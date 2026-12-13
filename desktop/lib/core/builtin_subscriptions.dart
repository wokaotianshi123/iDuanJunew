import 'package:flutter/foundation.dart' show immutable;

/// 内置推荐订阅：导入界面上点一下就直连导入，不用手动粘地址。
///
/// 五个地址都是**实测可用**的固定来源（2026-12-13 逐个 curl 验过：
/// 全部 200，非空），所以可以硬编码；上游改名/删文件时只改这里一处。
///
/// 每个条目带 `kind`，只用于界面上的小标签与提示文案——真正的路由仍然由
/// 兼容层 `compat.import` 按内容判定（`pySubscription` / `jsSubscription` /
/// `xbpqBatch` / `moduleIndex`），不在前端猜格式。
@immutable
class BuiltinSubscription {
  /// 显示名（中文短名，按钮上直接用）。
  final String label;

  /// 类型标签，界面上显示为小徽标。
  final String kind;

  /// 订阅地址。
  final String url;

  /// 一句话说明，鼠标悬停/副标题用。
  final String hint;

  const BuiltinSubscription({
    required this.label,
    required this.kind,
    required this.url,
    required this.hint,
  });
}

/// GitHub 原始文件的国内加速前缀。五个内置地址共用它——换镜像时把下面
/// 每一条 `url:` 里的这个前缀一起替换即可（`const` 列表没法调函数拼，
/// 所以地址写成字面量，但前缀统一在这一行注明）。
const String kGithubRawMirror = 'https://ghproxy.net/';

const List<BuiltinSubscription> kBuiltinSubscriptions = [
  BuiltinSubscription(
    label: '小果 py 源',
    kind: 'py 订阅',
    // 目录里是 144 条 `{"url":".\\xxx.py"}`，相对路径要按订阅自己的目录拼。
    url: 'https://ghproxy.net/https://raw.githubusercontent.com/'
        'wokaotianshi123/config/refs/heads/main/xiaoguopy/xiaoguo.json',
    hint: '144 个 python 源（小果 py 全集）',
  ),
  BuiltinSubscription(
    label: '小果 js 源',
    kind: 'js 订阅',
    // 注意是 `xiaoguo.json`，不是 `xiaoguojs.json`——后者上游 404。
    url: 'https://ghproxy.net/https://raw.githubusercontent.com/'
        'wokaotianshi123/config/refs/heads/main/xiaoguojs/xiaoguo.json',
    hint: '3 个 js 源（官方免费短剧 / 红果显季 / 国产剧网）',
  ),
  BuiltinSubscription(
    label: '网页 XBPQ',
    kind: 'XBPQ',
    // 36 个站，全部带裸规则对象，逐个拆成独立规则源。
    url: 'https://ghproxy.net/https://raw.githubusercontent.com/'
        'wokaotianshi123/wokaotianshi123.github.io/refs/heads/main/hongguo/config.json',
    hint: '36 个网页采集站（XBPQ 规则）',
  ),
  BuiltinSubscription(
    label: '在线模块仓库',
    kind: '模块',
    // `format:1` + `modules[19]`，每条只有 repo/tag/sha256，要自己拼归档包。
    url: 'https://ghproxy.net/https://raw.githubusercontent.com/'
        'guoapp-modules/index/main/index.json',
    hint: '19 个小果模块（笔盒 / a123 / dsd 等）',
  ),
  BuiltinSubscription(
    label: '采集站合集',
    kind: '采集',
    // 68 个苹果 CMS 采集接口，`rule` 全为空——走 maccms_sites，不走侧车。
    url: 'https://ghproxy.net/https://raw.githubusercontent.com/'
        'wokaotianshi123/jgcj/refs/heads/main/hongguo.json',
    hint: '68 个 MacCMS 采集接口',
  ),
];

/// 拼出某个 GitHub 仓库路径的镜像地址。
///
/// 插值必须用 `${…}` 花括号：写成 `'$kGithubRawMirrorhttps://…'` 时 Dart 会把
/// `$kGithubRawMirrorhttps` 当成一个标识符（`$` 后的标识符一直吃到非标识符字符
/// 为止），编译直接报 `Undefined name 'kGithubRawMirrorhttps'`。
/// 曾在 `builtinRawUrl` 里踩过这个坑，导致 Windows release 构建失败。
String builtinRawUrl(String path) =>
    '${kGithubRawMirror}https://raw.githubusercontent.com/$path';
