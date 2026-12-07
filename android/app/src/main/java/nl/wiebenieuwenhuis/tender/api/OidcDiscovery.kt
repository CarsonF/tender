package nl.wiebenieuwenhuis.tender.api

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import okhttp3.FormBody
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64

/** RFC 9728 protected resource metadata discovered from a server. */
data class ProtectedResourceMetadata(
    val issuer: String,
    val scopes: List<String>,
    val clientId: String,
)

/** OpenID Connect provider metadata from `<issuer>/.well-known/openid-configuration`. */
data class OidcDiscoveryDocument(
    val issuer: String,
    val authorizationEndpoint: String,
    val tokenEndpoint: String,
    val endSessionEndpoint: String? = null,
    val deviceAuthorizationEndpoint: String? = null,
)

/** Resolved OIDC configuration ready for Authorization Code + PKCE or Device Authorization sign-in. */
@Serializable
data class OidcConfig(
    val issuer: String,
    val authorizationEndpoint: String,
    val tokenEndpoint: String,
    val endSessionEndpoint: String? = null,
    val deviceAuthorizationEndpoint: String? = null,
    val clientId: String = OidcDiscovery.DEFAULT_CLIENT_ID,
    val scopes: List<String> = OidcDiscovery.DEFAULT_SCOPES,
)

/** Ephemeral PKCE (`S256`) and CSRF `state` parameters for one browser sign-in attempt. */
data class PkceChallenge(
    val codeVerifier: String,
    val codeChallenge: String,
    val state: String,
    val method: String = "S256",
)

/** Tokens returned by the OIDC token endpoint. */
data class OidcTokenResponse(
    val accessToken: String,
    val refreshToken: String? = null,
    val expiresIn: Long? = null,
)

/** Outcome of probing a Frigate server URL for direct access, OIDC SSO, or Frigate login. */
sealed class OidcProbeResult {
    data class Direct(val version: String) : OidcProbeResult()
    data class OidcRequired(val config: OidcConfig) : OidcProbeResult()
    data object BasicAuthRequired : OidcProbeResult()
    data object NotFrigate : OidcProbeResult()
}

/** OIDC / OAuth 2.0 flow errors. */
sealed class OidcException(message: String) : IOException(message) {
    class Cancelled : OidcException("Sign-in cancelled.")
    class StateMismatch : OidcException("OAuth state mismatch.")
    class MissingCode : OidcException("Missing authorization code.")
    class AuthorizationFailed(val error: String, val description: String?) :
        OidcException(description?.takeIf { it.isNotBlank() } ?: error)
    class TokenExchangeFailed(val code: Int, val error: String?, val description: String?) :
        OidcException(description?.takeIf { it.isNotBlank() } ?: error?.takeIf { it.isNotBlank() } ?: "Token request failed ($code).")
    class DiscoveryFailed(detail: String) : OidcException(detail)
    class NoBrowser : OidcException("No browser available for sign-in.")
    class DeviceCodeExpired : OidcException("Sign-in code expired. Try again.")
    class AccessDenied(description: String? = null) :
        OidcException(description?.takeIf { it.isNotBlank() } ?: "Sign-in was denied.")
}

/**
 * RFC 9728 Protected Resource Metadata discovery, OIDC Provider Metadata discovery, PKCE (`S256`)
 * challenge generation, and Authorization Code token exchange.
 */
object OidcDiscovery {
    const val REDIRECT_URI = "frigate://oauth/callback"
    const val DEFAULT_CLIENT_ID = "tender"
    val DEFAULT_SCOPES = listOf("openid", "profile", "email", "offline_access")

    private val b64Url = Base64.getUrlEncoder().withoutPadding()
    private val defaultRandom = SecureRandom()

    // MARK: PKCE & Authorization URL

    /** Generates cryptographically random `code_verifier` (32 bytes), `S256` challenge, and `state`. */
    fun generatePkce(random: SecureRandom = defaultRandom): PkceChallenge {
        val verifierBytes = ByteArray(32).also { random.nextBytes(it) }
        val stateBytes = ByteArray(24).also { random.nextBytes(it) }
        val verifier = b64Url.encodeToString(verifierBytes)
        val state = b64Url.encodeToString(stateBytes)
        return PkceChallenge(
            codeVerifier = verifier,
            codeChallenge = pkceChallengeS256(verifier),
            state = state,
        )
    }

