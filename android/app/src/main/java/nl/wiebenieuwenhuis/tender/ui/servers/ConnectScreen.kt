package nl.wiebenieuwenhuis.tender.ui.servers

import androidx.compose.foundation.layout.heightIn
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.ui.draw.rotate
import androidx.compose.foundation.clickable
import nl.wiebenieuwenhuis.tender.api.ProxyLogin
import androidx.compose.foundation.focusGroup
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.runtime.withFrameNanos
import nl.wiebenieuwenhuis.tender.ui.components.Tv
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.activity.compose.LocalActivity
import android.security.KeyChain
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Cancel
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.RemoveCircle
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import nl.wiebenieuwenhuis.tender.R
import nl.wiebenieuwenhuis.tender.api.ClientCertificate
import nl.wiebenieuwenhuis.tender.api.Format
import nl.wiebenieuwenhuis.tender.api.FrigateClient
import nl.wiebenieuwenhuis.tender.api.FrigateException
import nl.wiebenieuwenhuis.tender.api.FrigateJson
import nl.wiebenieuwenhuis.tender.api.Http
import nl.wiebenieuwenhuis.tender.api.L
import nl.wiebenieuwenhuis.tender.api.OidcAuth
import nl.wiebenieuwenhuis.tender.api.OidcConfig
import nl.wiebenieuwenhuis.tender.api.OidcDiscovery
import nl.wiebenieuwenhuis.tender.api.OidcException
import nl.wiebenieuwenhuis.tender.api.OidcProbeResult
import nl.wiebenieuwenhuis.tender.api.OidcSession
import nl.wiebenieuwenhuis.tender.api.ProxyHeader
import nl.wiebenieuwenhuis.tender.api.ProxyHeaders
import nl.wiebenieuwenhuis.tender.api.ServerAddress
import nl.wiebenieuwenhuis.tender.api.ServerTrust
import nl.wiebenieuwenhuis.tender.api.await
import nl.wiebenieuwenhuis.tender.app.AppModel
import nl.wiebenieuwenhuis.tender.app.LocalNetwork
import nl.wiebenieuwenhuis.tender.app.ServerConfig
import nl.wiebenieuwenhuis.tender.app.ServerConnection
import nl.wiebenieuwenhuis.tender.ui.ConnectRoute
import nl.wiebenieuwenhuis.tender.ui.LocalNav
import nl.wiebenieuwenhuis.tender.ui.components.ConfirmDialog
import nl.wiebenieuwenhuis.tender.ui.components.PasswordField
import nl.wiebenieuwenhuis.tender.ui.components.ProgressButton
import nl.wiebenieuwenhuis.tender.ui.components.ScreenScaffold
import nl.wiebenieuwenhuis.tender.ui.components.SectionCard
import nl.wiebenieuwenhuis.tender.ui.components.SectionLabel
import nl.wiebenieuwenhuis.tender.ui.components.SmallSpinner
import nl.wiebenieuwenhuis.tender.ui.components.StatusDot
import nl.wiebenieuwenhuis.tender.ui.components.SwitchRow
import nl.wiebenieuwenhuis.tender.ui.components.readableWidth
import nl.wiebenieuwenhuis.tender.ui.theme.Palette
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import java.net.Inet4Address
import java.net.NetworkInterface

