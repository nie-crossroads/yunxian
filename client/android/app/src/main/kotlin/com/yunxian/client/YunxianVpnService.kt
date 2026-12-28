package com.yunxian.client

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.content.edit
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Shared by the Activity and notification. A recreated Flutter engine can reattach. */
internal object VpnRuntime {
    val worker = Executors.newSingleThreadScheduledExecutor()
    val main = Handler(Looper.getMainLooper())
    @Volatile private var phoneUsage: UsageStore? = null

    fun usage(context: Context): UsageStore = phoneUsage ?:
        UsageStore(context.applicationContext).also { phoneUsage = it }
    @Volatile var active: Connection? = null
        private set
    @Volatile var failure: String? = null
        private set

    // prepare() can displace a different VPN. Never call it just to render the UI.
    var authorized: Boolean? = null

    private fun preferences(context: Context, namespace: String) =
        context.getSharedPreferences("connection-$namespace", Context.MODE_PRIVATE)

    fun automatic(context: Context, namespace: String) =
        preferences(context, namespace).getBoolean("autoReconnect", true)

    // Called on the worker, serialized with checks. Only change the live
    // setting once the preference write is durable.
    @SuppressLint("UseKtx") // KTX edit(commit = true) discards the commit result needed for rollback.
    fun setAutomatic(context: Context, namespace: String, enabled: Boolean) {
        val prefs = preferences(context, namespace)
        val previous = automatic(context, namespace)
        if (!prefs.edit().putBoolean("autoReconnect", enabled).commit()) {
            prefs.edit { putBoolean("autoReconnect", previous) }
            error("preference")
        }
        val job = active ?: return
        if (job.store.namespace != namespace) return
        job.automatic = enabled
        if (!enabled && job.recovery.phase != "connected") {
            main.post { if (active === job && !job.automatic) stop() }
        }
    }

    fun clearFailure() {
        if (active == null) failure = null
    }

    // Start, cancel and service lifecycle transitions are serialized on the main looper.
    fun start(context: Context, store: ProfileStore, id: String) {
        check(Looper.getMainLooper().isCurrentThread)
        check(active == null)
        check(!VpnChecks.otherVpn(context))
        authorized = VpnService.prepare(context) == null
        check(authorized == true)
        val connection = Connection(store, id, automatic(context, store.namespace))
        failure = null
        active = connection
        try {
            val intent = Intent(context, YunxianVpnService::class.java)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
            else context.startService(intent)
        } catch (_: Exception) {
            finish(connection, "start")
        }
    }

    fun stop(reason: String? = null) {
        val job = active ?: return
        if (job.cancelled) return
        job.cancelled = true
        job.error = reason
        job.socket?.let { runCatching { it.close() } }
        // A stop before onStartCommand must still let the service enter foreground.
        job.service?.let { service -> worker.execute { service.shutdown(job) } }
    }

    fun finish(job: Connection, reason: String?) {
        if (active !== job) return
        active = null
        failure = reason
        if (reason == "revoked") authorized = false
    }

    fun snapshot(context: Context): Map<String, Any?> {
        val job = active
        val access = NotificationAccess.read(context)
        val otherVpn = job == null && VpnChecks.otherVpn(context)
        val sample = job?.sample
        val recovery = job?.recovery
        val elapsed = SystemClock.elapsedRealtime()
        return mapOf(
            "phase" to when {
                job == null -> "idle"
                job.cancelled -> "stopping"
                sample == null -> "connecting"
                else -> job.recovery.phase
            },
            "autoReconnect" to (job?.automatic ?: automatic(context, "phone")),
            "networkType" to recovery?.network,
            "retryIn" to (((recovery?.retryAt ?: 0L) - elapsed + 999) / 1000).coerceAtLeast(0),
            "attempt" to recovery?.attempt,
            "recoveries" to recovery?.recoveries,
            "checkReason" to recovery?.reason,
            "lastCheckMs" to recovery?.latency,
            "checkedAt" to recovery?.takeIf { it.verifiedAt > 0 }?.let {
                System.currentTimeMillis() - (elapsed - it.verifiedAt)
            },
            "authorized" to if (otherVpn) null else authorized,
            "otherVpn" to otherVpn,
            "notifications" to (access == NotificationAccess.ENABLED),
            "notificationAccess" to access.code,
            "failure" to failure,
            "id" to job?.id,
            "mode" to job?.mode,
            "hits" to sample?.hits,
            "usageRevision" to (phoneUsage?.revision ?: 0L),
            "elapsedMs" to (sample?.let { elapsed - it.started } ?: 0L),
            "rx" to (sample?.rx ?: 0L),
            "tx" to (sample?.tx ?: 0L),
            "latencyMs" to sample?.latency,
            "handshake" to sample?.handshake,
        )
    }
}

internal data class Sample(val started: Long, val latency: Int?, val rx: Long, val tx: Long, val handshake: Long, val hits: List<Long>)

