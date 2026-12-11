/// 统一格式探测：唯一的一份判定实现，三端照这份逻辑移植。
///
/// 判定顺序与阈值见 `docs/guoapp-compat/FORMATS_ZH.md §6`；
/// 回归用例见 `docs/guoapp-compat/fixtures/expected.json`。
library;

import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:typed_data';

import 'compat_zip.dart';

/// 载体：源在磁盘/网络上的具体形态。
enum Carrier {
  moduleZip,
  moduleBundle,
  moduleIndex,
  moduleRepositories,
  moduleManifest,
  moduleScript,
  manifestOnly,
  xbpqRule,
  xbpqBatch,
  xbpqList,
  jsScript,
  jsSubscription,
  jsSubscriptionZip,
  pyScript,
  pySubscription,
  pySubscriptionZip,
  /// HGhubX 源包（`hg.json` / `hghubx-src://` 口令）：manifest + code 装在一个 JSON 里。
  hgxPackage,
  idjPlugin,
  idjSubscription,
  idjBackup,
  idjLegadoSource,
  tvbox,
  m3u,
  urlList,
  unknown,
}

extension CarrierX on Carrier {
  /// 该载体产出哪类源；仓库/订阅本身不是源，归到它将要产出的类型。
  CompatKind get kind {
    switch (this) {
      case Carrier.moduleZip:
      case Carrier.moduleBundle:
      case Carrier.moduleIndex:
      case Carrier.moduleRepositories:
      case Carrier.moduleManifest:
      case Carrier.moduleScript:
      case Carrier.manifestOnly:
        return CompatKind.guoappModule;
      case Carrier.xbpqRule:
      case Carrier.xbpqBatch:
      case Carrier.xbpqList:
        return CompatKind.xbpq;
      case Carrier.jsScript:
      case Carrier.jsSubscription:
      case Carrier.jsSubscriptionZip:
      case Carrier.hgxPackage:
        return CompatKind.js;
      case Carrier.pyScript:
      case Carrier.pySubscription:
      case Carrier.pySubscriptionZip:
        return CompatKind.py;
      case Carrier.idjPlugin:
      case Carrier.idjSubscription:
      case Carrier.idjBackup:
      case Carrier.idjLegadoSource:
      case Carrier.tvbox:
      case Carrier.m3u:
      case Carrier.urlList:
      case Carrier.unknown:
        return CompatKind.none;
    }
  }

  /// 该载体本身就是一个可直接安装的源吗（仓库/订阅要先展开）。
  bool get isDirectSource {
    switch (this) {
      case Carrier.moduleZip:
      case Carrier.xbpqRule:
      case Carrier.jsScript:
      case Carrier.pyScript:
      case Carrier.hgxPackage:
        return true;
      default:
        return false;
    }
  }

  String get code => name;
}

enum CompatKind { guoappModule, xbpq, js, py, none }

extension CompatKindX on CompatKind {
  String get code => name;
  String get label {
    switch (this) {
      case CompatKind.guoappModule:
        return '小果模块';
      case CompatKind.xbpq:
        return 'XBPQ 规则';
      case CompatKind.js:
        return 'JS 沙箱源';
      case CompatKind.py:
        return 'PY 沙箱源';
      case CompatKind.none:
        return '未识别';
    }
  }

  String get prefix {
    switch (this) {
      case CompatKind.guoappModule:
        return 'guoapp:';
      case CompatKind.xbpq:
        return 'xbpq:';
      case CompatKind.js:
        return 'js:';
      case CompatKind.py:
        return 'py:';
      case CompatKind.none:
        return '';
    }
  }
}

/// 探测结果。三端只依赖这里列出的字段，别各自加私货。
class DetectResult {
  DetectResult({
    required this.carrier,
    required this.reason,
    this.name = '',
    this.sourceIds = const [],
    this.score = 0,
    this.entries = 0,
  });

  final Carrier carrier;
  final String reason;
  final String name;
  final List<String> sourceIds;
  final int score;
  final int entries;

  CompatKind get kind => carrier.kind;
  bool get ok => carrier != Carrier.unknown;

  @override
  String toString() =>
      '${carrier.code}${kind == CompatKind.none ? '' : '(${kind.code})'}'
      '${name.isEmpty ? '' : ' name=$name'}'
      '${sourceIds.isEmpty ? '' : ' ids=${sourceIds.join(",")}'}';
}

// 下面 6 组键表是四端必须逐字一致的判定数据。
// 审计工具（bin/compat_audit.dart）按 `@set` 标记跨语言对拍，改动必须四端同步。