/** Adding a server (onboarding or from Settings) or editing how the app connects to one. */
@Composable
fun ConnectScreen(route: ConnectRoute, onboarding: Boolean = false) {
    val nav = LocalNav.current
    val scope = rememberCoroutineScope()
    val existing = route.serverId?.let { id -> AppModel.servers.firstOrNull { it.id == id } }
    var name by rememberSaveable { mutableStateOf(existing?.name ?: "") }
    var url by rememberSaveable { mutableStateOf(existing?.url ?: "") }
    var username by rememberSaveable { mutableStateOf(existing?.username ?: "") }
    var password by rememberSaveable { mutableStateOf(existing?.password ?: "") }
    /**
     * Where the app signs in: "frigate", "basic" (a proxy's Basic auth) or "page" (the proxy's
     * login page, [ProxyLogin]). Found by Test and save, from what the server answers.
     */
    var signIn by rememberSaveable {
        mutableStateOf(if (existing?.webLogin == true) "page" else if (existing?.basicAuth == true) "basic" else "frigate")
    }
    val basicAuth = signIn == "basic"
    /** The proxy's login page, open for this address. */
    var loginPage by remember { mutableStateOf<LoginPage?>(null) }
    /** The client certificate and headers, folded away until needed. */
    var showAdvanced by rememberSaveable {
        mutableStateOf(existing?.certAlias != null || existing?.let { ProxyHeaders.stored(it.id).isNotEmpty() } == true)
    }
    var loginHttp by remember { mutableStateOf<okhttp3.OkHttpClient?>(null) }
    /** Bumped after signing in or out, to read the cookie store again. */
    var loginChanged by remember { mutableStateOf(0) }
    val draftId = rememberSaveable { java.util.UUID.randomUUID().toString() }
    var useRemote by rememberSaveable { mutableStateOf(!existing?.remoteUrl.isNullOrEmpty()) }
    var remoteUrl by rememberSaveable { mutableStateOf(existing?.remoteUrl ?: "") }
    var certAlias by rememberSaveable { mutableStateOf(existing?.certAlias) }
    var certName by remember { mutableStateOf<String?>(null) }
    /** Extra headers for a proxy in front of Frigate ([ProxyHeaders]), as changed here; saved with the server. */
    var headers by rememberSaveable(stateSaver = proxyHeadersSaver) {
        mutableStateOf(existing?.let { ProxyHeaders.stored(it.id) } ?: emptyList())
    }
    val existingOidc = remember(existing?.id) { existing?.let { OidcAuth.session(it.id) } }
    var oidcSession by remember { mutableStateOf(existingOidc) }
    var discoveredOidc by remember { mutableStateOf<OidcConfig?>(existingOidc?.toConfig()) }
    var manualOidc by rememberSaveable { mutableStateOf(false) }
    var manualIssuer by rememberSaveable { mutableStateOf(existingOidc?.issuer ?: "") }
    var manualClientId by rememberSaveable { mutableStateOf(existingOidc?.clientId ?: "") }
    var manualScopes by rememberSaveable { mutableStateOf(existingOidc?.scopes?.joinToString(" ") ?: "") }
    var signingIn by remember { mutableStateOf(false) }
    var confirmSignOut by remember { mutableStateOf(false) }
    LaunchedEffect(certAlias) { certName = certAlias?.let { a -> withContext(Dispatchers.IO) { ClientCertificate.name(a) } } }
    val activity = LocalActivity.current
    var testing by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    // Fingerprints of the server certificates trusted here (ServerTrust); saved with the server.
    var trusted by rememberSaveable { mutableStateOf(existing?.trustedCertificates ?: emptyList()) }
    // A certificate the system does not trust, waiting for the user to trust it or not.
    var askTrust by remember { mutableStateOf<ServerTrust.Certificate?>(null) }
    // The last test's outcome per address, when there are two: null when it worked, else why not.
    var localResult by remember { mutableStateOf<AddressResult?>(null) }
    var remoteResult by remember { mutableStateOf<AddressResult?>(null) }
    // One address worked and the other did not: the next press saves anyway.
    var saveAnyway by remember { mutableStateOf(false) }
    LaunchedEffect(url, remoteUrl, username, password, useRemote, headers, basicAuth, oidcSession, manualOidc, manualIssuer, manualClientId, manualScopes) {
        localResult = null; remoteResult = null; saveAnyway = false
    }
    var confirmDelete by remember { mutableStateOf(false) }
    var confirmRemoveCertificate by remember { mutableStateOf(false) }
    val scanner = remember { NetworkScanner() }
    // Android 17: scanning needs local network access; without it the Scan button asks first.
    LaunchedEffect(Unit) { if (existing == null && LocalNetwork.granted) scanner.scan() }

    val title = when {
        onboarding -> stringResource(R.string.connect_to_frigate)
        existing == null -> stringResource(R.string.add_server)
        else -> stringResource(R.string.edit_server)
    }
    val intro = when {
        onboarding -> stringResource(R.string.connect_intro_onboarding)
        existing != null -> stringResource(R.string.connect_intro_edit)
        else -> stringResource(R.string.connect_intro_add)
    }
    val canSave = ServerConfig.normalizedUrl(url) != null

    val context = LocalContext.current
    val focusManager = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    val saveFocus = remember { FocusRequester() }

    fun parseScopes(raw: String): List<String> =
        OidcDiscovery.normalizeScopes(raw.split(Regex("[\\s,]+")).filter { it.isNotBlank() })

    fun signInWithSso(explicitConfig: OidcConfig? = null, preferDeviceFlow: Boolean = false) = scope.launch {
        if (!Tv.isTv) focusManager.clearFocus(force = true)
        keyboard?.hide()
        error = null
        signingIn = true
        val tokenHttp = OidcAuth.tokenClient()
        try {
            val config = when {
                explicitConfig != null -> explicitConfig
                manualOidc && manualIssuer.isNotBlank() -> {
                    OidcDiscovery.discoverFromIssuer(
                        issuer = manualIssuer,
                        clientId = manualClientId.ifBlank { OidcDiscovery.DEFAULT_CLIENT_ID },
                        scopes = parseScopes(manualScopes),
                        http = tokenHttp,
                    ) ?: run { error = L(R.string.oidc_discovery_failed); return@launch }
                }
                discoveredOidc != null -> discoveredOidc!!
                else -> { error = L(R.string.oidc_discovery_failed); return@launch }
            }
            discoveredOidc = config
            val session = OidcSignIn.signIn(
                context = activity ?: context,
                config = config,
                http = tokenHttp,
                preferDeviceFlow = preferDeviceFlow,
            )
            oidcSession = session
            manualIssuer = session.issuer
            manualClientId = session.clientId
            manualScopes = session.scopes.joinToString(" ")
            if (existing != null) {
                OidcAuth.save(existing.id, session)
                OidcAuth.update(AppModel.servers)
                AppModel.connections[existing.id]?.let { conn -> scope.launch { conn.connect() } }
            }
        } catch (_: OidcException.Cancelled) {
            // User dismissed the browser or QR dialog; leave the screen calm without an error.
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            error = OidcSignIn.errorMessage(e)
        } finally {
            signingIn = false
        }
    }

    fun testAndSave(triedBefore: Set<String> = emptySet()): kotlinx.coroutines.Job = scope.launch {
        // The login page counts as tried once it opened in this press, not because it was in use.
        val tried = if (signIn == "page") triedBefore else triedBefore + signIn
        error = null
        val guesses = ServerAddress.candidates(url)
        if (guesses.isEmpty()) { error = FrigateException.InvalidUrl().message; return@launch }
        val wantsRemote = useRemote && remoteUrl.isNotBlank()
        val remoteGuesses = if (wantsRemote) ServerAddress.candidates(remoteUrl) else emptyList()
        if (wantsRemote && remoteGuesses.isEmpty()) { error = FrigateException.InvalidUrl().message; return@launch }
        headersProblem(headers, context)?.let { error = it; return@launch }
        // On touch devices clear focus + keyboard; on TV keep focus on ProgressButton so non-touch
        // mode does not bounce focus onto an unrelated control above it.
        if (!Tv.isTv) focusManager.clearFocus(force = true)
        keyboard?.hide()
        testing = true
        val sent = ProxyHeaders.with(ProxyHeaders.map(headers), basicAuth, username, password)
        var saved = false
        // Refresh an existing server's expiring OIDC token before building the test client.
        if (existing != null && oidcSession == existingOidc && oidcSession != null && oidcSession?.needsReauth == false) {
            withContext(Dispatchers.IO) { OidcAuth.manager.activeTokenForRequest(existing.id) }
            oidcSession = OidcAuth.session(existing.id)
        }
        val extraClients = mutableListOf<OkHttpClient>()
        fun buildTestClient(bearer: String?): OkHttpClient =
            ClientCertificate.testClient(certAlias, guesses + remoteGuesses, trusted.toSet(), sent, bearer)
                .also { extraClients += it }
        // The test uses the certificates, headers and token chosen here (or none), before anything is saved.
        val initialBearer = oidcSession?.takeIf { !it.needsReauth && it.accessToken.isNotEmpty() }?.accessToken
        val testHttp = buildTestClient(initialBearer)
        try {
            // Android 17: a server at home (or a name that resolves to one) needs local network access.
            val local = !LocalNetwork.granted &&
                (LocalNetwork.mayBeLocal(url) || (wantsRemote && LocalNetwork.mayBeLocal(remoteUrl)))
            if (local) LocalNetwork.request()
            // Without http(s) or a port, try the usual ones (all at once) and keep the first that answers.
            suspend fun reach(timeoutMs: Long) = coroutineScope {
                val a = async { ServerAddress.firstReachable(guesses, timeoutMs, http = testHttp) }
                val b = async { if (remoteGuesses.isEmpty()) ServerAddress.Reach(null) else ServerAddress.firstReachable(remoteGuesses, timeoutMs, http = testHttp) }
                a.await() to b.await()
            }
            var (localReach, remoteReach) = reach(4000)
            fun nothingReplied() = localReach.noReply && (remoteGuesses.isEmpty() || remoteReach.noReply)
            // Nothing replied at all (each try timed out): often a slow or new connection, such as
            // the first request on mobile data. Once more with longer to answer.
            if (localReach.url == null && remoteReach.url == null && nothingReplied() && isOnline(context)) {
                val again = reach(12_000); localReach = again.first; remoteReach = again.second
            }
            // An address that answered with a certificate this device does not trust (Frigate's own
            // on port 8971): ask, and test again once it is trusted.
            for (reach in listOf(localReach, remoteReach)) {
                val cert = reach.untrusted?.second ?: continue
                if (reach.url == null && cert.fingerprint !in trusted) { askTrust = cert; return@launch }
            }
            val found = localReach.url
            val remoteFound = remoteReach.url
            val base = found ?: guesses.first()
            val remoteBase = remoteFound ?: remoteGuesses.firstOrNull()
            if (found == null && remoteFound == null) {
                localResult = null; remoteResult = null
                if (!isOnline(context)) { error = L(R.string.no_network); return@launch }
                if (nothingReplied()) { error = L(R.string.server_no_reply); return@launch }
                val typed = ServerAddress.parse(url)
                val host = typed?.let { p -> p.host + (p.port?.let { ":$it" } ?: "") } ?: url
                error = if (local && !LocalNetwork.granted) L(R.string.local_network_needed, host)
                else if (typed?.port == null) L(R.string.no_server_answered_port, host) else L(R.string.no_server_answered, host)
                return@launch
            }
            val baseStr = base.toString().trimEnd('/')
            var server = (existing ?: ServerConfig(id = draftId, name = "", url = "")).copy(
                name = name.trim().ifEmpty { base.host },
                url = baseStr,
                username = username.ifEmpty { null },
                basicAuth = basicAuth.takeIf { it },
                webLogin = (signIn == "page").takeIf { it },
                remoteUrl = remoteBase?.toString()?.trimEnd('/'),
                certAlias = certAlias,
                trustedCertificates = trusted.takeIf { it.isNotEmpty() }?.sorted(),
            )
            var activeHttp = testHttp
            var signedInDuringTest = false
            // If manual OIDC override is filled in and we haven't signed in to it yet, sign in first.
            if (manualOidc && manualIssuer.isNotBlank() &&
                (oidcSession == null || oidcSession?.needsReauth == true || oidcSession?.issuer?.trimEnd('/') != manualIssuer.trim().trimEnd('/'))
            ) {
                val cfg = OidcDiscovery.discoverFromIssuer(
                    issuer = manualIssuer,
                    clientId = manualClientId.ifBlank { OidcDiscovery.DEFAULT_CLIENT_ID },
                    scopes = parseScopes(manualScopes),
                    http = OidcAuth.tokenClient(testHttp),
                ) ?: run { error = L(R.string.oidc_discovery_failed); return@launch }
                discoveredOidc = cfg
                val session = try {
                    OidcSignIn.signIn(activity ?: context, cfg, OidcAuth.tokenClient(testHttp))
                } catch (_: OidcException.Cancelled) {
                    return@launch
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (e: Exception) {
                    error = OidcSignIn.errorMessage(e)
                    return@launch
                }
                oidcSession = session
                signedInDuringTest = true
                activeHttp = buildTestClient(session.accessToken)
            }
            // Each address that answered logs in on its own, so a remote address that does not
            // work is found now and not when away from home.
            suspend fun login(at: HttpUrl?, clientHttp: OkHttpClient): Exception? {
                at ?: return null
                return try {
                    ServerConnection.authenticate(FrigateClient(at, clientHttp), server, password); null
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (e: Exception) {
                    e
                }
            }
            var (localFailure, remoteFailure) = coroutineScope {
                val a = async { login(found, activeHttp) }
                val b = async { login(remoteFound, activeHttp) }
                a.await() to b.await()
            }
            // RFC 9728 auto-discovery: an address that refused the app may advertise SSO, which goes
            // before the proxy's login page (a web view cannot use passkeys).
            if (!signedInDuringTest && ((found != null && localFailure != null) || (remoteFound != null && remoteFailure != null))) {
                val probeTargets = buildList {
                    if (found != null && localFailure != null) add(found)
                    if (remoteFound != null && remoteFailure != null) add(remoteFound)
                }
                val discovered = probeTargets.firstNotNullOfOrNull { target ->
                    when (val p = runCatching { OidcDiscovery.probe(target, testHttp) }.getOrNull()) {
                        is OidcProbeResult.OidcRequired -> p.config
                        else -> null
                    }
                }
                if (discovered != null) {
                    discoveredOidc = discovered
                    manualIssuer = discovered.issuer
                    manualClientId = discovered.clientId
                    manualScopes = discovered.scopes.joinToString(" ")
                    val session = try {
                        OidcSignIn.signIn(activity ?: context, discovered, OidcAuth.tokenClient(testHttp))
                    } catch (_: OidcException.Cancelled) {
                        return@launch
                    } catch (e: kotlinx.coroutines.CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        error = OidcSignIn.errorMessage(e)
                        return@launch
                    }
                    oidcSession = session
                    activeHttp = buildTestClient(session.accessToken)
                    val retried = coroutineScope {
                        val a = async { login(found, activeHttp) }
                        val b = async { login(remoteFound, activeHttp) }
                        a.await() to b.await()
                    }
                    localFailure = retried.first
                    remoteFailure = retried.second
                }
            }
            // How to sign in follows from the answer: a proxy's login page opens here, and a proxy's
            // Basic sign-in or Frigate's own takes the username and password. Test again with that.
            val failures = listOf(remoteFailure to remoteFound, localFailure to found).filter { it.first != null }
            failures.firstOrNull { it.first is FrigateException.ProxyLogin && it.second != null }?.second?.let { address ->
                if ("page" !in tried) {
                    loginHttp = ClientCertificate.testClient(certAlias, listOf(address), trusted.toSet(), sent)
                    loginPage = LoginPage(address, thenSave = true, tried = tried + "page")
                    return@launch
                }
            }
            val asksBasic = failures.any { it.first is FrigateException.ProxyBasic }
            val wants = when {
                asksBasic -> "basic"
                signIn == "basic" && failures.any { it.first is FrigateException.Unauthorized } -> "frigate"
                else -> null
            }
            if (wants != null && wants !in tried && username.isNotEmpty()) {
                signIn = wants
                testAndSave(tried)
                return@launch
            }
            if (asksBasic && username.isEmpty()) {
                localResult = null; remoteResult = null
                error = L(R.string.error_proxy_basic_enter)
                return@launch
            }
            val localError = localFailure?.let { it.message ?: L(R.string.could_not_reach) }
            val remoteError = remoteFailure?.let { it.message ?: L(R.string.could_not_reach) }
            val localWorks = found != null && localError == null
            val remoteWorks = remoteFound != null && remoteError == null
            if (!localWorks && !remoteWorks) {
                localResult = null; remoteResult = null
                error = localError ?: remoteError ?: L(R.string.could_not_reach)
                return@launch
            }
            if (wantsRemote) {
                fun why(reach: ServerAddress.Reach, e: String?) =
                    e ?: L(if (reach.noReply) R.string.address_no_reply else R.string.address_no_frigate)
                localResult = if (localWorks) AddressResult(null) else AddressResult(why(localReach, localError))
                remoteResult = if (remoteWorks) AddressResult(null) else AddressResult(why(remoteReach, remoteError))
                // One works and the other does not: say which, and save only when pressed again.
                if (!(localWorks && remoteWorks) && !saveAnyway) { saveAnyway = true; return@launch }
            }
            url = baseStr
            remoteBase?.let { remoteUrl = it.toString().trimEnd('/') }
            // Before saving the server, which picks up its headers and OIDC session.
            ProxyHeaders.save(server.id, headers)
            if (signIn == "page") ProxyLogin.save(server)
            else if (existing?.webLogin == true) ProxyLogin.signOut(existing)
            val savedOidc = oidcSession
            if (savedOidc != null) OidcAuth.save(server.id, savedOidc) else if (existingOidc != null) OidcAuth.remove(server.id)
            AppModel.save(server, password.ifEmpty { null })
            saved = true
            if (!onboarding) nav.popBackStack()
        } finally {
            testing = false
            for (c in extraClients) ClientCertificate.closeTestClient(c)
            if (!saved && Tv.isTv) {
                withFrameNanos { }
                runCatching { saveFocus.requestFocus() }
            }
        }
    }

    /** The system's picker: installed certificates, or install one from a file. */
    fun chooseCertificate() {
        val act = activity ?: return
        val host = ServerAddress.candidates(if (useRemote && remoteUrl.isNotBlank()) remoteUrl else url).firstOrNull()
        KeyChain.choosePrivateKeyAlias(act, { alias -> if (alias != null) scope.launch(Dispatchers.Main) { certAlias = alias } },
            null, null, host?.host, host?.port ?: -1, certAlias)
    }

    val hasOidc = oidcSession != null || discoveredOidc != null
    val oidcCard: @Composable () -> Unit = {
        OidcCard(
            session = oidcSession,
            discovered = discoveredOidc,
            manual = manualOidc,
            onManualChange = { manualOidc = it },
            issuer = manualIssuer,
            onIssuerChange = { manualIssuer = it },
            clientId = manualClientId,
            onClientIdChange = { manualClientId = it },
            scopes = manualScopes,
            onScopesChange = { manualScopes = it },
            busy = signingIn,
            enabled = !testing,
            onSignIn = { signInWithSso() },
            onSignInOnAnotherDevice = { signInWithSso(preferDeviceFlow = true) },
            onSignOut = { confirmSignOut = true },
        )
    }

    ScreenScaffold(title, showsBack = !onboarding) { pad ->
        Column(
            Modifier.padding(pad).fillMaxSize().imePadding().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp).padding(bottom = 32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Column(Modifier.readableWidth(560.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Text(intro, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                if (existing == null) Discovered(scanner, url) { picked ->
                    url = picked
                    if (name.isEmpty()) name = "Frigate"
                }
                OutlinedTextField(name, { name = it }, label = { Text(stringResource(R.string.name)) }, placeholder = { Text(stringResource(R.string.name_placeholder)) },
                    singleLine = true, modifier = Modifier.fillMaxWidth(),
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Words, imeAction = ImeAction.Next))
                OutlinedTextField(url, { url = it }, label = { Text(stringResource(R.string.server_url)) }, placeholder = { Text("192.168.1.20") },
                    singleLine = true, modifier = Modifier.fillMaxWidth(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false, imeAction = ImeAction.Next))
                localResult?.let { ResultLine(it) }
                if (signIn == "page") {
                    // Signed in on the proxy's login page, which Test and save found and opened.
                    val address = (if (useRemote && remoteUrl.isNotBlank()) remoteUrl else url).let { ServerAddress.candidates(it).firstOrNull() }
                    val urls = listOfNotNull(url, remoteUrl.takeIf { useRemote }).mapNotNull { ServerConfig.normalizedUrl(it) }
                    val signedIn = remember(loginChanged, urls) { ProxyLogin.isSignedIn(urls) }
                    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (signedIn) {
                            Icon(Icons.Filled.CheckCircle, null, tint = androidx.compose.ui.graphics.Color(0xFF3ECF6E), modifier = Modifier.size(20.dp))
                            Spacer(Modifier.width(8.dp))
                            Text(stringResource(R.string.signed_in), style = MaterialTheme.typography.bodyLarge, modifier = Modifier.weight(1f))
                        } else {
                            Text(stringResource(R.string.not_signed_in), style = MaterialTheme.typography.bodyLarge,
                                color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f))
                        }
                        TextButton(enabled = signedIn || address != null, onClick = {
                            if (signedIn) {
                                val server = existing ?: ServerConfig(id = draftId, name = "", url = url, remoteUrl = remoteUrl.takeIf { useRemote })
                                ProxyLogin.signOut(server, urls)
                                loginChanged++
                                // Test and save finds out again how to sign in.
                                signIn = "frigate"
                            } else if (address != null) {
                                loginHttp = ClientCertificate.testClient(certAlias, listOf(address), trusted.toSet(), ProxyHeaders.map(headers))
                                loginPage = LoginPage(address, thenSave = false)
                            }
                        }) { Text(stringResource(if (signedIn) R.string.sign_out else R.string.sign_in)) }
                    }
                }
                // With a proxy's login page too, for Frigate's own login behind it.
                run {
                    OutlinedTextField(username, { username = it }, label = { Text(stringResource(R.string.username)) }, placeholder = { Text(stringResource(R.string.optional)) },
                        singleLine = true, modifier = Modifier.fillMaxWidth(),
                        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Next))
                    PasswordField(password, { password = it }, stringResource(R.string.password))
                }
                loginPage?.let { page ->
                    ProxyLoginDialog(page.address, loginHttp ?: nl.wiebenieuwenhuis.tender.api.Http.client) { visited ->
                        loginPage = null
                        loginHttp?.let { scope.launch { ClientCertificate.closeTestClient(it) } }
                        loginHttp = null
                        loginChanged++
                        if (visited != null) {
                            // Kept with the draft's ID, so signing out later clears the identity provider too.
                            existing?.let { ProxyLogin.save(it.copy(webLogin = true), visited) }
                            signIn = "page"
                            if (page.thenSave) testAndSave(page.tried)
                        }
                    }
                }
                SectionCard {
                    SwitchRow(stringResource(R.string.remote_address), useRemote, { useRemote = it }, subtitle = stringResource(R.string.remote_address_subtitle))
                }
                AnimatedVisibility(useRemote) {
                    Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
                        OutlinedTextField(remoteUrl, { remoteUrl = it }, label = { Text(stringResource(R.string.remote_url)) }, placeholder = { Text("nvr.example.com") },
                            singleLine = true, modifier = Modifier.fillMaxWidth(),
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false))
                        remoteResult?.let { ResultLine(it) }
                    }
                }
                // Shown once found: Test and save discovers it (RFC 9728), or it is set under Advanced.
                if (hasOidc) oidcCard()
                SectionCard {
                    // Folds the client certificate and headers away; open when one is set.
                    Row(Modifier.fillMaxWidth().clickable { showAdvanced = !showAdvanced }.padding(horizontal = 16.dp, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(stringResource(R.string.advanced), style = MaterialTheme.typography.bodyLarge)
                            Text(stringResource(R.string.advanced_info), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Icon(Icons.Filled.ExpandMore, null, Modifier.rotate(if (showAdvanced) 180f else 0f), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
                AnimatedVisibility(showAdvanced) { Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
                SectionCard {
                    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text(stringResource(R.string.client_certificate), style = MaterialTheme.typography.bodyLarge)
                            Text(certAlias?.let { certName ?: it } ?: stringResource(R.string.client_certificate_subtitle),
                                style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        if (certAlias == null) TextButton(onClick = { chooseCertificate() }) { Text(stringResource(R.string.add)) }
                        else TextButton(onClick = { confirmRemoveCertificate = true }) { Text(stringResource(R.string.remove), color = MaterialTheme.colorScheme.error) }
                    }
                }
                HeadersCard(headers) { headers = it }
                if (!hasOidc) oidcCard()
                } }
                // Another certificate: the message about the last test no longer applies.
                LaunchedEffect(certAlias) { error = null }
                error?.let {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Filled.Warning, null, tint = MaterialTheme.colorScheme.error)
                        Spacer(Modifier.width(8.dp))
                        Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyMedium)
                    }
                }
                ProgressButton(
                    when {
                        testing -> stringResource(R.string.testing)
                        saveAnyway -> stringResource(R.string.save_anyway)
                        else -> stringResource(R.string.test_and_save)
                    }, testing, { testAndSave() },
                    Modifier.fillMaxWidth().height(52.dp).focusRequester(saveFocus), enabled = canSave,
                )
                Text(stringResource(R.string.credentials_stored), Modifier.fillMaxWidth(), style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
                if (existing != null) TextButton(onClick = { confirmDelete = true }, Modifier.fillMaxWidth()) {
                    Text(stringResource(R.string.remove_server), color = MaterialTheme.colorScheme.error)
                }
            }
        }
    }
    askTrust?.let { cert ->
        ConfirmDialog(
            title = stringResource(R.string.trust_certificate_title),
            message = stringResource(R.string.trust_certificate_message, cert.name, cert.displayFingerprint),
            confirmText = stringResource(R.string.trust),
            onConfirm = {
                trusted = trusted + cert.fingerprint
                testAndSave()
            },
            onDismiss = { askTrust = null },
            destructive = false,
        )
    }
    if (confirmRemoveCertificate) ConfirmDialog(
        title = stringResource(R.string.remove_client_certificate),
        message = stringResource(R.string.remove_client_certificate_message),
        confirmText = stringResource(R.string.remove),
        onConfirm = { certAlias = null },
        onDismiss = { confirmRemoveCertificate = false },
    )
    if (confirmSignOut) ConfirmDialog(
        title = stringResource(R.string.oidc_sign_out_title),
        message = stringResource(R.string.oidc_sign_out_message),
        confirmText = stringResource(R.string.oidc_sign_out),
        onConfirm = {
            oidcSession = null
            if (existing != null) {
                AppModel.connections[existing.id]?.signOutSso()
                    ?: OidcAuth.manager.markNeedsReauth(existing.id)
            }
        },
        onDismiss = { confirmSignOut = false },
    )
    if (confirmDelete && existing != null) ConfirmDialog(
        title = stringResource(R.string.remove_named, existing.name),
        message = stringResource(R.string.remove_server_message),
        confirmText = stringResource(R.string.remove),
        onConfirm = {
            AppModel.delete(existing)
            // The server's settings page below closes itself once its server is gone.
            if (AppModel.servers.isNotEmpty()) nav.popBackStack()
        },
        onDismiss = { confirmDelete = false },
    )
}