    /** RFC 7636 S256 challenge: `BASE64URL-NOPAD(SHA256(ASCII(code_verifier)))`. */
    fun pkceChallengeS256(codeVerifier: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(codeVerifier.toByteArray(Charsets.US_ASCII))
        return b64Url.encodeToString(digest)
    }

    /** Builds the browser authorization URL for Authorization Code + PKCE (`S256`). */
    fun buildAuthorizationUrl(
        config: OidcConfig,
        pkce: PkceChallenge,
        redirectUri: String = REDIRECT_URI,
    ): HttpUrl {
        val base = config.authorizationEndpoint.toHttpUrlOrNull()
            ?: throw OidcException.DiscoveryFailed("Invalid authorization endpoint")
        val scopes = normalizeScopes(config.scopes)
        return base.newBuilder()
            .addQueryParameter("response_type", "code")
            .addQueryParameter("client_id", config.clientId.trim().ifEmpty { DEFAULT_CLIENT_ID })
            .addQueryParameter("redirect_uri", redirectUri)
            .addQueryParameter("scope", scopes.joinToString(" "))
            .addQueryParameter("state", pkce.state)
            .addQueryParameter("code_challenge", pkce.codeChallenge)
            .addQueryParameter("code_challenge_method", pkce.method)
            .build()
    }

    // MARK: URL & Scope helpers

    /** Normalizes requested scopes: falls back to [DEFAULT_SCOPES] when empty, always includes `openid`. */
    fun normalizeScopes(scopes: List<String>?): List<String> {
        val cleaned = scopes?.map { it.trim() }?.filter { it.isNotEmpty() }?.distinct().orEmpty()
        if (cleaned.isEmpty()) return DEFAULT_SCOPES
        return if ("openid" in cleaned) cleaned else listOf("openid") + cleaned
    }

    /** `<server-origin>/.well-known/oauth-protected-resource` per RFC 9728. */
    fun defaultResourceMetadataUrl(baseUrl: HttpUrl): HttpUrl =
        HttpUrl.Builder()
            .scheme(baseUrl.scheme)
            .host(baseUrl.host)
            .port(baseUrl.port)
            .addPathSegment(".well-known")
            .addPathSegment("oauth-protected-resource")
            .build()

    /** `<issuer without trailing slash>/.well-known/openid-configuration`. */
    fun openIdConfigurationUrl(issuer: String): HttpUrl? {
        val trimmed = issuer.trim().trimEnd('/')
        val base = trimmed.toHttpUrlOrNull() ?: return null
        if (base.scheme != "http" && base.scheme != "https") return null
        return base.newBuilder()
            .addPathSegment(".well-known")
            .addPathSegment("openid-configuration")
            .build()
    }

    // MARK: WWW-Authenticate parsing (RFC 9728 Section 5.1)

    /**
     * Extracts `resource_metadata` from any `Bearer` challenge in `WWW-Authenticate` headers.
     * Supports quoted and unquoted values, multiple challenges per header, and relative URLs.
     */
    fun parseResourceMetadataUrl(wwwAuthenticateHeaders: List<String>, baseUrl: HttpUrl? = null): HttpUrl? {
        for (header in wwwAuthenticateHeaders) {
            val raw = extractBearerParam(header, "resource_metadata") ?: continue
            val url = raw.toHttpUrlOrNull() ?: baseUrl?.resolve(raw)
            if (url != null && (url.scheme == "http" || url.scheme == "https")) return url
        }
        return null
    }

