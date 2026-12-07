package nl.wiebenieuwenhuis.tender

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.view.KeyEvent
import androidx.fragment.app.FragmentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.graphics.toArgb
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import androidx.lifecycle.withResumed
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import nl.wiebenieuwenhuis.tender.api.Format
import nl.wiebenieuwenhuis.tender.app.AppLock
import nl.wiebenieuwenhuis.tender.api.OidcBrowser
import nl.wiebenieuwenhuis.tender.app.AppModel
import nl.wiebenieuwenhuis.tender.app.Appearance
import nl.wiebenieuwenhuis.tender.app.LocalNetwork
import nl.wiebenieuwenhuis.tender.push.PushManager
import nl.wiebenieuwenhuis.tender.ui.AppLockScreen
import nl.wiebenieuwenhuis.tender.ui.AppRoot
import nl.wiebenieuwenhuis.tender.ui.theme.TenderTheme

class MainActivity : FragmentActivity() {
    /** A frigate:// link to open, picked up by the navigation once it is ready. */
    var pendingUri by mutableStateOf<Uri?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Light icons until the theme below knows the appearance.
        enableEdgeToEdge(SystemBarStyle.dark(android.graphics.Color.TRANSPARENT), SystemBarStyle.dark(android.graphics.Color.TRANSPARENT))
        current = this
        intent?.data?.let { if (!OidcBrowser.handleCallback(it)) pendingUri = it }
        // TV: the keyboard only when a text field asks for it, not by itself when the window gets
        // focus back (Android shows it then on large screens, also over the Live grid).
        if (nl.wiebenieuwenhuis.tender.ui.components.Tv.isTv) window.setSoftInputMode(
            android.view.WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN or android.view.WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
        setContent {
            // A TV stays dark: it is watched across a room, often in the dark.
            val dark = nl.wiebenieuwenhuis.tender.ui.components.Tv.isTv || when (AppModel.appearance) {
                Appearance.System -> isSystemInDarkTheme()
                Appearance.Light -> false
                Appearance.Dark -> true
            }
            TenderTheme(dark) {
                SystemBars(dark)
                AppRoot(this)
                AppLockScreen(this)
            }
        }
        ProcessLifecycleOwner.get().lifecycle.addObserver(foreground)
        LocalNetwork.update(this)
        AppLock.applyRecentsPreview(this)
    }

    override fun onResume() {
        super.onResume()
        AppLock.resumed(this)
        OidcBrowser.onActivityResumed()
    }

    /**
     * The status and navigation bars follow the appearance: dark icons on a light app, light icons
     * on a dark one and over full-screen video. The window behind the screens takes the background,
     * so screens that fade into each other do not show black between them.
     */
    @Composable
    private fun SystemBars(dark: Boolean) {
        val lightBars = !dark && !nl.wiebenieuwenhuis.tender.ui.AppChrome.immersive
        LaunchedEffect(lightBars) {
            val t = android.graphics.Color.TRANSPARENT
            val style = if (lightBars) SystemBarStyle.light(t, t) else SystemBarStyle.dark(t)
            enableEdgeToEdge(style, style)
        }
        val background = MaterialTheme.colorScheme.background
        LaunchedEffect(background) { window.setBackgroundDrawable(android.graphics.drawable.ColorDrawable(background.toArgb())) }
    }

    private var permissionResult: CompletableDeferred<Boolean>? = null
    private val permissionLauncher = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        LocalNetwork.update(this)
        val waiting = permissionResult
        permissionResult = null
        if (waiting != null) waiting.complete(granted)
        // Answered after the activity was recreated (rotated): nobody waits, so refresh here.
        else if (granted) AppModel.scope.launch { AppModel.refreshAll(reloadConfig = true) }
    }

    /**
     * Shows the system's permission dialog and waits for the answer (false when Android shows
     * none). The dialog is launched only while the activity is resumed: asked from a connection
     * that fails during start-up, it waits until the app is really in front. `onLaunched` runs
     * once it has been launched.
     */
    suspend fun requestPermission(permission: String, onLaunched: () -> Unit = {}): Boolean {
        permissionResult?.complete(false)
        val result = CompletableDeferred<Boolean>()
        try {
            lifecycle.withResumed {
                permissionResult = result
                permissionLauncher.launch(permission)
                onLaunched()
            }
        } catch (e: androidx.lifecycle.LifecycleDestroyedException) {
            return false
        }
        return result.await()
    }

    /**
     * Esc goes back on every screen, as Back does: it leaves full screen, closes a panel, or goes
     * to the screen before. Not every keyboard layout turns Esc into Back by itself. On a first
     * screen, with nothing to go back to, it does nothing rather than leave the app. A keyboard
     * app that is composing a word sees the key first and keeps it.
     */
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (event.keyCode == KeyEvent.KEYCODE_ESCAPE && event.hasNoModifiers()) {
            val back = onBackPressedDispatcher
            if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0 && back.hasEnabledCallbacks()) back.onBackPressed()
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun onPause() {
        OidcBrowser.onActivityPaused()
        super.onPause()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        intent.data?.let { if (!OidcBrowser.handleCallback(it)) pendingUri = it }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: android.content.res.Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        nl.wiebenieuwenhuis.tender.ui.AppChrome.pip = isInPictureInPictureMode
    }

    /** Leaving the app while a camera plays: on into picture in picture (Android 12 and later do this themselves). */
    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        val params = nl.wiebenieuwenhuis.tender.ui.AppChrome.pipParams ?: return
        if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.S) runCatching { enterPictureInPictureMode(params) }
    }

    override fun onDestroy() {
        ProcessLifecycleOwner.get().lifecycle.removeObserver(foreground)
        permissionResult?.complete(false)
        if (current === this) current = null
        super.onDestroy()
    }

    /** Back in the foreground: refresh every server (and reopen their feeds); in the background: close the feeds. */
    private val foreground = object : DefaultLifecycleObserver {
        private var started = false
        override fun onStart(owner: LifecycleOwner) {
            AppLock.foreground()
            Format.refreshClock()
            // Back from the app's settings, where local network access may have been switched on.
            current?.let { LocalNetwork.update(it) }
            if (!started) { started = true; return }
            // Back in front: try MSE again where it did not play, as Frigate's dashboard does.
            nl.wiebenieuwenhuis.tender.ui.live.MseFallback.reset()
            AppModel.scope.launch {
                AppModel.refreshAll(reloadConfig = true)
                PushManager.sync()
            }
        }
        override fun onStop(owner: LifecycleOwner) {
            AppLock.background()
            AppModel.stopFeeds()
        }
    }

    companion object {
        /** The running activity, for things that need one (full screen, picture in picture). */
        var current: MainActivity? = null
            private set
    }
}
