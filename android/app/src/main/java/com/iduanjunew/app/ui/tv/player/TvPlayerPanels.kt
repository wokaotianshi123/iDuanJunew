package com.iduanjunew.app.ui.tv.player

import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import com.iduanjunew.app.ui.player.PlayerSession
import com.iduanjunew.app.ui.player.speedText
import com.iduanjunew.app.ui.tv.components.TvMenuOption
import com.iduanjunew.app.ui.tv.components.TvOverlay
import com.iduanjunew.app.ui.tv.components.TvOverlayHost
import com.iduanjunew.app.ui.tv.components.TvOverlaySpec
import com.iduanjunew.app.ui.tv.components.TvOverlayVariant
import com.iduanjunew.app.ui.tv.detail.TvEpisodePicker
import com.iduanjunew.app.ui.tv.detail.defaultPickerState
import com.iduanjunew.app.ui.tv.detail.tvEpisodeLines
import com.iduanjunew.app.ui.tv.theme.TvDimens

/** 原版倍速预设。 */
val PLAYER_SPEEDS = listOf(0.75f, 1f, 1.25f, 1.5f, 2f, 3f)
private const val EPISODE_PREFIX = "player-ep"

/** Open synchronously on OK; the host owns dismissal and focus restoration. */
internal class TvPlayerPanels(private val host: TvOverlayHost, private val session: PlayerSession) {
    private var layer: TvOverlay? = null

    private fun open(spec: TvOverlaySpec) {
        if (!host.isShowing) layer = host.open(spec)
    }

    fun close() {
        layer?.let(host::close)
        layer = null
    }

    fun episodes() {
        val detail = session.detail ?: return
        val current = session.episode?.ep ?: 0
        val lines = tvEpisodeLines(detail)
        val state = mutableStateOf(defaultPickerState(detail, current, session.line?.id))
        open(TvOverlaySpec(
            title = "选集 · 共${session.episodes.size}集", subtitle = detail.title, variant = TvOverlayVariant.Side,
            autofocusKey = "$EPISODE_PREFIX:ep:$current", animateTransitions = false,
        ) {
            TvEpisodePicker(lines, state.value, EPISODE_PREFIX, current, onChange = { state.value = it }, onPick = { line, episode ->
                close()
                session.selectTvEpisode(line.id, episode.ep)
            }, modifier = Modifier.padding(top = TvDimens.spaceMd))
        })
    }

    fun speed() {
        val options = PLAYER_SPEEDS.map { speed ->
            TvMenuOption("speed:$speed", speedText(speed), isSelected = speed == session.speed) { session.applySpeed(speed) }
        }
        open(TvOverlaySpec(
            "倍速", "选 1.0× 即恢复原速", autofocusKey = SPEED_MENU_FOCUS_KEY,
            animateTransitions = false, returnFocusKey = "player:speed",
        ) {
            TvPlayerMenu(SPEED_MENU_FOCUS_KEY, options)
        })
    }

    fun quality() {
        open(TvOverlaySpec(
            "画质与线路", "切换后保持集数与进度", autofocusKey = QUALITY_MENU_FOCUS_KEY,
            animateTransitions = false, returnFocusKey = "player:quality",
        ) {
            androidx.compose.runtime.LaunchedEffect(session.seriesId, session.episode?.ep) {
                if (session.streams.isEmpty()) session.ensureStreams()
            }
            TvPlayerMenu(QUALITY_MENU_FOCUS_KEY, qualityOptions())
        })
    }

    private fun qualityOptions(): List<TvMenuOption> {
        val qualities = session.streams.distinctBy { it.streamId }.map { s ->
            TvMenuOption("quality:${s.streamId}", s.quality ?: "自动", detail = s.quality, isSelected = s.streamId == session.stream?.streamId) {
                session.streams.firstOrNull { it.streamId == s.streamId }?.let(session::selectStream)
            }
        }
        val lines = session.lines.filter { it.episodes.isNotEmpty() }.distinctBy { it.id }.map { line ->
            val selected = line.id == session.line?.id
            TvMenuOption("line:${line.id}", line.name, detail = if (selected) "当前线路" else "${line.episodes.size} 集", isSelected = selected) {
                session.lines.indexOfFirst { it.id == line.id && it.episodes.isNotEmpty() }
                    .takeIf { it >= 0 }?.let(session::selectLine)
            }
        }
        return (qualities + lines).ifEmpty { listOf(TvMenuOption("quality:none", "自动", isSelected = true) {}) }
    }
}
