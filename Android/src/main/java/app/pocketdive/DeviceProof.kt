// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.math.BigInteger
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import java.util.concurrent.Future
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

private val base64url = Base64.getUrlEncoder().withoutPadding()
private const val proofAlgorithm = "SHA256withECDSA"

internal fun deviceProofChallenge(message: String): String? {
    val prefix = "PH1:challenge:"
    if (!message.startsWith(prefix) || message.length != prefix.length + 43) return null
    val challenge = message.substring(prefix.length)
    val bytes = try {
        Base64.getUrlDecoder().decode(challenge)
    } catch (_: IllegalArgumentException) {
        return null
    }
    return challenge.takeIf { bytes.size == 32 && base64url.encodeToString(bytes) == it }
}

private fun BigInteger.p256Coordinate(): ByteArray {
    require(signum() >= 0 && bitLength() <= 256)
    val bytes = toByteArray()
    val offset = if (bytes.size == 33) 1 else 0
    return ByteArray(32).also { bytes.copyInto(it, it.size - bytes.size + offset, offset) }
}

internal fun signDeviceProof(challenge: String, key: KeyPair): String {
    val publicKey = key.public as ECPublicKey
    require(publicKey.params.curve.field.fieldSize == 256)
    val point = publicKey.w
    val uncompressed = byteArrayOf(4) + point.affineX.p256Coordinate() + point.affineY.p256Coordinate()
    val signature = Signature.getInstance(proofAlgorithm).apply {
        initSign(key.private)
        update("Pairhop control v1:$challenge".encodeToByteArray())
    }.sign()
    return "proof ${base64url.encodeToString(uncompressed)} ${base64url.encodeToString(signature)}"
}

internal object DeviceProof {
    private const val provider = "AndroidKeyStore"
    // Serialize key creation across connections and let the worker expire when idle.
    private val worker = ThreadPoolExecutor(0, 1, 30, TimeUnit.SECONDS, LinkedBlockingQueue<Runnable>())

    fun submit(pin: String, challenge: String, onProof: (String) -> Unit): Future<*> = worker.submit {
        val proof = try {
            signDeviceProof(challenge, deviceKey(pin))
        } catch (_: Exception) {
            null
        }
        if (proof != null && !Thread.currentThread().isInterrupted) onProof(proof)
    }

    private fun deviceKey(pin: String): KeyPair {
        val hash = MessageDigest.getInstance("SHA-256").digest(pin.encodeToByteArray())
        val alias = "app.pocketdive.control.${base64url.encodeToString(hash)}"
        val store = KeyStore.getInstance(provider).apply { load(null) }
        val entry = store.getEntry(alias, null)
        if (entry != null) {
            val existing = entry as KeyStore.PrivateKeyEntry
            return KeyPair(existing.certificate.publicKey, existing.privateKey)
        }
        return KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, provider).apply {
            initialize(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .build())
        }.generateKeyPair()
    }
}
