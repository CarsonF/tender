package nl.wiebenieuwenhuis.tender.ui.tv

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.outlined.Dns
import androidx.compose.material.icons.outlined.GridView
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material.icons.outlined.NotificationsActive
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.launch
import nl.wiebenieuwenhuis.tender.BuildConfig
import nl.wiebenieuwenhuis.tender.R
import nl.wiebenieuwenhuis.tender.api.OidcException
import nl.wiebenieuwenhuis.tender.app.AppModel
import nl.wiebenieuwenhuis.tender.app.ConnectionStatus
import nl.wiebenieuwenhuis.tender.app.Scope
import nl.wiebenieuwenhuis.tender.app.ServerConnection
import nl.wiebenieuwenhuis.tender.app.TileStream
import nl.wiebenieuwenhuis.tender.ui.ConnectRoute
import nl.wiebenieuwenhuis.tender.ui.LiveTab
import nl.wiebenieuwenhuis.tender.ui.LocalNav
import nl.wiebenieuwenhuis.tender.ui.PushSettingsRoute
import nl.wiebenieuwenhuis.tender.ui.ServerSettingsRoute
import nl.wiebenieuwenhuis.tender.ui.selectTab
import nl.wiebenieuwenhuis.tender.ui.servers.OidcSignIn

/**
 * Settings on a TV, in two columns as TV settings are: the sections on the left, and what the
 * focused one holds on the right, where right goes. A server shows its state, the way to its
 * settings and Frigate's switches per camera.
 */
@Composable
fun TvSettingsScreen() {
    val nav = LocalNav.current
    // "all", "server:<id>", "live", "push", "about"
    var section by rememberSaveable { mutableStateOf(AppModel.orderedConnections.firstOrNull()?.let { "server:${it.id}" } ?: "all") }
    val first = remember { FocusRequester() }
    // Opened from the gear in the top bar, the screen arrives while the old one is still leaving:
    // keep asking until the focus has come in.
    var hasFocus by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        repeat(20) {
            if (hasFocus) return@LaunchedEffect
            first.focusSoon()
            kotlinx.coroutines.delay(60)
        }
    }
    Row(Modifier.fillMaxSize().onFocusChanged { hasFocus = it.hasFocus }.padding(start = TvSafeX - 12.dp, end = TvSafeX, top = 10.dp)) {
        Column(Modifier.width(250.dp).fillMaxHeight().verticalScroll(rememberScrollState()).padding(bottom = TvSafeY)) {
            TvPanelHeader(stringResource(R.string.show))
            SectionRow(stringResource(R.string.all_servers), section == "all", icon = Icons.Outlined.Dns,
                checked = AppModel.scopeSelection == Scope.All, onFocus = { section = "all" }) {
                AppModel.selectScope(Scope.All); selectTab(nav, LiveTab)
            }
            TvPanelHeader(stringResource(R.string.your_servers))
            AppModel.orderedConnections.forEachIndexed { i, conn ->
                val key = "server:${conn.id}"
                SectionRow(conn.server.name, section == key, Modifier.then(if (i == 0) Modifier.focusRequester(first) else Modifier),
                    leading = { StatusLight(conn) }, checked = AppModel.scopeSelection == Scope.Server(conn.id), onFocus = { section = key }) {
                    nav.navigate(ServerSettingsRoute(conn.id))
                }
            }
            SectionRow(stringResource(R.string.add_server), false, icon = Icons.Filled.Add) { nav.navigate(ConnectRoute()) }
            TvPanelHeader(stringResource(R.string.settings))
            SectionRow(stringResource(R.string.live_view), section == "live", icon = Icons.Outlined.GridView, onFocus = { section = "live" }) { }
            SectionRow(stringResource(R.string.push_notifications), section == "push", icon = Icons.Outlined.NotificationsActive,
                onFocus = { section = "push" }) { nav.navigate(PushSettingsRoute) }
            SectionRow(stringResource(R.string.tv_about), section == "about", icon = Icons.Outlined.Info, onFocus = { section = "about" }) { }
        }
        Spacer(Modifier.width(28.dp))
        Column(Modifier.weight(1f).fillMaxHeight().verticalScroll(rememberScrollState()).padding(top = 8.dp, bottom = TvSafeY)) {
            when {
                section == "all" -> AllServers()
                section.startsWith("server:") -> AppModel.connection(section.removePrefix("server:"))?.let { ServerPane(it) }
                section == "live" -> LivePane()
                section == "push" -> InfoPane(stringResource(R.string.push_notifications), stringResource(R.string.push_subtitle))
                else -> InfoPane(stringResource(R.string.tv_about), stringResource(R.string.about_line) + "\n\n" +
                    stringResource(R.string.version_line, BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE) +
                    (if (BuildConfig.GIT_COMMIT.isNotEmpty()) " · ${BuildConfig.GIT_COMMIT}" else ""))
            }
        }
    }
}