/** How one address did in the last test: `message` null when it worked. */
private data class AddressResult(val message: String?)

/** Whether an address worked in the last test, under its field. Only with a remote address too. */
private val proxyHeadersSaver = androidx.compose.runtime.saveable.Saver<List<ProxyHeader>, String>(
    save = { FrigateJson.encodeToString(kotlinx.serialization.builtins.ListSerializer(ProxyHeader.serializer()), it) },
    restore = { runCatching { FrigateJson.decodeFromString(kotlinx.serialization.builtins.ListSerializer(ProxyHeader.serializer()), it) }.getOrNull() },
)

/** What is wrong with the headers, if anything. */
private fun headersProblem(headers: List<ProxyHeader>, context: android.content.Context): String? {
    for (h in headers) {
        val name = h.name.trim()
        if (name.isEmpty()) {
            if (h.value.isNotBlank()) return context.getString(R.string.headers_need_name)
            continue
        }
        if (!ProxyHeaders.isValidName(name)) return context.getString(R.string.headers_invalid_name, name)
        if (!ProxyHeaders.isValidValue(h.value)) return context.getString(R.string.headers_invalid_value)
    }
    return null
}

/**
 * Extra headers for a proxy or tunnel in front of Frigate that lets requests through only with
 * them (Pangolin's header authentication, Cloudflare Access service tokens).
 */
