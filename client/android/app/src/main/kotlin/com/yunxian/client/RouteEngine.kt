package com.yunxian.client

import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.VpnService
import android.os.Build
import androidx.annotation.Keep
import com.wireguard.config.Config
import java.net.InetAddress
import java.net.InetSocketAddress
import org.json.JSONObject

/** Owns one Android TUN. Only the native forwarding engine can request socket protection. */
@Keep
internal class RouteEngine(private val service: VpnService) {
    private val connectivity = service.getSystemService(ConnectivityManager::class.java)

    private external fun startNative(fd: Int, options: ByteArray, secret: ByteArray,
                                    sites: ByteArray, countries: ByteArray): Int
    private external fun statsNative(stop: Boolean): LongArray?
    private external fun healthNative(command: Int): Int

    @Keep
    private fun protectSocket(fd: Int): Boolean = service.protect(fd)

    @Keep
    private fun ownerUid(protocol: Int, local: ByteArray, localPort: Int, remote: ByteArray, remotePort: Int): Int {
        if (Build.VERSION.SDK_INT < 29) return -1
        return try {
            connectivity.getConnectionOwnerUid(protocol,
                InetSocketAddress(InetAddress.getByAddress(local), localPort),
                InetSocketAddress(InetAddress.getByAddress(remote), remotePort))
        } catch (_: SecurityException) {
            -1
        }
    }

    fun start(policy: RoutingPolicy, config: Config?, probe: InetSocketAddress?): InetAddress {
        val useRules = policy.mode == "rule"
        val direct = policy.mode == "direct"
        check(direct == (config == null))
        val actions = if (useRules) DeviceApps.resolve(service, policy) else emptyMap()
        val uidRules = actions.filterValues { it == "server" || it == "direct" }
        check(uidRules.isEmpty() || Build.VERSION.SDK_INT >= 29)
        val options = JSONObject(policy.toMap())
            .put("apps", JSONObject(uidRules.mapKeys { it.key.toString() }))
        fun asset(name: String) = if (useRules) {
            service.assets.open("routing/$name").use { it.readBytes() }
        } else ByteArray(0)
        val sites = asset("geosite.dat")
        val countries = asset("country.mmdb")
        val local = config?.`interface`
        val peer = config?.peers?.single()
        val mtu = local?.mtu?.orElse(1420) ?: 1420
        val builder = service.Builder().setSession("云弦").setMtu(mtu).setBlocking(false)
        if (Build.VERSION.SDK_INT >= 29) builder.setMetered(false)
        if (useRules) {
            for (app in policy.apps.filter { it.action == "excluded" }) {
                try {
                    builder.addDisallowedApplication(app.packageName)
                } catch (_: PackageManager.NameNotFoundException) {
                    // Keep the saved rule for a later installation.
                }
            }
        }
        val address: InetAddress
        if (local != null && peer != null) {
            address = local.addresses.first { it.address.address.size == 4 }.address
            local.addresses.forEach { builder.addAddress(it.address, it.mask) }
            local.dnsServers.forEach { builder.addDnsServer(it) }
            peer.allowedIps.forEach { builder.addRoute(it.address, it.mask) }
            if (peer.allowedIps.none { it.mask == 0 }) {
                builder.allowFamily(android.system.OsConstants.AF_INET)
                builder.allowFamily(android.system.OsConstants.AF_INET6)
            }
            val target = checkNotNull(probe)
            options.put("addresses", org.json.JSONArray(local.addresses.map { it.address.hostAddress }))
                .put("dns", org.json.JSONArray(local.dnsServers.map { it.hostAddress }))
                .put("routes", org.json.JSONArray(peer.allowedIps.map { it.toString() }))
                .put("endpoint", peer.endpoint.get().toString())
                .put("publicKey", peer.publicKey.toBase64())
                .put("keepalive", peer.persistentKeepalive.orElse(0))
                .put("probe", "${target.address.hostAddress}:${target.port}")
        } else {
            // Direct mode needs no server or WireGuard credentials.
            address = InetAddress.getByName("10.254.251.1")
            builder.addAddress(address, 32).addRoute("0.0.0.0", 0)
            builder.addAddress("fd73:7978::1", 128).addRoute("::", 0)
        }
        val bytes = options.put("mtu", mtu).toString().toByteArray()
        checkNotNull(builder.establish()).use { tun ->
            val secret = local?.keyPair?.privateKey?.bytes ?: ByteArray(0)
            try {
                check(startNative(tun.fd, bytes, secret, sites, countries) == 0)
            } finally {
                secret.fill(0)
            }
        }
        return address
    }

    fun stats() = RouteStats(checkNotNull(statsNative(false)))
    fun pollProbe() = healthNative(0)
    fun startProbe(rebind: Boolean) = healthNative(if (rebind) 2 else 1)
    fun cancelProbe() { healthNative(3) }
    fun close() = statsNative(true)?.let(::RouteStats)

    companion object {
        init {
            System.loadLibrary("yunxian_route")
        }

        // Calling the companion forces the same library load as start(), without a TUN.
        fun ensureLoaded() = Unit
    }
}
