package nl.wiebenieuwenhuis.tender.api

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import java.util.concurrent.TimeUnit

/**
 * Turns whatever someone types as a server address into the URLs worth trying, best guess
 * first. "192.168.1.20", "frigate.local:5000", "HTTP//nvr.example.com/review" and a link
 * pasted from the browser all work.
 */
object ServerAddress {
    /** Frigate's ports: 8971 with login, 5000 without. */
    val frigatePorts = listOf(8971, 5000)

    data class Parsed(val scheme: String?, val host: String, val port: Int?, val path: String)

    fun candidates(raw: String): List<HttpUrl> {
        val parsed = parse(raw) ?: return emptyList()
        val local = isLocal(parsed.host)
        val schemes: List<String> = when {
            parsed.scheme != null -> listOf(parsed.scheme)
            parsed.port == 443 -> listOf("https")
            parsed.port == 80 -> listOf("http")
            // At home Frigate usually serves plain http; a name on the internet usually sits behind https.
            local -> listOf("http", "https")
            else -> listOf("https", "http")
        }
        val list = mutableListOf<Pair<String, Int?>>()
        if (parsed.port != null) {
            schemes.forEach { list.add(it to parsed.port) }
        } else if (local && parsed.scheme == null) {
            for (s in schemes) for (p in frigatePorts) if (!(s == "https" && p == 5000)) list.add(s to p)
            for (s in schemes) list.add(s to null)
        } else {
            for (s in schemes) list.add(s to null)
            for (s in schemes) for (p in frigatePorts) if (!(s == "https" && p == 5000)) list.add(s to p)
        }
        val seen = mutableSetOf<String>()
        return list.mapNotNull { (scheme, port) ->
            val b = HttpUrl.Builder().scheme(scheme).host(parsed.host.trim('[', ']'))
            if (port != null) b.port(port)
            parsed.path.split("/").filter { it.isNotEmpty() }.forEach { b.addPathSegment(it) }
            val url = runCatching { b.build() }.getOrNull() ?: return@mapNotNull null
            if (seen.add(url.toString())) url else null
        }
    }

    /**
     * The first of `candidates` that answers like Frigate: with its version, or asking for a
     * login. All are tried at once; a better guess still wins over a faster one, but once one
     * has answered the others get only `graceMs` more. An http:// address on a port that serves
     * https becomes https://.
     */
    suspend fun firstReachable(candidates: List<HttpUrl>, timeoutMs: Long = 4000, graceMs: Long = 1000, http: OkHttpClient = Http.client): Reach {
        if (candidates.isEmpty()) return Reach(null)
        // A full address is kept whatever it answers, so the login says what is wrong, unless
        // nothing replied at all or nothing is there.
        if (candidates.size == 1) {
            val only = candidates.first()
            val tried = withTimeoutOrNull(timeoutMs) { answers(only, timeoutMs, http) } ?: Tried(Answer.NO_REPLY, only)
            return when (tried.answer) {
                Answer.NO_REPLY -> Reach(null, noReply = true)
                Answer.UNTRUSTED -> Reach(null, untrusted = tried.untrusted())
                Answer.NOTHING -> Reach(null)
                else -> Reach(tried.url)
            }
        }
        return coroutineScope {
            val results = arrayOfNulls<Boolean>(candidates.size)
            val urls = candidates.toTypedArray()
            val noReply = BooleanArray(candidates.size)
            val untrusted = arrayOfNulls<Pair<HttpUrl, ServerTrust.Certificate>>(candidates.size)
            val done = CompletableDeferred<HttpUrl?>()
            var graceStarted = false
            val lock = Any()
            fun check() {
                synchronized(lock) {
                    for ((j, r) in results.withIndex()) {
                        if (r == null) return
                        if (r) { done.complete(urls[j]); return }
                    }
                    done.complete(null)
                }
            }
            val jobs = candidates.mapIndexed { i, url ->
                launch {
                    val tried = withTimeoutOrNull(timeoutMs) { answers(url, timeoutMs, http) } ?: Tried(Answer.NO_REPLY, url)
                    val ok = tried.answer == Answer.FRIGATE
                    synchronized(lock) {
                        urls[i] = tried.url; results[i] = ok
                        noReply[i] = tried.answer == Answer.NO_REPLY
                        untrusted[i] = tried.untrusted()
                    }
                    check()
                    if (ok) synchronized(lock) {
                        if (!graceStarted) {
                            graceStarted = true
                            launch {
                                delay(graceMs)
                                synchronized(lock) { done.complete(results.indexOfFirst { it == true }.takeIf { it >= 0 }?.let { urls[it] }) }
                            }
                        }
                    }
                }
            }
            val r = done.await()
            jobs.forEach { it.cancel() }
            coroutineContext.cancelChildren()
            synchronized(lock) {
                Reach(r, noReply = r == null && noReply.all { it }, untrusted = if (r == null) untrusted.firstOrNull { it != null } else null)
            }
        }
    }