// @set begin xbpqStrong
const Set<String> _xbpqStrongKeys = {
  '分类url',
  '分类Url',
  '分类',
  '播放数组',
  '数组',
  '跳转播放链接',
};
// @set end

// @set begin xbpqWeak
const Set<String> _xbpqWeakKeys = {
  '主页url',
  '首页url',
  '标题',
  '链接',
  '列表图片',
  '搜索url',
  '详情url',
  '二次截取',
  '请求头',
  '类型',
  '线路数组',
  '播放列表',
  '播放标题',
  '播放链接',
};
// @set end

// @set begin xbpqVeto
const Set<String> _xbpqVetoKeys = {
  'bookSourceUrl',
  'ruleSearch',
  'bookSourceName',
};
// @set end

// @set begin subscriptionContainer
const Set<String> _subscriptionContainerKeys = {
  'sources',
  'js',
  'scripts',
  'list',
  'data',
  'plugins',
  'urls',
};
// @set end

// @set begin subscriptionUrl
const Set<String> _subscriptionUrlKeys = {'url', 'address', 'src', 'path'};
// @set end

// @set begin subscriptionName
const Set<String> _subscriptionNameKeys = {'name', 'title'};
// @set end

/// 文本输入探测。
DetectResult detectText(String text, {String fileName = ''}) {
  final body = _stripBom(text).replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  final trimmed = body.trim();
  if (trimmed.isEmpty) {
    // @T01
    return DetectResult(carrier: Carrier.unknown, reason: '内容为空');
  }
  if (trimmed.startsWith('#EXTM3U')) {
    // @T02
    return DetectResult(carrier: Carrier.m3u, reason: '以 #EXTM3U 开头');
  }
  if (trimmed.startsWith('hghubx-src://')) {
    // @T06
    final pkg = _hgxFromShare(trimmed.substring('hghubx-src://'.length));
    if (pkg != null) return pkg;
    return DetectResult(carrier: Carrier.unknown, reason: 'HGhubX 口令解码后不是有效源包');
  }
  if (_looksLikeBareShare(trimmed)) {
    final pkg = _hgxFromShare(trimmed);
    // 裸 base64 可能只是随手粘贴的脚本/配置，解不动就走原来的判定，不能直接报错。
    if (pkg != null) return pkg;
  }
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    // @T03
    final parsed = _parseJsonLoose(trimmed);
    if (parsed != null) return _classifyJson(parsed, fileName: fileName);
    // 看着像 JSON 但解析失败：可能是脚本里带了 JSON 字面量，继续按代码试。
  }
  final code = _classifyCode(trimmed, fileName: fileName);
  if (code != null) {
    // @T04
    return code;
  }
  // @T05
  return _classifyPlainLines(trimmed);
}

