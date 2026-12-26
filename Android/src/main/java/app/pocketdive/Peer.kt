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
    val pin: String, val bearer: String, val invitation: String,
    // Other addresses the host listens on (its Tailscale address), learned over
    // the pinned session, and the address that last worked. Never in the invite.
    val routes: List<String> = emptyList(), val preferred: String? = null
) {
    // Last address that worked first, then the invite's address, then the rest.
    val addresses: List<String>
        get() {
            val known = (listOf(ip) + routes).distinct()
            return (listOfNotNull(preferred?.takeIf { it in known }) + known).distinct()
        }

    fun withRoutes(learned: List<String>) =
        Peer(ip, platform, name, pin, bearer, invitation, cleanRoutes(learned), preferred)

    fun withPreferred(address: String) =
        if (address !in addresses || address == preferred) this
        else Peer(ip, platform, name, pin, bearer, invitation, routes, address)

    // What the vault stores: the untouched invite, then routes and the preferred address.
    val saved: String
        get() = if (routes.isEmpty() && preferred == null) invitation
            else "$invitation\tvia=${routes.joinToString(",")}\tlast=${preferred.orEmpty()}"

    private fun cleanRoutes(learned: List<String>) =
        learned.filter { it != ip && validAddress(it) }.distinct().take(3)

    companion object {
        private const val routesNotice = "XR1:via:"

        // A host notice listing every address it listens on. Null when it isn't one.
        fun parseRoutes(text: String): List<String>? {
            if (!text.startsWith(routesNotice) || text.length > 200) return null
            val list = text.removePrefix(routesNotice).split(',')
            return if (list.all(::validAddress)) list else null
        }

        fun validAddress(ip: String): Boolean {
            val address = ip.split('.').map {
                val n = it.toIntOrNull()
                if (n == null || n !in 0..255 || it != n.toString()) return false
                n
            }
            if (address.size != 4) return false
            val (a, b) = address
            return a == 10 || (a == 172 && b in 16..31) || (a == 192 && b == 168) ||
                (a == 100 && b in 64..127) || ip == "127.0.0.1"
        }

        // Reads a vault line: an invite alone (0.8 and earlier) or with saved routes.
        fun restore(line: String): Peer {
            val parts = line.split('\t')
            val peer = parse(parts[0])
            if (parts.size == 1) return peer
            require(parts.size == 3 && parts[1].startsWith("via=") && parts[2].startsWith("last="))
            val via = parts[1].removePrefix("via=").split(',').filter { it.isNotEmpty() }
            require(via.all(::validAddress))
            val routed = peer.withRoutes(via)
            val last = parts[2].removePrefix("last=")
            return if (last.isEmpty()) routed else routed.withPreferred(last)
        }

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
            require(validAddress(ip))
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
