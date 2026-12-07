package nl.wiebenieuwenhuis.tender.ui.servers

import android.content.Context
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import nl.wiebenieuwenhuis.tender.R
import nl.wiebenieuwenhuis.tender.api.DeviceAuthorizationResponse
import nl.wiebenieuwenhuis.tender.api.L
import nl.wiebenieuwenhuis.tender.api.OidcAuth
import nl.wiebenieuwenhuis.tender.api.OidcBrowser
import nl.wiebenieuwenhuis.tender.api.OidcConfig
import nl.wiebenieuwenhuis.tender.api.OidcDeviceFlow
import nl.wiebenieuwenhuis.tender.api.OidcDiscovery
import nl.wiebenieuwenhuis.tender.api.OidcException
import nl.wiebenieuwenhuis.tender.api.OidcSession
import nl.wiebenieuwenhuis.tender.api.QrCode
import nl.wiebenieuwenhuis.tender.ui.components.MonoDigits
import nl.wiebenieuwenhuis.tender.ui.components.SmallSpinner
import nl.wiebenieuwenhuis.tender.ui.components.Tv
import nl.wiebenieuwenhuis.tender.ui.components.tvFocusRing
import nl.wiebenieuwenhuis.tender.ui.components.tvKeys
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import java.util.Locale
import kotlin.math.roundToInt

/**
 * Coordinates interactive OIDC sign-in across phones, tablets, Android TV, and browserless
 * devices: selects RFC 8628 Device Authorization Grant automatically on TV or when no browser is
 * available, and otherwise uses Custom Tabs / system browser with automatic device-flow fallback.
 */
object OidcSignIn {
    fun shouldUseDeviceFlow(
        context: Context,
        config: OidcConfig,
        preferDeviceFlow: Boolean = false,
    ): Boolean = !config.deviceAuthorizationEndpoint.isNullOrBlank() &&
        (preferDeviceFlow || Tv.isTv || !OidcBrowser.canLaunchBrowser(context))

    /** Localized user-facing error message for an OIDC failure. */
    fun errorMessage(error: Throwable): String = when (error) {
        is OidcException.DeviceCodeExpired -> L(R.string.oidc_device_expired)
        is OidcException.AccessDenied -> L(R.string.oidc_device_denied)
        is OidcException.NoBrowser -> L(R.string.oidc_no_browser)
        else -> error.message?.takeIf { it.isNotBlank() } ?: L(R.string.oidc_sign_in_failed)
    }

    /**
     * Runs interactive OIDC sign-in for [config], returning a fresh [OidcSession] ready to save.
     * Supports both initial Connect and "Sign in again" re-authentication.
     */
    suspend fun signIn(
        context: Context,
        config: OidcConfig,
        http: OkHttpClient = OidcAuth.tokenClient(),
        preferDeviceFlow: Boolean = false,
    ): OidcSession {
        val wantsDeviceDiscovery = config.deviceAuthorizationEndpoint.isNullOrBlank() &&
            (preferDeviceFlow || Tv.isTv || !OidcBrowser.canLaunchBrowser(context))
        val resolved = if (config.authorizationEndpoint.isBlank() || config.tokenEndpoint.isBlank() || wantsDeviceDiscovery) {
            val discovered = OidcDiscovery.discoverFromIssuer(config.issuer, config.clientId, config.scopes, http)
            when {
                discovered != null -> discovered
                config.authorizationEndpoint.isNotBlank() && config.tokenEndpoint.isNotBlank() -> config
                else -> throw OidcException.DiscoveryFailed(L(R.string.oidc_discovery_failed))
            }
        } else {
            config
        }

        if (shouldUseDeviceFlow(context, resolved, preferDeviceFlow)) {
            return OidcDeviceSignInHost.signIn(resolved, http)
        }

        return try {
            OidcBrowser.signIn(context, resolved, http)
        } catch (e: OidcException.NoBrowser) {
            if (!resolved.deviceAuthorizationEndpoint.isNullOrBlank()) {
                OidcDeviceSignInHost.signIn(resolved, http)
            } else {
                throw e
            }
        }
    }
}