/// 字节输入（zip）探测。
DetectResult detectBytes(Uint8List bytes, {String fileName = ''}) {
  if (!isZip(bytes)) {
    // 不是 zip 就按文本再判一次，某些平台拿到的“文件”其实是文本。
    try {
      return detectText(utf8.decode(bytes, allowMalformed: true), fileName: fileName);
    } catch (_) {
      return DetectResult(carrier: Carrier.unknown, reason: '既不是 zip 也不是文本');
    }
  }
  List<ZipEntry> entries;
  try {
    entries = readCentralDirectory(bytes);
  } on ZipFormatException catch (error) {
    return DetectResult(carrier: Carrier.unknown, reason: '压缩包损坏：${error.message}');
  }
  if (entries.isEmpty) {
    return DetectResult(carrier: Carrier.unknown, reason: '空压缩包');
  }
  final names = entries
      .where((e) => !e.isDir)
      .map((e) => e.name.replaceAll('\\', '/'))
      .toList();
  final lower = names.map((n) => n.toLowerCase()).toSet();

  if (lower.contains('backup.json')) {
    // @Z01
    return DetectResult(carrier: Carrier.idjBackup, reason: '含 backup.json', entries: names.length);
  }

  if (lower.contains('manifest.json')) {
    final manifestBytes = readEntryByName(bytes, 'manifest.json', entries: entries);
    final manifest = manifestBytes == null
        ? null
        : _parseJsonLoose(utf8.decode(manifestBytes, allowMalformed: true));
    final map = manifest is Map ? manifest : const {};
    final hasMain = lower.contains('main.js');
    final idjMark = map.containsKey('idj') ||
        map.containsKey('engine') ||
        map.containsKey('script') ||
        map.containsKey('idjVersion');
    if (idjMark) {
      // @Z02
      return DetectResult(
        carrier: Carrier.idjPlugin,
        reason: 'manifest 含 idj/engine/script 字段',
        name: '${map['name'] ?? ''}',
        sourceIds: [if (map['id'] != null) '${map['id']}'],
        score: 95,
        entries: names.length,
      );
    }
    if (hasMain && map['id'] != null) {
      // @Z03
      return DetectResult(
        carrier: Carrier.moduleZip,
        reason: '根目录 manifest.json + main.js，清单有 id',
        name: '${map['name'] ?? map['id']}',
        sourceIds: ['${map['id']}'],
        score: 100,
        entries: names.length,
      );
    }
    if (!hasMain && map['id'] != null) {
      // @Z04 只有清单：可能是资源包，也可能漏了入口脚本。
      return DetectResult(
        carrier: Carrier.unknown,
        reason: '清单有 id 但缺少 main.js',
        name: '${map['name'] ?? ''}',
        entries: names.length,
      );
    }
  }

  if (lower.contains('xiaoguo.json')) {
    final hasPy = names.any((n) => n.toLowerCase().endsWith('.py'));
    final hasJs = names.any((n) => n.toLowerCase().endsWith('.js'));
    if (hasPy && !hasJs) {
      // @Z05
      return DetectResult(
        carrier: Carrier.pySubscriptionZip,
        reason: '含 xiaoguo.json 与 .py 脚本',
        name: 'xiaoguo.json',
        entries: names.length,
      );
    }
    // @Z06
    return DetectResult(
      carrier: Carrier.jsSubscriptionZip,
      reason: '含 xiaoguo.json 与 .js 脚本',
      name: 'xiaoguo.json',
      entries: names.length,
    );
  }

  final allZip = names.isNotEmpty && names.every((n) => n.toLowerCase().endsWith('.zip'));
  if (allZip) {
    // @Z07
    return DetectResult(
      carrier: Carrier.moduleBundle,
      reason: '成员全部是子 zip',
      name: fileName,
      entries: names.length,
    );
  }

  final folders = <String>{};
  for (final name in names) {
    final cut = name.indexOf('/');
    if (cut <= 0) continue;
    folders.add(name.substring(0, cut));
  }
  var folderModules = 0;
  for (final folder in folders) {
    if (lower.contains('$folder/manifest.json'.toLowerCase()) &&
        lower.contains('$folder/main.js'.toLowerCase())) {
      folderModules++;
    }
  }
  if (folderModules > 0) {
    // @Z08
    return DetectResult(
      carrier: Carrier.moduleBundle,
      reason: '一级子目录里含 manifest.json + main.js（$folderModules 个）',
      name: fileName,
      entries: names.length,
    );
  }

  // @Z09
  return DetectResult(
    carrier: Carrier.unknown,
    reason: 'zip 结构合法，但没有找到可导入的内容',
    entries: names.length,
  );
}

/// 统一入口：先给字节就给字节，否则按文本判。
DetectResult detect({String? text, Uint8List? bytes, String fileName = ''}) {
  if (bytes != null && bytes.isNotEmpty) {
    return detectBytes(bytes, fileName: fileName);
  }
  if (text != null && text.isNotEmpty) {
    return detectText(text, fileName: fileName);
  }
  return DetectResult(carrier: Carrier.unknown, reason: '没有输入');
}

// ---------------------------------------------------------------- JSON 分支


/// HGhubX 源包的结构判定（`hg.json` 本体）。
///
/// 条件与 guoappxp 的 `HgxSourcePackage.tryParse` 一致：manifest 是对象且 id/name
/// 非空、id 符合 `^[a-z0-9][a-z0-9._-]{1,95}$`、code 非空且不超过 256 KB。
DetectResult? _hgxResultOf(Map<String, Object?> map) {
  final manifest = map['manifest'];
  final code = map['code'];
  if (manifest is! Map || code is! String) return null;
  final id = (manifest['id'] ?? '').toString().trim();
  final name = (manifest['name'] ?? '').toString().trim();
  if (id.isEmpty || name.isEmpty) return null;
  if (!RegExp(r'^[a-z0-9][a-z0-9._-]{1,95}$').hasMatch(id)) return null;
  final body = code.trim();
  if (body.isEmpty || utf8.encode(body).length > 256 * 1024) return null;
  return DetectResult(
    carrier: Carrier.hgxPackage,
    reason: 'HGhubX 源包（manifest + code）',
    name: name,
    entries: 1,
    score: 100,
  );
}

