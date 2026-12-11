package com.iduanjunew.app.ui.tv.focus

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.iduanjunew.app.ui.tv.theme.TvDimens

/** 是否在一级 Tab 根页面（侧栏可见）；决定页面左侧留白。 */
val LocalTvAtTabRoot = staticCompositionLocalOf { true }

/** 页面间跳转的统一入口（原型 Actions）：传入完整路由字符串。 */
val LocalTvNavigate = staticCompositionLocalOf<(String) -> Unit> { {} }

private val TabStartPadding = 18.dp
private val PageStartPadding = 48.dp
private const val SCROLL_KEY = "scroll"

/**
 * 可纵向滚动的页面骨架：安全区左右 48dp（Tab 根页给侧栏留出 96dp）、上下 27dp；滚动位置按页面记忆。
 */
@Composable
fun TvPageShell(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    val atTabRoot = LocalTvAtTabRoot.current
    val memory = LocalTvPageMemory.current
    val scroll: ScrollState = TvMemory.stateOf(memory, SCROLL_KEY) { ScrollState(0) }
    val start = if (atTabRoot) TabStartPadding else PageStartPadding
    Column(
        modifier.fillMaxSize().verticalScroll(scroll).padding(start = start, end = TvDimens.safeX, top = TvDimens.safeY, bottom = TvDimens.pageBottom),
        content = content,
    )
}
