package com.example.ideaboard

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Encrypts cloud sign-in tokens with a non-exportable Keystore key. */
object SecretsChannel {
    private const val KEYSTORE = "AndroidKeyStore"
    private const val ALIAS = "ideaboard_cloud_secrets"
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val IV_SIZE = 12

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "ideaboard/secrets").setMethodCallHandler { call, result ->
            val data = call.argument<ByteArray>("data")
            if (data == null) {
                result.error("args", "data is required", null)
                return@setMethodCallHandler
            }
            try {
                when (call.method) {
                    "protect" -> result.success(protect(data))
                    "unprotect" -> result.success(unprotect(data))
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("crypto", e.message, null)
            }
        }
    }

    // Synchronized: the app engine and the background engine may both ask for
    // the key at the same time; generating it twice would orphan a ciphertext.
    @Synchronized
    private fun key(): SecretKey {
        val store = KeyStore.getInstance(KEYSTORE).apply { load(null) }
        (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE)
        generator.init(
            KeyGenParameterSpec.Builder(
                ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return generator.generateKey()
    }

    private fun protect(data: ByteArray): ByteArray {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key())
        return cipher.iv + cipher.doFinal(data)
    }

    private fun unprotect(data: ByteArray): ByteArray {
        require(data.size > IV_SIZE) { "invalid data" }
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, data, 0, IV_SIZE))
        return cipher.doFinal(data, IV_SIZE, data.size - IV_SIZE)
    }
}
