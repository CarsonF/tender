package nl.wiebenieuwenhuis.tender.api

import kotlinx.serialization.Serializable
import nl.wiebenieuwenhuis.tender.app.Secrets
import nl.wiebenieuwenhuis.tender.app.ServerConfig
import okhttp3.Authenticator
import okhttp3.FormBody
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Interceptor
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.Route
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

/**
 * Persisted OIDC configuration and OAuth 2.0 tokens for one server.
 * Stored encrypted in [Secrets] under `<serverId>.oidc`.
 */
@Serializable
data class OidcSession(
    val issuer: String,
    val authorizationEndpoint: String = "",
    val tokenEndpoint: String,
    val endSessionEndpoint: String? = null,
    val deviceAuthorizationEndpoint: String? = null,
    val clientId: String = OidcDiscovery.DEFAULT_CLIENT_ID,
    val scopes: List<String> = OidcDiscovery.DEFAULT_SCOPES,
    val accessToken: String,
    val refreshToken: String? = null,
    /** Epoch seconds when [accessToken] expires, or null if the token response omitted `expires_in`. */
    val expiresAt: Long? = null,
    /** Set when refresh failed permanently or 401 persisted after retry; user must sign in again. */
    val needsReauth: Boolean = false,
) {
    fun isExpiringSoon(nowSeconds: Long, leadSeconds: Long = OidcTokenManager.REFRESH_LEAD_SECONDS): Boolean {
        val exp = expiresAt ?: return false
        return exp - nowSeconds <= leadSeconds
    }

    fun toConfig(): OidcConfig = OidcConfig(
        issuer = issuer,
        authorizationEndpoint = authorizationEndpoint,
        tokenEndpoint = tokenEndpoint,
        endSessionEndpoint = endSessionEndpoint,
        deviceAuthorizationEndpoint = deviceAuthorizationEndpoint,
        clientId = clientId,
        scopes = scopes,
    )

    companion object {
        fun from(config: OidcConfig, tokens: OidcTokenResponse, nowSeconds: Long = System.currentTimeMillis() / 1000L): OidcSession =
            OidcSession(
                issuer = config.issuer,
                authorizationEndpoint = config.authorizationEndpoint,
                tokenEndpoint = config.tokenEndpoint,
                endSessionEndpoint = config.endSessionEndpoint,
                deviceAuthorizationEndpoint = config.deviceAuthorizationEndpoint,
                clientId = config.clientId.trim().ifEmpty { OidcDiscovery.DEFAULT_CLIENT_ID },
                scopes = OidcDiscovery.normalizeScopes(config.scopes),
                accessToken = tokens.accessToken,
                refreshToken = tokens.refreshToken,
                expiresAt = tokens.expiresIn?.let { nowSeconds + it },
                needsReauth = false,
            )
    }
}

/** Backing encrypted store for [OidcSession], abstracted so JVM unit tests need no Android Context. */
interface OidcSessionStore {
    fun read(serverId: String): OidcSession?
    fun write(serverId: String, session: OidcSession)
    fun delete(serverId: String)
}

/** Marker attached to a retried OkHttp request so [OidcTokenManager.TokenAuthenticator] never loops. */
private object OidcRetried

/**
 * Manages per-server OIDC sessions, host-to-server scoping, proactive token refresh (within 60 s),
 * reactive single-flight refresh on HTTP 401, and re-authentication signalling.
 */
