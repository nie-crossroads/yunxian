package com.yunxian.client

import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.security.GeneralSecurityException
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class UsageStoreTest {
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val file = File(context.noBackupFilesDir, "usage-acceptance.v1")
    private fun store() = UsageStore(context, "acceptance")
    private fun stats(n: Long) = RouteStats(longArrayOf(n, n, 0, 0, 0, context.applicationInfo.uid.toLong(), n, n))
    private val sampler = TrafficSampler(System.currentTimeMillis())

    @Before @After
    fun reset() = store().clearAcceptance()

    @Test fun encryptedReloadClearAndPause() {
        val active = store()
        active.sample(sampler, stats(50), final = true)
        val read = store().snapshot()
        assertEquals(100L, read["monthBytes"])
        assertTrue((read["labels"] as Map<*, *>).containsKey(context.packageName))
        assertFalse(file.readBytes().toString(Charsets.UTF_8).contains(context.packageName))
        active.update(keep = 90)
        assertEquals(90, store().snapshot()["retention"])
        active.update(clear = true)
        assertEquals(0L, store().snapshot()["monthBytes"])
        active.sample(sampler, stats(55), final = true)
        assertEquals(10L, store().snapshot()["monthBytes"])
        active.update(keep = 0)
        val paused = file.readBytes()
        active.sample(sampler, stats(300), final = true)
        assertTrue(paused.contentEquals(file.readBytes()))
        assertEquals(0, store().snapshot()["retention"])
        assertEquals(emptyList<String>(), store().snapshot()["dates"])
        active.update(keep = 30)
        active.sample(sampler, stats(303), final = true)
        assertEquals(6L, store().snapshot()["monthBytes"])
    }

    @Test fun authenticatedReadFailureNeverOverwritesHistory() {
        store().sample(sampler, stats(20), final = true)
        val bad = file.readBytes()
        bad[bad.lastIndex] = (bad.last().toInt() xor 2).toByte()
        file.writeBytes(bad)
        val next = store()
        next.sample(sampler, stats(90), final = true)
        assertThrows(GeneralSecurityException::class.java) { next.snapshot() }
        assertThrows(GeneralSecurityException::class.java) { next.update(keep = 30) }
        assertTrue(bad.contentEquals(file.readBytes()))
    }
}