bool _looksLikeBareShare(String text) =>
    text.length >= 80 &&
    text.length <= 4 * 1024 * 1024 &&
    RegExp(r'^[A-Za-z0-9+/\-_=\s]+$').hasMatch(text);

/// 解分享口令：base64url（标准 base64 也认）→ 可选 gzip → JSON → 源包。
DetectResult? _hgxFromShare(String payload) {
  try {
    final compact = payload.replaceAll(RegExp(r'\s'), '');
    var bytes = base64Url.decode(base64Url.normalize(compact));
    if (bytes.length > 8 * 1024 * 1024) return null;
    if (bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
      bytes = Uint8List.fromList(gzip.decode(bytes));
    }
    final parsed = jsonDecode(utf8.decode(bytes));
    if (parsed is! Map) return null;
    return _hgxResultOf(Map<String, Object?>.from(parsed));
  } catch (_) {
    return null;
  }
}

DetectResult _classifyJson(Object parsed, {String fileName = ''}) {
  // @A01 Legado 书源（数组或单条）：带 bookSourceUrl/ruleSearch，交给小说模块，
  // 绝不允许被订阅规则吞掉（真实踩过：书源数组会命中订阅容器）。
  if (_looksLegado(parsed)) {
    return DetectResult(
      carrier: Carrier.idjLegadoSource,
      reason: 'Legado 书源（bookSourceUrl/ruleSearch）',
      name: fileName,
      entries: parsed is List ? parsed.length : 1,
      score: 95,
    );
  }
  if (parsed is List) {
    // @A02 订阅数组：必须至少一条带地址，否则不是订阅。
    final rows = _subscriptionRowsOf(parsed);
    if (rows.isNotEmpty) {
      final result = _subscriptionResult(parsed, rows, reason: '数组形态的订阅');
      if (result != null) return result;
    }
    return DetectResult(carrier: Carrier.unknown, reason: '数组里没有可识别的条目');
  }
  if (parsed is! Map) {
    return DetectResult(carrier: Carrier.unknown, reason: 'JSON 根不是对象/数组');
  }
  final map = Map<String, Object?>.from(parsed);

  // @A03 HGhubX 源包（`hg.json`）：manifest 与 code 装在同一个 JSON 里，本身就是源。
  // 必须先于 iDuanJu 插件包判定——两者都带 manifest，区别在于 HGX 带 `code` 而没有 `files`。
  final hgx = _hgxResultOf(map);
  if (hgx != null) return hgx;

  // @J01 小果自定义源合集。
  if (map['format'] == 'duanju-custom-sources' && map['sites'] is List) {
    final sites = map['sites'] as List;
    return DetectResult(
      carrier: Carrier.xbpqBatch,
      reason: 'format=duanju-custom-sources 且含 sites',
      name: fileName,
      sourceIds: _xbpqIdsOf(sites),
      score: 100,
      entries: sites.length,
    );
  }

  // @J02 iDuanJu 插件订阅。
  if (map.containsKey('plugins') || map.containsKey('cms')) {
    return DetectResult(
      carrier: Carrier.idjSubscription,
      reason: '顶层含 plugins / cms（iDuanJu 既有订阅）',
      name: '${map['name'] ?? fileName}',
      score: 100,
    );
  }

  // @J03 iDuanJu 插件包（真实形态是 JSON 文本：{manifest,files} 或裸清单 + schema）。
  if (_looksIdjPluginJson(map)) {
    final manifest = map['manifest'];
    final id = manifest is Map ? manifest['id'] : map['id'];
    return DetectResult(
      carrier: Carrier.idjPlugin,
      reason: 'JSON 插件包：manifest+files / schema 以 idj 开头',
      name: '${(manifest is Map ? manifest['name'] : map['name']) ?? fileName}',
      sourceIds: [if (id != null) '$id'],
      score: 95,
      entries: 1,
    );
  }

  // @J04 在线仓库清单。
  if (map['modules'] is List && map['format'] is num) {
    final modules = map['modules'] as List;
    return DetectResult(
      carrier: Carrier.moduleIndex,
      reason: 'format 为数字且含 modules 数组',
      name: '在线仓库清单',
      sourceIds: [
        for (final row in modules)
          if (row is Map && row['id'] != null) '${row['id']}',
      ],
      score: 90,
      entries: modules.length,
    );
  }

  // @J05 在线仓库配置。
  if (map['items'] is List &&
      !map.containsKey('sites') &&
      !map.containsKey('plugins') &&
      !map.containsKey('modules')) {
    final items = map['items'] as List;
    final looksRepo = items.isNotEmpty &&
        items.every((row) => row is Map && row['name'] != null && row['url'] != null);
    if (looksRepo) {
      return DetectResult(
        carrier: Carrier.moduleRepositories,
        reason: 'items 每项含 name + url（在线仓库配置）',
        name: '在线仓库配置',
        entries: items.length,
        score: 60,
      );
    }
  }

  // @J06 单条模块清单：能认出来，但不是可导入载体（缺 main.js，导入端必须提示）。
  if (map['id'] != null &&
      (map.containsKey('hosts') || map.containsKey('runtime') || map.containsKey('capabilities'))) {
    return DetectResult(
      carrier: Carrier.manifestOnly,
      reason: '模块清单：需要与 main.js 一起打包成 zip 才能导入',
      name: '${map['name'] ?? map['id']}',
      score: 30,
    );
  }

  // @J07 单条规则：{name,url,rule}，rule 可为对象或字符串。
  if (map.containsKey('rule') && (map.containsKey('url') || map.containsKey('urls'))) {
    final rule = map['rule'];
    if (rule is Map && _xbpqScore(rule) > 0) {
      return DetectResult(
        carrier: Carrier.xbpqRule,
        reason: '含 rule 对象且命中 XBPQ 特征键',
        name: '${map['name'] ?? fileName}',
        score: 95,
        sourceIds: [if (map['url'] != null) _xbpqIdOf('${map['url']}')],
      );
    }
    if (rule is String && _xbpqScore(_parseJsonLoose(rule)) > 0) {
      return DetectResult(
        carrier: Carrier.xbpqRule,
        reason: '含 rule 字符串且解析出 XBPQ 特征键',
        name: '${map['name'] ?? fileName}',
        score: 95,
      );
    }
  }

  // @J08 根对象直接带 XBPQ 特征键（≥2 分）。
  final directScore = _xbpqScore(map);
  if (directScore >= 2) {
    return DetectResult(
      carrier: Carrier.xbpqRule,
      reason: '根对象直接命中 XBPQ 特征键（score=$directScore）',
      name: '${map['name'] ?? fileName}',
      score: 80,
      sourceIds: [if (map['url'] != null) _xbpqIdOf('${map['url']}')],
    );
  }

  // @J09 TVBox 配置：sites 元素带 api/key/type，或含 lives/spider/parses/pingtai。
  if (_looksTvbox(map)) {
    final sites = map['sites'];
    return DetectResult(
      carrier: Carrier.tvbox,
      reason: 'TVBox 配置：sites/lives/spider/parses/pingtai',
      name: '${map['name'] ?? 'TVBox 配置'}',
      score: 90,
      entries: sites is List ? sites.length : 0,
    );
  }

  // @J10 订阅容器 / 映射写法。
  final rows = _subscriptionRowsOf(map);
  if (rows.isNotEmpty && _allowSubscriptionMap(map)) {
    final result = _subscriptionResult(map, rows, reason: '订阅容器形态');
    if (result != null) return result;
  }

  // @J11 format 对但缺 sites。
  if (map['format'] is String && map['format'] == 'duanju-custom-sources') {
    return DetectResult(carrier: Carrier.unknown, reason: 'format 对但缺 sites');
  }
  // @J12 兜底。
  return DetectResult(carrier: Carrier.unknown, reason: 'JSON 结构不属于任何已知格式');
}