class OidcTokenManager(
    private val store: OidcSessionStore,
    private val clockSeconds: () -> Long = { System.currentTimeMillis() / 1000L },
    private val tokenClientProvider: () -> OkHttpClient,
    private val onReauthChanged: (serverId: String, needsReauth: Boolean) -> Unit = { _, _ -> },
) {
    /** Lowercased host -> server ID for saved servers that have an OIDC session. */
    private val byHost = ConcurrentHashMap<String, String>()
    private val locks = ConcurrentHashMap<String, Any>()
    private val cache = ConcurrentHashMap<String, OidcSession>()

    fun session(serverId: String): OidcSession? =
        cache[serverId] ?: store.read(serverId)?.also { cache[serverId] = it }

    fun save(serverId: String, session: OidcSession) {
        synchronized(lockFor(serverId)) {
            cache[serverId] = session
            store.write(serverId, session)
        }
        onReauthChanged(serverId, session.needsReauth)
    }

    fun remove(serverId: String) {
        synchronized(lockFor(serverId)) {
            cache.remove(serverId)
            store.delete(serverId)
        }
        byHost.entries.removeIf { it.value == serverId }
        onReauthChanged(serverId, false)
    }

    fun hasSession(serverId: String): Boolean = session(serverId) != null

    fun needsReauth(serverId: String): Boolean = session(serverId)?.needsReauth == true

    fun serverIdForHost(host: String?): String? = host?.lowercase()?.let { byHost[it] }

    fun hasHost(host: String?): Boolean = serverIdForHost(host)?.let { hasSession(it) } == true

    /** Returns `Authorization: Bearer <token>` for [host] if an active OIDC session exists. */
    fun bearerHeaderForHost(host: String?): String? {
        val serverId = serverIdForHost(host) ?: return null
        val s = session(serverId) ?: return null
        if (s.needsReauth || s.accessToken.isEmpty()) return null
        return "Bearer ${s.accessToken}"
    }

    /** Replaces the host-to-server map (used by [update] and unit tests). */
    fun updateHosts(hostToServerId: Map<String, String>) {
        val normalized = HashMap<String, String>(hostToServerId.size)
        for ((h, id) in hostToServerId) normalized[h.lowercase()] = id
        byHost.keys.retainAll(normalized.keys)
        byHost.putAll(normalized)
    }

    /** Rebuilds the host map for every saved server (primary + remote URL) with an OIDC session. */
    fun update(servers: List<ServerConfig>) {
        val map = HashMap<String, String>()
        for (s in servers) {
            if (!hasSession(s.id)) continue
            for (raw in listOfNotNull(s.url, s.remoteUrl)) {
                ServerConfig.normalizedUrl(raw)?.toHttpUrlOrNull()?.host?.lowercase()?.let { map[it] = s.id }
            }
        }
        updateHosts(map)
    }

    fun markNeedsReauth(serverId: String) {
        val changed = synchronized(lockFor(serverId)) {
            val current = session(serverId) ?: return@synchronized false
            if (current.needsReauth && current.accessToken.isEmpty()) return@synchronized false
            markNeedsReauthLocked(serverId, current)
            true
        }
        if (changed) onReauthChanged(serverId, true)
    }

    /** Returns an access token for an outgoing request, proactively refreshing if expiring within 60 s. */
    internal fun activeTokenForRequest(serverId: String): String? {
        val current = session(serverId) ?: return null
        if (current.needsReauth) return null
        if (current.isExpiringSoon(clockSeconds()) && !current.refreshToken.isNullOrEmpty()) {
            return refreshSingleFlight(serverId, failedToken = null)
        }
        return current.accessToken.takeIf { it.isNotEmpty() }
    }

    /**
     * Single-flight token refresh per server.
     *
     * Concurrent callers share a per-server lock; once the first caller rotates the access token,
     * waiting callers immediately observe the updated token and skip redundant HTTP refresh calls.
     */
    internal fun refreshSingleFlight(serverId: String, failedToken: String?): String? {
        var reauthNotify: Boolean? = null
        val token = synchronized(lockFor(serverId)) {
            val current = session(serverId) ?: return@synchronized null
            if (current.needsReauth) return@synchronized null

            if (failedToken != null) {
                if (current.accessToken.isNotEmpty() && current.accessToken != failedToken) {
                    return@synchronized current.accessToken
                }
            } else {
                if (current.accessToken.isNotEmpty() && !current.isExpiringSoon(clockSeconds())) {
                    return@synchronized current.accessToken
                }
            }

            val refreshToken = current.refreshToken?.takeIf { it.isNotEmpty() }
            if (refreshToken == null) {
                val expired = current.expiresAt != null && current.expiresAt <= clockSeconds()
                if (failedToken != null || expired) {
                    markNeedsReauthLocked(serverId, current)
                    reauthNotify = true
                    return@synchronized null
                }
                return@synchronized current.accessToken.takeIf { it.isNotEmpty() }
            }

            val form = FormBody.Builder()
                .add("grant_type", "refresh_token")
                .add("client_id", current.clientId.trim().ifEmpty { OidcDiscovery.DEFAULT_CLIENT_ID })
                .add("refresh_token", refreshToken)
                .build()
            val req = Request.Builder()
                .url(current.tokenEndpoint)
                .header("Accept", "application/json")
                .post(form)
                .build()

            try {
                tokenClientProvider().newCall(req).execute().use { res ->
                    val body = res.body.string()
                    when {
                        res.isSuccessful -> {
                            val parsed = OidcDiscovery.parseTokenResponse(body)
                            if (parsed != null) {
                                val now = clockSeconds()
                                val updated = current.copy(
                                    accessToken = parsed.accessToken,
                                    refreshToken = parsed.refreshToken ?: current.refreshToken,
                                    expiresAt = parsed.expiresIn?.let { now + it },
                                    needsReauth = false,
                                )
                                cache[serverId] = updated
                                store.write(serverId, updated)
                                reauthNotify = false
                                parsed.accessToken
                            } else {
                                markNeedsReauthLocked(serverId, current)
                                reauthNotify = true
                                null
                            }
                        }
                        res.code == 400 || res.code == 401 || res.code == 403 -> {
                            // Permanent OAuth rejection (e.g. invalid_grant): require re-sign-in.
                            markNeedsReauthLocked(serverId, current)
                            reauthNotify = true
                            null
                        }
                        else -> {
                            // Transient 5xx: keep refresh token intact; use current token if still valid.
                            if (failedToken == null && current.expiresAt != null && current.expiresAt > clockSeconds()) {
                                current.accessToken.takeIf { it.isNotEmpty() }
                            } else {
                                null
                            }
                        }
                    }
                }
            } catch (_: IOException) {
                // Network error: keep refresh token intact; use current token if still valid.
                if (failedToken == null && current.expiresAt != null && current.expiresAt > clockSeconds()) {
                    current.accessToken.takeIf { it.isNotEmpty() }
                } else {
                    null
                }
            }
        }
        reauthNotify?.let { onReauthChanged(serverId, it) }
        return token
    }

    private fun markNeedsReauthLocked(serverId: String, current: OidcSession) {
        val updated = current.copy(accessToken = "", needsReauth = true)
        cache[serverId] = updated
        store.write(serverId, updated)
    }

    private fun lockFor(serverId: String): Any = locks.computeIfAbsent(serverId) { Any() }

    /** OkHttp interceptor that attaches `Authorization: Bearer` only to hosts belonging to OIDC servers. */
    class BearerInterceptor(
        private val manager: OidcTokenManager,
        private val choice: ClientCertificate.Choice? = null,
    ) : Interceptor {
        override fun intercept(chain: Interceptor.Chain): Response {
            val request = chain.request()
            if (request.header("Authorization") != null) return chain.proceed(request)
            val host = request.url.host.lowercase()
            if (choice != null && host in choice.hosts) {
                val token = choice.bearerToken?.takeIf { it.isNotEmpty() } ?: return chain.proceed(request)
                return chain.proceed(request.newBuilder().header("Authorization", "Bearer $token").build())
            }
            val serverId = manager.serverIdForHost(host) ?: return chain.proceed(request)
            val token = manager.activeTokenForRequest(serverId) ?: return chain.proceed(request)
            return chain.proceed(request.newBuilder().header("Authorization", "Bearer $token").build())
        }
    }

    /** OkHttp authenticator that refreshes and retries once on HTTP 401 with a strict loop guard. */
    class TokenAuthenticator(private val manager: OidcTokenManager) : Authenticator {
        override fun authenticate(route: Route?, response: Response): Request? {
            val request = response.request
            val serverId = manager.serverIdForHost(request.url.host) ?: return null
            if (!manager.hasSession(serverId)) return null

            val authHeader = request.header("Authorization")
            if (authHeader != null && !authHeader.startsWith("Bearer ", ignoreCase = true)) {
                return null
            }

            if (request.tag(OidcRetried::class.java) != null || responseCount(response) >= 2) {
                manager.markNeedsReauth(serverId)
                return null
            }

            val failedToken = authHeader?.substring(7)?.trim() ?: ""
            val newToken = manager.refreshSingleFlight(serverId, failedToken = failedToken) ?: return null
            return request.newBuilder()
                .header("Authorization", "Bearer $newToken")
                .tag(OidcRetried::class.java, OidcRetried)
                .build()
        }

        private fun responseCount(response: Response): Int {
            var count = 1
            var prior = response.priorResponse
            while (prior != null) {
                count++
                prior = prior.priorResponse
            }
            return count
        }
    }

    companion object {
        const val REFRESH_LEAD_SECONDS = 60L
    }
}

