package com.iduanjunew.app.core.compat

import com.iduanjunew.app.core.plugin.DomainPolicy
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 兼容源提取出的 hosts 必须能放行**运行期才出现的**播放 CDN 子域。
 *
 * 这是「分类能显示、详情有分集、一集都播不了」的最后一道墙：
 *
 * 1. 官方免费短剧的播放地址来自 `v95-aw-reading-video.qznovelvod.com` 这类
 *    **随机前缀 CDN 子域**，脚本里只有裸 `qznovelvod.com` 字面量；
 * 2. `CompatHosts.hostsInText` 提取到的是精确 `qznovelvod.com`；
 * 3. 必须经 `expandToRules` 补出 `*.qznovelvod.com` 才能匹配子域；
 * 4. `DomainRule.matches` 对精确规则的判定是 `h == suffix`，
 *    **不匹配子域** —— 少了通配规则，`PluginHost.check()` 就抛
 *    「域名未授权」，源的 `readable()` 健康检查 catch 到后报 `MEDIA_NETWORK`。
 *
 * 桌面端 `compat/hosts.rs::expand_to_rules` 有这一步，Android 的
 * `CompatHosts.expandToRules` 也有 —— 这个测试钉住它别被绕过。
 */
class CompatHostsPlaybackCdnTest {

    /** 官方源里真实出现的字面量（`meta.hosts` 是我补的，脚本里另有这些）。 */
    private val officialScript = """
        const BASE_URL = "https://hongguoduanju.com";
        const APP_API_BASE = "https://api5-normal-sinfonlineb.fqnovel.com";
        const hosts = ["hongguoduanju.com","fqnovel.com","snssdk.com","qznovelvod.com","byteimg.com"];
    """.trimIndent()

    @Test
    fun playbackCdnSubdomainIsAllowedAfterExpansion() {
        val exact = CompatHosts.hostsInText(officialScript)
        assertTrue("没提取到 qznovelvod.com：$exact", exact.contains("qznovelvod.com"))

        val rules = CompatHosts.expandToRules(exact)
        assertTrue("没补出 *.qznovelvod.com 通配：$rules", rules.contains("*.qznovelvod.com"))

        val policy = DomainPolicy(rules)
        // 真实播放地址的 host 形态：随机前缀 + qznovelvod.com
        assertTrue(
            "播放 CDN 子域未被放行：v95-aw-reading-video.qznovelvod.com",
            policy.allows("v95-aw-reading-video.qznovelvod.com"),
        )
        assertTrue(policy.allows("v5-se-gddgtc-reading-video.qznovelvod.com"))
        assertTrue(policy.allows("qznovelvod.com"))
    }

    /** 精确规则单独用（不 expand）时，子域必须**不**放行 —— 证明 expand 是必需的。 */
    @Test
    fun exactRuleAloneDoesNotCoverSubdomain() {
        val policy = DomainPolicy(listOf("qznovelvod.com"))
        assertTrue(!policy.allows("v95-aw-reading-video.qznovelvod.com"))
        assertTrue(policy.allows("qznovelvod.com"))
    }

    /** 红果显季同源同 CDN，一并钉住。 */
    @Test
    fun redguoPlaybackCdnIsAllowed() {
        val script = """
            var MEDIA_HOSTS = ["hongguoduanju.com","fqnovel.com","qznovelvod.com"];
        """.trimIndent()
        val rules = CompatHosts.expandToRules(CompatHosts.hostsInText(script))
        val policy = DomainPolicy(rules)
        assertTrue(policy.allows("v5-se-ex-mc-reading-video.qznovelvod.com"))
    }

    /** 不该放行的仍然拦住（防止通配写太宽）。 */
    @Test
    fun unrelatedHostsStillBlocked() {
        val policy = DomainPolicy(CompatHosts.expandToRules(listOf("qznovelvod.com")))
        assertTrue(!policy.allows("evil.example.net"))
        assertTrue(!policy.allows("qznovelvod.com.evil.net"))
    }
}