/// 订阅判定：**没有一条带地址就不算订阅**（早先只看行数，会把 Legado 书源、
/// 纯清单对象都吞成 js 订阅）。返回 null 表示"不是订阅"，由调用方继续往下判。
DetectResult? _subscriptionResult(Object root, List<Map> rows, {required String reason}) {
  final urls = <String>[];
  for (final row in rows) {
    final url = _subscriptionUrlOf(row);
    if (url.isNotEmpty) urls.add(url);
  }
  if (urls.isEmpty) return null;
  final hasPy = urls.any((u) => _extOf(u) == 'py');
  final hasJs = urls.any((u) => _extOf(u) == 'js');
  final firstName = rows.isEmpty ? '' : _subscriptionNameOf(rows.first);
  if (hasPy && !hasJs) {
    return DetectResult(
      carrier: Carrier.pySubscription,
      reason: '$reason，条目指向 .py',
      name: firstName,
      entries: urls.length,
      score: 85,
    );
  }
  if (hasJs) {
    return DetectResult(
      carrier: Carrier.jsSubscription,
      reason: '$reason，条目指向 .js',
      name: firstName,
      entries: urls.length,
      score: 85,
    );
  }
  // 条目没有扩展名：默认按 JS 订阅处理（脚本体再逐个洗一遍判定）。
  return DetectResult(
    carrier: Carrier.jsSubscription,
    reason: '$reason，条目类型待拉取后确定',
    name: firstName,
    entries: urls.length,
    score: 70,
  );
}