    /**
     * Scans an RFC 9110 `WWW-Authenticate` header value and returns the value of [paramName]
     * inside a `Bearer` challenge (ignoring quoted strings from other schemes).
     */
    private fun extractBearerParam(header: String, paramName: String): String? {
        val n = header.length
        var i = 0
        var inBearer = false

        fun skipWsAndCommas() {
            while (i < n && (header[i] == ' ' || header[i] == '\t' || header[i] == ',')) i++
        }

        fun skipWs() {
            while (i < n && (header[i] == ' ' || header[i] == '\t')) i++
        }

        fun readToken(): String {
            val start = i
            while (i < n && isTokenChar(header[i])) i++
            return header.substring(start, i)
        }

        fun readQuotedString(): String {
            // Assumes header[i] == '"'
            i++
            val sb = StringBuilder()
            while (i < n) {
                val c = header[i++]
                if (c == '\\' && i < n) {
                    sb.append(header[i++])
                } else if (c == '"') {
                    break
                } else {
                    sb.append(c)
                }
            }
            return sb.toString()
        }

        while (i < n) {
            skipWsAndCommas()
            if (i >= n) break
            val token = readToken()
            if (token.isEmpty()) {
                // Skip unexpected character to guarantee progress.
                i++
                continue
            }
            skipWs()
            if (i < n && header[i] == '=') {
                // auth-param: key=value
                i++ // consume '='
                skipWs()
                val value = if (i < n && header[i] == '"') {
                    readQuotedString()
                } else {
                    val start = i
                    while (i < n && header[i] != ',' && header[i] != ' ' && header[i] != '\t') i++
                    header.substring(start, i)
                }
                if (inBearer && token.equals(paramName, ignoreCase = true)) {
                    return value.trim().takeIf { it.isNotEmpty() }
                }
            } else {
                // A standalone token (not followed by '='): either a new auth-scheme or a token68.
                // If followed by another token (with '=' or whitespace), it's a scheme name.
                inBearer = token.equals("Bearer", ignoreCase = true)
            }
        }
        return null
    }

    private fun isTokenChar(c: Char): Boolean =
        c in 'A'..'Z' || c in 'a'..'z' || c in '0'..'9' || c in "!#$%&'*+-.^_`|~"

    // MARK: Metadata JSON parsers

    /** Parses RFC 9728 `/.well-known/oauth-protected-resource` JSON. */
    fun parseProtectedResourceMetadata(jsonText: String): ProtectedResourceMetadata? {
        val root = runCatching { FrigateJson.parseToJsonElement(jsonText) }.getOrNull().obj() ?: return null
        val issuer = root["authorization_servers"].strings()
            ?.map { it.trim() }
            ?.firstOrNull { raw ->
                val u = raw.toHttpUrlOrNull()
                u != null && (u.scheme == "http" || u.scheme == "https")
            } ?: return null
        val scopes = normalizeScopes(root["scopes_supported"].strings())
        val clientId = root["client_id"].str()?.trim()?.takeIf { it.isNotEmpty() } ?: DEFAULT_CLIENT_ID
        return ProtectedResourceMetadata(issuer = issuer, scopes = scopes, clientId = clientId)
    }

    /** Parses OIDC `/.well-known/openid-configuration` JSON. */
    fun parseOpenIdConfiguration(jsonText: String, fallbackIssuer: String): OidcDiscoveryDocument? {
        val root = runCatching { FrigateJson.parseToJsonElement(jsonText) }.getOrNull().obj() ?: return null
        val authEndpoint = root["authorization_endpoint"].str()?.trim()
            ?.takeIf { it.toHttpUrlOrNull()?.let { u -> u.scheme == "http" || u.scheme == "https" } == true }
            ?: return null
        val tokenEndpoint = root["token_endpoint"].str()?.trim()
            ?.takeIf { it.toHttpUrlOrNull()?.let { u -> u.scheme == "http" || u.scheme == "https" } == true }
            ?: return null
        val endSessionEndpoint = root["end_session_endpoint"].str()?.trim()
            ?.takeIf { it.toHttpUrlOrNull()?.let { u -> u.scheme == "http" || u.scheme == "https" } == true }
        val deviceAuthorizationEndpoint = root["device_authorization_endpoint"].str()?.trim()
            ?.takeIf { it.toHttpUrlOrNull()?.let { u -> u.scheme == "http" || u.scheme == "https" } == true }
        val issuer = root["issuer"].str()?.trim()?.takeIf { it.isNotEmpty() } ?: fallbackIssuer
        return OidcDiscoveryDocument(
            issuer = issuer,
            authorizationEndpoint = authEndpoint,
            tokenEndpoint = tokenEndpoint,
            endSessionEndpoint = endSessionEndpoint,
            deviceAuthorizationEndpoint = deviceAuthorizationEndpoint,
        )
    }

