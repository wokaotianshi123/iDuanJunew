package com.iduanjunew.app

import android.content.res.Configuration
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.Surface
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import com.iduanjunew.app.ui.RootScreen
import com.iduanjunew.app.ui.theme.IdjTheme
import com.iduanjunew.app.ui.theme.IdjThemeColors

object PipHost {
    val isInPip = mutableStateOf(false)
    var onUserLeaveHint: (() -> Unit)? = null
}

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (com.iduanjunew.app.ui.tv.TvModePrefs.shouldRedirectToTv(this, intent)) {
            com.iduanjunew.app.ui.tv.TvModePrefs.openTvActivity(this)
            return
        }
        enableEdgeToEdge()
        val defaultOrientation = com.iduanjunew.app.ui.player.defaultAppOrientation(this)
        if (requestedOrientation != defaultOrientation) runCatching { requestedOrientation = defaultOrientation }
        if(BuildConfig.DEBUG) {
            com.iduanjunew.app.ui.UiEvidence.keepChrome=intent?.getBooleanExtra("qaKeepChrome",false) ?: false
            com.iduanjunew.app.ui.UiEvidence.page=intent?.getStringExtra("qaPage").orEmpty()
            if(com.iduanjunew.app.ui.UiEvidence.page=="novel")com.iduanjunew.app.ui.home.HomeJump.label="小说"
            com.iduanjunew.app.ui.UiEvidence.panel=intent?.getStringExtra("qaPanel")
            com.iduanjunew.app.ui.UiEvidence.scroll=intent?.getBooleanExtra("qaScroll",false) ?: false
            com.iduanjunew.app.ui.UiEvidence.landscape=intent?.getBooleanExtra("qaLandscape",false) ?: false
            com.iduanjunew.app.ui.UiEvidence.switchEpisode=intent?.getBooleanExtra("qaSwitch",false) ?: false
        }
        com.iduanjunew.app.ui.components.GlassRenderSafety.beginStartupRenderProbe()
        setContent {
            IdjTheme {
                Surface(Modifier.fillMaxSize(), color = IdjThemeColors.bg) {
                    RootScreen(initialRoute = intent?.getStringExtra("route"))
                }
            }
        }
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        PipHost.onUserLeaveHint?.invoke()
    }

    override fun onStop() {
        super.onStop()
        com.iduanjunew.app.ui.components.GlassRenderSafety.cancelPendingStartupProbe()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (!com.iduanjunew.app.ui.player.isPlayerWindowActive()) {
            val want = com.iduanjunew.app.ui.player.defaultAppOrientation(newConfig.smallestScreenWidthDp)
            if (requestedOrientation != want) runCatching { requestedOrientation = want }
        }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        PipHost.isInPip.value = isInPictureInPictureMode
    }
}
