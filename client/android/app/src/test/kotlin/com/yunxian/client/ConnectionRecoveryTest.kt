package com.yunxian.client

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ConnectionRecoveryTest {
    private val wifi = Uplink(17L, "wifi")
    private val mobile = Uplink(23L, "cellular")
    private fun plan(direct: Boolean = false) = ConnectionRecovery(direct, wifi, 0, true)

    @Test fun offlineWaitsWithoutRetryAndReturnsOnlyAfterProof() {
        val p = plan()
        repeat(120) {
            assertEquals(RecoveryAction.NONE, p.tick((it + 1) * 1000L, null, true, true))
            assertEquals("offline", p.status.phase)
            assertEquals(0, p.status.attempt)
        }
        assertEquals(RecoveryAction.REBIND, p.tick(121000, wifi, true, true))
        assertEquals("reconnecting", p.status.phase)
        assertEquals(RecoveryAction.NONE, p.tick(122000, wifi, true, true))
        assertTrue(p.probing)
        assertEquals(RecoveryAction.NONE, p.tick(123000, wifi, true, true, 72))
        assertEquals("connected", p.status.phase)
        assertEquals(1, p.status.recoveries)
        assertEquals("online", p.status.reason)
        assertEquals(72, p.status.latency)
    }

    @Test fun staleProofCannotMarkAnotherNetworkHealthy() {
        val p = plan()
        assertEquals(RecoveryAction.REBIND, p.tick(1000, mobile, true, true))
        assertEquals(RecoveryAction.REBIND, p.tick(2000, wifi, true, true, 11))
        assertEquals("reconnecting", p.status.phase)
        assertEquals(0, p.status.recoveries)
        assertEquals(RecoveryAction.CANCEL, p.tick(3000, null, true, true, 5))
        assertFalse(p.probing)
        assertEquals(RecoveryAction.NONE, p.tick(4000, null, true, true, 40))
        assertEquals("offline", p.status.phase)
    }

    @Test fun retriesAreSerializedAndCappedAtThirtySeconds() {
        val p = plan()
        var time = 1000L
        assertEquals(RecoveryAction.REBIND, p.tick(time, mobile, true, true))
        for ((i, delay) in listOf(1, 2, 4, 8, 16, 30, 30).withIndex()) {
            assertEquals(i + 1, p.status.attempt)
            time += 4000L
            assertEquals(RecoveryAction.NONE, p.tick(time, mobile, true, true, -1))
            assertEquals(time + 1000L * delay, p.status.retryAt)
            repeat(delay) {
                assertEquals(RecoveryAction.NONE, p.tick(time + 999, mobile, true, true))
                time += 1000L
            }
            assertEquals(RecoveryAction.REBIND, p.tick(time, mobile, true, true))
        }
        p.tick(time + 1, mobile, true, true, 91)
        assertEquals("retry", p.status.reason)
        assertEquals(0, p.status.retryAt)
        assertEquals(0, p.status.attempt)
    }

    @Test fun periodicFailureNeedsConfirmationAndTransientFailureDoesNotRebind() {
        val p = plan()
        for (time in 1..29) assertEquals(RecoveryAction.NONE, p.tick(time * 1000L, wifi, true, true))
        assertEquals(RecoveryAction.VERIFY, p.tick(30000, wifi, true, true))
        p.tick(34000, wifi, true, true, -1)
        assertEquals("connected", p.status.phase)
        assertEquals(RecoveryAction.VERIFY, p.tick(35000, wifi, true, true))
        p.tick(36000, wifi, true, true, 50)
        assertEquals("periodic", p.status.reason)
        assertEquals(0, p.status.recoveries)
        assertEquals(RecoveryAction.VERIFY, p.tick(66000, wifi, true, true))
        p.tick(70000, wifi, true, true, -1)
        assertEquals(RecoveryAction.VERIFY, p.tick(71000, wifi, true, true))
        p.tick(75000, wifi, true, true, -1)
        assertEquals("reconnecting", p.status.phase)
        assertEquals(RecoveryAction.REBIND, p.tick(76000, wifi, true, true))
    }

    @Test fun manualPreferenceAndNetworkLossPreventRetries() {
        assertEquals(RecoveryAction.STOP, plan().tick(1000, null, true, false))
        val p = plan()
        assertEquals(RecoveryAction.VERIFY, p.tick(1000, mobile, true, false))
        assertEquals(RecoveryAction.STOP, p.tick(5500, mobile, true, false, -1))
        val waiting = plan()
        waiting.tick(1000, null, true, true)
        assertEquals(RecoveryAction.STOP, waiting.tick(2000, wifi, true, false))
    }

    @Test fun resumeDoesNotOverlapAnActiveCheck() {
        val p = plan()
        repeat(60) {
            assertEquals(RecoveryAction.NONE, p.tick(it * 1000L, wifi, false, true))
        }
        assertEquals(RecoveryAction.VERIFY, p.tick(60000, wifi, true, true))
        assertEquals(RecoveryAction.NONE, p.tick(61000, wifi, true, true))
        p.tick(62000, wifi, true, true, 94)
        assertEquals("resume", p.status.reason)
        assertEquals(RecoveryAction.VERIFY, p.tick(132000, wifi, true, true))
        assertEquals(RecoveryAction.VERIFY, p.tick(164000, wifi, true, true, 5))
        assertEquals(62000L, p.status.verifiedAt)
    }

    @Test fun directModeNeverDialsWireGuardAndCountsNetworkReturns() {
        val p = plan(direct = true)
        assertEquals(RecoveryAction.NONE, p.tick(1000, mobile, true, true))
        assertEquals("cellular", p.status.network)
        assertEquals("switch", p.status.reason)
        assertEquals(RecoveryAction.NONE, p.tick(2000, null, true, true))
        assertEquals("offline", p.status.phase)
        assertEquals(RecoveryAction.NONE, p.tick(3000, wifi, true, true))
        assertEquals("connected", p.status.phase)
        assertEquals(2, p.status.recoveries)
        assertEquals(RecoveryAction.NONE, p.tick(100000, wifi, true, true))
        assertFalse(p.probing)
    }
}
