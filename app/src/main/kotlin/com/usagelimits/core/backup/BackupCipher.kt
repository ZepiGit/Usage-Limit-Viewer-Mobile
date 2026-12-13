package com.usagelimits.core.backup

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec

/** Version 1 fixes the KDF cost and field sizes. No work factor comes from an untrusted file. */
internal object BackupCipher {
    private val header = "UsageLimits/Android/1\n".encodeToByteArray()
    private const val SALT_BYTES = 16
    private const val NONCE_BYTES = 12
    private const val TAG_BYTES = 16
    private const val ITERATIONS = 600_000
    private val payloadOffset = header.size + SALT_BYTES + NONCE_BYTES
    private val maxBytes = payloadOffset + TAG_BYTES + 1024 * 1024
    private val random = SecureRandom()

    fun read(input: InputStream): ByteArray {
        val output = ByteArrayOutputStream()
        val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            require(count > 0 && output.size() + count <= maxBytes)
            output.write(buffer, 0, count)
        }
        return output.toByteArray()
    }

    fun encrypt(plain: ByteArray, password: String): ByteArray {
        require(plain.size in 1..(maxBytes - payloadOffset - TAG_BYTES))
        val file = ByteArray(payloadOffset + plain.size + TAG_BYTES)
        header.copyInto(file)
        ByteArray(SALT_BYTES + NONCE_BYTES).also(random::nextBytes).copyInto(file, header.size)
        cipher(Cipher.ENCRYPT_MODE, file, password).doFinal(plain, 0, plain.size, file, payloadOffset)
        return file
    }

    fun decrypt(file: ByteArray, password: String): ByteArray {
        require(file.size in (payloadOffset + TAG_BYTES + 1)..maxBytes)
        require(header.indices.all { file[it] == header[it] })
        return cipher(Cipher.DECRYPT_MODE, file, password).doFinal(file, payloadOffset, file.size - payloadOffset)
    }

    private fun cipher(mode: Int, file: ByteArray, password: String): Cipher {
        require(BackupRules.password(password))
        val salt = file.copyOfRange(header.size, header.size + SALT_BYTES)
        val chars = password.toCharArray()
        val spec = PBEKeySpec(chars, salt, ITERATIONS, 256)
        chars.fill('\u0000')
        val key = try {
            SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256").generateSecret(spec).encoded
        } finally {
            spec.clearPassword()
        }
        return try {
            Cipher.getInstance("AES/GCM/NoPadding").apply {
                init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BYTES * 8, file, payloadOffset - NONCE_BYTES, NONCE_BYTES))
                updateAAD(file, 0, payloadOffset)
            }
        } finally {
            key.fill(0)
        }
    }
}