    /** Parses an OAuth 2.0 token endpoint JSON response. */
    fun parseTokenResponse(jsonText: String): OidcTokenResponse? {
        val root = runCatching { FrigateJson.parseToJsonElement(jsonText) }.getOrNull().obj() ?: return null
        val accessToken = root["access_token"].str()?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val refreshToken = root["refresh_token"].str()?.trim()?.takeIf { it.isNotEmpty() }
        val expiresIn = root["expires_in"].dbl()?.toLong()?.takeIf { it > 0 }
        return OidcTokenResponse(accessToken = accessToken, refreshToken = refreshToken, expiresIn = expiresIn)
    }

    // MARK: Redirect & HTML detection

    /** True when a 3xx redirect from `/api/version` points to an SSO outpost or another host. */
    fun isSsoRedirect(requestUrl: HttpUrl, response: Response): Boolean {
        if (response.code !in 300..399) return false
        val location = response.header("Location")?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        val target = requestUrl.resolve(location) ?: return true
        if (!target.host.equals(requestUrl.host, ignoreCase = true)) return true
        if (target.encodedPath.contains("/outpost.goauthentik.io", ignoreCase = true)) return true
        val reqPath = requestUrl.encodedPath.trimEnd('/')
        val tgtPath = target.encodedPath.trimEnd('/')
        return !tgtPath.equals(reqPath, ignoreCase = true)
    }

    /** True when a response looks like an HTML login page instead of Frigate's plain-text version. */
    fun isHtmlResponse(response: Response, bodyPreview: String): Boolean {
        val contentType = response.header("Content-Type")?.lowercase() ?: ""
        if (contentType.contains("text/html")) return true
        val trimmed = bodyPreview.trimStart().lowercase()
        return trimmed.startsWith("<!doctype") || trimmed.startsWith("<html") || trimmed.startsWith("<head")
    }

    // MARK: Network discovery & token exchange