int _xbpqScore(Object? node) {
  if (node is! Map) return 0;
  final keys = node.keys.map((k) => '$k').toSet();
  if (keys.any(_xbpqVetoKeys.contains)) return 0;
  var score = 0;
  for (final key in keys) {
    if (_xbpqStrongKeys.contains(key)) score += 2;
    if (_xbpqWeakKeys.contains(key)) score += 1;
  }
  return score;
}

String _xbpqIdOf(String base) {
  // 与 guoappxp customMaccmsID 同算法，只换前缀：sha256(lower(trimSlash(base)))[0..8]。
  final normalized = base.trim().replaceAll(RegExp(r'/+$'), '').toLowerCase();
  final digest = _sha256(bytesOf(normalized));
  final hex = digest.take(8).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return 'xbpq:$hex';
}

List<String> _xbpqIdsOf(List sites) {
  final ids = <String>[];
  for (final row in sites) {
    if (row is Map) {
      final url = '${row['url'] ?? row['base'] ?? ''}';
      if (url.isNotEmpty) ids.add(_xbpqIdOf(url));
    }
  }
  return ids;
}

// ---------------------------------------------------------------- 代码分支

DetectResult? _classifyCode(String text, {String fileName = ''}) {
  final lower = text.toLowerCase();
  final looksPy = lower.contains('class spider') ||
      (lower.contains('def categorycontent(') && lower.contains('def detailcontent('));
  if (looksPy) {
    // @C01
    return DetectResult(
      carrier: Carrier.pyScript,
      reason: '含 class Spider / categoryContent + detailContent',
      name: fileName,
      score: 88,
    );
  }
  final hasSpider = lower.contains('var spider') ||
      RegExp(r'\bspider\s*=\s*\{').hasMatch(text) ||
      lower.contains('spider.home') ||
      lower.contains('spider.category');
  final hasMeta = RegExp(r'\bvar\s+meta\b|\bmeta\s*=\s*\{').hasMatch(text);
  if (hasSpider && hasMeta) {
    // @C02
    return DetectResult(
      carrier: Carrier.jsScript,
      reason: '含 spider 定义与 meta 字面量',
      name: _jsMetaName(text),
      score: 88,
    );
  }
  if (lower.contains('module.exports') || lower.contains('exports.') && lower.contains('host.')) {
    // @C03
    return DetectResult(
      carrier: Carrier.moduleScript,
      reason: '含 module.exports（模块入口脚本，需与 manifest.json 一起打包）',
      name: fileName,
    );
  }
  if (hasSpider) {
    // @C04
    return DetectResult(
      carrier: Carrier.jsScript,
      reason: '含 spider 定义（缺 meta，导入时补文件名兜底）',
      name: fileName,
    );
  }
  return null;
}

DetectResult _classifyPlainLines(String text) {
  final lines = text
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty && !l.startsWith('#') && !l.startsWith('//'))
      .toList();
  if (lines.isEmpty) {
    // @P01
    return DetectResult(carrier: Carrier.unknown, reason: '没有有效行');
  }
  var named = 0;
  var bare = 0;
  for (final line in lines) {
    if (_looksLikeSiteAddress(line)) {
      bare++;
      continue;
    }
    final parts = line.split(RegExp(r'[,，\s]'));
    if (parts.length >= 2 && _looksLikeSiteAddress(parts.last)) named++;
  }
  if (named > 0) {
    // @P02
    return DetectResult(
      carrier: Carrier.xbpqList,
      reason: '文本清单：$named 行「名称,网址」',
      entries: named + bare,
      score: 50,
    );
  }
  if (bare > 0) {
    // @P03
    final anyScript = lines.any((l) => _extOf(l) == 'js' || _extOf(l) == 'py');
    return DetectResult(
      carrier: anyScript ? Carrier.urlList : Carrier.xbpqList,
      reason: '文本清单：$bare 行地址',
      entries: bare,
      score: 40,
    );
  }
  // @P04
  return DetectResult(carrier: Carrier.unknown, reason: '文本里没有可识别的地址');
}

