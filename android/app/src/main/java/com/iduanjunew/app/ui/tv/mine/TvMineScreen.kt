package com.iduanjunew.app.ui.tv.mine

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.iduanjunew.app.BuildConfig
import com.iduanjunew.app.IdjApp
import com.iduanjunew.app.data.WatchProgress
import com.iduanjunew.app.ui.theme.IdjThemeColors
import com.iduanjunew.app.ui.tv.TvRoutes
import com.iduanjunew.app.ui.tv.components.TvContinueCard
import com.iduanjunew.app.ui.tv.components.TvIcon
import com.iduanjunew.app.ui.tv.components.TvListRow
import com.iduanjunew.app.ui.tv.components.TvListGroup
import com.iduanjunew.app.ui.tv.components.TvPosterCard
import com.iduanjunew.app.ui.tv.components.TvShelf
import com.iduanjunew.app.ui.tv.components.TvShelfMoreTile
import com.iduanjunew.app.ui.tv.components.TvTag
import com.iduanjunew.app.ui.tv.components.TvToggleSwitch
import com.iduanjunew.app.ui.tv.focus.LocalTvNavigate
import com.iduanjunew.app.ui.tv.focus.LocalTvToast
import com.iduanjunew.app.ui.tv.focus.TvPage
import com.iduanjunew.app.ui.tv.focus.TvPageShell
import com.iduanjunew.app.ui.tv.home.HomeShelfTitle
import com.iduanjunew.app.ui.tv.source.TvSourceRepo
import com.iduanjunew.app.ui.tv.theme.TvDimens
import kotlinx.coroutines.launch

private const val CONTINUE_LIMIT = 10
private const val FAVORITES_LIMIT = 6
private val CardBg = Color.White.copy(alpha = 0.055f)

/** 「我的」一级 Tab：账号卡、继续观看、我的收藏、功能分组（原型 mine.js）。 */
@Composable
fun TvMineScreen() {
    val navigate = LocalTvNavigate.current
    val toast = LocalTvToast.current
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    val backup = rememberMineBackupActions()
    TvPage(routeKey = TvRoutes.MINE, initialFocus = { initialMineKey() }) { memory ->
        val continueScroll = com.iduanjunew.app.ui.tv.focus.TvMemory.stateOf(memory, "shelf-scroll:continue") { androidx.compose.foundation.ScrollState(0) }
        val favoritesScroll = com.iduanjunew.app.ui.tv.focus.TvMemory.stateOf(memory, "shelf-scroll:favorites") { androidx.compose.foundation.ScrollState(0) }
        TvPageShell {
            AccountCard()
            ContinueShelf(continueScroll, onAll = { navigate(TvRoutes.HISTORY) }, onPlay = { navigate(com.iduanjunew.app.ui.Routes.resume(it)) })
            FavoritesShelf(favoritesScroll, onOpen = { navigate(TvRoutes.FAVORITES) })
            MineGroups(mineActions(navigate, scope, toast), backup)
            Text(FOOTNOTE + " i短剧 " + BuildConfig.VERSION_NAME, color = IdjThemeColors.secondary, fontSize = TvDimens.textSmall, modifier = Modifier.padding(top = TvDimens.spaceXl))
        }
    }
}

/** 首次进入：有观看记录落在第一张继续观看卡，其次第一部收藏，最后「全部」卡片。 */
private fun initialMineKey(): String {
    val lib = IdjApp.instance.library
    lib.continueWatching.firstOrNull { TvSourceRepo.isShowVisible(it.seriesId) }?.let { return "mine:continue:${it.seriesId}" }
    visibleTvFavorites(lib).firstOrNull()?.let { return "mine:fav:${it.seriesId}" }
    return "mine:fav:all"
}

/** 顶部账号卡：品牌圆标 + 名称 + 本机数据概览，只展示不聚焦。 */
@Composable
private fun AccountCard() {
    val c = IdjThemeColors
    val lib = IdjApp.instance.library
    val plugins = IdjApp.instance.plugins.plugins
    val enabled = plugins.count { it.enabled && (it.type == "video" || it.type == "shortdrama") }
    Row(Modifier.fillMaxWidth().background(CardBg, androidx.compose.foundation.shape.RoundedCornerShape(TvDimens.cardRadius)).padding(horizontal = TvDimens.spaceXl, vertical = TvDimens.spaceLg), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceLg)) {
        Box(Modifier.size(40.dp).background(Brush.horizontalGradient(listOf(c.accent, Color(0xFFA8DF28))), CircleShape), contentAlignment = Alignment.Center) {
            Text("i", color = c.onAccent, fontSize = TvDimens.textTitle, fontWeight = FontWeight.ExtraBold)
        }
        Column(Modifier.weight(1f)) {
            Text("i短剧", color = c.text, fontSize = TvDimens.textTitle, fontWeight = FontWeight.ExtraBold)
            Text("本机数据 · 可通过 WebDAV 与手机多端同步", color = c.secondary, fontSize = TvDimens.textMeta)
        }
        AccountStat(lib.history.size.toString(), "观看记录")
        AccountStat(lib.favorites.size.toString(), "收藏")
        AccountStat("$enabled/${plugins.size}", "已启用片源")
    }
}

