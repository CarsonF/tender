package nl.wiebenieuwenhuis.tender.api

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import okhttp3.FormBody
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request

/**
 * RFC 8628 Section 3.2 Device Authorization Response returned by the IdP's
 * `device_authorization_endpoint`.
 */
data class DeviceAuthorizationResponse(
    val deviceCode: String,
    val userCode: String,
    val verificationUri: String,
    val verificationUriComplete: String? = null,
    val expiresIn: Long = OidcDeviceFlow.DEFAULT_EXPIRES_IN,
    val interval: Long = OidcDeviceFlow.DEFAULT_INTERVAL,
) {
    /** URL encoded in the QR code: prefers `verification_uri_complete` when provided. */
    val qrUri: String
        get() = verificationUriComplete?.takeIf { it.isNotBlank() } ?: verificationUri
}

/**
 * OAuth 2.0 Device Authorization Grant (RFC 8628) for Android TV and browserless devices.
 */
object OidcDeviceFlow {
    const val GRANT_TYPE = "urn:ietf:params:oauth:grant-type:device_code"
    const val DEFAULT_EXPIRES_IN = 300L
    const val DEFAULT_INTERVAL = 5L
    const val SLOW_DOWN_INCREMENT = 5L

    /** Parses RFC 8628 Section 3.2 device authorization response JSON. */
    fun parseDeviceAuthorizationResponse(jsonText: String): DeviceAuthorizationResponse? {
        val root = runCatching { FrigateJson.parseToJsonElement(jsonText) }.getOrNull().obj() ?: return null
        val deviceCode = root["device_code"].str()?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val userCode = root["user_code"].str()?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val verificationUri = (root["verification_uri"].str() ?: root["verification_url"].str())
            ?.trim()
            ?.takeIf { it.isHttpOrHttps() }
            ?: return null
        val verificationUriComplete = root["verification_uri_complete"].str()
            ?.trim()
            ?.takeIf { it.isHttpOrHttps() }
        val expiresIn = root["expires_in"].dbl()?.toLong()?.takeIf { it > 0 } ?: DEFAULT_EXPIRES_IN
        val interval = root["interval"].dbl()?.toLong()?.takeIf { it > 0 } ?: DEFAULT_INTERVAL
        return DeviceAuthorizationResponse(
            deviceCode = deviceCode,
            userCode = userCode,
            verificationUri = verificationUri,
            verificationUriComplete = verificationUriComplete,
            expiresIn = expiresIn,
            interval = interval,
        )
    }

    /**
     * Initiates RFC 8628 Device Authorization by posting `client_id` and `scope` to
     * [OidcConfig.deviceAuthorizationEndpoint].
     */
    suspend fun startDeviceAuthorization(
        config: OidcConfig,
        client: OkHttpClient,
    ): DeviceAuthorizationResponse {
        val endpoint = config.deviceAuthorizationEndpoint?.trim()?.takeIf { it.isHttpOrHttps() }
            ?: throw OidcException.DiscoveryFailed("Missing device authorization endpoint")
        val scopes = OidcDiscovery.normalizeScopes(config.scopes)
        val form = FormBody.Builder()
            .add("client_id", config.clientId.trim().ifEmpty { OidcDiscovery.DEFAULT_CLIENT_ID })
            .add("scope", scopes.joinToString(" "))
            .build()
        val req = Request.Builder()
            .url(endpoint)
            .header("Accept", "application/json")
            .post(form)
            .build()
        client.newCall(req).await().use { res ->
            val body = withContext(Dispatchers.IO) { res.body.string() }
            if (!res.isSuccessful) {
                val obj = runCatching { FrigateJson.parseToJsonElement(body) }.getOrNull().obj()
                throw OidcException.TokenExchangeFailed(
                    code = res.code,
                    error = obj["error"].str(),
                    description = obj["error_description"].str(),
                )
            }
            return parseDeviceAuthorizationResponse(body)
                ?: throw OidcException.TokenExchangeFailed(
                    code = res.code,
                    error = "invalid_response",
                    description = "Invalid device authorization response",
                )
        }
    }

    /**
     * Polls [OidcConfig.tokenEndpoint] per RFC 8628 Section 3.4–3.5 until the user approves,
     * denies, the code expires, or the calling coroutine is cancelled.
     */
    suspend fun pollDeviceToken(
        config: OidcConfig,
        deviceAuth: DeviceAuthorizationResponse,
        client: OkHttpClient,
        delayMs: suspend (Long) -> Unit = { delay(it) },
        nowMs: () -> Long = { System.currentTimeMillis() },
    ): OidcTokenResponse {
        val tokenEndpoint = config.tokenEndpoint.trim().takeIf { it.isHttpOrHttps() }
            ?: throw OidcException.DiscoveryFailed("Invalid token endpoint")
        val clientId = config.clientId.trim().ifEmpty { OidcDiscovery.DEFAULT_CLIENT_ID }
        var intervalSeconds = deviceAuth.interval.coerceAtLeast(1L)
        val deadlineMs = nowMs() + deviceAuth.expiresIn.coerceAtLeast(1L) * 1000L

        while (true) {
            currentCoroutineContext().ensureActive()
            if (nowMs() >= deadlineMs) throw OidcException.DeviceCodeExpired()

            delayMs(intervalSeconds * 1000L)
            currentCoroutineContext().ensureActive()
            if (nowMs() >= deadlineMs) throw OidcException.DeviceCodeExpired()

            val form = FormBody.Builder()
                .add("grant_type", GRANT_TYPE)
                .add("client_id", clientId)
                .add("device_code", deviceAuth.deviceCode)
                .build()
            val req = Request.Builder()
                .url(tokenEndpoint)
                .header("Accept", "application/json")
                .post(form)
                .build()

            client.newCall(req).await().use { res ->
                val body = withContext(Dispatchers.IO) { res.body.string() }
                if (res.isSuccessful) {
                    return OidcDiscovery.parseTokenResponse(body)
                        ?: throw OidcException.TokenExchangeFailed(
                            code = res.code,
                            error = "invalid_response",
                            description = "Token response missing access_token",
                        )
                }
                val obj = runCatching { FrigateJson.parseToJsonElement(body) }.getOrNull().obj()
                val error = obj["error"].str()?.trim()
                val description = obj["error_description"].str()?.trim()
                when (error) {
                    "authorization_pending" -> Unit
                    "slow_down" -> intervalSeconds += SLOW_DOWN_INCREMENT
                    "expired_token" -> throw OidcException.DeviceCodeExpired()
                    "access_denied" -> throw OidcException.AccessDenied(description)
                    else -> throw OidcException.TokenExchangeFailed(res.code, error, description)
                }
            }
        }
    }

    private fun String.isHttpOrHttps(): Boolean =
        toHttpUrlOrNull()?.let { it.scheme == "http" || it.scheme == "https" } == true
}
