package com.yunxian.client

import android.content.Context
import org.json.JSONObject

/** The policy has its own encrypted file and key, independent of the phone's WireGuard identity. */
internal class PolicyStore(context: Context, private val namespace: String = "phone") {
    init {
        require(namespace == "phone" || namespace == "acceptance")
    }

    private val app = context.applicationContext
    private val file = EncryptedFile(app, namespace, "routing", 2L * 1024 * 1024)

    fun load(): RoutingPolicy = synchronized(lock) {
        val plain = file.read() ?: return@synchronized RoutingPolicy()
        try {
            val json = JSONObject(plain.toString(Charsets.UTF_8))
            val data = json.keys().asSequence().associateWith { key ->
                when (key) {
                    "apps", "domains" -> {
                        val rows = json.getJSONArray(key)
                        List(rows.length()) { index ->
                            val row = rows.getJSONObject(index)
                            row.keys().asSequence().associateWith { row.get(it) }
                        }
                    }
                    else -> json.get(key)
                }
            }
            RoutingPolicy.parse(data).also { check(it.version > 0) }
        } finally {
            plain.fill(0)
        }
    }

    fun save(data: Map<*, *>): RoutingPolicy = synchronized(lock) {
        val requested = RoutingPolicy.parse(data)
        val current = load()
        require(requested.version == current.version) { "规则已变更，请重新加载后再保存。" }
        require(current.version < Int.MAX_VALUE) { "规则版本已达到上限。" }
        DeviceApps.resolve(app, requested)
        val updated = requested.copy(version = current.version + 1)
        file.write(JSONObject(updated.toMap()).toString().toByteArray(), current.version == 0)
        updated
    }

    fun clearAcceptance() = synchronized(lock) { file.clearAcceptance() }

    private companion object {
        val lock = Any()
    }
}