    /**
     * What trying the candidates found: the first that answers like Frigate, and whether none
     * replied at all (each timed out), which is a slow or missing network as often as a wrong
     * address. A wrong host or a closed port fails at once instead.
     */
    data class Reach(
        val url: HttpUrl?,
        val noReply: Boolean = false,
        /**
         * An address that answered with a certificate the system does not trust (Frigate's own on
         * port 8971), and that certificate: the connect screen offers to trust it.
         */
        val untrusted: Pair<HttpUrl, ServerTrust.Certificate>? = null,
    )

    /** NOTHING: no server at all (refused, or an unknown name), which a login cannot explain better. */
    private enum class Answer { FRIGATE, OTHER, NO_REPLY, UNTRUSTED, NOTHING }

    /** An answer, and the address that gave it (https:// where http:// met an https port). */
    private data class Tried(val answer: Answer, val url: HttpUrl) {
        fun untrusted(): Pair<HttpUrl, ServerTrust.Certificate>? =
            if (answer == Answer.UNTRUSTED) ServerTrust.refusedCertificate(url.host)?.let { url to it } else null
    }

    /**
     * On the IO threads, not the caller's: closing a response whose body was not read (a proxy's
     * login page over HTTP/2) writes a reset to the socket, which Android refuses on the main thread.
     */
    private suspend fun answers(base: HttpUrl, timeoutMs: Long, http: OkHttpClient): Tried =
        withContext(Dispatchers.IO) { tryAddress(base, timeoutMs, http) }

    private suspend fun tryAddress(base: HttpUrl, timeoutMs: Long, http: OkHttpClient): Tried = try {
        val url = base.newBuilder().addPathSegment("api").addPathSegment("version").build()
        // The whole time for connecting too: Http.withTimeout caps the connect timeout at 8 s, and a
        // connect timeout is just the no-reply case the longer retry is for.
        val client = http.newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .connectTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .readTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .callTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .build()
        var needsOidcCheck = false
        val httpsPort = client.newCall(Request.Builder().url(url).build()).await().use { res ->
            val peek = if (res.code == 400 || res.code == 403) res.peekBody(4096).bytes() else ByteArray(0)
            val answer = when {
                res.code == 401 -> Answer.FRIGATE
                // Cloudflare Access's sign-in page: the address is right, the login says what is wrong.
                FrigateClient.isLoginPage(res, url) -> Answer.FRIGATE
                // http:// to Frigate's https port: tried again over https below.
                base.scheme == "http" && FrigateClient.isHttpsPort(res.code, peek) -> null
                // A proxy asking for a client certificate: the address is right, the error comes later.
                (res.code == 400 || res.code == 403) && ClientCertificate.isRefusal(res, peek) -> Answer.FRIGATE
                res.code in 300..399 -> {
                    val loc = res.header("Location")?.let { url.resolve(it) }
                    if (base.scheme == "http" && loc != null && loc.scheme == "https" &&
                        loc.host.equals(base.host, ignoreCase = true) && !OidcDiscovery.isSsoRedirect(url, res)
                    ) {
                        null // http -> https upgrade to the same /api/version endpoint
                    } else {
                        // Not followed here, so any other redirect may be a proxy's login page.
                        Answer.FRIGATE
                    }
                }
                res.code != 200 -> Answer.OTHER
                else -> {
                    val body = res.body.string()
                    when {
                        body.trim().firstOrNull()?.isDigit() == true && body.trim().length < 40 -> Answer.FRIGATE
                        OidcDiscovery.isHtmlResponse(res, body) -> {
                            needsOidcCheck = true
                            Answer.OTHER
                        }
                        else -> Answer.OTHER
                    }
                }
            }
            answer
        }
        if (httpsPort == null) {
            tryAddress(base.newBuilder().scheme("https").build(), timeoutMs, http)
        } else if (needsOidcCheck && OidcDiscovery.fetchProtectedResource(base, client) != null) {
            Tried(Answer.FRIGATE, base)
        } else {
            Tried(httpsPort, base)
        }
    } catch (e: java.io.InterruptedIOException) {
        Tried(Answer.NO_REPLY, base)   // a timeout (SocketTimeoutException is one)
    } catch (e: kotlinx.coroutines.CancellationException) {
        throw e
    } catch (e: java.net.ConnectException) {
        Tried(Answer.NOTHING, base)
    } catch (e: java.net.UnknownHostException) {
        Tried(Answer.NOTHING, base)
    } catch (e: java.net.NoRouteToHostException) {
        Tried(Answer.NOTHING, base)
    } catch (e: Exception) {
        Tried(if (ServerTrust.isUntrusted(e, base)) Answer.UNTRUSTED else Answer.OTHER, base)
    }