@Composable
private fun HeadersCard(headers: List<ProxyHeader>, onChange: (List<ProxyHeader>) -> Unit) {
    // A header just added: its name field gets the focus.
    var focusId by remember { mutableStateOf<String?>(null) }
    SectionCard {
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(stringResource(R.string.headers), style = MaterialTheme.typography.bodyLarge)
                    Text(stringResource(if (headers.isEmpty()) R.string.headers_subtitle else R.string.headers_sent),
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                TextButton(onClick = { val added = ProxyHeader(); focusId = added.id; onChange(headers + added) }) { Text(stringResource(R.string.add)) }
            }
            for (header in headers) {
                val nameFocus = remember(header.id) { FocusRequester() }
                if (header.id == focusId) LaunchedEffect(header.id) { nameFocus.requestFocus(); focusId = null }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        OutlinedTextField(header.name, { v -> onChange(headers.map { if (it.id == header.id) it.copy(name = v) else it }) },
                            label = { Text(stringResource(R.string.header_name)) }, placeholder = { Text("Authorization") },
                            singleLine = true, modifier = Modifier.fillMaxWidth().focusRequester(nameFocus),
                            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, capitalization = KeyboardCapitalization.None))
                        PasswordField(header.value, { v -> onChange(headers.map { if (it.id == header.id) it.copy(value = v) else it }) },
                            stringResource(R.string.header_value))
                    }
                    IconButton(onClick = { onChange(headers.filter { it.id != header.id }) }) {
                        Icon(Icons.Filled.RemoveCircle, contentDescription = stringResource(R.string.remove_header), tint = MaterialTheme.colorScheme.error)
                    }
                }
            }
        }
    }
}

