package nl.wiebenieuwenhuis.tender.api

import android.os.Handler
import android.os.Looper
import android.security.KeyChain
import android.net.http.SslError
import android.webkit.ClientCertRequest
import android.webkit.HttpAuthHandler
import android.webkit.SslErrorHandler
import android.webkit.WebView
import android.webkit.WebViewClient
import nl.wiebenieuwenhuis.tender.TenderApplication
import nl.wiebenieuwenhuis.tender.app.ServerConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import okhttp3.ConnectionPool
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Response
import java.net.InetAddress
import java.net.Socket
import java.security.KeyStore
import java.security.Principal
import java.security.PrivateKey
import java.security.cert.X509Certificate
import java.util.Collections
import java.util.WeakHashMap
import java.util.concurrent.ConcurrentHashMap
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509TrustManager
import kotlin.concurrent.thread

/**
 * A client certificate for a server behind a proxy that asks for one (mutual TLS, such as
 * Cloudflare's mTLS or nginx with `ssl_verify_client`). It lives in the Android key store
 * (installed in Settings, or from the system picker) and the server keeps only its alias. It is
 * offered to that server's hosts (its address and remote address) only when they ask for a
 * certificate; other servers never see it. As `ClientCertificate.swift`.
 */
object ClientCertificate {
    /** Host (lowercased) -> alias, for the saved servers. */
    private val byHost = ConcurrentHashMap<String, String>()
    private val material = ConcurrentHashMap<String, Pair<PrivateKey, Array<X509Certificate>>>()

    @Volatile private var started = false

    /** Call when the servers change. */
    fun update(servers: List<ServerConfig>) {
        ProxyHeaders.update(servers)
        ProxyLogin.update(servers)
        OidcAuth.update(servers)
        val map = HashMap<String, String>()
        for (s in servers) {
            val alias = s.certAlias ?: continue
            for (raw in listOfNotNull(s.url, s.remoteUrl)) host(raw)?.let { map[it] = alias }
        }
        val trustChanged = ServerTrust.update(servers)
        if (map == HashMap(byHost) && !trustChanged) { started = true; return }
        byHost.clear(); byHost.putAll(map)
        if (started) forgetAnswers() else started = true
    }

    /**
     * The connect screen's certificate (or none) for the addresses it tests, before anything is
     * saved, and the server certificates it trusts for them. Only the test's own client uses it;
     * the rest of the app keeps the saved choice.
     */
    data class Choice(val alias: String?, val hosts: Set<String>, val trusted: Set<String> = emptySet(),
                      /** The extra headers chosen on the connect screen ([ProxyHeaders]). */
                      val headers: Map<String, String> = emptyMap(),
                      /** An OIDC Bearer token held on the connect screen while testing. */
                      val bearerToken: String? = null)

    /**
     * A client for the connect screen's test: `alias` (also none: then no certificate, not the saved
     * server's) and the server certificates in `trusted` for these addresses. Its own TLS context and connection pool, so it neither reuses
     * nor leaves behind connections made with another choice. Close it with [closeTestClient].
     */
    fun testClient(alias: String?, urls: List<HttpUrl>, trusted: Set<String> = emptySet(),
                   headers: Map<String, String> = emptyMap(), bearerToken: String? = null): OkHttpClient {
        val choice = Choice(alias, urls.map { it.host.lowercase() }.toSet(), trusted, headers, bearerToken)
        val trust = ServerTrust.TrustManager(trustManager, choice)
        val context = newContext(HostKeyManager(choice), trust)
        return Http.client.newBuilder()
            .connectionPool(ConnectionPool())
            .sslSocketFactory(newSocketFactory { context }, trust)
            .hostnameVerifier(ServerTrust.hostnameVerifier(choice))
            .authenticator(okhttp3.Authenticator.NONE)
            .apply {
                // The headers and bearer token chosen here, not the saved server's.
                interceptors().removeAll { it is ProxyHeaders.HeaderInterceptor || it is OidcTokenManager.BearerInterceptor }
                addInterceptor(ProxyHeaders.HeaderInterceptor(choice))
                addInterceptor(OidcAuth.BearerInterceptor(choice))
            }
            .build()
    }

