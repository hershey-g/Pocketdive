// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.Base64
import javax.net.ssl.X509TrustManager

// Never include the invitation in toString(), diagnostics, or saved instance state.
internal class Peer private constructor(
    val ip: String, val platform: String, val name: String,
    val pin: String, val bearer: String, val invitation: String
) {
    companion object {
        private fun decode(value: String): ByteArray {
            val bytes = Base64.getUrlDecoder().decode(value)
            require(Base64.getUrlEncoder().withoutPadding().encodeToString(bytes) == value)
            return bytes
        }

        fun parse(input: String): Peer {
            require(input.length <= 2048)
            val raw = input.trim()
            val fields = raw.split(':')
            require(fields.size == 6 && fields[0] == "R1")
            val ip = fields[1]
            val address = ip.split('.').map {
                val n = it.toIntOrNull()
                require(n != null && n in 0..255 && it == n.toString())
                n
            }
            require(address.size == 4)
            val (a, b) = address
            require(a == 10 || (a == 172 && b in 16..31) || (a == 192 && b == 168) ||
                (a == 100 && b in 64..127) || ip == "127.0.0.1")
            require(fields[2] in listOf("darwin", "windows"))
            val name = decode(fields[3]).decodeToString(throwOnInvalidSequence = true)
            require(name.isNotBlank() && name.none {
                it.isISOControl() || it.category == CharCategory.FORMAT || it in "\u2028\u2029"
            })
            require(decode(fields[4]).size == 32 && decode(fields[5]).size == 32)
            return Peer(ip, fields[2], name, fields[4], fields[5], raw)
        }
    }
}

// R1 pins the full DER leaf. The self-signed host certificate has no address SAN.
internal class HostTrust(peer: Peer) : X509TrustManager {
    private val expected = Base64.getUrlDecoder().decode(peer.pin)
    fun matches(der: ByteArray) =
        MessageDigest.isEqual(expected, MessageDigest.getInstance("SHA-256").digest(der))

    override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
        if (chain.isEmpty() || !matches(chain.first().encoded)) throw CertificateException()
    }

    override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {
        throw CertificateException()
    }

    override fun getAcceptedIssuers() = emptyArray<X509Certificate>()
}
