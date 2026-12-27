package com.yunxian.client

import androidx.test.platform.app.InstrumentationRegistry
import com.wireguard.crypto.KeyPair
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

class ProfileStoreTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private fun freshStore() = ProfileStore(context, "acceptance")
    private val file = File(context.noBackupFilesDir, "wireguard-acceptance.v1")
    private val data = mapOf(
        "label" to "Synthetic peer",
        "endpoint" to "192.0.2.10:51820",
        "publicKey" to KeyPair().publicKey.toBase64(),
        "addresses" to "10.42.0.2/32",
        "allowedRoutes" to "0.0.0.0/0",
        "probeHost" to "10.42.0.1",
    )

    @Before
    @After
    fun resetFixture() {
        freshStore().clearAcceptance()
    }

    @Test
    fun identityAndSelectedProfilePersistAcrossReopeningAndDeletion() {
        val store = freshStore()
        val initial = store.catalog()
        assertNull(initial["selectedId"])
        val key = initial["devicePublicKey"] as String
        assertTrue(key.isNotBlank())
        assertThrows(IllegalArgumentException::class.java) { store.config() }

        store.save(data)
        val first = store.catalog()["selectedId"] as String
        val otherKey = KeyPair().publicKey
        store.save(data + mapOf("label" to "Other peer", "publicKey" to otherKey.toBase64()))
        val second = store.catalog()["selectedId"] as String
        assertTrue(first != second)
        val reopened = freshStore()
        assertTrue(reopened.config().peers.single().publicKey == otherKey)
        assertTrue(reopened.config().getInterface().keyPair.publicKey.toBase64() == key)
        reopened.select(first)
        assertEquals(first, freshStore().catalog()["selectedId"])
        assertThrows(IllegalArgumentException::class.java) { reopened.save(data) }
        reopened.save(data + mapOf("id" to first, "mtu" to 1300))
        assertEquals(1300, freshStore().config().getInterface().mtu.get())
        reopened.remove(first)
        assertEquals(second, reopened.catalog()["selectedId"])
        reopened.remove(second)
        assertTrue(freshStore().catalog() == initial)
    }

    @Test
    fun encryptedFileRejectsTamperingWithoutReplacingIdentity() {
        val store = freshStore()
        store.save(data)
        val records = store.catalog()["profiles"] as List<*>
        assertFalse((records.single() as Map<*, *>).containsKey("privateKey"))
        val keystore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val key = keystore.getKey("com.yunxian.client.acceptance.wireguard.v1", null)
        assertNull(key.encoded)
        val encrypted = file.readBytes()
        assertFalse(encrypted.toString(Charsets.UTF_8).contains(data.getValue("label")))
        encrypted[encrypted.lastIndex] = (encrypted.last().toInt() xor 1).toByte()
        file.writeBytes(encrypted)
        assertThrows(GeneralSecurityException::class.java) { freshStore().catalog() }
        assertTrue(file.readBytes().contentEquals(encrypted))
    }
}
