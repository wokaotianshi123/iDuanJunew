package com.iduanjunew.app.ui.tv.home

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.key
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.iduanjunew.app.core.hongguo.HGSeries
import com.iduanjunew.app.ui.home.HomeFmt
import com.iduanjunew.app.ui.theme.IdjThemeColors
import com.iduanjunew.app.ui.tv.TvKey
import com.iduanjunew.app.ui.tv.TvKeys
import com.iduanjunew.app.ui.tv.components.TvButton
import com.iduanjunew.app.ui.tv.components.TvIcon
import com.iduanjunew.app.ui.tv.components.TvIconView
import com.iduanjunew.app.ui.tv.components.TvProgressBar
import com.iduanjunew.app.ui.tv.components.TvSkeletonBlock
import com.iduanjunew.app.ui.tv.components.TvTagRow
import com.iduanjunew.app.ui.tv.focus.TvFocusRegistry
import com.iduanjunew.app.ui.tv.focus.tvFocus
import com.iduanjunew.app.ui.tv.theme.TvDimens
import com.iduanjunew.app.ui.tv.tvResumeTarget
import coil.compose.AsyncImage
import kotlinx.coroutines.delay

const val HERO_KEY_DETAIL = "home:hero:detail"
const val HERO_KEY_PLAY = "home:hero:play"
const val HERO_ZONE = "home:hero"
const val HERO_AUTOPLAY_MS = 6_000L
const val HERO_PICKS = 5
internal enum class HeroMotion(val direction: Int) { Auto(0), Previous(-1), Next(1) }

private const val HERO_MOTION_MS = 180
private val HeroTravel = 16.dp
private val HeroPosterHeight = 176.dp
private val HeroInfoHeight = HeroPosterHeight - TvDimens.controlHeight - TvDimens.spaceXs
private const val HERO_SIDE_ROWS = 3
private const val HERO_POSTER_WIDTH_DP = 132
private val HeroShape = RoundedCornerShape(TvDimens.heroRadius)
private val CardBorder = Color.White.copy(alpha = 0.11f)

/** Hero 轮播的按键：第一个按钮按左切上一部（第一部时交还焦点引擎以便进入侧栏），最后一个按钮按右切下一部。 */
fun handleHeroKey(event: androidx.compose.ui.input.key.KeyEvent, state: TvHomeState, registry: TvFocusRegistry, count: Int): Boolean {
    val key = TvKeys.from(event) ?: return false
    if (!TvKeys.isKeyDown(event)) return false
    if (count <= 1) return false
    val current = registry.currentKey
    val isPrevious = key == TvKey.Move(TvKey.Direction.Left) && current == HERO_KEY_DETAIL && state.heroIndex > 0
    val isNext = key == TvKey.Move(TvKey.Direction.Right) && current == HERO_KEY_PLAY
    if (!isPrevious && !isNext) return false
    state.moveHero(count, if (isNext) HeroMotion.Next else HeroMotion.Previous)
    return true
}

/** 6 秒自动轮播：焦点在 Hero 内、页面不可见或有弹层时暂停。 */
@Composable
fun HeroAutoplay(state: TvHomeState, registry: TvFocusRegistry, count: Int, isPaused: Boolean, contentKey: Pair<String?, String?>) {
    val focus = registry.currentKey
    val inHero = focus?.startsWith("$HERO_ZONE:") == true
    LaunchedEffect(contentKey, count, state.heroIndex, inHero, isPaused) {
        if (count <= 1 || inHero || isPaused) return@LaunchedEffect
        delay(HERO_AUTOPLAY_MS)
        state.moveHero(count, HeroMotion.Auto)
    }
}

@Composable
internal fun HomeHeroSkeleton() {
    Row(
        Modifier.fillMaxWidth().padding(top = TvDimens.spaceLg)
            .background(IdjThemeColors.surface, HeroShape).padding(TvDimens.spaceLg),
        horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceXl),
    ) {
        TvSkeletonBlock(Modifier.width(HERO_POSTER_WIDTH_DP.dp).height(HeroPosterHeight), TvDimens.posterRadius)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(TvDimens.spaceSm)) {
            TvSkeletonBlock(Modifier.width(TvDimens.shelfMoreWidth).height(TvDimens.spaceMd))
            TvSkeletonBlock(Modifier.width(TvDimens.wideCardWidth).height(TvDimens.spaceXxl))
            TvSkeletonBlock(Modifier.width(TvDimens.posterWidth).height(TvDimens.spaceLg))
        }
    }
}

