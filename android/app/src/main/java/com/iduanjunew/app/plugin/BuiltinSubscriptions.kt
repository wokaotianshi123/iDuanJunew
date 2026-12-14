package com.iduanjunew.app.plugin

/**
 * 内置推荐订阅：导入界面上点一下就直连导入，不用手动粘地址。
 *
 * 与 `desktop/lib/core/builtin_subscriptions.dart` 同一份清单（五条，2026-12-13 逐个 curl
 * 验过：全部 200、非空）。上游改名/删文件时**两端一起改**。
 *
 * `kind` 只用于界面上的小标签与提示文案——真正的路由仍由兼容层 `CompatDetect` 按内容判定
 * （`pySubscription` / `jsSubscription` / `xbpqBatch` / `moduleIndex`），不在前端猜格式。
 */
data class BuiltinSubscription(
    /** 显示名（中文短名，按钮上直接用）。 */
    val label: String,
    /** 类型标签，界面上显示为小徽标。 */
    val kind: String,
    /** 订阅地址。 */
    val url: String,
    /** 一句话说明，副标题用。 */
    val hint: String,
)

/** GitHub 原始文件的国内加速前缀。换镜像时改这一处 + 下面每条 url 的前缀。 */
const val GITHUB_RAW_MIRROR = "https://ghproxy.net/"

private const val RAW = "https://raw.githubusercontent.com/"

/** 拼出某个 GitHub 仓库路径的镜像地址。 */
fun builtinRawUrl(path: String): String = GITHUB_RAW_MIRROR + RAW + path

val BUILTIN_SUBSCRIPTIONS: List<BuiltinSubscription> = listOf(
    BuiltinSubscription(
        label = "小果 py 源",
        kind = "py 订阅",
        // 目录里是 144 条 `{"url":".\\xxx.py"}`，相对路径要按订阅自己的目录拼。
        url = builtinRawUrl("wokaotianshi123/config/refs/heads/main/xiaoguopy/xiaoguo.json"),
        hint = "144 个 python 源（小果 py 全集）",
    ),
    BuiltinSubscription(
        label = "小果 js 源",
        kind = "js 订阅",
        // 注意是 `xiaoguo.json`，不是 `xiaoguojs.json`——后者上游 404。
        url = builtinRawUrl("wokaotianshi123/config/refs/heads/main/xiaoguojs/xiaoguo.json"),
        hint = "3 个 js 源（官方免费短剧 / 红果显季 / 国产剧网）",
    ),
    BuiltinSubscription(
        label = "网页 XBPQ",
        kind = "XBPQ",
        // 36 个站，全部带裸规则对象，逐个拆成独立规则源。
        url = builtinRawUrl("wokaotianshi123/wokaotianshi123.github.io/refs/heads/main/hongguo/config.json"),
        hint = "36 个网页采集站（XBPQ 规则）",
    ),
    BuiltinSubscription(
        label = "在线模块仓库",
        kind = "模块",
        // `format:1` + `modules[19]`，每条只有 repo/tag/sha256，要自己拼归档包。
        url = builtinRawUrl("guoapp-modules/index/main/index.json"),
        hint = "19 个小果模块（笔盒 / a123 / dsd 等）",
    ),
    BuiltinSubscription(
        label = "采集站合集",
        kind = "采集",
        // 68 个苹果 CMS 采集接口，`rule` 全为空——走 maccms_sites，不走规则引擎。
        url = builtinRawUrl("wokaotianshi123/jgcj/refs/heads/main/hongguo.json"),
        hint = "68 个 MacCMS 采集接口",
    ),
)