@Composable
private fun AccountStat(value: String, label: String) {
    Column(horizontalAlignment = Alignment.End, modifier = Modifier.padding(horizontal = TvDimens.spaceXl)) {
        Text(value, color = IdjThemeColors.text, fontSize = 18.sp, fontWeight = FontWeight.ExtraBold)
        Text(label, color = IdjThemeColors.secondary, fontSize = TvDimens.textSmall)
    }
}

@Composable
private fun ContinueShelf(scroll: androidx.compose.foundation.ScrollState, onAll: () -> Unit, onPlay: (WatchProgress) -> Unit) {
    val records = IdjApp.instance.library.continueWatching.filter { TvSourceRepo.isShowVisible(it.seriesId) }.take(CONTINUE_LIMIT)
    if (records.isEmpty()) return
    HomeShelfTitle("继续观看")
    TvShelf("继续观看", scroll, Modifier.padding(top = TvDimens.spaceSm), action = Triple("全部", "mine:continue:all", onAll), actionHeight = TvDimens.wideCardWidth * 9f / 16f) {
        records.forEach { p -> TvContinueCard(p, key = "mine:continue:${p.seriesId}", onClick = { onPlay(p) }) }
    }
}

/** 原版 favoritesBlock：前 6 部 +「管理 · 全部 N」；没有收藏时给出提示。 */
@Composable
private fun FavoritesShelf(scroll: androidx.compose.foundation.ScrollState, onOpen: () -> Unit) {
    val lib = IdjApp.instance.library
    val shows = visibleTvFavorites(lib)
    val host = com.iduanjunew.app.ui.tv.components.LocalTvOverlayHost.current
    val navigate = LocalTvNavigate.current
    val toast = LocalTvToast.current
    var focusTarget by remember { mutableStateOf<String?>(null) }
    var deletion by remember { mutableStateOf(0) }
    LibraryFocusAfterChange(focusTarget) { focusTarget = null }
    HomeShelfTitle("我的收藏")
    val actionLabel = if (shows.isEmpty()) "全部 0" else "管理 · 全部 ${shows.size}"
    TvShelf("我的收藏", scroll, Modifier.padding(top = TvDimens.spaceSm)) {
        if (shows.isEmpty()) {
            LibraryEmptyFade(deletion) {
                TvTag("在详情页或播放页按 ♥ 收藏，喜欢的剧会出现在这里", Modifier.padding(TvDimens.spaceMd))
            }
        }
        val shelfShows = shows.take(FAVORITES_LIMIT)
        shelfShows.forEach { show ->
            val sid = show.seriesId
            key(sid) {
                LibraryDeletionItem(deletion) {
                    TvPosterCard(show, key = "mine:fav:$sid", onClick = {
                        openTvFavoriteMenu(host, navigate, show) {
                            val neighbor = neighborKey(shelfShows.map { it.seriesId }, sid)
                            lib.removeFavorite(sid)
                            deletion++
                            toast.show("已移出收藏")
                            focusTarget = neighbor?.let { "mine:fav:$it" } ?: "mine:fav:all"
                        }
                    })
                }
            }
        }
        LibraryDeletionItem(deletion) { TvShelfMoreTile("mine:fav:all", actionLabel, onOpen) }
    }
}

/** 「我的」页各入口的动作，避免分组组件参数过多。 */
private class MineActions(
    val onHistory: () -> Unit,
    val onFavorites: () -> Unit,
    val onSources: () -> Unit,
    val onUpdate: () -> Unit,
    val onToggleAutoUpdate: () -> Unit,
    val onUpdateMirror: () -> Unit,
    val onSwitchMobile: () -> Unit,
    val onWebdav: () -> Unit,
)

@Composable
private fun mineActions(navigate: (String) -> Unit, scope: kotlinx.coroutines.CoroutineScope, toast: com.iduanjunew.app.ui.tv.focus.TvToast): MineActions {
    val ctx = androidx.compose.ui.platform.LocalContext.current
    val host = com.iduanjunew.app.ui.tv.components.LocalTvOverlayHost.current
    val up = IdjApp.instance.updater
    val onUpdate: () -> Unit = { scope.launch { up.manualCheck()?.let(toast::show) } }
    val onToggleAutoUpdate: () -> Unit = {
        val next = !up.autoCheckEnabled
        up.updateAutoCheckEnabled(next)
        toast.show(if (next) "已开启自动检测更新" else "已关闭自动检测更新")
    }
    val onUpdateMirror: () -> Unit = {
        com.iduanjunew.app.ui.tv.components.openTextEntry(
            host,
            com.iduanjunew.app.ui.tv.components.TvTextEntrySpec(
                title = "更新加速镜像（留空直连 GitHub）",
                value = up.mirrorPrefix,
                placeholder = "https://gh-proxy.com/",
                snippets = com.iduanjunew.app.core.update.AppRelease.MIRROR_PRESETS,
            ) { next ->
                val err = up.setMirrorPrefix(next)
                toast.show(err ?: if (up.mirrorPrefix.isEmpty()) "已恢复直连 GitHub 更新" else "已保存镜像：${up.mirrorLabel}")
            },
        )
    }
    return MineActions(
        onHistory = { navigate(TvRoutes.HISTORY) },
        onFavorites = { navigate(TvRoutes.FAVORITES) },
        onSources = { navigate(TvRoutes.SOURCES) },
        onUpdate = onUpdate,
        onToggleAutoUpdate = onToggleAutoUpdate,
        onUpdateMirror = onUpdateMirror,
        onSwitchMobile = { com.iduanjunew.app.ui.tv.TvModePrefs.switchToMobileUi(ctx) },
        onWebdav = { navigate(TvRoutes.SYNC) },
    )
}