// ---------------------------------------------------------------- 工具

String _stripBom(String text) =>
    text.startsWith('\uFEFF') ? text.substring(1) : text;

bool _looksLikeSiteAddress(String candidate) {
  final value = candidate.trim();
  if (value.isEmpty) return false;
  if (value.contains(' ') || value.contains('\t')) return false;
  return value.startsWith('http://') || value.startsWith('https://') || value.startsWith('www.');
}

String _extOf(String url) {
  final clean = url.split('#').first.split('?').first;
  final dot = clean.lastIndexOf('.');
  if (dot < 0) return '';
  return clean.substring(dot + 1).toLowerCase().replaceAll('"', '').replaceAll('\\', '');
}

String _subscriptionUrlOf(Map row) {
  for (final key in _subscriptionUrlKeys) {
    final value = row[key];
    if (value is String && value.trim().isNotEmpty) return value.trim();
  }
  return '';
}

String _subscriptionNameOf(Map row) {
  for (final key in _subscriptionNameKeys) {
    final value = row[key];
    if (value is String && value.trim().isNotEmpty) return value.trim();
  }
  return '';
}

/// Legado 书源：单条对象或数组元素里出现这些键，一律归小说模块。
///
/// 这条规则是移植时补的：书源数组的元素本身就是 Map，早先会被
/// `_subscriptionRowsOf` 收成「订阅行」，再被兜底判成 js 订阅。
bool _looksLegado(Object? node) {
  if (node is List) {
    return node.any((row) => row is Map && _isLegadoRow(row));
  }
  return node is Map && _isLegadoRow(node);
}

bool _isLegadoRow(Map row) =>
    row.containsKey('bookSourceUrl') || row.containsKey('ruleSearch');

/// iDuanJu 插件包的真实形态：JSON 文本 `{manifest:{…},files:{…}}`，
/// 或裸清单（`schema` 以 `idj` 开头）+ 入口脚本。
///
/// 注意：zip 里带 `idj` 字段的清单走 `detectBytes` 的 `@Z02`，
/// 两条路都是 `idjPlugin`，但入口不同，别合并。
bool _looksIdjPluginJson(Map<String, Object?> map) {
  if (map['manifest'] is Map && map['files'] is Map) return true;
  final schema = map['schema'];
  return schema is String && schema.toLowerCase().startsWith('idj');
}

/// TVBox 配置：`sites` 元素带 api/key/type，或直接有 lives/spider/parses/pingtai。
///
/// 与 `xbpqBatch` 的区分点：小果合集必有 `format: "duanju-custom-sources"`，
/// 而 TVBox 的 sites 元素是 `api`/`key`/`type`，不是 `rule`。
bool _looksTvbox(Map<String, Object?> map) {
  if (map['format'] == 'duanju-custom-sources') return false;
  final sites = map['sites'];
  if (sites is List &&
      sites.any((row) =>
          row is Map &&
          (row.containsKey('api') || row.containsKey('key') || row.containsKey('type')))) {
    return true;
  }
  return const ['lives', 'spider', 'parses', 'pingtai']
      .any(map.containsKey);
}

/// 映射写法订阅的保护：根对象像「已知格式」时不许被当成 {源名: 地址} 映射。
///
/// 真实踩过的坑：`{"主页url":"https://a/"}` 只有一个站点地址值的对象，
/// 早先会被误判成映射订阅，导致残缺的 XBPQ 规则被当成 js 订阅装进去。
bool _allowSubscriptionMap(Map<String, Object?> map) {
  final keys = map.keys.map((k) => '$k').toSet();
  if (keys.any(_xbpqVetoKeys.contains)) return false;
  if (keys.any(_xbpqStrongKeys.contains) || keys.any(_xbpqWeakKeys.contains)) {
    // XBPQ 字段名出现在键上：只在它同时也是「订阅容器」时才让路（容器键更具体）。
    final hasContainer = keys.any(_subscriptionContainerKeys.contains);
    if (!hasContainer) return false;
  }
  const known = {
    'id', 'name', 'version', 'api', 'runtime', 'hosts', 'capabilities',
    'format', 'modules', 'items', 'plugins', 'cms', 'sites', 'type',
    'manifest', 'files', 'schema', 'lives', 'spider', 'parses', 'pingtai',
  };
  if (keys.any(known.contains) && !keys.any(_subscriptionContainerKeys.contains)) {
    return false;
  }
  return true;
}

