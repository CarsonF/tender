package nl.wiebenieuwenhuis.tender.ui.tv

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.DirectionsRun
import androidx.compose.material.icons.filled.Fullscreen
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.outlined.VideocamOff
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import nl.wiebenieuwenhuis.tender.R
import nl.wiebenieuwenhuis.tender.api.CameraConfig
import nl.wiebenieuwenhuis.tender.api.OidcException
import nl.wiebenieuwenhuis.tender.app.AppModel
import nl.wiebenieuwenhuis.tender.app.ServerConnection
import nl.wiebenieuwenhuis.tender.ui.CameraRoute
import nl.wiebenieuwenhuis.tender.ui.LocalNav
import nl.wiebenieuwenhuis.tender.ui.components.EmptyState
import nl.wiebenieuwenhuis.tender.ui.components.KeepScreenOn
import nl.wiebenieuwenhuis.tender.ui.components.LoadingBox
import nl.wiebenieuwenhuis.tender.ui.components.LucideIcon
import nl.wiebenieuwenhuis.tender.ui.live.AlertEntry
import nl.wiebenieuwenhuis.tender.ui.live.CameraTile
import nl.wiebenieuwenhuis.tender.ui.live.openAlert
import nl.wiebenieuwenhuis.tender.ui.live.rememberRecentAlerts
import nl.wiebenieuwenhuis.tender.ui.review.ReviewActions
import nl.wiebenieuwenhuis.tender.ui.review.ReviewActionsHost
import nl.wiebenieuwenhuis.tender.ui.review.ReviewEntry
import nl.wiebenieuwenhuis.tender.ui.servers.OidcSignIn

/** A camera group to pick at the top of Live. `key` null: all cameras. */
class TvGroup(val key: String?, val title: String, val icon: String? = null, val nowActive: Boolean = false)

/**
 * Live on a TV: the camera wall is the home screen. Every camera of the group is live, as large
 * as fits, with the groups above and the newest alerts below. After 10 s without a key the tabs
 * and groups step aside and the cameras fill the screen; the next key brings them back.
 */