/** 原版分组卡：资料库 / 片源与更新 / 数据备份与迁移，两列排布。 */
@Composable
private fun MineGroups(actions: MineActions, backup: MineBackupActions) {
    val lib = IdjApp.instance.library
    Row(Modifier.fillMaxWidth().padding(top = TvDimens.spaceLg), horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceLg)) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(TvDimens.spaceLg)) {
            LibraryGroup(lib, actions)
            SourcesUpdateGroup(actions)
        }
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(TvDimens.spaceLg)) { BackupGroup(actions, backup) }
    }
}

@Composable
private fun LibraryGroup(lib: com.iduanjunew.app.data.LibraryStore, actions: MineActions) {
    MineGroup("资料库") {
        TvListRow("mine:row:history", "观看历史", actions.onHistory, icon = TvIcon.History, subtitle = "续看进度可通过 WebDAV 多端同步", trailing = { CountTrailing(lib.history.size) })
        TvListRow("mine:row:favorites", "我的收藏", actions.onFavorites, icon = TvIcon.HeartOutline, subtitle = "播放、查看详情或移出收藏", trailing = { CountTrailing(lib.favorites.size) })
    }
}

@Composable
private fun SourcesUpdateGroup(actions: MineActions) {
    MineGroup("片源与更新") {
        TvListRow("mine:row:sources", "片源管理", actions.onSources, icon = TvIcon.Extension, subtitle = "开关片源、扫码或输入网址添加订阅", trailing = { CountTrailing(IdjApp.instance.plugins.plugins.size, suffix = " 个片源") })
        TvListRow("mine:row:update", "检查更新", actions.onUpdate, icon = TvIcon.Refresh, subtitle = "当前版本", trailing = { TextTrailing(BuildConfig.VERSION_NAME) })
        TvListRow("mine:row:auto-update", "自动检测更新", actions.onToggleAutoUpdate, icon = TvIcon.Refresh, subtitle = "启动时自动检查 GitHub 新版本", trailing = { TvToggleSwitch(IdjApp.instance.updater.autoCheckEnabled) })
        TvListRow("mine:row:update-mirror", "更新加速镜像", actions.onUpdateMirror, icon = TvIcon.CloudUpload, subtitle = "国内更新可填 https://gh-proxy.com/（强制 SHA-256 校验）", trailing = { TextTrailing(IdjApp.instance.updater.mirrorLabel) })
        TvListRow("mine:row:mobile-ui", "切换为触屏手机界面", actions.onSwitchMobile, icon = TvIcon.Grid, subtitle = "返回常规竖屏触控模式")
    }
}

@Composable
private fun BackupGroup(actions: MineActions, backup: MineBackupActions) {
    MineGroup("数据备份与迁移") {
        TvListRow("mine:row:webdav", "WebDAV 多端同步", actions.onWebdav, icon = TvIcon.CloudUpload, subtitle = "iOS / Android 双向合并进度、收藏与已装插件", trailing = { TextTrailing(IdjApp.instance.webdav.statusBadge ?: "未配置") })
        TvListRow("mine:row:export", "导出完整备份（.idjbackup）", backup.export, icon = TvIcon.File, subtitle = "打包观看进度、收藏与删除记录")
        TvListRow("mine:row:restore", "从备份文件恢复", backup.restore, icon = TvIcon.Restore, subtitle = "智能合并导入，不覆盖本机更新的观看进度")
    }
}

@Composable
private fun MineGroup(title: String, content: @Composable () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(TvDimens.spaceSm)) {
        Text(title, color = IdjThemeColors.secondary, fontSize = TvDimens.textMeta, fontWeight = FontWeight.SemiBold, modifier = Modifier.padding(start = TvDimens.spaceXs))
        TvListGroup { content() }
    }
}

@Composable
private fun CountTrailing(count: Int, suffix: String = "") = TextTrailing(if (count > 0) "$count$suffix" else "")

@Composable
private fun TextTrailing(text: String) {
    Row(horizontalArrangement = Arrangement.spacedBy(2.dp)) {
        if (text.isNotEmpty()) Text(text, color = IdjThemeColors.secondary, fontSize = TvDimens.textMeta)
        com.iduanjunew.app.ui.tv.components.TvIconView(TvIcon.ChevronRight, tint = IdjThemeColors.secondary)
    }
}

private const val FOOTNOTE = "所有数据由本机直连上游；观看记录和收藏保存在本机。"