List<Map> _subscriptionRowsOf(Object? root) {  final rows = <Map>[];
  if (root is List) {
    for (final row in root) {
      if (row is Map) {
        rows.add(Map<String, Object?>.from(row));
      } else if (row is String && _looksLikeSiteAddress(row)) {
        rows.add({'url': row});
      }
    }
    return rows;
  }
  if (root is Map) {
    for (final key in _subscriptionContainerKeys) {
      final value = root[key];
      if (value is List && value.isNotEmpty) {
        var usable = 0;
        for (final row in value) {
          if (row is Map && _subscriptionUrlOf(row).isNotEmpty) usable++;
        }
        if (usable > 0) {
          return _subscriptionRowsOf(value);
        }
      }
    }
    if (_subscriptionUrlOf(root).isNotEmpty) {
      return [Map<String, Object?>.from(root)];
    }
    // 映射写法：{"源名": "https://…"}
    final mapped = <Map>[];
    for (final entry in root.entries) {
      final value = entry.value;
      if (value is String && _looksLikeSiteAddress(value)) {
        mapped.add({'name': '${entry.key}', 'url': value});
      }
    }
    return mapped;
  }
  return rows;
}

Object? _parseJsonLoose(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    final repaired = _repairBackslashPaths(text);
    if (repaired == text) return null;
    try {
      return jsonDecode(repaired);
    } on FormatException {
      return null;
    }
  }
}

final RegExp _jsonStringPattern = RegExp(r'"((?:[^"\\]|\\.)*)"');

String _repairBackslashPaths(String text) {
  return text.replaceAllMapped(_jsonStringPattern, (match) {
    final body = match.group(1)!;
    if (!body.contains(RegExp(r'(?:^|[^\\])\\(?:[^"\\/bfnrtu]|$)')) &&
        !body.contains(RegExp(r'\\[a-zA-Z](?![a-zA-Z])'))) {
      return match.group(0)!;
    }
    final fixed = body.replaceAllMapped(
      RegExp(r'(^|[^\\])\\([^\\"])'),
      (m) => '${m.group(1)}\\\\${m.group(2)}',
    );
    return '"$fixed"';
  });
}

String _jsMetaName(String text) {
  final match = RegExp('''\\bname\\s*:\\s*["']([^"']+)["']''').firstMatch(text);
  return match?.group(1) ?? '';
}

// ---------------------------------------------------------------- sha256

Uint8List bytesOf(String text) => Uint8List.fromList(utf8.encode(text));

const List<int> _k = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & 0xffffffff;

Uint8List _sha256(Uint8List message) {
  var h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
  var h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;

  final bitLength = message.length * 8;
  final totalLength = ((message.length + 9 + 63) ~/ 64) * 64;
  final padded = Uint8List(totalLength)..setAll(0, message);
  padded[message.length] = 0x80;
  for (var i = 0; i < 8; i++) {
    padded[totalLength - 1 - i] = (bitLength >> (8 * i)) & 0xff;
  }

  final w = List<int>.filled(64, 0);
  for (var chunk = 0; chunk < totalLength; chunk += 64) {
    for (var i = 0; i < 16; i++) {
      final o = chunk + i * 4;
      w[i] = ((padded[o] << 24) | (padded[o + 1] << 16) | (padded[o + 2] << 8) | padded[o + 3]) & 0xffffffff;
    }
    for (var i = 16; i < 64; i++) {
      final s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = (h + s1 + ch + _k[i] + w[i]) & 0xffffffff;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }
    h0 = (h0 + a) & 0xffffffff;
    h1 = (h1 + b) & 0xffffffff;
    h2 = (h2 + c) & 0xffffffff;
    h3 = (h3 + d) & 0xffffffff;
    h4 = (h4 + e) & 0xffffffff;
    h5 = (h5 + f) & 0xffffffff;
    h6 = (h6 + g) & 0xffffffff;
    h7 = (h7 + h) & 0xffffffff;
  }
  final out = Uint8List(32);
  final words = [h0, h1, h2, h3, h4, h5, h6, h7];
  for (var i = 0; i < 8; i++) {
    out[i * 4] = (words[i] >> 24) & 0xff;
    out[i * 4 + 1] = (words[i] >> 16) & 0xff;
    out[i * 4 + 2] = (words[i] >> 8) & 0xff;
    out[i * 4 + 3] = words[i] & 0xff;
  }
  return out;
}

/// 供导出/其它模块复用的 xbpq 标识计算。
String xbpqSourceId(String base) => _xbpqIdOf(base);