internal class Connection(val store: ProfileStore, val id: String, @Volatile var automatic: Boolean) {
    val token = SystemClock.elapsedRealtimeNanos()
    @Volatile var recovery = RecoveryStatus()
    @Volatile var mode: String? = null
    @Volatile var service: YunxianVpnService? = null
    @Volatile var cancelled = false
    var revoked = false // main looper only
    @Volatile var socket: Socket? = null
    @Volatile var sample: Sample? = null
    @Volatile var error: String? = null
    @Volatile var globalIpv4 = false
    @Volatile var network: Network? = null
}

class YunxianVpnService : VpnService() {
    private var backend: RouteEngine? = null
    private var monitor: UnderlayMonitor? = null
    private lateinit var recovery: ConnectionRecovery
    private val power by lazy { getSystemService(PowerManager::class.java) }
    private lateinit var history: UsageStore
    private lateinit var sampler: TrafficSampler
    private var owner: Connection? = null
    private val channel = NotificationAccess.CHANNEL_ID
    private val disconnect = "com.yunxian.client.DISCONNECT"

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        super.onStartCommand(intent, flags, startId)
        val job = VpnRuntime.active
        if (job == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (intent?.action == disconnect) {
            if (owner === job && intent.getLongExtra("session", -1L) == job.token) VpnRuntime.stop()
            return START_NOT_STICKY
        }
        if (owner != null) return START_NOT_STICKY
        owner = job
        job.service = this
        try {
            showNotification(job)
            monitor = UnderlayMonitor(getSystemService(ConnectivityManager::class.java)).also {
                it.start(VpnRuntime.main)
            }
            VpnRuntime.worker.execute { connect(job) }
        } catch (_: Exception) {
            job.error = "foreground"
            job.cancelled = true
            stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun showNotification(job: Connection) {
        val manager = getSystemService(NotificationManager::class.java)
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(
                NotificationChannel(channel, "VPN 连接", NotificationManager.IMPORTANCE_LOW)
            )
            Notification.Builder(this, channel)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val open = PendingIntent.getActivity(this, 1, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, job.token.toInt(),
            Intent(this, YunxianVpnService::class.java).setAction(disconnect).putExtra("session", job.token),
            PendingIntent.FLAG_IMMUTABLE)
        val state = job.recovery
        val (title, body, action) = when {
            job.sample == null -> Triple("正在连接", "正在准备分流规则", "取消连接")
            state.phase == "offline" -> Triple("等待网络", "联网后自动恢复，计时和流量保留", "停止重连")
            state.phase == "reconnecting" -> Triple("重连中",
                if (state.retryAt > 0) "正在等待下一次重试" else "正在验证 WireGuard 隧道", "停止重连")
            job.mode == "direct" -> Triple("直连中", "本机直连，已启用流量统计", "断开连接")
            else -> Triple("已连接", "WireGuard 隧道已启用", "断开连接")
        }
        val notification = builder.setSmallIcon(R.drawable.sail)
            .setContentTitle("云弦 · $title")
            .setContentText(body)
            .setContentIntent(open).setOnlyAlertOnce(true).setOngoing(true)
            .addAction(Notification.Action.Builder(null, action, stop).build())
            .build()
        startForeground(72, notification)
    }

    private fun refreshNotification(job: Connection) {
        VpnRuntime.main.post {
            if (VpnRuntime.active === job && !job.cancelled) {
                try { showNotification(job) } catch (_: Exception) { VpnRuntime.stop("foreground") }
            }
        }
    }

    private fun connect(job: Connection) {
        var stage = "rules"
        try {
            if (job.cancelled) return
            val rules = PolicyStore(applicationContext, job.store.namespace).load()
            job.mode = rules.mode
            val direct = rules.mode == "direct"
            check(direct == job.id.isEmpty())
            // Registration delivers the first physical network asynchronously.
            // Do not publish a direct session (or open a TUN) while offline.
            stage = "noNetwork"
            val networkDeadline = SystemClock.elapsedRealtime() + 1500
            while (!job.cancelled && monitor?.current == null && SystemClock.elapsedRealtime() < networkDeadline) {
                Thread.sleep(50)
            }
            if (job.cancelled || monitor?.current == null) return
            stage = "profile"
            val target = if (direct) {
                job.globalIpv4 = true
                null
            } else {
                val catalog = job.store.catalog()
                check(catalog["selectedId"] == job.id)
                val profile = (catalog["profiles"] as List<*>).first() as Map<*, *>
                job.globalIpv4 = (profile["allowedRoutes"] as String).split(',').contains("0.0.0.0/0")
                InetSocketAddress(profile["probeHost"] as String, profile["probePort"] as Int)
            }
            val config = if (direct) null else job.store.config()
            if (job.cancelled) return
            stage = "rules"
            val engine = RouteEngine(this)
            backend = engine
            history = if (job.store.namespace == "phone") VpnRuntime.usage(this)
                else UsageStore(applicationContext, job.store.namespace)
            sampler = TrafficSampler(System.currentTimeMillis())
            val address = engine.start(rules, config, target)
            stage = if (direct) "start" else "unreachable"
            val until = SystemClock.elapsedRealtime() + 15000
            while (!job.cancelled && SystemClock.elapsedRealtime() < until) {
                val vpn = ownNetwork(address)
                if (vpn == null) {
                    Thread.sleep(100)
                    continue
                }
                val start = SystemClock.elapsedRealtime()
                try {
                    // Never fall back to an unbound socket when the VPN is absent.
                    if (target != null) vpn.socketFactory.createSocket().use { socket ->
                        job.socket = socket
                        if (job.cancelled) return
                        socket.connect(target, (until - start).coerceIn(1L, 3000L).toInt())
                    }
                    val stats = engine.stats()
                    val path = monitor?.current
                    if (path != null && (direct || (stats.handshake > 0 && stats.received > 0)) && !job.cancelled) {
                        val now = SystemClock.elapsedRealtime()
                        recovery = ConnectionRecovery(direct, path, now, power.isInteractive)
                        job.recovery = recovery.status
                        job.network = vpn
                        job.sample = Sample(now, if (direct) null else (now - start).toInt(),
                            stats.rx, stats.tx, stats.handshake, stats.hits)
                        history.sample(sampler, stats)
                        refreshNotification(job)
                        sample(job)
                        return
                    }
                } catch (_: java.io.IOException) {
                    // Allow the first handshake to finish within the activation budget.
                } finally {
                    job.socket = null
                }
                Thread.sleep(180)
            }
        } catch (_: LinkageError) {
            stage = "start"
        } catch (_: Exception) {
            // Library errors can include endpoints. Only pass a fixed category.
        } finally {
            if (job.sample == null) {
                if (!job.cancelled) job.error = stage
                shutdown(job)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun ownNetwork(address: InetAddress): Network? {
        val cm = getSystemService(ConnectivityManager::class.java)
        return cm.allNetworks.firstOrNull { net ->
            cm.getNetworkCapabilities(net)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true &&
                cm.getLinkProperties(net)?.linkAddresses?.any { it.address == address } == true
        }
    }

    private fun sample(job: Connection) {
        VpnRuntime.worker.schedule({
            if (job.cancelled || VpnRuntime.active !== job) return@schedule
            try {
                val caps = getSystemService(ConnectivityManager::class.java)
                    .getNetworkCapabilities(checkNotNull(job.network))
                check(caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true)
                checkpoint(job)
                if (job.cancelled) return@schedule
                val engine = checkNotNull(backend)
                val result = if (recovery.probing) engine.pollProbe() else 0
                val path = monitor?.current
                val action = recovery.tick(SystemClock.elapsedRealtime(), path, power.isInteractive, job.automatic, result)
                if (job.cancelled) return@schedule
                when (action) {
                    RecoveryAction.STOP -> {
                        job.error = if (path == null) "offline" else "lost"
                        shutdown(job)
                        return@schedule
                    }
                    RecoveryAction.CANCEL -> engine.cancelProbe()
                    RecoveryAction.VERIFY, RecoveryAction.REBIND -> engine.startProbe(action == RecoveryAction.REBIND)
                    RecoveryAction.NONE -> Unit
                }
                val previous = job.recovery
                job.recovery = recovery.status
                if (previous.phase != job.recovery.phase || previous.retryAt != job.recovery.retryAt) {
                    refreshNotification(job)
                }
                sample(job)
            } catch (_: Exception) {
                if (!job.cancelled) job.error = "lost"
                shutdown(job)
            }
        }, 1, TimeUnit.SECONDS)
    }

    // Run before a retention change/clear as well as on each tick. Bytes from
    // before the user's action must never be replayed into a new history.
    internal fun checkpoint(job: Connection) {
        if (owner !== job || job.sample == null) return
        val stats = backend?.stats() ?: return
        history.sample(sampler, stats)
        job.sample = job.sample?.copy(rx = stats.rx, tx = stats.tx,
            handshake = stats.handshake, hits = stats.hits)
    }

    private fun closeEngine(job: Connection) {
        val engine = backend ?: return
        backend = null
        val last = engine.close()
        if (job.sample != null && last != null) history.sample(sampler, last, final = true)
    }

    internal fun shutdown(job: Connection) {
        if (VpnRuntime.active !== job) return
        job.cancelled = true
        try {
            closeEngine(job)
        } catch (_: Exception) {
            job.error = "stop"
        } finally {
            stopSelf()
        }
    }

    override fun onRevoke() {
        VpnRuntime.main.post {
            val job = owner ?: return@post
            if (job !== VpnRuntime.active) return@post
            // Revocation may race a failed stats read or the loss of the VPN Network.
            VpnRuntime.authorized = false
            job.revoked = true
            VpnRuntime.stop("revoked")
        }
    }

    override fun onDestroy() {
        runCatching { monitor?.stop() }
        val job = owner
        if (job != null) {
            job.cancelled = true
            job.socket?.let { runCatching { it.close() } }
            VpnRuntime.worker.execute { runCatching { closeEngine(job) } }
        }
        super.onDestroy()
        if (job != null) VpnRuntime.finish(job, if (job.revoked) "revoked" else job.error)
        stopForeground(STOP_FOREGROUND_REMOVE)
    }
}
