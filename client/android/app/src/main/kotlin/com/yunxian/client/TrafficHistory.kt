package com.yunxian.client

import java.time.Instant
import java.time.LocalDate
import java.time.YearMonth
import java.time.ZoneId
import kotlin.math.roundToLong

internal data class TrafficBytes(val rx: Long, val tx: Long) {
    init { require(rx >= 0 && tx >= 0) }
    val total get() = Math.addExact(rx, tx)
    operator fun plus(other: TrafficBytes) =
        TrafficBytes(Math.addExact(rx, other.rx), Math.addExact(tx, other.tx))
    operator fun minus(other: TrafficBytes) = TrafficBytes(rx - other.rx, tx - other.tx)

    fun fraction(part: Long, duration: Long): TrafficBytes {
        fun share(n: Long) = (n * (part.toDouble() / duration)).roundToLong().coerceIn(0, n)
        return TrafficBytes(share(rx), share(tx))
    }

    fun toMap() = mapOf("rx" to rx, "tx" to tx)
}

internal typealias AppTotals = MutableMap<String, TrafficBytes>

/** Only local calendar dates and per-package aggregates leave the sampler. */
internal class TrafficHistory(
    val retention: Int = 30,
    val days: MutableMap<LocalDate, AppTotals> = sortedMapOf(),
    var carryMonth: YearMonth? = null,
    var carryBytes: Long = 0,
) {
    init {
        require(retention == 0 || retention == 30 || retention == 90)
        require(carryBytes >= 0 && (carryBytes == 0L || carryMonth != null))
        require(retention != 0 || (days.isEmpty() && carryMonth == null))
    }

    fun add(day: LocalDate, app: String, bytes: TrafficBytes) {
        if (retention == 0 || bytes.total == 0L) return
        val totals = days.getOrPut(day) { mutableMapOf() }
        totals[app] = totals[app]?.plus(bytes) ?: bytes
    }

    // On day 31 only the monthly sum of expired bytes survives, never the app rows.
    fun prune(today: LocalDate): Boolean {
        val month = YearMonth.from(today)
        var changed = false
        if (carryMonth != null && carryMonth != month) {
            carryMonth = null
            carryBytes = 0
            changed = true
        }
        val first = today.minusDays(retention - 1L)
        val entries = days.iterator()
        while (entries.hasNext()) {
            val (day, apps) = entries.next()
            if (day >= first) continue
            if (YearMonth.from(day) == month) {
                carryMonth = month
                carryBytes = Math.addExact(carryBytes, apps.values.sumOf { it.total })
            }
            entries.remove()
            changed = true
        }
        return changed
    }

    fun withRetention(daysToKeep: Int, today: LocalDate): TrafficHistory {
        if (daysToKeep == 0) return TrafficHistory(0)
        return TrafficHistory(daysToKeep, days.toSortedMap(), carryMonth, carryBytes).apply { prune(today) }
    }
}

/** A new instance for each native session. Cumulative UID counters survive closed sockets.
 * Advance the baseline even when retention is disabled, so old bytes cannot reappear. */
internal class TrafficSampler(private var previousTime: Long) {
    private var previous = emptyMap<Int, TrafficBytes>()

    fun record(
        history: TrafficHistory,
        current: Map<Int, TrafficBytes>,
        now: Long,
        zone: ZoneId,
        packageFor: (Int) -> String,
    ): Boolean {
        val before = previous
        val start = previousTime
        previous = current
        previousTime = now
        if (history.retention == 0) return false
        var changed = false
        for ((uid, bytes) in current) {
            val old = before[uid]
            if (bytes == old || (old != null && (bytes.rx < old.rx || bytes.tx < old.tx))) continue
            var delta = if (old == null) bytes else bytes - old
            if (delta.total == 0L) continue
            val app = packageFor(uid)
            // A backwards clock or a large wall-clock jump is not a multi-day transfer.
            var cursor = if (now - start in 1..86_400_000L) start else now
            while (true) {
                val day = Instant.ofEpochMilli(cursor).atZone(zone).toLocalDate()
                val boundary = day.plusDays(1).atStartOfDay(zone).toInstant().toEpochMilli()
                if (boundary >= now || boundary <= cursor) {
                    history.add(day, app, delta)
                    break
                }
                val portion = delta.fraction(boundary - cursor, now - cursor)
                history.add(day, app, portion)
                delta -= portion
                cursor = boundary
            }
            changed = true
        }
        return changed
    }
}

/** Matches router.counters in the native module. */
internal class RouteStats(raw: LongArray) {
    val rx = raw[0]
    val tx = raw[1]
    val handshake = raw[2]
    val received = raw[3]
    private val offset = 5 + raw[4].toInt()
    val hits = raw.copyOfRange(5, offset).toList()
    val apps = buildMap {
        for (i in offset until raw.size step 3) {
            put(raw[i].toInt(), TrafficBytes(raw[i + 1], raw[i + 2]))
        }
    }
}
