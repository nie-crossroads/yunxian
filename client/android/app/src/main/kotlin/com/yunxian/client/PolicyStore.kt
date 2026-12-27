package com.yunxian.client

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONObject

/** The policy has its own encrypted file and key, independent of the phone's WireGuard identity. */
internal class PolicyStore(context: Context, private val namespace: String = "phone") {
    init {
        require(namespace == "phone" || namespace == "acceptance")
    }

    private val app = context.applicationContext
    private val alias = "com.yunxian.client.$namespace.routing.v1"
    private val base = File(app.noBackupFilesDir, "routing-$namespace.v1")
    private val file = AtomicFile(base)

    fun load(): RoutingPolicy = synchronized(lock) {
        if (!base.exists() && !File("$base.bak").exists()) return@synchronized RoutingPolicy()
        val encrypted = file.openRead().use { input ->
            check(input.channel.size() in (IV_SIZE + TAG_BITS / 8 + 1L)..MAX_BYTES)
            input.readBytes()
        }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, storageKey(false), GCMParameterSpec(TAG_BITS, encrypted, 0, IV_SIZE))
        val plain = cipher.doFinal(encrypted, IV_SIZE, encrypted.size - IV_SIZE)
        try {
            val json = JSONObject(plain.toString(Charsets.UTF_8))
            val data = json.keys().asSequence().associateWith { key ->
                when (key) {
                    "apps", "domains" -> {
                        val rows = json.getJSONArray(key)
                        List(rows.length()) { index ->
                            val row = rows.getJSONObject(index)
                            row.keys().asSequence().associateWith { row.get(it) }
                        }
                    }
                    else -> json.get(key)
                }
            }
            RoutingPolicy.parse(data).also { check(it.version > 0) }
        } finally {
            plain.fill(0)
        }
    }

    fun save(data: Map<*, *>): RoutingPolicy = synchronized(lock) {
        val requested = RoutingPolicy.parse(data)
        val current = load()
        require(requested.version == current.version) { "规则已变更，请重新加载后再保存。" }
        require(current.version < Int.MAX_VALUE) { "规则版本已达到上限。" }
        DeviceApps.resolve(app, requested)
        val updated = requested.copy(version = current.version + 1)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, storageKey(current.version == 0))
        check(cipher.iv.size == IV_SIZE)
        val plain = JSONObject(updated.toMap()).toString().toByteArray(Charsets.UTF_8)
        val encrypted = try {
            cipher.iv + cipher.doFinal(plain)
        } finally {
            plain.fill(0)
        }
        check(encrypted.size <= MAX_BYTES)
        val out = file.startWrite()
        try {
            out.write(encrypted)
            out.fd.sync()
            file.finishWrite(out)
        } catch (error: Exception) {
            file.failWrite(out)
            throw error
        }
        check(file.readFully().contentEquals(encrypted)) { "无法保存分流规则。" }
        updated
    }

    fun clearAcceptance() = synchronized(lock) {
        check(namespace == "acceptance")
        file.delete()
        keystore().deleteEntry(alias)
    }

    private fun keystore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun storageKey(create: Boolean): SecretKey {
        val store = keystore()
        if (store.containsAlias(alias)) return store.getKey(alias, null) as SecretKey
        check(create) { "分流规则密钥不可用。" }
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

    private companion object {
        val lock = Any()
        const val IV_SIZE = 12
        const val TAG_BITS = 128
        const val MAX_BYTES = 2L * 1024 * 1024
    }
}