/** Hero 行：影片海报、信息和速览切换；双按钮始终留在同一布局与焦点树。 */
@Composable
internal fun TvHomeHero(picks: List<HGSeries>, index: Int, motion: HeroMotion, contentKey: Pair<String, String>, boardTitle: String, navUpKey: String, onOpen: (String) -> Unit, onPlay: (String, Int) -> Unit) {
    val activeIndex = index.coerceIn(0, picks.lastIndex)
    val show = picks[activeIndex]
    val resume = tvResumeTarget(show.seriesId, show.episodeCount)
    val slides = picks.mapIndexed { i, item -> HeroSlide(item, i, boardTitle) }
    val slide = slides[activeIndex]
    Row(Modifier.fillMaxWidth().padding(top = TvDimens.spaceLg), horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceLg)) {
        Row(
            Modifier.weight(16f).clip(HeroShape).background(Brush.horizontalGradient(listOf(Color.Black.copy(alpha = 0.32f), Color.Black.copy(alpha = 0.62f))), HeroShape)
                .border(1.dp, CardBorder, HeroShape).padding(TvDimens.spaceLg),
            horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceXl),
        ) {
            HeroSwitch(contentKey, slide, HeroSlide::index, motion, Modifier.width(HERO_POSTER_WIDTH_DP.dp)) { HeroPoster(it.show) }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(TvDimens.spaceXs)) {
                // Keep the title and details in sync with the active action targets immediately.
                Column(Modifier.fillMaxWidth().heightIn(min = HeroInfoHeight), verticalArrangement = Arrangement.spacedBy(TvDimens.spaceXs)) {
                    HeroInfo(show, activeIndex, boardTitle)
                }
                HeroActions(show, resume, navUpKey, onOpen, onPlay)
            }
        }
        if (picks.size > 1) HeroSwitch(contentKey, HeroPreview(slides, activeIndex), HeroPreview::index, motion, Modifier.weight(9f)) {
            HeroSide(it.slides.map(HeroSlide::show), it.index, it.slides[it.index].boardTitle, Modifier.fillMaxWidth())
        }
    }
}

private data class HeroSlide(val show: HGSeries, val index: Int, val boardTitle: String)
private data class HeroPreview(val slides: List<HeroSlide>, val index: Int)

@Composable
private fun <T> HeroSwitch(contentKey: Any, target: T, indexOf: (T) -> Int, motion: HeroMotion, modifier: Modifier, content: @Composable (T) -> Unit) = key(contentKey) {
    if (android.os.Build.VERSION.SDK_INT <= android.os.Build.VERSION_CODES.M) {
        Box(modifier) { content(target) }
    } else {
    val travel = with(LocalDensity.current) { HeroTravel.roundToPx() } * motion.direction
    AnimatedContent(
        targetState = target,
        contentKey = indexOf,
        modifier = modifier.clipToBounds(),
        transitionSpec = {
            val enter = fadeIn(tween(HERO_MOTION_MS))
            val exit = fadeOut(tween(HERO_MOTION_MS))
            if (travel == 0) (enter togetherWith exit).using(null)
            else ((enter + slideInHorizontally(tween(HERO_MOTION_MS)) { travel }) togetherWith
                (exit + slideOutHorizontally(tween(HERO_MOTION_MS)) { -travel })).using(null)
        },
        label = "Hero content",
    ) { item ->
        // Keep outgoing text out of accessibility; these layers never contain controls.
        Box(if (item == target) Modifier else Modifier.clearAndSetSemantics {}) { content(item) }
    }
    }
}

@Composable
private fun HeroPoster(show: HGSeries) {
    Box(Modifier.width(HERO_POSTER_WIDTH_DP.dp).aspectRatio(3f / 4f).clip(RoundedCornerShape(TvDimens.posterRadius)).background(IdjThemeColors.elevated)) {
        HeroArtwork(show)
    }
}

@Composable
private fun HeroArtwork(show: HGSeries) {
    val candidates = (listOf(show.cover) + com.iduanjunew.app.data.Catalog.knownCovers(show.seriesId) +
        com.iduanjunew.app.data.Catalog.peekCover(show.seriesId)).filter { it.isNotBlank() }.distinct()
    val index = androidx.compose.runtime.remember(show.seriesId, candidates) { androidx.compose.runtime.mutableIntStateOf(0) }
    val attempted = index.intValue
    val cover = candidates.getOrNull(attempted)
    if (cover == null) com.iduanjunew.app.ui.tv.components.TvPosterPlaceholder(show.title)
    else AsyncImage(cover, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop,
        onError = { if (index.intValue == attempted) index.intValue++ })
}