    /** Off the main thread: closing a TLS connection sends its close_notify over the network. */
    suspend fun closeTestClient(client: OkHttpClient) =
        withContext(NonCancellable + Dispatchers.IO) { client.connectionPool.evictAll() }

    /**
     * After a certificate is added, changed or removed: connections and TLS sessions made before
     * would be reused without (or with the old) certificate, and web views remember their answer
     * per host for the life of the process.
     */
    private fun forgetAnswers() {
        thread(name = "client-certificate") { closeConnections() }
        forgetWebViewAnswers()
    }

    /**
     * Off the main thread: closing a TLS connection sends its close_notify over the network.
     * A fresh TLS context first, so no new connection resumes a session made with the old choice
     * (Android's TLS cannot list its sessions to invalidate them one by one).
     */
    private fun closeConnections() {
        context = null
        Http.renewTls()
    }

    private fun forgetWebViewAnswers() {
        Handler(Looper.getMainLooper()).post { WebView.clearClientCertPreferences(null) }
    }

    private fun host(raw: String): String? =
        ServerConfig.normalizedUrl(raw)?.toHttpUrlOrNull()?.host?.lowercase()

    fun alias(forHost: String?, choice: Choice? = null): String? {
        val host = forHost?.lowercase() ?: return null
        if (choice != null && host in choice.hosts) return choice.alias
        return byHost[host]
    }

    /** The key and its chain. Reads the key store, so never on the main thread. */
    fun material(alias: String): Pair<PrivateKey, Array<X509Certificate>>? {
        material[alias]?.let { return it }
        val ctx = TenderApplication.context
        val m = runCatching {
            val key = KeyChain.getPrivateKey(ctx, alias) ?: return null
            val chain = KeyChain.getCertificateChain(ctx, alias) ?: return null
            key to chain
        }.getOrNull() ?: return null
        material[alias] = m
        return m
    }

    /** The certificate's name (its common name), for the settings row. */
    fun name(alias: String): String {
        val subject = material(alias)?.second?.firstOrNull()?.subjectX500Principal?.name ?: return alias
        return Regex("CN=([^,]+)").find(subject)?.groupValues?.get(1) ?: alias
    }

    /** Hosts (lowercased) that asked for a client certificate in a TLS handshake, in this run. */
    private val asking: MutableSet<String> = ConcurrentHashMap.newKeySet()

    private fun asked(host: String?) { host?.lowercase()?.let { asking.add(it) } }

    /**
     * A proxy that asks for a client certificate turned the request away before it reached
     * Frigate: Cloudflare's block page (an HTML 403 from its servers), or nginx's "No required SSL
     * certificate was sent" (400). Only for a host that asked for a certificate in its handshake:
     * Cloudflare's other blocks (WAF, country, bots) look the same. Frigate's own 403s (a viewer on
     * an admin page) are JSON, also when they pass through Cloudflare.
     */
    fun isRefusal(res: Response, body: ByteArray): Boolean {
        if (res.request.url.host.lowercase() !in asking) return false
        val server = res.header("Server")?.lowercase() ?: ""
        val html = res.header("Content-Type")?.lowercase()?.contains("text/html") == true
        if (res.code == 403 && server.contains("cloudflare") && html) return true
        return res.code == 400 && body.take(2048).toByteArray().decodeToString().contains("SSL certificate")
    }

    /** Chooses the certificate by the host being connected to; `choice` first, for the connect screen. */
    private class HostKeyManager(private val choice: Choice? = null) : X509ExtendedKeyManager() {
        /** Without a host to go by, no certificate: never one server's certificate for another. */
        /** Called only when the server asks for a certificate. */
        private fun choose(host: String?): String? {
            asked(host)
            return alias(host, choice)
        }

        override fun chooseClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?): String? =
            choose(socket?.let { hostOf(it) })