/** App-wide OIDC session storage and OkHttp auth wiring, backed by [Secrets]. */
object OidcAuth {
    @Volatile
    private var reauthListener: ((serverId: String, needsReauth: Boolean) -> Unit)? = null

    private val secretsStore = object : OidcSessionStore {
        private fun account(id: String) = "$id.oidc"

        override fun read(serverId: String): OidcSession? =
            Secrets.read(account(serverId))?.let {
                runCatching { FrigateJson.decodeFromString(OidcSession.serializer(), it) }.getOrNull()
            }

        override fun write(serverId: String, session: OidcSession) {
            Secrets.write(account(serverId), FrigateJson.encodeToString(OidcSession.serializer(), session))
        }

        override fun delete(serverId: String) {
            Secrets.delete(account(serverId))
        }
    }

    /** Clean OkHttp client for IdP token calls (no OIDC interceptor or authenticator recursion). */
    fun tokenClient(base: OkHttpClient = Http.client): OkHttpClient = base.newBuilder()
        .authenticator(Authenticator.NONE)
        .apply { interceptors().removeAll { it is OidcTokenManager.BearerInterceptor } }
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(15, TimeUnit.SECONDS)
        .callTimeout(20, TimeUnit.SECONDS)
        .build()

    val manager = OidcTokenManager(
        store = secretsStore,
        tokenClientProvider = { tokenClient() },
        onReauthChanged = { serverId, needsReauth -> reauthListener?.invoke(serverId, needsReauth) },
    )

    fun setReauthListener(listener: (serverId: String, needsReauth: Boolean) -> Unit) {
        reauthListener = listener
    }

    fun session(serverId: String): OidcSession? = manager.session(serverId)
    fun save(serverId: String, session: OidcSession) = manager.save(serverId, session)
    fun remove(serverId: String) = manager.remove(serverId)
    fun hasSession(serverId: String): Boolean = manager.hasSession(serverId)
    fun needsReauth(serverId: String): Boolean = manager.needsReauth(serverId)
    fun hasHost(host: String?): Boolean = manager.hasHost(host)
    fun bearerHeaderForHost(host: String?): String? = manager.bearerHeaderForHost(host)
    fun update(servers: List<ServerConfig>) = manager.update(servers)

    fun BearerInterceptor(choice: ClientCertificate.Choice? = null): OidcTokenManager.BearerInterceptor =
        OidcTokenManager.BearerInterceptor(manager, choice)

    fun TokenAuthenticator(): OidcTokenManager.TokenAuthenticator =
        OidcTokenManager.TokenAuthenticator(manager)
}
