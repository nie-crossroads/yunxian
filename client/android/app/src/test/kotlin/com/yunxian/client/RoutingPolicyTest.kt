package com.yunxian.client

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Test

class RoutingPolicyTest {
    private val base = RoutingPolicy()
    private val app = AppRule("org.example.demo", "示例", "server")

    private fun parse(policy: RoutingPolicy) = RoutingPolicy.parse(policy.toMap())
    private fun reject(policy: RoutingPolicy) {
        assertThrows(IllegalArgumentException::class.java) { parse(policy) }
    }

    @Test
    fun defaultsAndAllActionsRoundTrip() {
        assertEquals(RoutingPolicy("rule", true, 0, emptyList(), emptyList()), parse(base))
        val apps = listOf("server", "direct", "excluded", "default").mapIndexed { index, action ->
            app.copy(packageName = "org.example.app$index", action = action)
        }
        val domains = listOf(DomainRule("example.org", "server"), DomainRule("sub.example.org", "direct"))
        for (mode in listOf("rule", "global", "direct")) {
            val policy = RoutingPolicy(mode, false, 42, apps, domains)
            assertEquals(policy, parse(policy))
        }
    }

    @Test
    fun normalizesDomainsAndDetectsDuplicatesBeforeSaving() {
        val rule = DomainRule("  Example.ORG. ", "direct")
        val idn = DomainRule("例子.测试", "server")
        val result = parse(base.copy(domains = listOf(rule, idn)))
        assertEquals(listOf("example.org", "xn--fsqu00a.xn--0zwm56d"), result.domains.map { it.domain })
        assertEquals(result, parse(result))
        reject(base.copy(domains = listOf(rule, DomainRule("example.org", "server"))))
        reject(base.copy(domains = listOf(idn, result.domains.last())))
    }

    @Test
    fun rejectsNonDomainTargetsAndUnsupportedDomainActions() {
        for (target in listOf(
            "", ".", "local", "127.0.0.1", "[fd00::1]", "*.example.org", "https://example.org",
            "user@example.org", "example.org:80", "example.org/path", "-x.org", "x..org",
            "x.org\n", "x\u202E.org", "a".repeat(64) + ".org", ("a.".repeat(126) + "xx"),
        )) {
            reject(base.copy(domains = listOf(DomainRule(target, "direct"))))
        }
        reject(base.copy(domains = listOf(DomainRule("example.org", "excluded"))))
        reject(base.copy(domains = listOf(DomainRule("example.org", "default"))))
    }

    @Test
    fun rejectsMalformedBridgeValuesAndEmbeddedIcons() {
        val row = mapOf("packageName" to app.packageName, "label" to app.label, "action" to app.action)
        for (invalid in listOf(
            base.toMap() - "lan", base.toMap() + ("mode" to "other"), base.toMap() + ("lan" to 1),
            base.toMap() + ("version" to -1), base.toMap() + ("version" to 2.0),
            base.toMap() + ("apps" to listOf(row + ("icon" to byteArrayOf(1)))),
            base.toMap() + ("apps" to listOf("other")), base.toMap() + ("domains" to mapOf("x" to "y")),
        )) {
            assertThrows(IllegalArgumentException::class.java) { RoutingPolicy.parse(invalid) }
        }
    }

    @Test
    fun validatesPackageIdentitiesAndRuleLimits() {
        for (name in listOf("", "demo", "a.b.", "a..b", "org.1app", "org.demo apk", "com.yunxian.client")) {
            reject(base.copy(apps = listOf(app.copy(packageName = name, action = "excluded"))))
        }
        reject(base.copy(apps = listOf(app.copy(action = "global"))))
        reject(base.copy(apps = listOf(app.copy(label = "a".repeat(129)))))
        reject(base.copy(apps = listOf(app.copy(label = "a\nb"))))
        reject(base.copy(apps = listOf(app, app.copy(action = "direct"))))
        val apps = List(512) { app.copy(packageName = "org.example.app$it") }
        val domains = List(512) { DomainRule("domain$it.example.org", "server") }
        assertEquals(512, parse(base.copy(apps = apps, domains = domains)).apps.size)
        reject(base.copy(apps = apps + app))
        reject(base.copy(domains = domains + DomainRule("more.example.org", "direct")))
    }

    @Test
    fun resolvesInstalledPackagesEachTimeAndCollapsesMatchingUids() {
        val mirror = app.copy(packageName = "org.example.mirror")
        val removed = app.copy(packageName = "org.example.removed", action = "excluded")
        val policy = base.copy(apps = listOf(app, mirror, removed))
        for (uid in listOf(10200, 10301)) {
            val actual = DeviceApps.resolve(policy, "org.test.vpn", 10000) {
                if (it == removed.packageName) null else uid
            }
            assertEquals(mapOf(uid to "server"), actual)
        }
    }

    @Test
    fun rejectsHostUidAndConflictingSharedUidWithoutDisclosingPackages() {
        val mirror = app.copy(packageName = "org.example.mirror", action = "excluded")
        val rules = base.copy(apps = listOf(app, mirror))
        val error = assertThrows(IllegalArgumentException::class.java) {
            DeviceApps.resolve(rules, "org.test.vpn", 10000) { 10200 }
        }
        assertFalse(error.message.orEmpty().contains("org.example"))
        assertThrows(IllegalArgumentException::class.java) {
            DeviceApps.resolve(base.copy(apps = listOf(mirror)), "org.test.vpn", 10000) { 10000 }
        }
        assertThrows(IllegalArgumentException::class.java) {
            DeviceApps.resolve(base.copy(apps = listOf(mirror)), mirror.packageName, 10000) { null }
        }
    }
}