/**
 * App-wide host state for [OidcDeviceSignInDialog], mounted at the root of [nl.wiebenieuwenhuis.tender.ui.AppRoot]
 * so Connect, Live, Settings, and TV screens all share one clean QR sign-in dialog.
 */
object OidcDeviceSignInHost {
    internal class Request(
        val config: OidcConfig,
        val http: OkHttpClient,
        val deferred: CompletableDeferred<OidcSession>,
    )

    internal var active by mutableStateOf<Request?>(null)
        private set

    internal suspend fun signIn(config: OidcConfig, http: OkHttpClient): OidcSession {
        val prev = active
        val req = Request(config, http, CompletableDeferred())
        active = req
        prev?.deferred?.completeExceptionally(OidcException.Cancelled())
        return try {
            req.deferred.await()
        } finally {
            if (active === req) active = null
        }
    }

    internal fun complete(req: Request, session: OidcSession) {
        if (active === req) active = null
        req.deferred.complete(session)
    }

    internal fun cancel(req: Request) {
        if (active === req) active = null
        req.deferred.completeExceptionally(OidcException.Cancelled())
    }
}

/** Renders [OidcDeviceSignInDialog] whenever a device authorization flow is active. */
@Composable
fun OidcDeviceSignInDialogHost() {
    val req = OidcDeviceSignInHost.active ?: return
    OidcDeviceSignInDialog(
        config = req.config,
        http = req.http,
        onSuccess = { session -> OidcDeviceSignInHost.complete(req, session) },
        onCancel = { OidcDeviceSignInHost.cancel(req) },
    )
}

private sealed class DeviceSignInState {
    data object Loading : DeviceSignInState()
    data class Waiting(
        val auth: DeviceAuthorizationResponse,
        val qr: QrCode.Matrix?,
        val expiresAtMs: Long,
    ) : DeviceSignInState()
    data object Expired : DeviceSignInState()
    data class Failed(val message: String) : DeviceSignInState()
}

/**
 * TV-remote-friendly Material 3 dialog for RFC 8628 Device Authorization Grant sign-in.
 * Displays a crisp QR code on a white card with quiet zone, verification URI, spaced monospace
 * user code, live countdown, D-pad focusable Cancel button, and New code retry on expiry.
 */
