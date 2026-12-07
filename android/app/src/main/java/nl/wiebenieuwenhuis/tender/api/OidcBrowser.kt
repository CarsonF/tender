package nl.wiebenieuwenhuis.tender.api

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.browser.customtabs.CustomTabsClient
import androidx.browser.customtabs.CustomTabsIntent
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient

/**
 * Runs OAuth 2.0 Authorization Code + PKCE (`S256`) in Chrome Custom Tabs (falling back to the
 * default system browser via `ACTION_VIEW`) and resumes the waiting coroutine when
 * `frigate://oauth/callback` returns to [nl.wiebenieuwenhuis.tender.MainActivity].
 */
object OidcBrowser {
    private class PendingAuth(
        val state: String,
        val deferred: CompletableDeferred<Uri>,
        @Volatile var sawPause: Boolean = false,
    )

    @Volatile
    private var pending: PendingAuth? = null

    private val mainHandler: Handler by lazy { Handler(Looper.getMainLooper()) }
    private var cancelCheck: Runnable? = null

    /** True when [uri] is the `frigate://oauth/callback` OAuth redirect URI. */
    fun isCallback(uri: Uri?): Boolean {
        if (uri == null) return false
        return uri.scheme.equals("frigate", ignoreCase = true) &&
            uri.host.equals("oauth", ignoreCase = true) &&
            uri.path?.trimEnd('/') == "/callback"
    }

    /**
     * Consumes a `frigate://oauth/callback` intent URI in `MainActivity`.
     * Returns true when [uri] is an OAuth callback (so normal `frigate://` deep links ignore it).
     */
    fun handleCallback(uri: Uri?): Boolean {
        if (!isCallback(uri)) return false
        clearCancelCheck()
        val current = pending
        pending = null
        if (uri != null) current?.deferred?.complete(uri)
        return true
    }

    /** Called from `MainActivity.onPause` so we know the browser actually took foreground focus. */
    fun onActivityPaused() {
        pending?.sawPause = true
    }

    /**
     * Called from `MainActivity.onResume`. If the user closed the Custom Tab without finishing
     * sign-in, no `frigate://oauth/callback` intent arrives; cancel the pending coroutine after
     * a brief grace period so `onNewIntent` (if any) always wins first.
     */
    fun onActivityResumed() {
        val current = pending ?: return
        if (!current.sawPause || current.deferred.isCompleted) return
        clearCancelCheck()
        val check = Runnable {
            if (pending === current && !current.deferred.isCompleted) {
                pending = null
                current.deferred.completeExceptionally(OidcException.Cancelled())
            }
        }
        cancelCheck = check
        mainHandler.postDelayed(check, 600L)
    }

    private fun clearCancelCheck() {
        cancelCheck?.let { mainHandler.removeCallbacks(it) }
        cancelCheck = null
    }

    /** Validates callback parameters (`error`, `state`, `code`) and returns the authorization code. */
    fun parseCallbackParams(params: Map<String, String?>, expectedState: String): String {
        val error = params["error"]?.trim()?.takeIf { it.isNotEmpty() }
        if (error != null) {
            val desc = params["error_description"]?.trim()?.takeIf { it.isNotEmpty() }
            if (error == "access_denied") throw OidcException.Cancelled()
            throw OidcException.AuthorizationFailed(error, desc)
        }
        val state = params["state"]
        if (state.isNullOrEmpty() || state != expectedState) {
            throw OidcException.StateMismatch()
        }
        val code = params["code"]?.trim()
        if (code.isNullOrEmpty()) {
            throw OidcException.MissingCode()
        }
        return code
    }

    private fun parseCallbackUri(uri: Uri, expectedState: String): String = parseCallbackParams(
        mapOf(
            "error" to uri.getQueryParameter("error"),
            "error_description" to uri.getQueryParameter("error_description"),
            "state" to uri.getQueryParameter("state"),
            "code" to uri.getQueryParameter("code"),
        ),
        expectedState,
    )

    /**
     * Launches the system browser (Chrome Custom Tabs when available, else `Intent.ACTION_VIEW`)
     * for [config] and suspends until `frigate://oauth/callback` returns or the user cancels.
     */
    suspend fun authorize(
        context: Context,
        config: OidcConfig,
        pkce: PkceChallenge = OidcDiscovery.generatePkce(),
    ): Pair<String, PkceChallenge> {
        val authUrl = OidcDiscovery.buildAuthorizationUrl(config, pkce)
        val authUri = Uri.parse(authUrl.toString())

        clearCancelCheck()
        pending?.deferred?.completeExceptionally(OidcException.Cancelled())
        val deferred = CompletableDeferred<Uri>()
        val auth = PendingAuth(state = pkce.state, deferred = deferred)
        pending = auth

        try {
            withContext(Dispatchers.Main) {
                launchBrowser(context, authUri)
            }
            val callbackUri = deferred.await()
            val code = parseCallbackUri(callbackUri, pkce.state)
            return code to pkce
        } finally {
            if (pending === auth) {
                clearCancelCheck()
                pending = null
            }
        }
    }

    /** Full interactive sign-in: optional discovery -> browser PKCE auth -> token exchange. */
    suspend fun signIn(
        context: Context,
        config: OidcConfig,
        http: OkHttpClient = OidcAuth.tokenClient(),
    ): OidcSession {
        val resolved = if (config.authorizationEndpoint.isBlank() || config.tokenEndpoint.isBlank()) {
            OidcDiscovery.discoverFromIssuer(config.issuer, config.clientId, config.scopes, http)
                ?: throw OidcException.DiscoveryFailed("Could not load OpenID configuration from ${config.issuer}")
        } else {
            config
        }
        val (code, pkce) = authorize(context, resolved)
        val tokens = OidcDiscovery.exchangeAuthorizationCode(
            tokenEndpoint = resolved.tokenEndpoint,
            clientId = resolved.clientId,
            code = code,
            codeVerifier = pkce.codeVerifier,
            http = http,
        )
        return OidcSession.from(resolved, tokens)
    }

    /**
     * True when the device has a Chrome Custom Tabs provider or a browsable HTTP(S) activity
     * capable of handling interactive browser sign-in.
     */
    fun canLaunchBrowser(context: Context): Boolean {
        val customTabsPackage = runCatching { CustomTabsClient.getPackageName(context, null) }.getOrNull()
        if (customTabsPackage != null) return true
        val probe = Intent(Intent.ACTION_VIEW, Uri.parse("https://example.com")).apply {
            addCategory(Intent.CATEGORY_BROWSABLE)
        }
        return runCatching { context.packageManager.resolveActivity(probe, 0) != null }.getOrDefault(false)
    }

    private fun launchBrowser(context: Context, uri: Uri) {
        val customTabsPackage = runCatching { CustomTabsClient.getPackageName(context, null) }.getOrNull()
        if (customTabsPackage != null) {
            try {
                val customTabs = CustomTabsIntent.Builder()
                    .setShowTitle(true)
                    .build()
                customTabs.intent.setPackage(customTabsPackage)
                if (context !is Activity) customTabs.intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                customTabs.launchUrl(context, uri)
                return
            } catch (_: ActivityNotFoundException) {
                // Fall through to standard ACTION_VIEW below.
            }
        }
        val fallback = Intent(Intent.ACTION_VIEW, uri).apply {
            addCategory(Intent.CATEGORY_BROWSABLE)
            if (context !is Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        try {
            context.startActivity(fallback)
        } catch (_: ActivityNotFoundException) {
            throw OidcException.NoBrowser()
        }
    }
}