    /** True when the address names the full URL, so there is nothing to guess. */
    fun isComplete(raw: String): Boolean = parse(raw)?.let { it.scheme != null && it.port != null } ?: false

    /** The pages of Frigate's web app; a pasted link to one of them means the server root. */
    private val appPages = setOf("api", "review", "explore", "export", "exports", "settings", "system", "config", "logs",
        "faces", "classification", "chat", "live", "events", "recording", "login", "#")

    fun parse(raw: String): Parsed? {
        var s = raw.trim().replace(" ", "")
        if (s.isEmpty()) return null
        var scheme: String? = null
        Regex("^[hH]*[tT]+[pP]+[sS]*:?/{1,3}").find(s)?.let { m ->
            scheme = if (m.value.lowercase().contains("s")) "https" else "http"
            s = s.substring(m.range.last + 1)
        } ?: Regex("^https?:", RegexOption.IGNORE_CASE).find(s)?.let { m ->
            scheme = if (m.value.lowercase().startsWith("https")) "https" else "http"
            s = s.substring(m.range.last + 1)
        }
        // Login details in the address belong in their own fields.
        val at = s.indexOf('@')
        if (at >= 0 && !s.substring(0, at).contains('/')) s = s.substring(at + 1)

        val hostEnd = s.indexOfFirst { it == '/' || it == '#' || it == '?' }.let { if (it < 0) s.length else it }
        var hostPort = s.substring(0, hostEnd)
        var rest = s.substring(hostEnd)
        // "192,168,1,20" from a keyboard with a comma.
        if (hostPort.all { it.isDigit() || it == ',' || it == ':' || it == '.' }) hostPort = hostPort.replace(',', '.')

        var host = hostPort
        var port: Int? = null
        if (hostPort.startsWith("[")) {
            val close = hostPort.indexOf(']')
            if (close < 0) return null
            host = hostPort.substring(0, close + 1)
            val after = hostPort.substring(close + 1)
            if (after.startsWith(":")) port = after.drop(1).toIntOrNull()
        } else {
            val colon = hostPort.lastIndexOf(':')
            if (colon >= 0) {
                host = hostPort.substring(0, colon)
                val p = hostPort.substring(colon + 1)
                if (p.isNotEmpty()) {
                    val n = p.toIntOrNull() ?: return null
                    if (n !in 1..65535) return null
                    port = n
                }
            }
        }
        host = host.lowercase().trim('.')
        if (host.isEmpty() || !Regex("^(\\[[0-9a-f:.]+]|[a-z0-9.-]+)$").matches(host)) return null

        val cut = rest.indexOfFirst { it == '#' || it == '?' }
        if (cut >= 0) rest = rest.substring(0, cut)
        var parts = rest.split("/").filter { it.isNotEmpty() }
        val i = parts.indexOfFirst { it.lowercase() in appPages }
        if (i >= 0) parts = parts.take(i)
        val path = if (parts.isEmpty()) "" else "/" + parts.joinToString("/")
        return Parsed(scheme, host, port, path)
    }

    /** An address on the home network or a private VPN, where Frigate's own ports are likely. */
    fun isLocal(host: String): Boolean {
        if (host.startsWith("[")) return true
        if (host.split(".").size == 4 && host.all { it.isDigit() || it == '.' }) return true
        if (!host.contains('.')) return true
        return listOf(".local", ".lan", ".home", ".internal", ".home.arpa", ".localdomain", ".ts.net").any { host.endsWith(it) }
    }

    /** Display form of the URL without scheme. */
    fun display(raw: String): String = raw.replace("https://", "").replace("http://", "").trim('/')

    /** Hides the password in an address such as rtsp://user:pass@host, for display and logs. */
    fun maskPassword(text: String): String = Regex("(://[^:/@\\s]+:)([^@\\s]+)(@)").replace(text) { "${it.groupValues[1]}••••${it.groupValues[3]}" }
}
