package com.yunxian.client

import android.app.NotificationManager
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.SystemClock
import android.util.Log
import androidx.test.platform.app.InstrumentationRegistry
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.FutureTask
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Requires a user-approved VPN, cmd/android_peer and adb reverse tcp:28772 tcp:28772.
 * Only the test address is routed. Never start, edit or stop a production profile.
 */
class ControlledVpnTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext
    private val store = ProfileStore(context, "acceptance")
    private val connectivity = checkNotNull(context.getSystemService(ConnectivityManager::class.java))
    private val notifications = checkNotNull(context.getSystemService(NotificationManager::class.java))

    @Test
    fun controlledWireGuard() {
        assertNull("Approve VPN in the app before this test", VpnService.prepare(context))
        assertNull("An existing session must be stopped manually", VpnRuntime.active)
        val initial = VpnChecks.inspect(context)
        assertEquals(true, initial["engine"])
        assertEquals(true, initial["data"])
        assertEquals(false, initial["vpnInterface"])
        assertNull(VpnRuntime.active)
        val activity = instrumentation.startActivitySync(
            Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
        try {
            store.clearAcceptance()
            VpnRuntime.setAutomatic(context, "acceptance", true)
            UsageStore(context, "acceptance").clearAcceptance()
            val publicKey = store.catalog()["devicePublicKey"] as String
            PeerRelay(publicKey).use { relay ->
                val profile = mapOf(
                    "label" to "USB acceptance",
                    "publicKey" to relay.serverPublicKey,
                    "addresses" to "172.16.0.2/32",
                    "allowedRoutes" to "$HOST/32",
                    "probeHost" to HOST,
                    "probePort" to PORT,
                )
                // A bound loopback sink receives packets without answering handshakes.
                DatagramSocket(0, InetAddress.getByName("127.0.0.1")).use { sink ->
                    store.save(profile + ("endpoint" to "127.0.0.1:${sink.localPort}"))
                    start(cancelImmediately = true)
                    expectIdle(null)
                    Log.i(TAG, "Immediate cancellation passed")
                    start()
                    val started = SystemClock.elapsedRealtime()
                    expectIdle("unreachable", 25000)
                    assertTrue("Activation failed before the probe budget", SystemClock.elapsedRealtime() - started >= 14000)
                    Log.i(TAG, "Unreachable peer timed out without reporting connected")
                }
                store.save(profile + mapOf("id" to store.catalog().getValue("selectedId"), "endpoint" to relay.endpoint))
                var previous = 0L
                repeat(2) { round ->
                    start()
                    val network = checkTraffic()
                    assertEquals(true, VpnChecks.inspect(context)["vpnInterface"])
                    assertEquals(false, snapshot()["otherVpn"])
                    val before = snapshot()
                    if (round == 1) onMain { activity.moveTaskToBack(true) }
                    // Drop real WireGuard datagrams while Android still reports a healthy underlay.
                    relay.paused = true
                    await("confirmed tunnel loss", 115000) {
                        val state = snapshot()
                        check(state["phase"] != "idle") { "Unexpected session termination" }
                        state["phase"] == "reconnecting" && (state["attempt"] as Int) > 0
                    }
                    val lost = snapshot()
                    assertEquals(before["rx"], lost["rx"])
                    assertEquals(before["tx"], lost["tx"])
                    assertEquals(before["hits"], lost["hits"])
                    assertTrue((lost["elapsedMs"] as Long) > (before["elapsedMs"] as Long))
                    if (round == 0) {
                        // Keep the first retry offline too, so we exercise the delayed retry path.
                        await("retry backoff", 10000) { (snapshot()["retryIn"] as Long) > 0L }
                        relay.paused = false
                        await("verified recovery", 18000) {
                            snapshot()["phase"] == "connected" && (snapshot()["recoveries"] as Int) > 0
                        }
                        val restored = snapshot()
                        assertEquals(before["rx"], restored["rx"])
                        assertEquals(before["tx"], restored["tx"])
                        assertEquals(before["hits"], restored["hits"])
                        assertTrue((restored["elapsedMs"] as Long) > (lost["elapsedMs"] as Long))
                        assertEquals(network, checkTraffic())
                        Log.i(TAG, "Verified recovery on original VPN with continuous accounting")
                    }
                    if (round == 0) {
                        // Invoke the system callback on a binder-like background thread.
                        // This does not change Android's stored approval for the app.
                        checkNotNull(VpnRuntime.active?.service).onRevoke()
                    } else if (NotificationAccess.read(context) == NotificationAccess.ENABLED) {
                        await("foreground notification", 5000) {
                            notifications.activeNotifications.any {
                                it.id == 72 && it.notification.actions?.singleOrNull()?.title.toString() == "停止重连"
                            }
                        }
                        val notification = notifications.activeNotifications.single { it.id == 72 }.notification
                        checkNotNull(checkNotNull(notification.actions).single().actionIntent).send()
                        Log.i(TAG, "Notification disconnect sent")
                    } else {
                        stopFixture()
                    }
                    expectIdle(if (round == 0) "revoked" else null, wasConnected = true)
                    if (round == 0) assertEquals(false, snapshot()["authorized"])
                    relay.paused = false
                    if (round == 1) {
                        SystemClock.sleep(3200)
                        assertNull("Stopped VPN unexpectedly restarted", VpnRuntime.active)
                    }
                    val saved = UsageStore(context, "acceptance").snapshot()
                    val total = saved["monthBytes"] as Long
                    assertTrue("Missing persisted session traffic", total > previous)
                    assertTrue("Missing per-app totals", (saved["labels"] as Map<*, *>).isNotEmpty())
                    previous = total
                    await("VPN network cleanup", 5000) { connectivity.getNetworkCapabilities(network) == null }
                    Log.i(TAG, "Round ${round + 1}: handshake, HTTP 204, traffic and disconnect passed")
                }
            }
        } finally {
            try {
                stopFixture()
                await("test session cleanup", 8000) { VpnRuntime.active?.store !== store }
            } finally {
                store.clearAcceptance()
                UsageStore(context, "acceptance").clearAcceptance()
                context.deleteSharedPreferences("connection-acceptance")
                onMain { activity.finish() }
            }
        }
    }

    private fun start(cancelImmediately: Boolean = false) {
        val id = store.catalog().getValue("selectedId") as String
        onMain {
            VpnRuntime.start(context, store, id)
            check(VpnRuntime.active?.store === store) { "VPN start failed: ${VpnRuntime.failure}" }
            if (cancelImmediately) VpnRuntime.stop()
        }
    }

    private fun checkTraffic(): Network {
        await("authenticated WireGuard session", 22000) {
            val state = snapshot()
            check(state["phase"] != "idle") { "Activation failed: ${state["failure"]}" }
            state["phase"] == "connected"
        }
        val before = snapshot()
        assertTrue((before["handshake"] as Long) > 0)
        val network = checkNotNull(VpnRuntime.active?.network)
        assertTrue(connectivity.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true)
        network.socketFactory.createSocket().use { socket ->
            socket.soTimeout = 5000
            socket.connect(InetSocketAddress(HOST, PORT), 5000)
            val request = "GET /health HTTP/1.1\r\nHost: $HOST:$PORT\r\nConnection: close\r\n\r\n"
            socket.getOutputStream().write(request.toByteArray(Charsets.US_ASCII))
            val status = socket.getInputStream().bufferedReader(Charsets.US_ASCII).readLine()
            assertTrue("Missing tunnel HTTP response", status?.startsWith("HTTP/1.1 204 ") == true)
        }
        await("inbound and outbound byte growth", 5000) {
            val after = snapshot()
            (after["rx"] as Long) > (before["rx"] as Long) && (after["tx"] as Long) > (before["tx"] as Long)
        }
        return network
    }

    private fun stopFixture() = onMain {
        if (VpnRuntime.active?.store === store) VpnRuntime.stop()
    }

    private fun expectIdle(failure: String?, timeout: Long = 8000, wasConnected: Boolean = false) {
        await("VPN shutdown", timeout) {
            val state = snapshot()
            check(wasConnected || state["phase"] != "connected") { "Unverified connection marked active" }
            state["phase"] == "idle"
        }
        val state = snapshot()
        assertEquals(failure, state["failure"])
        assertNull(state["id"])
        assertEquals(0L, state["rx"])
        assertEquals(0L, state["tx"])
    }

    private fun snapshot() = onMain { VpnRuntime.snapshot(context) }

    private fun <T> onMain(action: () -> T): T {
        val task = FutureTask { action() }
        instrumentation.runOnMainSync(task)
        return task.get()
    }

    private fun await(label: String, timeout: Long, ready: () -> Boolean) {
        val deadline = SystemClock.elapsedRealtime() + timeout
        while (!ready()) {
            check(SystemClock.elapsedRealtime() < deadline) { "Timed out waiting for $label" }
            SystemClock.sleep(100)
        }
    }

    companion object {
        private const val TAG = "YunxianAcceptance"
        private const val HOST = "198.51.100.2"
        private const val PORT = 8080
    }
}
