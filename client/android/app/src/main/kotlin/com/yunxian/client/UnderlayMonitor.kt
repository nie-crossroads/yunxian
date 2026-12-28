package com.yunxian.client

import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler

/** Observe physical Internet networks only. Asking for the app's default
 * network here would observe our own VPN and hide Wi-Fi/cellular handovers. */
internal class UnderlayMonitor(private val manager: ConnectivityManager) :
    ConnectivityManager.NetworkCallback() {
    private data class Candidate(val kind: String, val priority: Int)
    private val candidates = mutableMapOf<Network, Candidate>()
    private val addresses = mutableMapOf<Network, Set<android.net.LinkAddress>>()
    private var serial = 0L
    @Volatile var current: Uplink? = null
        private set

    @Suppress("DEPRECATION")
    fun start(handler: Handler) {
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        if (Build.VERSION.SDK_INT >= 31) {
            manager.registerBestMatchingNetworkCallback(request, this, handler)
        } else if (Build.VERSION.SDK_INT >= 26) {
            manager.registerNetworkCallback(request, this, handler)
        } else {
            // API 24/25 do not guarantee capability callbacks after onAvailable.
            manager.registerNetworkCallback(request, this)
            refreshLegacy()
        }
    }

    fun stop() {
        manager.unregisterNetworkCallback(this)
    }

    @Suppress("DEPRECATION")
    @Synchronized private fun refreshLegacy() {
        candidates.clear()
        for (net in manager.allNetworks) {
            val caps = manager.getNetworkCapabilities(net) ?: continue
            candidate(caps)?.let { candidates[net] = it }
        }
        publish()
    }

    override fun onAvailable(network: Network) {
        if (Build.VERSION.SDK_INT < 26) VpnRuntime.worker.execute { refreshLegacy() }
    }

    @Synchronized override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
        if (Build.VERSION.SDK_INT >= 31) {
            // Only the latest best match keeps receiving callbacks.
            candidates.keys.retainAll(setOf(network))
            addresses.keys.retainAll(setOf(network))
        }
        val candidate = candidate(caps)
        if (candidate == null) candidates.remove(network) else candidates[network] = candidate
        publish()
    }

    @Synchronized override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
        val next = properties.linkAddresses.toSet()
        val previous = addresses.put(network, next)
        if (previous != null && previous != next && network.networkHandle == current?.handle) {
            publish(addressChanged = true)
        }
    }

    @Synchronized override fun onLost(network: Network) {
        candidates.remove(network)
        addresses.remove(network)
        publish()
    }

    private fun candidate(caps: NetworkCapabilities): Candidate? {
        if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) ||
            !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)) return null
        if (Build.VERSION.SDK_INT >= 28 &&
            !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_SUSPENDED)) return null
        val rank = if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) 10 else 0
        return when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> Candidate("ethernet", rank + 3)
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> Candidate("wifi", rank + 2)
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> Candidate("cellular", rank + 1)
            else -> Candidate("other", rank)
        }
    }

    private fun publish(addressChanged: Boolean = false) {
        val best = candidates.maxByOrNull { it.value.priority }
        if (best == null) {
            current = null
            return
        }
        if (addressChanged || current?.handle != best.key.networkHandle || current?.kind != best.value.kind) {
            current = Uplink(best.key.networkHandle, best.value.kind, ++serial)
        }
    }
}