    /**
     * Fetches RFC 9728 Protected Resource Metadata without following redirects to HTML login pages.
     */
    suspend fun fetchProtectedResource(
        baseUrl: HttpUrl,
        http: OkHttpClient,
        metadataUrl: HttpUrl? = null,
    ): ProtectedResourceMetadata? {
        val target = metadataUrl ?: defaultResourceMetadataUrl(baseUrl)
        val noRedirectClient = http.newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .build()
        val req = Request.Builder()
            .url(target)
            .header("Accept", "application/json")
            .header("Cache-Control", "no-cache")
            .build()
        return try {
            noRedirectClient.newCall(req).await().use { res ->
                if (!res.isSuccessful) return@use null
                val body = withContext(Dispatchers.IO) { res.body.string() }
                if (isHtmlResponse(res, body)) return@use null
                parseProtectedResourceMetadata(body)
            }
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
    }

    /** Fetches `<issuer without trailing slash>/.well-known/openid-configuration`. */
    suspend fun fetchOpenIdConfiguration(issuer: String, http: OkHttpClient): OidcDiscoveryDocument? {
        val target = openIdConfigurationUrl(issuer) ?: return null
        val req = Request.Builder()
            .url(target)
            .header("Accept", "application/json")
            .header("Cache-Control", "no-cache")
            .build()
        return try {
            http.newCall(req).await().use { res ->
                if (!res.isSuccessful) return@use null
                val body = withContext(Dispatchers.IO) { res.body.string() }
                if (isHtmlResponse(res, body)) return@use null
                parseOpenIdConfiguration(body, fallbackIssuer = issuer.trim())
            }
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
    }

    /** Resolves an [OidcConfig] from an explicit issuer URL (manual OIDC override). */
    suspend fun discoverFromIssuer(
        issuer: String,
        clientId: String = DEFAULT_CLIENT_ID,
        scopes: List<String> = DEFAULT_SCOPES,
        http: OkHttpClient,
    ): OidcConfig? {
        val doc = fetchOpenIdConfiguration(issuer, http) ?: return null
        return OidcConfig(
            issuer = doc.issuer,
            authorizationEndpoint = doc.authorizationEndpoint,
            tokenEndpoint = doc.tokenEndpoint,
            endSessionEndpoint = doc.endSessionEndpoint,
            deviceAuthorizationEndpoint = doc.deviceAuthorizationEndpoint,
            clientId = clientId.trim().ifEmpty { DEFAULT_CLIENT_ID },
            scopes = normalizeScopes(scopes),
        )
    }

    /**
     * Resolves an [OidcConfig] for a server URL via RFC 9728 (`resource_metadata` header or
     * `/.well-known/oauth-protected-resource`) followed by OIDC Provider Metadata discovery.
     */
    suspend fun discover(
        baseUrl: HttpUrl,
        http: OkHttpClient,
        metadataUrl: HttpUrl? = null,
    ): OidcConfig? {
        val resource = fetchProtectedResource(baseUrl, http, metadataUrl) ?: return null
        val doc = fetchOpenIdConfiguration(resource.issuer, http) ?: return null
        return OidcConfig(
            issuer = doc.issuer,
            authorizationEndpoint = doc.authorizationEndpoint,
            tokenEndpoint = doc.tokenEndpoint,
            endSessionEndpoint = doc.endSessionEndpoint,
            deviceAuthorizationEndpoint = doc.deviceAuthorizationEndpoint,
            clientId = resource.clientId,
            scopes = resource.scopes,
        )
    }

    /**
     * Probes `<baseUrl>/api/version` without following SSO redirects.
     * On `401`, SSO `3xx` redirect, or HTML response, attempts RFC 9728 + OIDC discovery.
     */
    suspend fun probe(baseUrl: HttpUrl, http: OkHttpClient): OidcProbeResult {
        val noRedirectClient = http.newBuilder()
            .followRedirects(false)
            .followSslRedirects(false)
            .build()
        val versionUrl = baseUrl.newBuilder()
            .addPathSegment("api")
            .addPathSegment("version")
            .build()
        val req = Request.Builder()
            .url(versionUrl)
            .header("Cache-Control", "no-cache")
            .build()
        return noRedirectClient.newCall(req).await().use { res ->
            val body = withContext(Dispatchers.IO) { res.body.string() }
            when {
                res.code == 200 && body.trim().let { it.isNotEmpty() && it.first().isDigit() && it.length < 40 } ->
                    OidcProbeResult.Direct(body.trim())
                res.code == 401 -> {
                    val hinted = parseResourceMetadataUrl(res.headers("WWW-Authenticate"), versionUrl)
                    val config = discover(baseUrl, http, hinted)
                    if (config != null) OidcProbeResult.OidcRequired(config) else OidcProbeResult.BasicAuthRequired
                }
                isSsoRedirect(versionUrl, res) -> {
                    val config = discover(baseUrl, http)
                    if (config != null) OidcProbeResult.OidcRequired(config) else OidcProbeResult.NotFrigate
                }
                res.code == 200 && isHtmlResponse(res, body) -> {
                    val config = discover(baseUrl, http)
                    if (config != null) OidcProbeResult.OidcRequired(config) else OidcProbeResult.NotFrigate
                }
                else -> OidcProbeResult.NotFrigate
            }
        }
    }

    /** Exchanges an OAuth 2.0 authorization `code` + PKCE `code_verifier` at `tokenEndpoint`. */
    suspend fun exchangeAuthorizationCode(
        tokenEndpoint: String,
        clientId: String,
        code: String,
        codeVerifier: String,
        http: OkHttpClient,
        redirectUri: String = REDIRECT_URI,
    ): OidcTokenResponse {
        val form = FormBody.Builder()
            .add("grant_type", "authorization_code")
            .add("client_id", clientId.trim().ifEmpty { DEFAULT_CLIENT_ID })
            .add("code", code)
            .add("redirect_uri", redirectUri)
            .add("code_verifier", codeVerifier)
            .build()
        val req = Request.Builder()
            .url(tokenEndpoint)
            .header("Accept", "application/json")
            .post(form)
            .build()
        http.newCall(req).await().use { res ->
            val body = withContext(Dispatchers.IO) { res.body.string() }
            if (!res.isSuccessful) {
                val obj = runCatching { FrigateJson.parseToJsonElement(body) }.getOrNull().obj()
                throw OidcException.TokenExchangeFailed(
                    code = res.code,
                    error = obj["error"].str(),
                    description = obj["error_description"].str(),
                )
            }
            return parseTokenResponse(body)
                ?: throw OidcException.TokenExchangeFailed(res.code, "invalid_response", "Token response missing access_token")
        }
    }
}
