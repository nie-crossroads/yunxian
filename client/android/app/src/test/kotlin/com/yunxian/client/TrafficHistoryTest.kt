package com.yunxian.client

import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class TrafficHistoryTest {
    private val midnight = Instant.parse("2026-12-31T00:00:00Z").toEpochMilli()
    private val today = LocalDate.parse("2026-12-31")
    private val utc = ZoneId.of("UTC")
    private fun stats(rx: Long, tx: Long) = mapOf(1 to TrafficBytes(rx, tx))

    @Test fun firstAndLastSampleRepeatedCountersAndReset() {
        val history = TrafficHistory()
        val sampler = TrafficSampler(midnight)
        fun take(t: Long, rx: Long, tx: Long) =
            sampler.record(history, stats(rx, tx), midnight + t, utc) { "app" }
        assertTrue(take(1000, 5000, 70))
        assertFalse(take(2000, 5000, 70))
        assertFalse(take(3000, 1, 1))
        assertTrue(take(3010, 22, 5))
        assertEquals(TrafficBytes(5021, 74), history.days[today]?.get("app"))
    }

    @Test fun midnightSplitsPerAppWithoutCreatingOrLosingBytes() {
        val history = TrafficHistory()
        val sampler = TrafficSampler(midnight - 250)
        sampler.record(history, mapOf(1 to TrafficBytes(401, 17), 2 to TrafficBytes(7, 1)),
            midnight + 750, utc) { "app$it" }
        assertEquals(TrafficBytes(100, 4), history.days[today.minusDays(1)]?.get("app1"))
        assertEquals(TrafficBytes(301, 13), history.days[today]?.get("app1"))
        assertEquals(TrafficBytes(2, 0), history.days[today.minusDays(1)]?.get("app2"))
        assertEquals(TrafficBytes(5, 1), history.days[today]?.get("app2"))
    }

    @Test fun zoneChangeAndClockRollbackOnlyAffectNewBytes() {
        val history = TrafficHistory()
        val sampler = TrafficSampler(midnight)
        sampler.record(history, stats(100, 7), midnight + 1000, utc) { "app" }
        sampler.record(history, stats(101, 11), midnight + 2000, ZoneId.of("America/New_York")) { "app" }
        sampler.record(history, stats(203, 12), midnight - 1000, utc) { "app" }
        assertEquals(TrafficBytes(100, 7), history.days[today]?.get("app"))
        assertEquals(TrafficBytes(103, 5), history.days[today.minusDays(1)]?.get("app"))
    }

    @Test fun pruningKeepsOnlyMonthlyCarryThroughDay31() {
        val history = TrafficHistory(90)
        for (day in 0..90) history.add(today.minusDays(day.toLong()), "app", TrafficBytes(100, 7))
        assertTrue(history.prune(today))
        assertEquals(90, history.days.size)
        val next = history.withRetention(30, today)
        assertEquals(30, next.days.size)
        assertEquals(107L, next.carryBytes)
        assertFalse(next.prune(today))
        assertEquals(107L, next.withRetention(90, today).carryBytes)
        assertTrue(next.prune(today.plusDays(1)))
        assertEquals(0L, next.carryBytes)
        assertEquals(90, history.days.size)
        assertThrows(IllegalArgumentException::class.java) { history.withRetention(60, today) }
    }

    @Test fun clearAndPauseNeverReimportSessionTotals() {
        var history = TrafficHistory()
        val sampler = TrafficSampler(midnight)
        fun take(n: Long) = sampler.record(history, stats(n, n), midnight + n, utc) { "app" }
        take(120)
        history = TrafficHistory()
        take(123)
        assertEquals(TrafficBytes(3, 3), history.days[today]?.get("app"))
        history = history.withRetention(0, today)
        assertFalse(take(800))
        assertTrue(history.days.isEmpty())
        history = history.withRetention(30, today)
        take(811)
        assertEquals(TrafficBytes(11, 11), history.days[today]?.get("app"))
    }

    @Test fun nativeCountersDoNotLeakIntoHitList() {
        val stats = RouteStats(longArrayOf(12, 18, 10, 11, 2, 3, 4, -1, 2, 3, 12345, 10, 15))
        assertEquals(listOf(3L, 4L), stats.hits)
        assertEquals(mapOf(-1 to TrafficBytes(2, 3), 12345 to TrafficBytes(10, 15)), stats.apps)
        assertEquals(stats.rx, stats.apps.values.sumOf { it.rx })
        assertEquals(stats.tx, stats.apps.values.sumOf { it.tx })
    }
}
