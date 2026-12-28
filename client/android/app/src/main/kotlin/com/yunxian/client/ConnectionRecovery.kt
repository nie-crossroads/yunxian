package com.yunxian.client

internal data class Uplink(val handle: Long, val kind: String, val generation: Long = 0)

internal data class RecoveryStatus(
    val phase: String = "connected",
    val network: String? = null,
    val attempt: Int = 0,
    val retryAt: Long = 0,
    val recoveries: Int = 0,
    val verifiedAt: Long = 0,
    val reason: String = "initial",
    val latency: Int? = null,
)

internal enum class RecoveryAction { NONE, VERIFY, REBIND, CANCEL, STOP }

/** All transitions run on the VPN worker. Time inputs are elapsedRealtime ms.
 * One tick may finish one probe or start one probe, never a second retry loop. */
internal class ConnectionRecovery(
    private val direct: Boolean,
    initial: Uplink?,
    started: Long,
    interactive: Boolean,
) {
    private var previous = initial
    private var lastTick = started
    private var awake = interactive
    private var lastSuccess = started
    private var failedOnce = false
    private var confirmAt = 0L
    private var pendingReason = "periodic"
    private var began = 0L
    var probing = false
        private set
    var status = RecoveryStatus(network = initial?.kind, verifiedAt = started)
        private set

    fun tick(
        now: Long,
        path: Uplink?,
        interactive: Boolean,
        automatic: Boolean,
        result: Int = 0,
    ): RecoveryAction {
        val woke = (!awake && interactive) || now - lastTick > 15_000
        lastTick = now
        awake = interactive
        val changed = previous != path
        previous = path
        if (path == null) {
            if (!automatic) return RecoveryAction.STOP
            val cancel = probing
            probing = false
            failedOnce = false
            status = status.copy(phase = "offline", network = null, attempt = 0, retryAt = 0)
            return if (cancel) RecoveryAction.CANCEL else RecoveryAction.NONE
        }

        // A result from a previous uplink is invalid even if it was successful.
        if (changed) {
            val restored = status.phase == "offline"
            if (restored && !automatic) return RecoveryAction.STOP
            status = status.copy(network = path.kind, attempt = 0, retryAt = 0)
            failedOnce = false
            pendingReason = if (restored) "online" else "switch"
            if (direct) return success(now, null, true)
            return begin(now, rebind = automatic, recovering = true)
        }
        if (direct) {
            if (woke) {
                pendingReason = "resume"
                return success(now, null, false)
            }
            return RecoveryAction.NONE
        }
        if (probing) {
            // A suspended process may resume after an old check has expired.
            if (woke && now - began > 15_000) {
                pendingReason = "resume"
                return begin(now, rebind = false, recovering = status.phase == "reconnecting")
            }
            if (result == 0 && now - began < 6_000) return RecoveryAction.NONE
            probing = false
            if (result > 0) return success(now, result, status.phase == "reconnecting")
            if (status.phase == "connected" && !failedOnce) {
                failedOnce = true
                confirmAt = now + 1_000
                return RecoveryAction.NONE
            }
            if (!automatic) return RecoveryAction.STOP
            val delay = delays[status.attempt.coerceIn(1, delays.size) - 1]
            status = status.copy(phase = "reconnecting", retryAt = now + delay)
            return RecoveryAction.NONE
        }
        if (status.phase == "reconnecting") {
            if (!automatic) return RecoveryAction.STOP
            if (now < status.retryAt) return RecoveryAction.NONE
            pendingReason = "retry"
            return begin(now, rebind = true, recovering = true)
        }
        val interval = if (interactive) 30_000 else 90_000
        if (woke || (failedOnce && now >= confirmAt) || now - lastSuccess >= interval) {
            if (!failedOnce) pendingReason = if (woke) "resume" else "periodic"
            return begin(now, rebind = false, recovering = false)
        }
        return RecoveryAction.NONE
    }

    private fun begin(now: Long, rebind: Boolean, recovering: Boolean): RecoveryAction {
        probing = true
        began = now
        if (recovering) status = status.copy(phase = "reconnecting", attempt = status.attempt + 1, retryAt = 0)
        return if (rebind) RecoveryAction.REBIND else RecoveryAction.VERIFY
    }

    private fun success(now: Long, latency: Int?, recovered: Boolean): RecoveryAction {
        probing = false
        failedOnce = false
        lastSuccess = now
        status = RecoveryStatus(
            network = previous?.kind,
            recoveries = status.recoveries + if (recovered) 1 else 0,
            verifiedAt = now,
            reason = pendingReason,
            latency = latency,
        )
        return RecoveryAction.NONE
    }

    private companion object {
        val delays = longArrayOf(1000, 2000, 4000, 8000, 16000, 30000)
    }
}
