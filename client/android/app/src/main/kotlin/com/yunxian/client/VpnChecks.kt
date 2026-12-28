package com.yunxian.client

import android.Manifest
import android.app.NotificationManager
import android.content.Context
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build

internal enum class NotificationAccess(val code: String) {
    ENABLED("enabled"), PERMISSION("permission"), APP("app"), CHANNEL("channel");

    companion object {
        const val CHANNEL_ID = "wireguard"

        fun resolve(permission: Boolean, app: Boolean, channel: Boolean) = when {
            !permission -> PERMISSION
            !app -> APP
            !channel -> CHANNEL
            else -> ENABLED
        }

        fun read(context: Context): NotificationAccess {
            val manager = context.getSystemService(NotificationManager::class.java)
            val granted = Build.VERSION.SDK_INT < 33 ||
                context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
            // The service creates the channel on first use. Absence is not a user block.
            val visible = Build.VERSION.SDK_INT < 26 ||
                manager.getNotificationChannel(CHANNEL_ID)?.importance != NotificationManager.IMPORTANCE_NONE
            return resolve(granted, manager.areNotificationsEnabled(), visible)
        }
    }
}

/** Pure observation. Never prepare a VPN, resolve a name or dial a server here. */
internal object VpnChecks {
    fun otherVpn(context: Context): Boolean {
        if (VpnRuntime.active != null) return false
        val manager = context.getSystemService(ConnectivityManager::class.java)
        return manager.getNetworkCapabilities(manager.activeNetwork)
            ?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
    }

    // Called on the worker. Only report categories, never addresses or config.
    fun inspect(context: Context): Map<String, Any> {
        val engine = try {
            RouteEngine.ensureLoaded()
            true
        } catch (_: LinkageError) {
            false
        }
        val data = listOf("geosite.dat", "country.mmdb").all { file ->
            runCatching { context.assets.open("routing/$file").use { it.read() >= 0 } }.getOrDefault(false)
        }
        val manager = context.getSystemService(ConnectivityManager::class.java)
        val network = manager.activeNetwork
        val caps = manager.getNetworkCapabilities(network)
        val own = VpnRuntime.active?.network
        val path = when {
            caps == null -> "none"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ->
                if (network == own) "vpn" else "otherVpn"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            else -> "other"
        }
        return mapOf(
            "engine" to engine,
            "data" to data,
            "path" to path,
            "vpnInterface" to (own != null && manager.getNetworkCapabilities(own)
                ?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true),
            "captive" to (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL) == true),
            "dns" to (manager.getLinkProperties(network)?.dnsServers?.isNotEmpty() == true),
        )
    }
}