/** 「榜名 · TOP n」小标题、剧名、标签与两行信息。 */
@Composable
private fun HeroInfo(show: HGSeries, index: Int, boardTitle: String) {
    val c = IdjThemeColors
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceXs)) {
        HomeSparkle(c.accentWarm)
        Text("$boardTitle · TOP ${index + 1}", color = c.accentWarm, fontSize = TvDimens.textMeta, fontWeight = FontWeight.ExtraBold)
    }
    Text(show.title, color = c.text, fontSize = TvDimens.textHero, fontWeight = FontWeight.ExtraBold, maxLines = 2)
    TvTagRow(show.tags)
    Text(HomeFmt.metaLine(show), color = c.text.copy(alpha = 0.74f), fontSize = TvDimens.textMeta, maxLines = 1)
    Text(listOfNotNull(show.tags.firstOrNull(), HomeFmt.progress(show)).joinToString(" · "), color = c.text.copy(alpha = 0.74f), fontSize = TvDimens.textMeta, maxLines = 1)
}

/** 双按钮：查看详情 + 播放（三态文案，有进度时嵌一条进度条）；上移固定回到选中的子榜。 */
@Composable
private fun HeroActions(show: HGSeries, resume: com.iduanjunew.app.ui.tv.TvResumeTarget, navUpKey: String, onOpen: (String) -> Unit, onPlay: (String, Int) -> Unit) {
    val sid = show.seriesId
    val focus = tvFocus(key = HERO_KEY_PLAY, onClick = { onPlay(sid, resume.episode) }, shape = RoundedCornerShape(50), zone = HERO_ZONE, nav = mapOf(TvKey.Direction.Up to navUpKey))
    val accent = Brush.horizontalGradient(listOf(IdjThemeColors.accent, Color(0xFFA8DF28)))
    Row(horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceMd), verticalAlignment = Alignment.CenterVertically) {
        TvButton(key = HERO_KEY_DETAIL, text = "查看详情", onClick = { onOpen(sid) }, zone = HERO_ZONE, nav = mapOf(TvKey.Direction.Up to navUpKey))
        Row(
            focus.modifier.height(TvDimens.controlHeight).widthIn(min = 168.dp).background(accent, RoundedCornerShape(50)).padding(horizontal = TvDimens.spaceXl),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceSm),
        ) {
            TvIconView(TvIcon.Play, tint = IdjThemeColors.onAccent, size = 18.dp)
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(resume.label, color = IdjThemeColors.onAccent, fontSize = TvDimens.textBody, fontWeight = FontWeight.SemiBold)
                if (resume.progress != null) TvProgressBar(resume.progress?.fraction ?: 0f, Modifier.width(96.dp))
            }
        }
    }
}

/** 「热播速览」：当前之后的几部，顺序与按右键切换的顺序一致。 */
@Composable
private fun HeroSide(picks: List<HGSeries>, index: Int, boardTitle: String, modifier: Modifier) {
    val c = IdjThemeColors
    val rows = minOf(HERO_SIDE_ROWS, picks.size - 1)
    val upcoming = List(rows) { offset -> picks[(index + offset + 1) % picks.size] }
    Column(
        modifier.clip(HeroShape).background(Color.White.copy(alpha = 0.055f), HeroShape).border(1.dp, CardBorder, HeroShape).padding(TvDimens.spaceLg),
        verticalArrangement = Arrangement.spacedBy(TvDimens.spaceSm),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceSm)) {
            Text("热播速览", color = c.text, fontSize = TvDimens.textBody, fontWeight = FontWeight.Bold)
            Text(boardTitle, color = c.secondary, fontSize = TvDimens.textSmall)
            Spacer(Modifier.weight(1f))
            Text("左右键切换", color = c.secondary, fontSize = TvDimens.textSmall)
        }
        upcoming.forEachIndexed { offset, show -> HeroSideRow(show, (index + offset + 1) % picks.size + 1) }
    }
}

@Composable
private fun HeroSideRow(show: HGSeries, rank: Int) {
    val c = IdjThemeColors
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(TvDimens.spaceMd)) {
        Box(Modifier.size(29.dp, 38.dp).clip(RoundedCornerShape(TvDimens.tagRadius)).background(c.elevated)) {
            HeroArtwork(show)
        }
        Text(rank.toString(), color = c.accent, fontSize = TvDimens.textMeta, fontWeight = FontWeight.ExtraBold, modifier = Modifier.width(14.dp))
        Column {
            Text(show.title, color = c.text, fontSize = TvDimens.textMeta, fontWeight = FontWeight.SemiBold, maxLines = 1)
            Text(HomeFmt.meta(show), color = c.secondary, fontSize = TvDimens.textSmall, maxLines = 1)
        }
    }
}
