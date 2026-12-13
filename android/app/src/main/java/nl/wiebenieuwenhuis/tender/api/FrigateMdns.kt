package nl.wiebenieuwenhuis.tender.api

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.mapNotNull
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import kotlin.coroutines.resume

/**
 * Frigate servers announced over mDNS as `_frigate._tcp`.
 *
 * A `url` TXT entry gives the address to connect to, e.g. a proxy's public name:
 * `url=https://frigate.example.com`.
 */
object FrigateMdns {
    private const val SERVICE_TYPE = "_frigate._tcp"

    data class Server(val name: String, val url: HttpUrl)

    /** Servers as they are found; runs until cancelled. */
    fun browse(context: Context): Flow<Server> {
        val nsd = context.getSystemService(NsdManager::class.java) ?: return emptyFlow()
        return callbackFlow {
            val listener = object : NsdManager.DiscoveryListener {
                override fun onServiceFound(info: NsdServiceInfo) { trySend(info) }
                override fun onStartDiscoveryFailed(type: String, code: Int) { close() }
                override fun onDiscoveryStarted(type: String) {}
                override fun onDiscoveryStopped(type: String) {}
                override fun onServiceLost(info: NsdServiceInfo) {}
                override fun onStopDiscoveryFailed(type: String, code: Int) {}
            }
            nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
            awaitClose { runCatching { nsd.stopServiceDiscovery(listener) } }
        }.mapNotNull { found ->
            val info = resolve(nsd, found) ?: return@mapNotNull null
            urlOf(info)?.let { Server(info.serviceName, it) }
        }
    }

    // Before Android 14, NsdManager fails a second resolve while one is running.
    private val resolving = Mutex()

    @Suppress("DEPRECATION")
    private suspend fun resolve(nsd: NsdManager, info: NsdServiceInfo): NsdServiceInfo? = resolving.withLock {
        suspendCancellableCoroutine { cont ->
            nsd.resolveService(info, object : NsdManager.ResolveListener {
                override fun onServiceResolved(resolved: NsdServiceInfo) { cont.resume(resolved) }
                override fun onResolveFailed(failed: NsdServiceInfo, code: Int) { cont.resume(null) }
            })
        }
    }

    @Suppress("DEPRECATION")
    private fun urlOf(info: NsdServiceInfo): HttpUrl? =
        info.attributes["url"]?.decodeToString()?.toHttpUrlOrNull()
            ?: info.host?.hostAddress?.let { ip ->
                "http://${if (':' in ip) "[$ip]" else ip}:${info.port}".toHttpUrlOrNull()
            }
}
