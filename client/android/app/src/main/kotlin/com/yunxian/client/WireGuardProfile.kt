package com.yunxian.client

import com.wireguard.config.Config
import com.wireguard.config.InetAddresses
import com.wireguard.config.InetEndpoint
import com.wireguard.config.InetNetwork
import com.wireguard.config.Interface
import com.wireguard.config.Peer
import com.wireguard.crypto.Key
import com.wireguard.crypto.KeyPair
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress

/** Typed inputs only. Never interpolate the editor's text into a wg-quick file. */
internal class WireGuardProfile private constructor(
    val fields: Map<String, Any>,
    private val endpoint: InetEndpoint,
    private val publicKey: Key,
    private val addresses: List<InetNetwork>,
    private val routes: List<InetNetwork>,
    private val dns: List<InetAddress>,
) {
    val id get() = fields.getValue("id") as String
    val label get() = fields.getValue("label") as String

    fun config(device: KeyPair): Config {
        // Resolve before starting GoBackend, whose DNS retry logs include the host name.
        val resolved = endpoint.resolved.orElseThrow {
            IllegalArgumentException("无法解析服务器地址，请检查网络或主机名。")
        }
        val local = Interface.Builder()
            .setKeyPair(device)
            .addAddresses(addresses)
            .addDnsServers(dns)
            .setMtu(fields.getValue("mtu") as Int)
            .build()
        val peer = Peer.Builder()
            .setEndpoint(resolved)
            .setPublicKey(publicKey)
            .addAllowedIps(routes)
            .setPersistentKeepalive(fields.getValue("persistentKeepalive") as Int)
            .build()
        return Config.Builder().setInterface(local).addPeer(peer).build()
    }

    companion object {
        fun parse(id: String, input: Map<*, *>, deviceKey: Key): WireGuardProfile {
            fun text(name: String): String {
                val raw = input[name] ?: return ""
                require(raw is String && raw.none { it.isISOControl() }) { "服务器资料包含无效字符。" }
                return raw.trim()
            }
            fun number(name: String, default: Int, limits: IntRange, error: String): Int {
                val value = input[name] ?: default
                require(value is Int && value in limits) { error }
                return value
            }
            fun items(name: String) = text(name).split(',').map { it.trim() }

            val label = text("label")
            require(label.length in 1..64) { "请填写 1 至 64 个字符的服务器名称。" }
            val endpointText = text("endpoint")
            val endpoint = validated("请填写服务器地址和有效端口，IPv6 地址需用方括号括起。") {
                val parsed = InetEndpoint.parse(endpointText)
                val host = endpointText.substringBeforeLast(':')
                require(parsed.port > 0 && endpointText.substringAfterLast(':').all { it in '0'..'9' })
                when {
                    host.startsWith('[') && host.endsWith(']') ->
                        require(ip(host.drop(1).dropLast(1)) is Inet6Address)
                    host.all { it in '0'..'9' || it == '.' } -> require(ip(host) is Inet4Address)
                    else -> require(InetAddresses.isHostname(host))
                }
                parsed
            }
            val publicKey = validated("请填写有效的 WireGuard 服务器公钥。") {
                val raw = text("publicKey")
                Key.fromBase64(raw).also {
                    require(it.toBase64() == raw && it.bytes.any { byte -> byte.toInt() != 0 })
                }
            }
            require(publicKey != deviceKey) { "请填写服务器公钥，不能使用本机公钥。" }
            val addresses = validated("请填写有效的设备隧道地址和前缀长度。") {
                items("addresses").map { cidr(it) }.onEach {
                    require(it.address.isUnicast() && it.mask > 0)
                }
            }
            val families = addresses.map { it.address is Inet4Address }
            require(true in families && families.distinct().size == addresses.size) {
                "请填写一个 IPv4 隧道地址，可另加一个 IPv6 地址。"
            }
            val routes = validated("路由需使用有效的网络地址和前缀长度，并有相应的隧道地址。") {
                items("allowedRoutes").map { cidr(it) }.onEach {
                    require((it.address is Inet4Address) in families && it.isNetwork())
                }
            }
            if (routes.any { it.mask == 0 && it.address is Inet4Address } && addresses.size > 1) {
                require(routes.any { it.mask == 0 && it.address is Inet6Address }) {
                    "双栈全局连接还需添加 IPv6 默认路由 ::/0。"
                }
            }
            fun routed(host: InetAddress) = host.isUnicast() &&
                addresses.none { it.address == host } && routes.any { it.includes(host) }
            val dns = validated("DNS 需填写隧道路由范围内的 IP 地址或留空。") {
                if (text("dns").isEmpty()) emptyList() else items("dns").map { ip(it) }.onEach {
                    require(routed(it))
                }
            }
            val probe = validated("验证地址需填写隧道路由内的 IPv4 地址，不能是设备自身地址。") {
                ip(text("probeHost")).also { require(it is Inet4Address && routed(it)) }
            }
            val fields = mapOf(
                "id" to id,
                "label" to label,
                "endpoint" to endpointText,
                "publicKey" to publicKey.toBase64(),
                "addresses" to items("addresses").joinToString(","),
                "allowedRoutes" to items("allowedRoutes").joinToString(","),
                "dns" to items("dns").joinToString(","),
                "probeHost" to probe.hostAddress!!,
                "probePort" to number("probePort", 443, 1..65535, "验证端口范围为 1 至 65535。"),
                "mtu" to number("mtu", 1420, 1280..1500, "MTU 范围为 1280 至 1500。"),
                "persistentKeepalive" to number(
                    "persistentKeepalive", 25, 0..65535, "保活间隔范围为 0 至 65535 秒。",
                ),
            )
            return WireGuardProfile(fields, endpoint, publicKey, addresses, routes, dns)
        }

        // Library parser exceptions may contain raw user input.
        private inline fun <T> validated(message: String, block: () -> T): T = try {
            block()
        } catch (_: Exception) {
            throw IllegalArgumentException(message)
        }

        private fun ip(text: String): InetAddress {
            require('%' !in text && '[' !in text && ']' !in text)
            val host = InetAddresses.parse(text)
            if (host is Inet4Address) require(host.hostAddress == text)
            return host
        }

        private fun InetAddress.isUnicast(): Boolean {
            if (isAnyLocalAddress || isMulticastAddress || isLoopbackAddress || isLinkLocalAddress) return false
            return this !is Inet4Address || (address[0].toInt() and 255) in 1..223
        }

        private fun cidr(text: String): InetNetwork {
            val address = ip(text.substringBefore('/'))
            val length = text.substringAfter('/', "")
            require(length.isNotEmpty() && length.all { it in '0'..'9' })
            return InetNetwork.parse(text).also { require(it.address == address) }
        }

        private fun InetNetwork.isNetwork(): Boolean {
            val bytes = address.address
            return (mask until bytes.size * 8).all { bit ->
                bytes[bit / 8].toInt() and (128 shr (bit % 8)) == 0
            }
        }

        private fun InetNetwork.includes(host: InetAddress): Boolean {
            val network = address.address
            val target = host.address
            return network.size == target.size && (0 until mask).all { bit ->
                val changed = network[bit / 8].toInt() xor target[bit / 8].toInt()
                changed and (128 shr (bit % 8)) == 0
            }
        }
    }
}
