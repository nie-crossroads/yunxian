package com.yunxian.client

import android.Manifest
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.provider.Settings
import androidx.core.content.edit
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.net.Inet4Address
import java.net.URL
import javax.net.ssl.HttpsURLConnection

class MainActivity : FlutterActivity() {
    private val store by lazy { ProfileStore(applicationContext) }
    private val policies by lazy { PolicyStore(applicationContext) }
    private var permissionResult: MethodChannel.Result? = null
    private var notificationResult: MethodChannel.Result? = null
    private var editing = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "yunxian/vpn")
            .setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "snapshot" -> result.success(VpnRuntime.snapshot(this))
                "diagnose" -> VpnRuntime.worker.execute {
                    val checks = runCatching { VpnChecks.inspect(applicationContext) }.getOrNull()
                    runOnUiThread {
                        if (checks == null) result.error("diagnose", "无法检查本机网络，请稍后重试。", null)
                        else result.success(checks)
                    }
                }
                "setAutoReconnect" -> VpnRuntime.worker.execute {
                    val saved = runCatching {
                        VpnRuntime.setAutomatic(applicationContext, store.namespace, call.arguments as Boolean)
                    }
                    runOnUiThread {
                        if (saved.isSuccess) result.success(null)
                        else result.error("preference", "无法保存自动重连设置，请稍后再试。", null)
                    }
                }
                "usage", "clearUsage", "retainUsage" -> VpnRuntime.worker.execute {
                    val outcome = runCatching {
                        val usage = VpnRuntime.usage(this)
                        if (call.method != "usage") {
                            val job = VpnRuntime.active
                            if (job != null && job.store.namespace == "phone") job.service?.checkpoint(job)
                            if (call.method == "clearUsage") usage.update(clear = true)
                            else usage.update(keep = call.arguments as Int)
                        }
                        usage.snapshot()
                    }
                    runOnUiThread {
                        outcome.fold({ result.success(it) }, {
                            result.error("usage", "无法读写本机流量历史，请检查存储后重试。", null)
                        })
                    }
                }
                "authorize" -> {
                    if (permissionResult != null || notificationResult != null || VpnRuntime.active != null) {
                        return result.error("busy", "请先完成当前操作。", null)
                    }
                    if (VpnChecks.otherVpn(this)) {
                        VpnRuntime.authorized = null
                        return result.error("otherVpn", "其他 VPN 正在使用，请先在系统设置中断开。", null)
                    }
                    VpnRuntime.clearFailure()
                    val request = VpnService.prepare(this)
                    VpnRuntime.authorized = request == null
                    if (request == null) result.success(true)
                    else {
                        permissionResult = result
                        @Suppress("DEPRECATION")
                        startActivityForResult(request, VPN_REQUEST)
                    }
                }
                "vpnSettings" -> {
                    if (VpnRuntime.active == null) VpnRuntime.authorized = null
                    startActivity(Intent(Settings.ACTION_VPN_SETTINGS))
                    result.success(null)
                }
                "notificationSettings" -> notificationSettings(result)
                "catalog", "save", "select", "remove", "saveRules" -> profiles(call, result)
                "listApps" -> {
                    if (Build.VERSION.SDK_INT < 29) {
                        result.error("apps", "按应用选择出口需要 Android 10 或以上版本。", null)
                        return
                    }
                    VpnRuntime.worker.execute {
                        val apps = runCatching { DeviceApps.list(applicationContext) }.getOrNull()
                        runOnUiThread {
                            if (apps == null) result.error("apps", "无法读取可用应用。", null)
                            else result.success(apps)
                        }
                    }
                }
                "connect" -> {
                    check(!editing && permissionResult == null && notificationResult == null)
                    VpnRuntime.start(applicationContext, store, call.arguments as String)
                    result.success(null)
                }
                "disconnect" -> {
                    VpnRuntime.stop()
                    result.success(null)
                }
                "publicIp" -> {
                    val job = checkNotNull(VpnRuntime.active)
                    Thread({
                        val ip = runCatching { queryPublicIp(job) }.getOrNull()
                        runOnUiThread {
                            if (ip != null && VpnRuntime.active === job && !job.cancelled &&
                                job.recovery.phase == "connected") result.success(ip)
                            else result.error("ip", "无法通过当前隧道查询外网 IP", null)
                        }
                    }, "vpn-ip").start()
                }
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            if (permissionResult === result) permissionResult = null
            if (notificationResult === result) notificationResult = null
            result.error("platform", "系统暂时无法执行该操作，请检查 VPN 授权及设备设置", null)
        }
    }

    private fun notificationSettings(result: MethodChannel.Result) {
        if (notificationResult != null || permissionResult != null) {
            return result.error("busy", "请先完成当前授权。", null)
        }
        val access = NotificationAccess.read(this)
        val prompts = getSharedPreferences("permissions", MODE_PRIVATE)
        if (Build.VERSION.SDK_INT >= 33 && access == NotificationAccess.PERMISSION &&
            !prompts.getBoolean("notificationAsked", false)) {
            notificationResult = result
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_REQUEST)
            prompts.edit { putBoolean("notificationAsked", true) }
            return
        }
        val details = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            android.net.Uri.fromParts("package", packageName, null))
        val intent = when {
            Build.VERSION.SDK_INT < 26 -> details
            access == NotificationAccess.CHANNEL -> Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                .putExtra(Settings.EXTRA_CHANNEL_ID, NotificationAccess.CHANNEL_ID)
            else -> Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
        }
        try {
            startActivity(intent)
        } catch (_: android.content.ActivityNotFoundException) {
            startActivity(details)
        }
        result.success(null)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        if (requestCode != NOTIFICATION_REQUEST) {
            super.onRequestPermissionsResult(requestCode, permissions, grantResults)
            return
        }
        val pending = notificationResult
        notificationResult = null
        pending?.success(null)
    }

    private fun profiles(call: MethodCall, result: MethodChannel.Result) {
        val edit = call.method != "catalog"
        if (edit && (editing || VpnRuntime.active != null)) {
            result.error("busy", "请先断开连接，再修改服务器资料", null)
            return
        }
        if (edit) editing = true
        VpnRuntime.worker.execute {
            val outcome = runCatching {
                if (call.method == "saveRules") return@runCatching policies.save(call.arguments as Map<*, *>).toMap()
                when (call.method) {
                    "save" -> store.save(call.arguments as Map<*, *>)
                    "select" -> store.select(call.arguments as String)
                    "remove" -> store.remove(call.arguments as String)
                }
                store.catalog() + ("rules" to policies.load().toMap())
            }
            runOnUiThread {
                if (edit) editing = false
                outcome.fold({
                    if (edit) VpnRuntime.clearFailure()
                    result.success(it)
                }, { error ->
                    val message = if (error is IllegalArgumentException &&
                        error.message?.matches(Regex("[\u4e00-\u9fffA-Za-z0-9，。、： /。:]+。")) == true)
                        error.message else "无法读写本机加密资料，请检查设备密钥和存储"
                    result.error("profile", message, null)
                })
            }
        }
    }

    @Deprecated("FlutterActivity delegates Android activity results")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != VPN_REQUEST) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val pending = permissionResult ?: return
        permissionResult = null
        val allowed = runCatching {
            resultCode == RESULT_OK && !VpnChecks.otherVpn(this) && VpnService.prepare(this) == null
        }.getOrDefault(false)
        VpnRuntime.authorized = allowed
        pending.success(allowed)
    }

    override fun onStop() {
        // The user can forget an idle VPN while we're in the background.
        // Never call prepare() just to refresh the label.
        if (VpnRuntime.active == null && VpnRuntime.authorized == true) VpnRuntime.authorized = null
        super.onStop()
    }

    override fun onDestroy() {
        permissionResult?.success(false)
        permissionResult = null
        notificationResult?.success(null)
        notificationResult = null
        super.onDestroy()
    }

    companion object {
        private const val VPN_REQUEST = 7272
        private const val NOTIFICATION_REQUEST = 7273

        internal fun queryPublicIp(job: Connection): String {
            val network = checkNotNull(job.network)
            check(!job.cancelled && job.sample != null && job.globalIpv4 && job.recovery.phase == "connected")
            val request = network.openConnection(URL("https://api.ipify.org")) as HttpsURLConnection
            return try {
                request.connectTimeout = 6000
                request.readTimeout = 6000
                request.instanceFollowRedirects = false
                request.useCaches = false
                check(request.responseCode == 200)
                val address = request.inputStream.bufferedReader().use { it.readLine().trim() }
                check(address.matches(Regex("[0-9.]{7,15}")) &&
                    java.net.InetAddress.getByName(address) is Inet4Address)
                address
            } finally {
                request.disconnect()
            }
        }
    }
}
