package me.zhanghai.android.files.bridge

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.charset.CharacterCodingException
import kotlin.concurrent.thread
import org.json.JSONException
import org.json.JSONObject

/** Accept unicast discovery hints only at the phone's VPN address. Pairing and TLS verify identity. */
internal class TailnetDiscovery(context: Context,
                                private val found: (BridgeDiscovery.MacEndpoint) -> Unit,
                                private val lost: (BridgeDiscovery.MacEndpoint) -> Unit) {
    private val manager = context.getSystemService(ConnectivityManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private var active = false
    private var registered = false
    private var network: Network? = null
    private var socket: DatagramSocket? = null
    private val peers = mutableMapOf<String, Seen>()
    private class Seen(val endpoint: BridgeDiscovery.MacEndpoint, var time: Long)
    private val expire = Runnable { expirePeers() }
    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            main.post { if (active) bind(network, manager.getLinkProperties(network)) }
        }
        override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
            main.post { if (active) bind(network, properties) }
        }
        override fun onLost(network: Network) {
            main.post { if (active && this@TailnetDiscovery.network == network) unbind() }
        }
    }

    fun start() {
        if (active) return
        active = true
        val request = NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_VPN)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN).build()
        try {
            manager.registerNetworkCallback(request, callback)
            registered = true
        } catch (_: RuntimeException) { /* Bonjour remains available without VPN visibility. */ }
    }

    private fun bind(candidate: Network, properties: LinkProperties?) {
        val address = properties?.linkAddresses?.map { it.address }?.firstOrNull {
            it is Inet4Address && BridgeConfig.isTailnetIPv4(it.hostAddress.orEmpty())
        }
        if (address == null) {
            if (network == candidate) unbind()
            return
        }
        if (network == candidate && socket?.localAddress == address) return
        unbind()
        val listener = try { DatagramSocket(InetSocketAddress(address, PORT)) }
            catch (_: IOException) { return }
            catch (_: SecurityException) { return }
        network = candidate
        socket = listener
        thread(name = "fileweave-tailnet-discovery", isDaemon = true) { receive(listener) }
    }

    private fun receive(listener: DatagramSocket) {
        val bytes = ByteArray(MAX_BYTES + 1)
        val packet = DatagramPacket(bytes, bytes.size)
        val lastDelivery = linkedMapOf<InetAddress, Long>()
        try {
            while (!listener.isClosed) {
                packet.length = bytes.size
                listener.receive(packet)
                val now = SystemClock.elapsedRealtime()
                val previous = lastDelivery[packet.address]
                if (previous != null && now - previous < 1_000) continue
                val endpoint = parseAnnouncement(packet.address, bytes, packet.length) ?: continue
                if (lastDelivery.size >= 32 && previous == null) lastDelivery.remove(lastDelivery.keys.first())
                lastDelivery[packet.address] = now
                main.post { if (socket === listener) observe(endpoint, now) }
            }
        } catch (_: IOException) {
            // Closing or replacing the VPN unblocks receive().
        }
    }

    private fun observe(endpoint: BridgeDiscovery.MacEndpoint, now: Long) {
        val old = peers[endpoint.host]
        if (old?.endpoint == endpoint) {
            old.time = now
            return
        }
        if (old == null && peers.size >= 32) return
        peers[endpoint.host] = Seen(endpoint, now)
        if (old != null) lost(old.endpoint)
        found(endpoint)
        if (peers.size == 1) {
            main.removeCallbacks(expire)
            main.postDelayed(expire, EXPIRY_MS)
        }
    }

    private fun expirePeers() {
        val now = SystemClock.elapsedRealtime()
        val iterator = peers.values.iterator()
        while (iterator.hasNext()) {
            val peer = iterator.next()
            if (now - peer.time >= EXPIRY_MS) {
                iterator.remove()
                lost(peer.endpoint)
            }
        }
        val oldest = peers.values.minOfOrNull { it.time } ?: return
        main.postDelayed(expire, (oldest + EXPIRY_MS - now).coerceAtLeast(1))
    }

    private fun unbind() {
        socket?.close()
        socket = null
        network = null
        main.removeCallbacks(expire)
        peers.values.forEach { lost(it.endpoint) }
        peers.clear()
    }

    fun stop() {
        active = false
        if (registered) {
            manager.unregisterNetworkCallback(callback)
            registered = false
        }
        unbind()
    }

    companion object {
        const val PORT = 48787
        const val MAX_BYTES = 768
        private const val EXPIRY_MS = 90_000L
        private val fingerprint = Regex("[a-f0-9]{64}")

        internal fun parseAnnouncement(source: InetAddress, bytes: ByteArray, size: Int): BridgeDiscovery.MacEndpoint? {
            val host = source.hostAddress ?: return null
            if (source !is Inet4Address || !BridgeConfig.isTailnetIPv4(host) || size !in 1..minOf(bytes.size, MAX_BYTES)) return null
            val info = try { JSONObject(bytes.decodeToString(0, size, throwOnInvalidSequence = true)) }
                catch (_: JSONException) { return null }
                catch (_: CharacterCodingException) { return null }
            if (info.opt("service") != "fileweave-mac" || info.opt("v") != 1) return null
            val name = (info.opt("name") as? String)?.trim() ?: return null
            if (name.isEmpty() || name.length > 80 || name.any(Char::isISOControl)) return null
            val port = info.opt("port") as? Int ?: return null
            val pin = info.opt("pin") as? String ?: return null
            if (port !in 1..65535 || !fingerprint.matches(pin)) return null
            return BridgeDiscovery.MacEndpoint(name, host, port, pin)
        }
    }
}