@Composable
fun TvLiveScreen(
    groups: List<TvGroup>,
    selected: String?,
    onSelect: (String?) -> Unit,
    cams: List<Pair<ServerConnection, CameraConfig>>,
    loading: Boolean,
    emptyTitle: String,
    emptyMessage: String?,
) {
    val nav = LocalNav.current
    val scope = rememberCoroutineScope()
    val ctx = LocalContext.current
    val activity = androidx.activity.compose.LocalActivity.current
    val reauthConns = AppModel.scopedConnections.filter { it.needsReauth }
    var reauthBusyId by remember { mutableStateOf<String?>(null) }
    var reauthError by remember { mutableStateOf<String?>(null) }
    // Nobody touches the remote while watching: keep the TV from dimming or starting its screensaver.
    KeepScreenOn(true)
    DisposableEffect(Unit) { onDispose { TvChrome.idle = false } }
    LaunchedEffect(TvChrome.lastKey, TvChrome.panel == null, cams.isEmpty()) {
        if (TvChrome.panel != null || cams.isEmpty()) return@LaunchedEffect
        delay(10_000)
        TvChrome.idle = true
    }
    val idle = TvChrome.idle && cams.isNotEmpty()
    val scroll = rememberScrollState()
    LaunchedEffect(idle) { if (idle) scroll.animateScrollTo(0) }

    // Back from a camera: the focus returns to its tile.
    var focusedKey by rememberSaveable { mutableStateOf<String?>(null) }
    val requesters = remember { mutableMapOf<String, FocusRequester>() }
    val firstReauth = remember { FocusRequester() }
    fun key(p: Pair<ServerConnection, CameraConfig>) = "${p.first.id}|${p.second.name}"
    LaunchedEffect(cams.isNotEmpty(), reauthConns.isNotEmpty()) {
        if (cams.isNotEmpty()) {
            val k = focusedKey?.takeIf { f -> cams.any { key(it) == f } } ?: key(cams.first())
            requesters.getOrPut(k) { FocusRequester() }.focusSoon()
        } else if (reauthConns.isNotEmpty()) {
            firstReauth.focusSoon()
        }
    }

    val alerts = rememberRecentAlerts()
    val actions = remember { ReviewActions(scope) }
    actions.onDeleted = { e -> alerts.removeAll { it.item.id == e.item.id } }
    val shownAlerts = if (AppModel.showRecentAlerts) alerts.filter { AppModel.reviewedIds[it.item.id] != true } else emptyList()

    ReviewActionsHost(actions, Modifier.fillMaxSize()) {
        BoxWithConstraints(Modifier.fillMaxSize()) {
            val viewport = maxHeight
            val pad = if (idle) 6.dp else TvSafeX
            Column(Modifier.fillMaxSize().verticalScroll(scroll, enabled = !idle)) {
                AnimatedVisibility(!idle) {
                    Row(
                        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = TvSafeX, vertical = 8.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically,
                    ) {
                        for (g in groups) TvPill(g.title, selected = selected == g.key,
                            icon = if (g.nowActive) Icons.AutoMirrored.Filled.DirectionsRun else null,
                            leading = g.icon?.let { name -> { tint -> LucideIcon(name, size = 15.dp, tint = tint) } }) { onSelect(g.key) }
                        Spacer(Modifier.width(8.dp))
                        TvPill(stringResource(R.string.camera_wall), icon = Icons.Filled.Fullscreen) { TvChrome.idle = true }
                    }
                }
                if (!idle && reauthConns.isNotEmpty()) {
                    Column(
                        Modifier.fillMaxWidth().padding(horizontal = TvSafeX, vertical = 4.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        reauthConns.forEachIndexed { idx, conn ->
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                            ) {
                                TvPill(
                                    text = stringResource(R.string.oidc_sign_in_again),
                                    modifier = if (idx == 0) Modifier.focusRequester(firstReauth) else Modifier,
                                    icon = Icons.Filled.Warning,
                                    busy = reauthBusyId == conn.id,
                                ) {
                                    if (reauthBusyId != null) return@TvPill
                                    scope.launch {
                                        reauthBusyId = conn.id
                                        reauthError = null
                                        conn.signInAgain(activity ?: ctx).onFailure { e ->
                                            if (e !is OidcException.Cancelled) reauthError = OidcSignIn.errorMessage(e)
                                        }
                                        reauthBusyId = null
                                    }
                                }
                                Text(
                                    text = reauthError ?: stringResource(R.string.oidc_sign_in_expired_for, conn.server.name),
                                    fontSize = 13.sp,
                                    color = TvColors.secondary,
                                    maxLines = 1,
                                )
                            }
                        }
                    }
                }
                // The wall leaves a strip of the alerts below in sight, so it is clear there is more.
                val peek = if (shownAlerts.isEmpty() || idle) 0.dp else 46.dp
                val wallHeight = (viewport - (if (idle) 0.dp else 42.dp) - peek).coerceAtLeast(160.dp)
                when {
                    cams.isEmpty() && loading -> LoadingBox(Modifier.fillMaxWidth().height(wallHeight))
                    cams.isEmpty() -> EmptyState(Icons.Outlined.VideocamOff, emptyTitle, emptyMessage, Modifier.fillMaxWidth().height(wallHeight))
                    else -> Wall(cams, centered = idle, modifier = Modifier.fillMaxWidth().then(if (idle) Modifier.height(wallHeight) else Modifier.heightIn(max = wallHeight)).padding(horizontal = pad, vertical = if (idle) 6.dp else 4.dp)) { p, m ->
                        val k = key(p)
                        CameraTile(p.first, p.second, m
                            .focusRequester(requesters.getOrPut(k) { FocusRequester() })
                            .onFocusChanged { if (it.isFocused) focusedKey = k }
                            // The white ring shows the focus; Material's grey shade would dull the video.
                            .clickable(interactionSource = null, indication = null) { nav.navigate(CameraRoute(p.first.id, p.second.name)) },
                            wall = true)
                    }
                }
                if (!idle && shownAlerts.isNotEmpty()) {
                    Column(Modifier.padding(top = 14.dp, bottom = TvSafeY)) {
                        TvRowTitle(stringResource(R.string.tv_recent_alerts), shownAlerts.size.toString(), Modifier.padding(horizontal = TvSafeX))
                        LazyRow(
                            Modifier.fillMaxWidth().height(110.dp), contentPadding = PaddingValues(horizontal = TvSafeX, vertical = 6.dp),
                            horizontalArrangement = Arrangement.spacedBy(14.dp),
                        ) {
                            items(shownAlerts, key = { it.serverId + it.item.id }) { e: AlertEntry ->
                                val me = remember { FocusRequester() }
                                TvReviewCard(e.serverId, e.item, Modifier.size(170.dp, 96.dp).focusRequester(me),
                                    onLongClick = { openReviewPanel(ReviewEntry(e.serverId, e.item), actions, nav, onPlay = { openAlert(nav, scope, e) }, returnTo = me) },
                                    onClick = { openAlert(nav, scope, e) })
                            }
                        }
                    }
                }
            }
        }
    }
}

/** The cameras side by side, in the number of columns that gives the largest 16:9 tiles. */
@Composable
private fun Wall(
    cams: List<Pair<ServerConnection, CameraConfig>>,
    centered: Boolean,
    modifier: Modifier,
    tile: @Composable (Pair<ServerConnection, CameraConfig>, Modifier) -> Unit,
) {
    BoxWithConstraints(modifier) {
        val gap = 8.dp
        val n = cams.size
        val columns = (1..n).maxBy { c ->
            val rows = (n + c - 1) / c
            val w = (maxWidth - gap * (c - 1)) / c
            val h = (maxHeight - gap * (rows - 1)) / rows
            minOf(w.value, h.value * 16f / 9f)
        }
        val rows = (n + columns - 1) / columns
        val tileWidth = (maxWidth - gap * (columns - 1)) / columns
        val tileHeight = minOf((maxHeight - gap * (rows - 1)) / rows, tileWidth * 9f / 16f)
        val width = minOf(tileWidth, tileHeight * 16f / 9f)
        Column(if (centered) Modifier.fillMaxSize() else Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(gap, if (centered) Alignment.CenterVertically else Alignment.Top)) {
            for (r in 0 until rows) {
                Row(Modifier.fillMaxWidth().height(tileHeight), horizontalArrangement = Arrangement.spacedBy(gap, Alignment.CenterHorizontally)) {
                    for (c in 0 until columns) {
                        val i = r * columns + c
                        if (i >= n) break
                        tile(cams[i], Modifier.fillMaxHeight().width(width))
                    }
                }
            }
        }
    }
}
