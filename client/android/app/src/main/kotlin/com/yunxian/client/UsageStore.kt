package com.yunxian.client

import android.content.Context
import android.os.SystemClock
import java.time.LocalDate
import java.time.YearMonth
import java.time.ZoneId
import org.json.JSONObject

/** All access is serialized on VpnRuntime.worker, including changes from Flutter. */
internal class UsageStore(context: Context, namespace: String = "phone") {
    private val pm = context.packageManager
    private val file = EncryptedFile(context, namespace, "usage", 16L * 1024 * 1024)
    private val labels = mutableMapOf<String, String>()
    private var cached: TrafficHistory? = null
    private var dirty = false
    private var lastWrite: Long? = null
    private var failed = false
    private var lastDate: LocalDate? = null
    @Volatile var revision = 0L
        private set

    private fun load(): TrafficHistory {
        cached?.let { return it }
        val bytes = file.read()
        val history = if (bytes == null) TrafficHistory() else try {
            val json = JSONObject(bytes.toString(Charsets.UTF_8))
            check(json.getInt("schema") == 1)
            val days = json.getJSONObject("days")
            val rows = sortedMapOf<LocalDate, AppTotals>()
            for (date in days.keys()) {
                val apps = days.getJSONObject(date)
                rows[LocalDate.parse(date)] = apps.keys().asSequence().associateWithTo(mutableMapOf()) { app ->
                    val entry = apps.getJSONObject(app)
                    TrafficBytes(entry.getLong("rx"), entry.getLong("tx"))
                }
            }
            TrafficHistory(json.getInt("retention"), rows,
                if (json.has("month")) YearMonth.parse(json.getString("month")) else null,
                json.getLong("carry"))
        } finally {
            bytes.fill(0)
        }
        cached = history
        return history
    }

    private fun write(history: TrafficHistory) {
        val json = JSONObject().put("schema", 1).put("retention", history.retention)
            .put("carry", history.carryBytes).put("month", history.carryMonth?.toString())
            .put("days", JSONObject(history.days.entries.associate { (date, apps) ->
                date.toString() to apps.mapValues { it.value.toMap() }
            }))
        file.write(json.toString().toByteArray(), create = true)
        lastWrite = SystemClock.elapsedRealtime()
        dirty = false
        failed = false
    }

    // A failed read must not silently replace a damaged file or interrupt routing.
    fun sample(sampler: TrafficSampler, stats: RouteStats, final: Boolean = false) {
        try {
            val now = System.currentTimeMillis()
            val zone = ZoneId.systemDefault()
            val today = java.time.Instant.ofEpochMilli(now).atZone(zone).toLocalDate()
            val history = load()
            val changed = sampler.record(history, stats.apps, now, zone, ::packageFor)
            val expired = history.prune(today)
            if (changed || expired) dirty = true
            if (changed || expired || today != lastDate) revision++
            lastDate = today
            val due = lastWrite?.let { SystemClock.elapsedRealtime() - it >= 15_000 } ?: true
            if (dirty && (final || expired || due)) {
                val retry = failed
                write(history)
                if (retry) revision++
            }
        } catch (_: Exception) {
            if (!failed) revision++
            failed = true
        }
    }

    /** Commit the new preference and pruned days together before publishing either. */
    fun update(keep: Int? = null, clear: Boolean = false) {
        val history = load()
        val next = if (clear) TrafficHistory(history.retention)
            else history.withRetention(checkNotNull(keep), LocalDate.now())
        write(next)
        cached = next
        labels.clear()
        revision++
    }

    fun snapshot(): Map<String, Any> {
        val history = load()
        val today = LocalDate.now()
        if (history.prune(today)) {
            dirty = true
            revision++
        }
        if (dirty && (failed || today != lastDate)) write(history)
        failed = false
        lastDate = today
        // Older rows stay on the phone. Only dates are needed for purge previews.
        val first = today.minusDays(29)
        val shown = history.days.filterKeys { it in first..today }
        val days = shown.entries.associate { (date, apps) ->
            val rx = apps.values.sumOf { it.rx }
            val tx = apps.values.sumOf { it.tx }
            date.toString() to mapOf("rx" to rx, "tx" to tx, "apps" to apps.mapValues { it.value.toMap() })
        }
        val month = YearMonth.from(today)
        val monthBytes = history.days.filterKeys { it <= today && YearMonth.from(it) == month }
            .values.sumOf { apps -> apps.values.sumOf { it.total } } + history.carryBytes
        val names = shown.values.flatMap { it.keys }.toSet()
        labels.keys.retainAll(names)
        return mapOf(
            "today" to today.toString(),
            "retention" to history.retention,
            "monthBytes" to monthBytes,
            "dates" to history.days.keys.map { it.toString() },
            "days" to days,
            "labels" to names.associateWith { name -> labels.getOrPut(name) { label(name) } },
            "revision" to revision,
        )
    }

    // Resolve only UIDs with new bytes. Never persist numeric Android UIDs, which can be reused.
    private fun packageFor(uid: Int): String {
        if (uid < 0) return UNKNOWN
        return runCatching {
            val names = pm.getPackagesForUid(uid)
            when {
                names.isNullOrEmpty() -> UNKNOWN
                names.size > 1 -> SHARED
                else -> names.single()
            }
        }.getOrDefault(UNKNOWN)
    }

    @Suppress("DEPRECATION")
    private fun label(name: String): String = when (name) {
        UNKNOWN -> "未识别应用"
        SHARED -> "共享系统身份"
        else -> runCatching {
            pm.getApplicationInfo(name, 0).loadLabel(pm).toString()
                .filterNot { it.isISOControl() || it.category == CharCategory.FORMAT }
                .trim().take(80).dropLastWhile { it.isHighSurrogate() }.ifBlank { name }
        }.getOrDefault(name)
    }

    fun clearAcceptance() {
        file.clearAcceptance()
        cached = null
        labels.clear()
    }

    companion object {
        private const val UNKNOWN = "@unknown"
        private const val SHARED = "@shared"
    }
}