@Composable
private fun OidcCard(
    session: OidcSession?,
    discovered: OidcConfig?,
    manual: Boolean,
    onManualChange: (Boolean) -> Unit,
    issuer: String,
    onIssuerChange: (String) -> Unit,
    clientId: String,
    onClientIdChange: (String) -> Unit,
    scopes: String,
    onScopesChange: (String) -> Unit,
    busy: Boolean,
    enabled: Boolean,
    onSignIn: () -> Unit,
    onSignInOnAnotherDevice: () -> Unit,
    onSignOut: () -> Unit,
) {
    val activeIssuer = session?.issuer ?: discovered?.issuer
    val issuerHost = activeIssuer?.toHttpUrlOrNull()?.host ?: activeIssuer
    val signedIn = session != null && !session.needsReauth && session.accessToken.isNotEmpty()
    val expired = session != null && session.needsReauth
    val hasDeviceFlow = !discovered?.deviceAuthorizationEndpoint.isNullOrBlank() ||
        !session?.deviceAuthorizationEndpoint.isNullOrBlank()

    SectionCard {
        Column(Modifier.fillMaxWidth()) {
            if (signedIn || expired || discovered != null) {
                Column(
                    Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        StatusDot(
                            when {
                                signedIn -> Palette.status.online
                                expired -> MaterialTheme.colorScheme.error
                                else -> Palette.status.warning
                            },
                            size = 8.dp,
                        )
                        Spacer(Modifier.width(10.dp))
                        Column(Modifier.weight(1f)) {
                            Text(stringResource(R.string.oidc_sso), style = MaterialTheme.typography.bodyLarge)
                            val statusText = when {
                                signedIn && issuerHost != null -> stringResource(R.string.oidc_signed_in_host, issuerHost)
                                signedIn -> stringResource(R.string.oidc_signed_in)
                                expired && issuerHost != null -> stringResource(R.string.oidc_expired_host, issuerHost)
                                expired -> stringResource(R.string.oidc_sign_in_expired)
                                issuerHost != null -> stringResource(R.string.oidc_detected_host, issuerHost)
                                else -> stringResource(R.string.oidc_sso_subtitle)
                            }
                            Text(statusText, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                    val signInFocus = remember { FocusRequester() }
                    Row(
                        Modifier
                            .fillMaxWidth()
                            .focusGroup()
                            .focusProperties { onEnter = { signInFocus.requestFocus() } },
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        ProgressButton(
                            text = stringResource(if (signedIn || expired) R.string.oidc_sign_in_again else R.string.oidc_sign_in_sso),
                            busy = busy,
                            onClick = onSignIn,
                            modifier = Modifier.weight(1f).focusRequester(signInFocus),
                            enabled = enabled,
                            filled = !signedIn,
                        )
                        if (session != null) {
                            TextButton(onClick = onSignOut, enabled = enabled && !busy, modifier = Modifier.weight(1f)) {
                                Text(stringResource(R.string.oidc_sign_out), color = MaterialTheme.colorScheme.error, maxLines = 1)
                            }
                        }
                    }
                    if (!nl.wiebenieuwenhuis.tender.ui.components.Tv.isTv && hasDeviceFlow && !signedIn) {
                        TextButton(
                            onClick = onSignInOnAnotherDevice,
                            enabled = enabled && !busy,
                        ) {
                            Text(stringResource(R.string.oidc_sign_in_other_device), maxLines = 1)
                        }
                    }
                }
            }
            SwitchRow(
                title = stringResource(if (activeIssuer != null) R.string.oidc_manual_override else R.string.oidc_sso),
                checked = manual,
                onCheckedChange = onManualChange,
                subtitle = stringResource(if (activeIssuer != null) R.string.oidc_manual_override_subtitle else R.string.oidc_sso_subtitle),
                enabled = enabled && !busy,
            )
            AnimatedVisibility(manual) {
                Column(
                    Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, bottom = 14.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    OutlinedTextField(
                        value = issuer,
                        onValueChange = onIssuerChange,
                        label = { Text(stringResource(R.string.oidc_issuer_url)) },
                        placeholder = { Text("https://auth.example.com/application/o/frigate/") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false, imeAction = ImeAction.Next),
                    )
                    OutlinedTextField(
                        value = clientId,
                        onValueChange = onClientIdChange,
                        label = { Text(stringResource(R.string.oidc_client_id)) },
                        placeholder = { Text(OidcDiscovery.DEFAULT_CLIENT_ID) },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, capitalization = KeyboardCapitalization.None, imeAction = ImeAction.Next),
                    )
                    OutlinedTextField(
                        value = scopes,
                        onValueChange = onScopesChange,
                        label = { Text(stringResource(R.string.oidc_scopes)) },
                        placeholder = { Text(OidcDiscovery.DEFAULT_SCOPES.joinToString(" ")) },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, capitalization = KeyboardCapitalization.None),
                    )
                    ProgressButton(
                        text = stringResource(R.string.oidc_sign_in_sso),
                        busy = busy,
                        onClick = onSignIn,
                        modifier = Modifier.fillMaxWidth(),
                        enabled = enabled && issuer.isNotBlank(),
                        filled = false,
                    )
                }
            }
        }
    }
}

