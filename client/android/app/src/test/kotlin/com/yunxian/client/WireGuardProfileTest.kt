package com.yunxian.client

import com.wireguard.crypto.Key
import com.wireguard.crypto.KeyPair
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class WireGuardProfileTest {
    private val device = KeyPair()
    private val server = KeyPair().publicKey
    private val data = mapOf(
        "label" to "个人服务器",
        "endpoint" to "192.0.2.35:51820",
        "publicKey" to server.toBase64(),
        "addresses" to "10.42.0.2/32",
        "allowedRoutes" to "10.42.0.0/24",
        "probeHost" to "10.42.0.1",
    )

    private fun parse(vararg changes: Pair<String, Any>) =
        WireGuardProfile.parse("local", data + changes, device.publicKey)

    private fun reject(name: String, vararg values: Any) {
        for (value in values) {
            assertThrows("Unexpectedly accepted $name", IllegalArgumentException::class.java) {
                parse(name to value)
            }
        }
    }

    @Test
    fun narrowRouteCreatesOnePeerWithDeviceIdentity() {
        val profile = parse("privateKey" to "unexpected input")
        assertFalse(profile.fields.containsKey("privateKey"))
        val config = profile.config(device)
        val peer = config.peers.single()
        assertEquals(device.publicKey, config.getInterface().keyPair.publicKey)
        assertEquals(server, peer.publicKey)
        assertEquals("10.42.0.0/24", peer.allowedIps.single().toString())
        assertEquals(51820, peer.endpoint.get().port)
        assertEquals(1420, config.getInterface().mtu.get())
        assertEquals(25, peer.persistentKeepalive.get())
        assertEquals(443, profile.fields["probePort"])
    }

    @Test
    fun dualStackDefaultRouteKeepsBothFamilies() {
        val profile = parse(
            "addresses" to "10.42.0.2/32, fd00::2/128",
            "allowedRoutes" to "0.0.0.0/0, ::/0",
            "dns" to "10.42.0.1,fd00::1",
            "persistentKeepalive" to 0,
        )
        val config = profile.config(device)
        assertEquals(2, config.getInterface().addresses.size)
        assertEquals(2, config.getInterface().dnsServers.size)
        assertEquals(2, config.peers.single().allowedIps.size)
        assertFalse(config.peers.single().persistentKeepalive.isPresent)
        assertThrows(IllegalArgumentException::class.java) {
            parse("addresses" to "10.42.0.2/32,fd00::2/128", "allowedRoutes" to "0.0.0.0/0")
        }
    }

    @Test
    fun noDnsLookupAtEditTimeAndNoConfigLineInjection() {
        for (endpoint in listOf("[2001:db8::1]:51820", "server.invalid:51820")) {
            assertEquals(endpoint, parse("endpoint" to endpoint).fields["endpoint"])
        }
        reject("endpoint", "host", "host:0", "host:65536", "user@host:23", "300.1.2.3:10",
            "host:23\n[Peer]", "2001:db8::1:23", "host:1?arg", "host:443/file")
        reject("label", "  ", "a".repeat(65), "a\nPrivateKey = test")
        val badInput = "not-a-key"
        val e = assertThrows(IllegalArgumentException::class.java) { parse("publicKey" to badInput) }
        assertTrue(e.message?.contains(badInput) == false)
        reject("publicKey", Key.fromBytes(ByteArray(32)).toBase64(), device.publicKey.toBase64())
    }

    @Test
    fun preventsLocalAndUnroutedProbesIncludingNonBytePrefixes() {
        parse("allowedRoutes" to "10.42.0.0/25", "probeHost" to "10.42.0.127")
        assertThrows(IllegalArgumentException::class.java) {
            parse("allowedRoutes" to "10.42.0.0/25", "probeHost" to "10.42.0.128")
        }
        reject("probeHost", "10.42.0.2", "10.43.0.1", "probe.invalid", "fd00::1", "")
        reject("dns", "10.42.0.2", "10.43.0.1", "dns.invalid", "10.42.0.1,")
        for (target in listOf("127.0.0.1", "169.254.1.1", "224.0.0.1", "0.0.0.0", "255.255.255.255")) {
            assertThrows(IllegalArgumentException::class.java) {
                parse("allowedRoutes" to "0.0.0.0/0", "probeHost" to target)
            }
        }
    }

    @Test
    fun invalidAddressesRoutesAndNumbersFailClosed() {
        reject("addresses", "", "10.42.0.2", "10.42.0.2/-1", "10.42.0.2/33", "127.0.0.1/32",
            "10.42.0.2/32,10.42.0.3/32", "fd00::2/128")
        reject("allowedRoutes", "", "10.42.0.0/33", "10.42.0.2/24", "10.42.0.0/24,::/0")
        reject("probePort", 0, 65536, 443.5, "443")
        reject("persistentKeepalive", -1, 65536)
        reject("mtu", 0, 1279, 1501)
    }
}
