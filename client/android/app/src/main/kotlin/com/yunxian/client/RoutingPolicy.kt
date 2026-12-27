package com.yunxian.client

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.util.DisplayMetrics
import androidx.core.graphics.createBitmap
import java.io.ByteArrayOutputStream
import java.net.IDN
import java.text.Collator
import java.util.Locale

internal data class AppRule(val packageName: String, val label: String, val action: String)
internal data class DomainRule(val domain: String, val action: String)

internal data class RoutingPolicy(
    val mode: String = "rule",
    val lan: Boolean = true,
    val version: Int = 0,
    val apps: List<AppRule> = emptyList(),
    val domains: List<DomainRule> = emptyList(),
) {
    fun toMap(): Map<String, Any> = mapOf(
        "mode" to mode,
        "lan" to lan,
        "version" to version,
        "apps" to apps.map {
            mapOf("packageName" to it.packageName, "label" to it.label, "action" to it.action)
        },
        "domains" to domains.map { mapOf("domain" to it.domain, "action" to it.action) },
    )

    companion object {
        private const val MAX_RULES = 512
        private const val INVALID_DOMAIN = "请填写有效域名，省略协议、端口、通配符和路径。"
        private val domainLabel = Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")

        fun parse(data: Map<*, *>): RoutingPolicy {
            require(data.keys == setOf("mode", "lan", "version", "apps", "domains")) { "规则资料不完整。" }
            val mode = data["mode"]
            val lan = data["lan"]
            val version = data["version"]
            require(mode is String && mode in setOf("rule", "global", "direct")) { "请选择有效的分流模式。" }
            require(lan is Boolean) { "局域网开关无效。" }
            require(version is Int && version >= 0) { "规则版本无效。" }

            val apps = rows(data["apps"]).map { row ->
                require(row.keys == setOf("packageName", "label", "action")) { "应用规则格式无效。" }
                val name = row["packageName"]
                val label = row["label"]
                val action = row["action"]
                require(name is String && validPackage(name)) { "应用包名无效。" }
                require(name != OWN_PACKAGE) { "不能为云弦本身设置分流规则。" }
                require(label is String && label.isNotBlank() && label.length <= MAX_LABEL &&
                    label.none(::unsafeChar)) { "应用名称无效。" }
                require(action is String && action in setOf("default", "server", "direct", "excluded")) {
                    "请选择有效的应用策略。"
                }
                AppRule(name, label.trim(), action)
            }
            require(apps.distinctBy { it.packageName }.size == apps.size) { "同一应用只能设置一条规则。" }

            val domains = rows(data["domains"]).map { row ->
                require(row.keys == setOf("domain", "action")) { "域名规则格式无效。" }
                val action = row["action"]
                require(action == "direct" || action == "server") { "请选择有效的域名策略。" }
                DomainRule(normalizeDomain(row["domain"]), action as String)
            }
            require(domains.distinctBy { it.domain }.size == domains.size) { "同一域名只能设置一条规则。" }
            return RoutingPolicy(mode, lan, version, apps, domains)
        }

        private fun rows(value: Any?): List<Map<*, *>> {
            require(value is List<*> && value.size <= MAX_RULES) { "应用规则和域名规则各限 512 条。" }
            return value.map { it as? Map<*, *> ?: throw IllegalArgumentException("规则格式无效。") }
        }

        private fun normalizeDomain(value: Any?): String {
            require(value is String && value.length in 1..254 && value.none(::unsafeChar)) { INVALID_DOMAIN }
            val ascii = try {
                IDN.toASCII(value.trim(), IDN.USE_STD3_ASCII_RULES).lowercase(Locale.ROOT).removeSuffix(".")
            } catch (_: IllegalArgumentException) {
                throw IllegalArgumentException(INVALID_DOMAIN)
            }
            val parts = ascii.split('.')
            require(ascii.length <= 253 && parts.size >= 2 && parts.all(domainLabel::matches) &&
                parts.last().first() in 'a'..'z') { INVALID_DOMAIN }
            return ascii
        }
    }
}

private const val OWN_PACKAGE = "com.yunxian.client"
private const val MAX_LABEL = 128
private val packagePart = Regex("[a-zA-Z][a-zA-Z0-9_]*")
private fun validPackage(name: String) =
    name.length in 3..255 && '.' in name && name.split('.').all(packagePart::matches)