@Composable
private fun ResultLine(result: AddressResult) {
    val works = result.message == null
    val color = if (works) Palette.status.online else MaterialTheme.colorScheme.error
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(top = 0.dp)) {
        Icon(if (works) Icons.Filled.CheckCircle else Icons.Filled.Cancel, null, tint = color, modifier = Modifier.size(16.dp))
        Spacer(Modifier.width(6.dp))
        Text(result.message ?: stringResource(R.string.address_works), color = color, style = MaterialTheme.typography.bodySmall)
    }
}

@Composable
private fun Discovered(scanner: NetworkScanner, url: String, onPick: (String) -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        val scope = rememberCoroutineScope()
        val ctx = LocalContext.current
        var refused by remember { mutableStateOf(false) }
        Row(verticalAlignment = Alignment.CenterVertically) {
            SectionLabel(stringResource(R.string.found_on_network), Modifier.weight(1f))
            when {
                scanner.scanning -> SmallSpinner(size = 14.dp)
                // Android 17 after a refusal: only the app's settings can allow it now.
                !LocalNetwork.granted && refused -> TextButton(onClick = { LocalNetwork.openSettings(ctx) }) { Text(stringResource(R.string.settings)) }
                !LocalNetwork.granted -> TextButton(onClick = {
                    scope.launch { if (LocalNetwork.request()) scanner.scan() else refused = true }
                }) { Text(stringResource(R.string.scan)) }
                else -> TextButton(onClick = { scope.launch { scanner.scan() } }) { Text(stringResource(R.string.scan_again)) }
            }
        }
        if (!LocalNetwork.granted) {
            Text(stringResource(R.string.scan_needs_local_network), style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
            return@Column
        }
        val known = AppModel.servers.mapNotNull { runCatching { ServerConfig.normalizedUrl(it.url)?.toHttpUrl()?.host }.getOrNull() }.toSet()
        val found = scanner.found.filter { it.url.host !in known }
        if (found.isEmpty()) Text(
            stringResource(if (scanner.scanning) R.string.looking_for_servers else R.string.no_new_servers),
            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        for (s in found) {
            val selected = ServerConfig.normalizedUrl(url) == s.url.toString().trimEnd('/')
            Card(
                onClick = { onPick(s.url.toString().trimEnd('/')) }, modifier = Modifier.fillMaxWidth(), shape = RoundedCornerShape(12.dp),
                colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
                border = if (selected) BorderStroke(1.5.dp, MaterialTheme.colorScheme.primary) else null,
            ) {
                Row(Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
                    StatusDot(Palette.status.online, size = 8.dp)
                    Spacer(Modifier.width(12.dp))
                    Column(Modifier.weight(1f)) {
                        Text(s.url.host, style = MaterialTheme.typography.titleSmall)
                        Text(ServerAddress.display(s.url.toString()) + (if (s.version.isEmpty()) "" else " · ${Format.shortVersion(s.version)}"),
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    if (selected) Icon(Icons.Filled.Check, null, tint = MaterialTheme.colorScheme.primary)
                }
            }
        }
    }
}

/** Finds Frigate servers on the local /24 network by probing /api/version. */
class NetworkScanner {
    data class Found(val url: HttpUrl, val version: String)

    val found = mutableStateListOf<Found>()
    var scanning by mutableStateOf(false)
        private set

    suspend fun scan() {
        if (scanning) return
        scanning = true
        try {
            // Port 8971 serves https by default, with a certificate Frigate makes itself.
            val ports = listOf("http://%s:8971", "https://%s:8971", "http://%s:5000")
            val hosts = mutableListOf("frigate.local", "frigate")
            for (prefix in localPrefixes()) for (i in 1..254) hosts.add("$prefix.$i")
            val client = Http.withTimeout(2)
            val gate = Semaphore(64)
            val results = Channel<Found>(Channel.UNLIMITED)
            coroutineScope {
                for (h in hosts) for (p in ports) launch(Dispatchers.IO) {
                    gate.withPermit {
                        val url = runCatching { p.format(h).toHttpUrl() }.getOrNull() ?: return@withPermit
                        val v = withTimeoutOrNull(2000) { probe(client, url) } ?: return@withPermit
                        withContext(Dispatchers.Main) { add(Found(url, v)) }
                    }
                }
            }
            results.close()
        } finally {
            scanning = false
        }
    }

    /** Prefer port 8971 when a host answers on both. */
    private fun add(f: Found) {
        val i = found.indexOfFirst { it.url.host == f.url.host }
        if (i >= 0) { if (found[i].url.port != 8971) found[i] = f }
        else { found.add(f); found.sortBy { it.url.toString() } }
    }

    /**
     * The server's version; "" for Frigate's https port with its own certificate, which this
     * device does not trust yet (connecting asks to trust it), so its version cannot be read.
     */
    private suspend fun probe(client: okhttp3.OkHttpClient, url: HttpUrl): String? = try {
        client.newCall(Request.Builder().url(url.newBuilder().addPathSegments("api/version").build()).build()).await().use { res ->
            if (res.code != 200) return@use null
            val t = res.body.string().trim()
            if (t.firstOrNull()?.isDigit() == true && t.length < 40 && t.contains('.')) t else null
        }
    } catch (e: kotlinx.coroutines.CancellationException) {
        throw e
    } catch (e: Exception) {
        if (url.isHttps && url.port == 8971 && ServerTrust.isUntrusted(e, url)) "" else null
    }

    /** First three octets of each private IPv4 interface address. */
    private fun localPrefixes(): List<String> = runCatching {
        NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }.filterIsInstance<Inet4Address>()
            .map { it.hostAddress ?: "" }
            .filter { ip ->
                val p = ip.split(".")
                p.size == 4 && (ip.startsWith("192.168.") || ip.startsWith("10.") || (p[0] == "172" && (p[1].toIntOrNull() ?: 0) in 16..31))
            }
            .map { it.split(".").take(3).joinToString(".") }.distinct()
    }.getOrDefault(emptyList())
}

/** The device has a network with internet access (Wi-Fi, mobile data, Ethernet). */
private fun isOnline(context: android.content.Context): Boolean {
    val cm = context.getSystemService(android.net.ConnectivityManager::class.java) ?: return true
    val caps = cm.getNetworkCapabilities(cm.activeNetwork) ?: return false
    return caps.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET)
}

/** The proxy's login page to open; Test and save runs again once signed in when [thenSave]. */
private data class LoginPage(val address: HttpUrl, val thenSave: Boolean, val tried: Set<String> = emptySet())