        override fun chooseEngineClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?): String? =
            choose(engine?.peerHost)

        override fun getPrivateKey(alias: String?): PrivateKey? = alias?.let { material(it)?.first }
        override fun getCertificateChain(alias: String?): Array<X509Certificate>? = alias?.let { material(it)?.second }
        override fun getClientAliases(keyType: String?, issuers: Array<out Principal>?): Array<String>? = null
        override fun getServerAliases(keyType: String?, issuers: Array<out Principal>?): Array<String>? = null
        override fun chooseServerAlias(keyType: String?, issuers: Array<out Principal>?, socket: Socket?): String? = null
    }

    /** The system's trust and the server certificates the user trusts, for the app's own connections. */
    val serverTrustManager: X509TrustManager by lazy { ServerTrust.TrustManager(trustManager, null) }

    /** The system's trust (and the app's network security config), unchanged. */
    val trustManager: X509TrustManager by lazy {
        val f = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
        f.init(null as KeyStore?)
        f.trustManagers.filterIsInstance<X509TrustManager>().first()
    }

    /** The current TLS context; replaced (with its remembered sessions) after a certificate change. */
    @Volatile private var context: SSLContext? = null

    private fun newContext(keyManager: X509ExtendedKeyManager, trust: X509TrustManager = serverTrustManager): SSLContext =
        SSLContext.getInstance("TLS").apply { init(arrayOf(keyManager), arrayOf(trust), null) }

    private fun currentContext(): SSLContext = context ?: synchronized(this) {
        context ?: newContext(HostKeyManager()).also { context = it }
    }

    /**
     * The host each TLS socket was made for. OkHttp names it when it wraps its connection
     * (`createSocket(socket, host, …)`), so the key manager knows it even where the handshake
     * session does not say (it is null outside a handshake, and Android does not promise it).
     */
    private val socketHosts: MutableMap<Socket, String> = Collections.synchronizedMap(WeakHashMap())

    fun hostOf(socket: Socket): String? =
        socketHosts[socket] ?: (socket as? SSLSocket)?.handshakeSession?.peerHost

    /** For OkHttp: every new socket comes from the current TLS context. A new one per [Http.renewTls]. */
    fun newSocketFactory(): SSLSocketFactory = newSocketFactory { currentContext() }

    private fun newSocketFactory(context: () -> SSLContext): SSLSocketFactory = object : SSLSocketFactory() {
        private val f: SSLSocketFactory get() = context().socketFactory
        private fun named(socket: Socket, host: String?): Socket = socket.also { if (host != null) socketHosts[it] = host }
        override fun getDefaultCipherSuites(): Array<String> = f.defaultCipherSuites
        override fun getSupportedCipherSuites(): Array<String> = f.supportedCipherSuites
        override fun createSocket(): Socket = f.createSocket()
        override fun createSocket(s: Socket?, host: String?, port: Int, autoClose: Boolean): Socket =
            named(f.createSocket(s, host, port, autoClose), host)
        override fun createSocket(host: String?, port: Int): Socket = named(f.createSocket(host, port), host)
        override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket =
            named(f.createSocket(host, port, localHost, localPort), host)
        override fun createSocket(host: InetAddress?, port: Int): Socket = f.createSocket(host, port)
        override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket =
            f.createSocket(address, port, localAddress, localPort)
    }

    /** Web views: the certificate when the host asks for one that a server has. */
    fun answer(request: ClientCertRequest) {
        asked(request.host)
        val alias = alias(request.host) ?: return request.ignore()
        thread(name = "client-cert") {
            val m = material(alias)
            if (m != null) request.proceed(m.first, m.second) else request.ignore()
        }
    }
}

/**
 * A web view client that presents the server's client certificate when asked, and goes on past
 * a server certificate the user trusts for that host.
 */
open class CertificateWebViewClient : WebViewClient() {
    override fun onReceivedClientCertRequest(view: WebView, request: ClientCertRequest) = ClientCertificate.answer(request)

    /** A proxy's Basic sign-in, asked by the page's own requests: the server's, once (a second ask means it is wrong). */
    override fun onReceivedHttpAuthRequest(view: WebView, handler: HttpAuthHandler, host: String, realm: String?) {
        val credential = ProxyHeaders.basicCredential(ProxyHeaders.forHost(host))
        if (credential != null && handler.useHttpAuthUsernamePassword()) handler.proceed(credential.first, credential.second)
        else super.onReceivedHttpAuthRequest(view, handler, host, realm)
    }

    override fun onReceivedSslError(view: WebView, handler: SslErrorHandler, error: SslError) {
        if (ServerTrust.accepts(error)) handler.proceed() else super.onReceivedSslError(view, handler, error)
    }
}
