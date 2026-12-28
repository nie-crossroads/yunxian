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

/** Called under the owning store's lock or on the single VPN worker. */
internal class EncryptedFile(context: Context, private val namespace: String, kind: String, private val maxBytes: Long) {
    init {
        require(namespace == "phone" || namespace == "acceptance")
    }

    private val alias = "com.yunxian.client.$namespace.$kind.v1"
    private val base = File(context.noBackupFilesDir, "$kind-$namespace.v1")
    private val file = AtomicFile(base)

    fun read(): ByteArray? {
        if (!base.exists() && !File("$base.bak").exists()) return null
        val encrypted = file.openRead().use { input ->
            check(input.channel.size() in (IV_SIZE + TAG_BITS / 8 + 1L)..maxBytes)
            input.readBytes()
        }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, storageKey(false), GCMParameterSpec(TAG_BITS, encrypted, 0, IV_SIZE))
        return cipher.doFinal(encrypted, IV_SIZE, encrypted.size - IV_SIZE)
    }

    fun write(plain: ByteArray, create: Boolean) {
        val encrypted = try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, storageKey(create))
            check(cipher.iv.size == IV_SIZE)
            cipher.iv + cipher.doFinal(plain)
        } finally {
            plain.fill(0)
        }
        check(encrypted.size <= maxBytes)
        val out = file.startWrite()
        try {
            out.write(encrypted)
            out.fd.sync()
            file.finishWrite(out)
        } catch (error: Exception) {
            file.failWrite(out)
            throw error
        }
        check(file.readFully().contentEquals(encrypted)) { "无法保存加密文件。" }
    }

    fun clearAcceptance() {
        check(namespace == "acceptance")
        file.delete()
        keystore().deleteEntry(alias)
    }

    private fun keystore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun storageKey(create: Boolean): SecretKey {
        val store = keystore()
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

    private companion object {
        const val IV_SIZE = 12
        const val TAG_BITS = 128
    }
}
