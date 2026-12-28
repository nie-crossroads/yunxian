package com.yunxian.client

import android.util.Base64
import java.io.Closeable
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketAddress
import kotlin.concurrent.thread

/** Instrumentation only. ADB reverse carries public keys and encrypted datagrams. */
class PeerRelay(devicePublicKey: String) : Closeable {
    private val loopback = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))
    private val udp = DatagramSocket(0, loopback)
    private val usb = Socket()
    @Volatile private var source: SocketAddress? = null
    @Volatile var paused = false

    val endpoint = "127.0.0.1:${udp.localPort}"
    val serverPublicKey: String

    init {
        try {
            val key = Base64.decode(devicePublicKey, Base64.DEFAULT)
            require(key.size == 32)
            usb.connect(InetSocketAddress(loopback, 28772), 5000)
            usb.tcpNoDelay = true
            usb.soTimeout = 10000
            val input = DataInputStream(usb.getInputStream())
            val output = DataOutputStream(usb.getOutputStream().buffered())
            output.write(key)
            output.flush()
            val peerKey = ByteArray(32)
            input.readFully(peerKey)
            serverPublicKey = Base64.encodeToString(peerKey, Base64.NO_WRAP)
            usb.soTimeout = 0

            pump("udp-to-usb") {
                val packet = DatagramPacket(ByteArray(65535), 65535)
                while (true) {
                    packet.length = packet.data.size
                    udp.receive(packet)
                    if (paused || packet.length == 0 || !packet.address.isLoopbackAddress) continue
                    source = packet.socketAddress
                    output.writeShort(packet.length)
                    output.write(packet.data, packet.offset, packet.length)
                    output.flush()
                }
            }
            pump("usb-to-udp") {
                val bytes = ByteArray(65535)
                while (true) {
                    val length = input.readUnsignedShort()
                    input.readFully(bytes, 0, length)
                    if (paused) continue
                    val target = source ?: continue
                    udp.send(DatagramPacket(bytes, length, target))
                }
            }
        } catch (e: Exception) {
            close()
            throw e
        }
    }

    private fun pump(name: String, relay: () -> Unit) {
        thread(name = name, isDaemon = true) {
            try {
                relay()
            } catch (_: IOException) {
                // Either socket closing ends both directions.
            } finally {
                close()
            }
        }
    }

    override fun close() {
        udp.close()
        usb.close()
    }
}
