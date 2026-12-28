package com.yunxian.client

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Build
import android.provider.Settings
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
    private var askedNotifications = false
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
                    VpnRuntime.clearFailure()
                    val request = VpnService.prepare(this)
                    VpnRuntime.authorized = request == null
                    when {
                        request == null -> result.success(true)
                        permissionResult != null -> result.error("busy", "正在等待系统授权", null)
                        else -> {
                            permissionResult = result
                            @Suppress("DEPRECATION")
                            startActivityForResult(request, VPN_REQUEST)
                        }
                    }
                }
                "vpnSettings" -> {
                    if (VpnRuntime.active == null) VpnRuntime.authorized = null
                    startActivity(Intent(Settings.ACTION_VPN_SETTINGS))
                    result.success(null)
                }
                "notificationSettings" -> {
                    if (Build.VERSION.SDK_INT >= 33 && !askedNotifications &&
                        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                        askedNotifications = true
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 73)
                    } else if (Build.VERSION.SDK_INT >= 26) {
                        startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                            .putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
                    } else {
                        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            android.net.Uri.fromParts("package", packageName, null)))
                    }
                    result.success(null)
                }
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
                    check(!editing && permissionResult == null)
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
            result.error("platform", "系统暂时无法执行该操作，请检查 VPN 授权及设备设置", null)
        }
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
        val pending = permissionResult
        permissionResult = null
        val allowed = resultCode == RESULT_OK && VpnService.prepare(this) == null
        VpnRuntime.authorized = allowed
        pending?.success(allowed)
    }

    override fun onDestroy() {
        permissionResult?.success(false)
        permissionResult = null
        super.onDestroy()
    }

    companion object {
        private const val VPN_REQUEST = 7272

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
