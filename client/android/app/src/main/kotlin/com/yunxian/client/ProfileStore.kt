package com.yunxian.client

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import com.wireguard.config.Config
import com.wireguard.crypto.Key
import com.wireguard.crypto.KeyPair
import java.io.File
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONArray

/**
 * One phone identity per installation. All calls run on the VPN worker.
 * Only a public catalog crosses the Flutter bridge. The first entry is active.
 */
internal class ProfileStore(context: Context, private val namespace: String = "phone") {
    init {
        require(namespace == "phone" || namespace == "acceptance")
    }

    private val alias = "com.yunxian.client.$namespace.wireguard.v1"
    private val base = File(context.noBackupFilesDir, "wireguard-$namespace.v1")
    private val file = AtomicFile(base)
    private var publicCatalog: Map<String, Any?>? = null

    fun catalog(): Map<String, Any?> {
        publicCatalog?.let { return it }
        val (device, profiles) = read()
        val catalog = mapOf(
            "devicePublicKey" to device.publicKey.toBase64(),
            "profiles" to profiles.map { it.fields },
            "selectedId" to profiles.firstOrNull()?.id,
        )
        publicCatalog = catalog
        return catalog
    }

    fun save(data: Map<*, *>) {
        val (device, profiles) = read()
        val requested = data["id"] ?: ""
        require(requested is String) { "无效的服务器标识。" }
        if (requested.isNotEmpty()) requirePresent(profiles, requested)
        val id = requested.ifEmpty { UUID.randomUUID().toString() }
        val profile = WireGuardProfile.parse(id, data, device.publicKey)
        val others = profiles.filterNot { it.id == id }
        require(others.none { it.label.equals(profile.label, ignoreCase = true) }) {
            "服务器名称已存在。"
        }
        write(device, listOf(profile) + others)
    }

    fun select(id: String) {
        val (device, profiles) = read()
        val profile = requirePresent(profiles, id)
        write(device, listOf(profile) + profiles.filterNot { it.id == id })
    }

    fun remove(id: String) {
        val (device, profiles) = read()
        requirePresent(profiles, id)
        // Removing a server must never rotate the shared device identity.
        write(device, profiles.filterNot { it.id == id })
    }

    fun config(): Config {
        val (device, profiles) = read()
        val selected = profiles.firstOrNull() ?: throw IllegalArgumentException("请先添加个人服务器。")
        return selected.config(device)
    }

    private fun requirePresent(profiles: List<WireGuardProfile>, id: String) =
        profiles.singleOrNull { it.id == id } ?: throw IllegalArgumentException("服务器资料已变更，请重新选择。")

    // The instrumentation fixture is deliberately unable to clear the live identity.
    fun clearAcceptance() {
        check(namespace == "acceptance")
        publicCatalog = null
        file.delete()
        keyStore().deleteEntry(alias)
    }

    private fun keyStore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun storageKey(create: Boolean): SecretKey {
        val store = keyStore()
        if (store.containsAlias(alias)) return store.getKey(alias, null) as SecretKey
        check(create) { "本机密钥不可用。" }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build(),
        )
        return generator.generateKey()
    }

    private fun read(): Pair<KeyPair, List<WireGuardProfile>> {
        // Older Android AtomicFile versions recover an interrupted write from .bak.
        if (!base.exists() && !File("$base.bak").exists()) {
            val device = KeyPair()
            write(device, emptyList(), create = true)
            return device to emptyList()
        }
        val bytes = file.readFully()
        check(bytes.size >= IV_SIZE + KEY_SIZE + TAG_BITS / 8)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, storageKey(false), GCMParameterSpec(TAG_BITS, bytes, 0, IV_SIZE))
        val plain = cipher.doFinal(bytes, IV_SIZE, bytes.size - IV_SIZE)
        val rawKey = plain.copyOfRange(0, KEY_SIZE)
        try {
            val device = KeyPair(Key.fromBytes(rawKey))
            val records = JSONArray(String(plain, KEY_SIZE, plain.size - KEY_SIZE, Charsets.UTF_8))
            val profiles = List(records.length()) { index ->
                val row = records.getJSONObject(index)
                val data = row.keys().asSequence().associateWith { row.get(it) }
                WireGuardProfile.parse(row.getString("id"), data, device.publicKey)
            }
            return device to profiles
        } finally {
            rawKey.fill(0)
            plain.fill(0)
        }
    }

    private fun write(device: KeyPair, profiles: List<WireGuardProfile>, create: Boolean = false) {
        // Keep private bytes out of Strings, JSON and plaintext temporary files.
        val metadata = JSONArray(profiles.map { it.fields }).toString().toByteArray(Charsets.UTF_8)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, storageKey(create))
        check(cipher.iv.size == IV_SIZE)
        val rawKey = device.privateKey.bytes
        val plain = rawKey + metadata
        val bytes = try {
            cipher.iv + cipher.doFinal(plain)
        } finally {
            plain.fill(0)
            rawKey.fill(0)
        }
        publicCatalog = null
        val out = file.startWrite()
        try {
            out.write(bytes)
            out.fd.sync()
            file.finishWrite(out)
        } catch (error: Exception) {
            file.failWrite(out)
            throw error
        }
        // AtomicFile can report a failed rename only via logcat.
        check(file.readFully().contentEquals(bytes)) { "无法保存服务器资料。" }
    }

    private companion object {
        const val KEY_SIZE = 32
        const val IV_SIZE = 12
        const val TAG_BITS = 128
    }
}
