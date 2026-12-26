// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import org.junit.Assert.*
import org.junit.Test

class DeviceProofTest {
    private val encoder = Base64.getUrlEncoder().withoutPadding()
    private val decoder = Base64.getUrlDecoder()

    @Test fun challengeRequiresCanonicalBase64urlAndExactly32Bytes() {
        val challenge = encoder.encodeToString(ByteArray(32))
        assertEquals(challenge, deviceProofChallenge("PH1:challenge:$challenge"))
        assertNull(deviceProofChallenge("PH1:challenge:$challenge="))
        assertNull(deviceProofChallenge("PH1:challenge:${challenge.dropLast(1)}B"))
        assertNull(deviceProofChallenge("PH1:challenge:${encoder.encodeToString(ByteArray(31))}"))
        assertNull(deviceProofChallenge("PH1:challenge:${encoder.encodeToString(ByteArray(33))}"))
        assertNull(deviceProofChallenge("PH1:challenge:${challenge.dropLast(1)}+"))
        assertNull(deviceProofChallenge("PH1:ready"))
    }

    @Test fun proofSendsAnUncompressedP256PointAndBindsTheExactChallenge() {
        val key = KeyPairGenerator.getInstance("EC").apply {
            initialize(ECGenParameterSpec("secp256r1"))
        }.generateKeyPair()
        val challenge = encoder.encodeToString(ByteArray(32) { it.toByte() })
        val fields = signDeviceProof(challenge, key).split(" ")
        assertEquals(3, fields.size)
        assertEquals("proof", fields[0])
        val publicBytes = decoder.decode(fields[1])
        assertEquals(65, publicBytes.size)
        assertEquals(4.toByte(), publicBytes.first())
        val point = (key.public as ECPublicKey).w
        assertEquals(point.affineX, BigInteger(1, publicBytes.copyOfRange(1, 33)))
        assertEquals(point.affineY, BigInteger(1, publicBytes.copyOfRange(33, 65)))
        assertEquals(fields[1], encoder.encodeToString(publicBytes))
        val signature = decoder.decode(fields[2])
        assertEquals(fields[2], encoder.encodeToString(signature))
        val verifier = Signature.getInstance("SHA256withECDSA").apply { initVerify(key.public) }
        verifier.update("Pairhop control v1:$challenge".encodeToByteArray())
        assertTrue(verifier.verify(signature))
        verifier.update("Pairhop control v1:${encoder.encodeToString(ByteArray(32))}".encodeToByteArray())
        assertFalse(verifier.verify(signature))
    }
}