private fun unsafeChar(c: Char) = c.isISOControl() || c.category == CharCategory.FORMAT ||
    c.category == CharCategory.LINE_SEPARATOR || c.category == CharCategory.PARAGRAPH_SEPARATOR

internal object DeviceApps {
    private const val ICON_SIZE = 64
    private const val ICON_BUDGET = 2 * 1024 * 1024
    private const val MAX_PNG = 20 * 1024

    /** Called on demand. Never store a package inventory or put icons in a policy. */
    @Suppress("DEPRECATION")
    fun list(context: Context): List<Map<String, Any>> {
        val pm = context.packageManager
        val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val apps = pm.queryIntentActivities(intent, 0).asSequence()
            .mapNotNull { it.activityInfo }
            .filter { it.enabled && it.exported }
            .map { it.applicationInfo }
            .filter {
                it.enabled && it.uid != context.applicationInfo.uid && it.packageName != context.packageName &&
                    it.packageName != OWN_PACKAGE && validPackage(it.packageName)
            }
            .distinctBy { it.packageName }
            .toList()
        val bitmap = createBitmap(ICON_SIZE, ICON_SIZE)
        val canvas = Canvas(bitmap)
        val png = ByteArrayOutputStream()
        var remaining = ICON_BUDGET
        return try {
            val order = Collator.getInstance()
            apps.map { app ->
                val label = try {
                    app.loadLabel(pm).toString().filterNot(::unsafeChar).trim()
                } catch (_: RuntimeException) {
                    ""
                }
                val row = mutableMapOf<String, Any>(
                    "packageName" to app.packageName,
                    "label" to label.ifBlank { app.packageName }.take(MAX_LABEL).dropLastWhile { it.isHighSurrogate() },
                )
                if (remaining > 0 && drawIcon(pm, app, bitmap, canvas, png) &&
                    png.size() in 1..minOf(MAX_PNG, remaining)) {
                    row["icon"] = png.toByteArray()
                    remaining -= png.size()
                }
                row
            }.sortedWith { a, b -> order.compare(a["label"] as String, b["label"] as String) }
        } finally {
            bitmap.recycle()
        }
    }

    private fun drawIcon(
        pm: PackageManager,
        app: ApplicationInfo,
        bitmap: Bitmap,
        canvas: Canvas,
        png: ByteArrayOutputStream,
    ): Boolean {
        if (app.icon == 0) return false
        return try {
            val icon = pm.getResourcesForApplication(app)
                .getDrawableForDensity(app.icon, DisplayMetrics.DENSITY_MEDIUM, null) ?: return false
            bitmap.eraseColor(0)
            icon.setBounds(0, 0, ICON_SIZE, ICON_SIZE)
            icon.draw(canvas)
            png.reset()
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, png)
        } catch (_: PackageManager.NameNotFoundException) {
            false
        } catch (_: RuntimeException) {
            false
        }
    }

    @Suppress("DEPRECATION")
    fun resolve(context: Context, policy: RoutingPolicy): Map<Int, String> {
        val pm = context.packageManager
        return resolve(policy, context.packageName, context.applicationInfo.uid) { name ->
            try {
                pm.getApplicationInfo(name, 0).uid
            } catch (_: PackageManager.NameNotFoundException) {
                null
            }
        }
    }

    /** Always resolve packages anew. Android can reuse a UID after an uninstall. */
    internal fun resolve(
        policy: RoutingPolicy,
        ownPackage: String,
        ownUid: Int,
        uidFor: (String) -> Int?,
    ): Map<Int, String> {
        val actions = mutableMapOf<Int, String>()
        for (app in policy.apps) {
            require(app.packageName != ownPackage && app.packageName != OWN_PACKAGE) {
                "不能为云弦本身设置分流规则。"
            }
            val uid = uidFor(app.packageName) ?: continue
            require(uid != ownUid) { "不能为与云弦共用身份的应用设置分流规则。" }
            val previous = actions.put(uid, app.action)
            require(previous == null || previous == app.action) {
                "有应用共用同一个系统身份，请将它们的分流策略设为一致。"
            }
        }
        return actions
    }
}
