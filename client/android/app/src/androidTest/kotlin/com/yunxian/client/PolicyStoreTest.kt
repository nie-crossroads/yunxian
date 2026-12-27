package com.yunxian.client

import android.graphics.BitmapFactory
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.security.GeneralSecurityException
import java.security.KeyStore
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class PolicyStoreTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val file = File(context.noBackupFilesDir, "routing-acceptance.v1")
    private fun store() = PolicyStore(context, "acceptance")
    private val sample = RoutingPolicy(
        lan = false,
        apps = listOf(AppRule("org.example.app", "示例", "server")),
        domains = listOf(DomainRule("example.org", "direct")),
    )

    @Before
    @After
    fun resetFixture() {
        store().clearAcceptance()
    }

    @Test
    fun reloadsRulesRejectsStaleOrInvalidEditsAndAdvancesVersion() {
        assertEquals(RoutingPolicy(), store().load())
        val first = store().save(sample.toMap())
        assertEquals(sample.copy(version = 1), first)
        assertEquals(first, store().load())
        val before = file.readBytes()
        assertThrows(IllegalArgumentException::class.java) { store().save(sample.toMap()) }
        assertThrows(IllegalArgumentException::class.java) { store().save(first.copy(mode = "bad").toMap()) }
        assertTrue(before.contentEquals(file.readBytes()))
        val next = store().save(first.copy(mode = "global").toMap())
        assertEquals(2, next.version)
        assertEquals(next, store().load())
    }

    @Test
    fun encryptedStoreRejectsTamperingAndPreservesFailedInput() {
        store().save(sample.toMap())
        val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        assertNull(keys.getKey("com.yunxian.client.acceptance.routing.v1", null).encoded)
        val encrypted = file.readBytes()
        val text = encrypted.toString(Charsets.UTF_8)
        assertFalse(text.contains("org.example.app") || text.contains("example.org"))
        encrypted[encrypted.lastIndex] = (encrypted.last().toInt() xor 1).toByte()
        file.writeBytes(encrypted)
        assertThrows(GeneralSecurityException::class.java) { store().load() }
        assertThrows(GeneralSecurityException::class.java) { store().save(sample.toMap()) }
        assertTrue(file.readBytes().contentEquals(encrypted))
    }

    @Test
    fun launcherAppsAreDistinctAndExcludeTheVpnUid() {
        val apps = DeviceApps.list(context)
        assertTrue(apps.isNotEmpty())
        assertEquals(apps.size, apps.distinctBy { it["packageName"] }.size)
        var bytes = 0
        for (app in apps) {
            val rule = AppRule(app["packageName"] as String, app["label"] as String, "excluded")
            val policy = RoutingPolicy.parse(RoutingPolicy(apps = listOf(rule)).toMap())
            val resolved = DeviceApps.resolve(context, policy)
            assertTrue(resolved.size == 1 && context.applicationInfo.uid !in resolved)
            val icon = app["icon"] as? ByteArray ?: continue
            val image = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(icon, 0, icon.size, image)
            assertTrue(image.outWidth == 64 && image.outHeight == 64 && image.outMimeType == "image/png")
            bytes += icon.size
        }
        assertTrue(bytes <= 2 * 1024 * 1024)
    }
}