/** A section on the left: lit while its content shows on the right. */
@Composable
private fun SectionRow(
    title: String,
    current: Boolean,
    modifier: Modifier = Modifier,
    icon: androidx.compose.ui.graphics.vector.ImageVector? = null,
    leading: (@Composable (Color) -> Unit)? = null,
    checked: Boolean = false,
    onFocus: () -> Unit = {},
    onClick: () -> Unit,
) {
    Box(Modifier.background(if (current) TvColors.pill else Color.Transparent, RoundedCornerShape(10.dp))) {
        TvPanelRow(title, modifier.onFocusChanged { if (it.isFocused) onFocus() }, icon = icon, leading = leading,
            value = if (checked) "✓" else null, onClick = onClick)
    }
}

@Composable
private fun StatusLight(conn: ServerConnection) {
    val color = when (conn.status) {
        ConnectionStatus.Online -> Color(0xFF3DDC84)
        ConnectionStatus.Connecting -> Color(0xFFF5C518)
        is ConnectionStatus.Offline -> Color(0xFFE5484D)
    }
    Box(Modifier.size(18.dp), contentAlignment = Alignment.Center) { Box(Modifier.size(8.dp).background(color, CircleShape)) }
}

@Composable
private fun PaneTitle(title: String, sub: String? = null) {
    Text(title, fontSize = 22.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
    if (sub != null) Text(sub, Modifier.padding(top = 3.dp), fontSize = 13.sp, color = TvColors.secondary)
    Spacer(Modifier.height(12.dp))
}

@Composable
private fun ColumnScope.AllServers() {
    val online = AppModel.onlineConnections
    val cams = online.sumOf { it.cameras.size }
    PaneTitle(stringResource(R.string.all_servers),
        pluralStringResource(R.plurals.n_cameras, cams, cams) + " " + pluralStringResource(R.plurals.from_n_online_servers, online.size, online.size))
    val nav = LocalNav.current
    TvPill(stringResource(R.string.show), icon = Icons.Filled.Check, selected = AppModel.scopeSelection == Scope.All) {
        AppModel.selectScope(Scope.All); selectTab(nav, LiveTab)
    }
}

/** A server: its state, show it alone, its settings, and Frigate's switches per camera. */
@Composable
private fun ColumnScope.ServerPane(conn: ServerConnection) {
    val nav = LocalNav.current
    val scope = rememberCoroutineScope()
    val ctx = LocalContext.current
    val activity = androidx.activity.compose.LocalActivity.current
    var signingIn by remember(conn.id) { mutableStateOf(false) }
    var signInError by remember(conn.id) { mutableStateOf<String?>(null) }
    PaneTitle(conn.server.name, signInError ?: conn.metaLine)
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        if (conn.needsReauth) {
            TvPill(stringResource(R.string.oidc_sign_in_again), icon = Icons.Filled.Warning, busy = signingIn) {
                if (signingIn) return@TvPill
                scope.launch {
                    signingIn = true
                    signInError = null
                    conn.signInAgain(activity ?: ctx).onFailure { e ->
                        if (e !is OidcException.Cancelled) signInError = OidcSignIn.errorMessage(e)
                    }
                    signingIn = false
                }
            }
        }
        TvPill(stringResource(R.string.show), icon = Icons.Filled.Check, selected = AppModel.scopeSelection == Scope.Server(conn.id)) {
            AppModel.selectScope(Scope.Server(conn.id)); selectTab(nav, LiveTab)
        }
        TvPill(stringResource(R.string.settings), icon = Icons.Outlined.Settings) { nav.navigate(ServerSettingsRoute(conn.id)) }
    }
    if (conn.config == null) return
    Spacer(Modifier.height(10.dp))
    TvPanelHeader(stringResource(R.string.cameras))
    for (cam in conn.cameras) {
        val on = conn.isCameraEnabled(cam)
        Row(Modifier.fillMaxWidth().height(40.dp).padding(start = 12.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(cam.displayName, Modifier.weight(1f), fontSize = 14.sp, color = if (on) TvColors.text else TvColors.dim, maxLines = 1,
                overflow = TextOverflow.Ellipsis)
            if (on && !conn.isAdmin) {
                // Switching is for admins, as in Frigate; a viewer only sees what is on.
                val parts = listOfNotNull(
                    stringResource(R.string.detection).takeIf { conn.isDetectEnabled(cam) },
                    stringResource(R.string.recordings).takeIf { conn.canSwitchRecording(cam) && conn.isRecordEnabled(cam) },
                )
                Text(parts.joinToString(" · "), fontSize = 13.sp, color = TvColors.dim, maxLines = 1)
            } else if (on) {
                val detect = conn.isDetectEnabled(cam)
                TvPill(stringResource(R.string.detection), icon = if (detect) Icons.Filled.Check else null, selected = detect,
                    busy = conn.isSwitchPending(cam, "detect")) { if (!conn.isSwitchPending(cam, "detect")) conn.setDetectEnabled(cam, !detect) }
                if (conn.canSwitchRecording(cam)) {
                    val rec = conn.isRecordEnabled(cam)
                    TvPill(stringResource(R.string.recordings), icon = if (rec) Icons.Filled.Check else null, selected = rec,
                        busy = conn.isSwitchPending(cam, "recordings")) { if (!conn.isSwitchPending(cam, "recordings")) conn.setRecordEnabled(cam, !rec) }
                }
            } else Text(stringResource(R.string.offline), fontSize = 13.sp, color = TvColors.dim)
        }
    }
}

/** What Live shows on a TV: the stream of the wall, labels, the alerts row. */
@Composable
private fun ColumnScope.LivePane() {
    PaneTitle(stringResource(R.string.live_view))
    TvPanelHeader(stringResource(R.string.stream))
    for (s in TileStream.entries) {
        val title = stringResource(when (s) { TileStream.Automatic -> R.string.automatic; TileStream.Main -> R.string.main_stream; TileStream.Sub -> R.string.sub_stream })
        TvPanelRow(title, leading = { TvCheck(AppModel.tileStream == s, it) }) { AppModel.updateTileStream(s) }
    }
    Spacer(Modifier.height(8.dp))
    TvSwitchRow(stringResource(R.string.live_labels), AppModel.liveLabels) { AppModel.updateLiveLabels(it) }
    TvSwitchRow(stringResource(R.string.show_recent_alerts), AppModel.showRecentAlerts) { AppModel.updateShowRecentAlerts(it) }
    if (AppModel.showRecentAlerts) TvSwitchRow(stringResource(R.string.play_alerts), AppModel.playAlertPreviews) { AppModel.updatePlayAlertPreviews(it) }
}

@Composable
private fun InfoPane(title: String, text: String) {
    Text(title, fontSize = 22.sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1)
    Text(text, Modifier.padding(top = 8.dp), fontSize = 14.sp, color = TvColors.secondary, lineHeight = 20.sp)
}