@Composable
fun OidcDeviceSignInDialog(
    config: OidcConfig,
    http: OkHttpClient,
    onSuccess: (OidcSession) -> Unit,
    onCancel: () -> Unit,
) {
    var attempt by remember(config) { mutableIntStateOf(0) }
    var state by remember(config) { mutableStateOf<DeviceSignInState>(DeviceSignInState.Loading) }
    var secondsLeft by remember(config) { mutableLongStateOf(0L) }
    val primaryFocus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    val issuerHost = remember(config.issuer) { config.issuer.toHttpUrlOrNull()?.host }

    LaunchedEffect(Unit) { keyboard?.hide() }

    // Start device authorization + poll until approved, expired, failed, or cancelled.
    LaunchedEffect(config, attempt) {
        state = DeviceSignInState.Loading
        secondsLeft = 0L
        val auth = try {
            OidcDeviceFlow.startDeviceAuthorization(config, http)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            state = DeviceSignInState.Failed(OidcSignIn.errorMessage(e))
            return@LaunchedEffect
        }

        val qr = withContext(Dispatchers.Default) {
            runCatching { QrCode.encode(auth.qrUri) }.getOrNull()
                ?: runCatching { QrCode.encode(auth.verificationUri) }.getOrNull()
        }
        val expiresAtMs = System.currentTimeMillis() + auth.expiresIn * 1000L
        secondsLeft = auth.expiresIn
        state = DeviceSignInState.Waiting(auth = auth, qr = qr, expiresAtMs = expiresAtMs)

        val ticker = launch {
            while (isActive) {
                val remaining = ((expiresAtMs - System.currentTimeMillis()) + 999L) / 1000L
                secondsLeft = remaining.coerceAtLeast(0L)
                if (remaining <= 0L) break
                delay(1000L)
            }
        }
        try {
            val tokens = OidcDeviceFlow.pollDeviceToken(config, auth, http)
            ticker.cancel()
            onSuccess(OidcSession.from(config, tokens))
        } catch (e: CancellationException) {
            ticker.cancel()
            throw e
        } catch (_: OidcException.DeviceCodeExpired) {
            ticker.cancel()
            secondsLeft = 0L
            state = DeviceSignInState.Expired
        } catch (e: Exception) {
            ticker.cancel()
            state = DeviceSignInState.Failed(OidcSignIn.errorMessage(e))
        }
    }

    // Move D-pad focus onto the primary actionable button whenever the dialog enters a new phase.
    LaunchedEffect(state is DeviceSignInState.Expired || state is DeviceSignInState.Failed, state is DeviceSignInState.Waiting) {
        if (Tv.isTv) {
            withFrameNanos { }
            runCatching { primaryFocus.requestFocus() }
        }
    }

    Dialog(
        onDismissRequest = onCancel,
        properties = DialogProperties(usePlatformDefaultWidth = false),
    ) {
        BoxWithConstraints(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = if (Tv.isTv) 48.dp else 20.dp, vertical = 20.dp),
            contentAlignment = Alignment.Center,
        ) {
            val wide = maxWidth >= 560.dp
            Surface(
                modifier = Modifier
                    .widthIn(max = if (wide) 680.dp else 420.dp)
                    .fillMaxWidth()
                    .tvKeys()
                    .tvFocusRing(),
                shape = RoundedCornerShape(24.dp),
                color = MaterialTheme.colorScheme.surfaceContainerHigh,
                tonalElevation = 6.dp,
            ) {
                Column(
                    modifier = Modifier
                        .verticalScroll(rememberScrollState())
                        .padding(if (wide) 28.dp else 22.dp),
                    verticalArrangement = Arrangement.spacedBy(18.dp),
                ) {
                    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(
                            text = stringResource(R.string.oidc_sign_in_sso),
                            style = MaterialTheme.typography.headlineSmall,
                        )
                        if (issuerHost != null) {
                            Text(
                                text = issuerHost,
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    when (val current = state) {
                        DeviceSignInState.Loading -> {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(vertical = 24.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.Center,
                            ) {
                                SmallSpinner(size = 20.dp)
                                Spacer(Modifier.width(12.dp))
                                Text(
                                    text = stringResource(R.string.oidc_device_starting),
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.End,
                            ) {
                                OutlinedButton(
                                    onClick = onCancel,
                                    modifier = Modifier.focusRequester(primaryFocus),
                                ) {
                                    Text(stringResource(R.string.cancel), maxLines = 1)
                                }
                            }
                        }

                        is DeviceSignInState.Waiting -> {
                            val qrSize = if (wide) 216.dp else 200.dp
                            if (wide) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.spacedBy(24.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    if (current.qr != null) {
                                        QrCodeCard(matrix = current.qr, size = qrSize)
                                    }
                                    DeviceCodeInstructions(
                                        auth = current.auth,
                                        secondsLeft = secondsLeft,
                                        wide = true,
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                            } else {
                                Column(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(16.dp),
                                ) {
                                    if (current.qr != null) {
                                        QrCodeCard(matrix = current.qr, size = qrSize)
                                    }
                                    DeviceCodeInstructions(
                                        auth = current.auth,
                                        secondsLeft = secondsLeft,
                                        wide = false,
                                        modifier = Modifier.fillMaxWidth(),
                                    )
                                }
                            }

                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.End,
                            ) {
                                OutlinedButton(
                                    onClick = onCancel,
                                    modifier = Modifier.focusRequester(primaryFocus),
                                ) {
                                    Text(stringResource(R.string.cancel), maxLines = 1)
                                }
                            }
                        }

                        DeviceSignInState.Expired -> {
                            DeviceErrorBody(stringResource(R.string.oidc_device_expired))
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(12.dp, Alignment.End),
                            ) {
                                TextButton(onClick = onCancel) {
                                    Text(stringResource(R.string.cancel), maxLines = 1)
                                }
                                Button(
                                    onClick = { attempt++ },
                                    modifier = Modifier.focusRequester(primaryFocus),
                                ) {
                                    Text(stringResource(R.string.oidc_device_new_code), maxLines = 1)
                                }
                            }
                        }

                        is DeviceSignInState.Failed -> {
                            DeviceErrorBody(current.message)
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(12.dp, Alignment.End),
                            ) {
                                TextButton(onClick = onCancel) {
                                    Text(stringResource(R.string.cancel), maxLines = 1)
                                }
                                Button(
                                    onClick = { attempt++ },
                                    modifier = Modifier.focusRequester(primaryFocus),
                                ) {
                                    Text(stringResource(R.string.try_again), maxLines = 1)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun DeviceCodeInstructions(
    auth: DeviceAuthorizationResponse,
    secondsLeft: Long,
    wide: Boolean,
    modifier: Modifier = Modifier,
) {
    val align = if (wide) Alignment.Start else Alignment.CenterHorizontally
    val textAlign = if (wide) TextAlign.Start else TextAlign.Center
    Column(
        modifier = modifier,
        horizontalAlignment = align,
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Text(
            text = stringResource(R.string.oidc_device_scan_or_visit),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = textAlign,
        )
        Text(
            text = auth.verificationUri,
            style = MaterialTheme.typography.titleSmall,
            color = MaterialTheme.colorScheme.primary,
            textAlign = textAlign,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
        Spacer(Modifier.height(2.dp))
        Text(
            text = stringResource(R.string.oidc_device_enter_code),
            style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = textAlign,
        )
        Surface(
            shape = RoundedCornerShape(12.dp),
            color = MaterialTheme.colorScheme.surfaceContainerHighest,
        ) {
            Text(
                text = auth.userCode,
                modifier = Modifier.padding(horizontal = 18.dp, vertical = 10.dp),
                fontFamily = FontFamily.Monospace,
                fontWeight = FontWeight.Bold,
                fontSize = if (wide) 28.sp else 24.sp,
                letterSpacing = 3.sp,
                maxLines = 1,
            )
        }
        Spacer(Modifier.height(2.dp))
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            SmallSpinner(size = 14.dp)
            Text(
                text = stringResource(R.string.oidc_device_waiting, formatCountdown(secondsLeft)),
                style = MaterialTheme.typography.bodySmall.merge(MonoDigits),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
            )
        }
    }
}

@Composable
private fun DeviceErrorBody(message: String) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Icon(Icons.Filled.Warning, contentDescription = null, tint = MaterialTheme.colorScheme.error)
        Text(
            text = message,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.error,
        )
    }
}

/** Crisp white card rendering [matrix] with a 4-module white quiet zone for effortless TV scanning. */
@Composable
fun QrCodeCard(matrix: QrCode.Matrix, size: Dp, modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier.size(size),
        shape = RoundedCornerShape(16.dp),
        color = Color.White,
        shadowElevation = 2.dp,
    ) {
        Canvas(modifier = Modifier.size(size).padding(6.dp)) {
            drawRect(color = Color.White)
            val quiet = QrCode.QUIET_ZONE_MODULES
            val total = matrix.size + quiet * 2
            val side = minOf(this.size.width, this.size.height)
            val cell = side / total
            val ox = (this.size.width - side) / 2f
            val oy = (this.size.height - side) / 2f

            for (y in 0 until matrix.size) {
                val top = (oy + (y + quiet) * cell).roundToInt().toFloat()
                val bottom = (oy + (y + 1 + quiet) * cell).roundToInt().toFloat()
                val height = bottom - top
                for (x in 0 until matrix.size) {
                    if (!matrix[x, y]) continue
                    val left = (ox + (x + quiet) * cell).roundToInt().toFloat()
                    val right = (ox + (x + 1 + quiet) * cell).roundToInt().toFloat()
                    drawRect(
                        color = Color.Black,
                        topLeft = Offset(left, top),
                        size = Size(right - left, height),
                    )
                }
            }
        }
    }
}

private fun formatCountdown(seconds: Long): String {
    val clamped = seconds.coerceAtLeast(0L)
    val mins = clamped / 60L
    val secs = clamped % 60L
    return String.format(Locale.ROOT, "%d:%02d", mins, secs)
}
