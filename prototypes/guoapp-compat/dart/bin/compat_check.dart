/// 兼容层回归检查器。
///
/// 用法（在仓库根目录）：
///   dart prototypes/guoapp-compat/dart/bin/compat_check.dart
///   dart prototypes/guoapp-compat/dart/bin/compat_check.dart docs/guoapp-compat/fixtures
///   dart prototypes/guoapp-compat/dart/bin/compat_check.dart docs/guoapp-compat/fixtures --emit build/compat
///
/// 做三件事：
///   1. 按 fixtures/expected.json 逐条跑探测，核对 carrier / kind；
///   2. 用合成包验证 zip 布局判定（子 zip / 文件夹 / 订阅包 / iDJ 插件）；
///   3. 导出后重新探测（round-trip），保证导出产物能被自己再吃回来。
/// 加 `--emit <dir>` 会把导出产物落盘，便于拿去给小果原版做交叉验证。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../lib/compat_detect.dart';
import '../lib/compat_export.dart';
import '../lib/compat_zip.dart';

int failures = 0;
int checks = 0;
Directory? emitTarget;

void _emit(String fileName, List<int> bytes) {
  final target = emitTarget;
  if (target == null) return;
  File('${target.path}/$fileName').writeAsBytesSync(bytes);
  stdout.writeln('  [EMIT] ${target.path}/$fileName（${bytes.length} 字节）');
}

void _emitText(String fileName, String text) => _emit(fileName, utf8.encode(text));

void main(List<String> args) {
  final positional = args.where((a) => !a.startsWith('--')).toList();
  final emitIndex = args.indexOf('--emit');
  if (emitIndex >= 0 && emitIndex + 1 < args.length) {
    emitTarget = Directory(args[emitIndex + 1])..createSync(recursive: true);
  }
  final fixturesDir = Directory(
    positional.isNotEmpty ? positional.first : 'docs/guoapp-compat/fixtures',
  );
  if (!fixturesDir.existsSync()) {
    stderr.writeln('找不到 fixtures 目录：${fixturesDir.path}');
    exit(2);
  }
  final expected =
      jsonDecode(File('${fixturesDir.path}/expected.json').readAsStringSync())
          as Map<String, dynamic>;
  final cases = (expected['cases'] as List).cast<Map<String, dynamic>>();

  stdout.writeln('== 1. fixtures 探测 ==');
  for (final testCase in cases) {
    final path = testCase['path'] as String;
    final expectedCarrier = testCase['carrier'] as String;
    final result = path.startsWith('build:')
        ? _buildAndDetect(path.substring(6), fixturesDir)
        : _detectFixtureFile(File('${fixturesDir.path}/$path'), path);
    final pass = result.carrier.code == expectedCarrier;
    _expect(
      label: path,
      actual: result.carrier.code,
      expected: expectedCarrier,
      detail: result.reason,
    );
    final expectedKind = testCase['kind'] as String?;
    if (expectedKind != null) {
      _expect(
        label: '$path · kind',
        actual: result.kind.code,
        expected: expectedKind,
        detail: result.kind.label,
      );
    }
    if (pass && result.sourceIds.isNotEmpty) {
      stdout.writeln('        ids: ${result.sourceIds.join(', ')}');
    }
  }

  stdout.writeln();
  stdout.writeln('== 2. 导出 round-trip ==');
  _roundTripModules(fixturesDir);
  _roundTripXbpq(fixturesDir);
  _roundTripScripts(fixturesDir, 'js');
  _roundTripScripts(fixturesDir, 'py');

  stdout.writeln();
  stdout.writeln('== 3. 反例 ==');
  _negativeCases();

  stdout.writeln();
  stdout.writeln('检查项 $checks，失败 $failures');
  if (failures > 0) exit(1);
}

// ------------------------------------------------------------------ fixtures

DetectResult _detectFixtureFile(File file, String label) {
  if (!file.existsSync()) {
    stderr.writeln('fixture 缺失：${file.path}');
    failures++;
    return DetectResult(carrier: Carrier.unknown, reason: '文件不存在');
  }
  final bytes = file.readAsBytesSync();
  if (label.toLowerCase().endsWith('.zip') || label.endsWith('.idjplugin') || isZip(bytes)) {
    return detectBytes(bytes, fileName: file.uri.pathSegments.last);
  }
  return detectText(utf8.decode(bytes, allowMalformed: true), fileName: file.uri.pathSegments.last);
}

String _read(Directory dir, String path) => File('${dir.path}/$path').readAsStringSync();

DetectResult _buildAndDetect(String kind, Directory dir) {
  switch (kind) {
    case 'module-single.zip':
      final pkg = buildModulePackage(
        ModuleExportEntry(
          id: 'hello',
          manifest: _read(dir, 'modules/hello/manifest.json'),
          code: _read(dir, 'modules/hello/main.js'),
        ),
      );
      return detectBytes(pkg, fileName: 'hello.zip');
    case 'module-bundle.zip':
      final bundle = ZipWriter();
      for (final id in ['hello', 'hello2']) {
        bundle.addFile(
          '$id.zip',
          buildModulePackage(
            ModuleExportEntry(
              id: id,
              manifest: _read(dir, 'modules/$id/manifest.json'),
              code: _read(dir, 'modules/$id/main.js'),
            ),
          ),
        );
      }
      return detectBytes(bundle.build(), fileName: 'bundle.zip');
    case 'module-bundle-folder.zip':
      final folder = ZipWriter();
      for (final id in ['hello', 'hello2']) {
        folder.addText('$id/manifest.json', _read(dir, 'modules/$id/manifest.json'));
        folder.addText('$id/main.js', _read(dir, 'modules/$id/main.js'));
      }
      return detectBytes(folder.build(), fileName: 'bundle-folder.zip');
    case 'js-sub.zip':
      return detectBytes(
        buildScriptSubscription(
          [ScriptExportEntry(name: '演示 JS 源', fileName: 'source.js', script: _read(dir, 'js/source.js'))],
          extension: 'js',
        ),
        fileName: 'xiaoguo-js.zip',
      );
    case 'py-sub.zip':
      return detectBytes(
        buildScriptSubscription(
          [ScriptExportEntry(name: '演示 PY 源', fileName: 'source.py', script: _read(dir, 'py/source.py'))],
          extension: 'py',
        ),
        fileName: 'xiaoguo-py.zip',
      );
    case 'idj-plugin.idjplugin':
      final plugin = ZipWriter()
        ..addText(
          'manifest.json',
          jsonEncode({
            'id': 'idj-demo',
            'name': '既有插件',
            'idj': 1,
            'engine': 'quickjs',
            'script': 'main.js',
            'hosts': ['idj.example.com'],
          }),
        )
        ..addText('main.js', 'module.exports = { home() { return []; } };');
      return detectBytes(plugin.build(), fileName: 'idj-demo.idjplugin');
    default:
      return DetectResult(carrier: Carrier.unknown, reason: '未知的合成用例 $kind');
  }
}

// ------------------------------------------------------------------ round-trip

void _roundTripModules(Directory dir) {
  final entries = <ModuleExportEntry>[
    for (final id in ['hello', 'hello2'])
      ModuleExportEntry(
        id: id,
        manifest: _read(dir, 'modules/$id/manifest.json'),
        code: _read(dir, 'modules/$id/main.js'),
      ),
  ];
  final bytes = buildModuleBundle(entries);
  _emit(moduleBundleFileName, bytes);
  final result = detectBytes(bytes, fileName: moduleBundleFileName);
  _expect(label: '导出模块合集再探测', actual: result.carrier.code, expected: 'moduleBundle', detail: result.reason);
  final cd = readCentralDirectory(bytes);
  _expectCount(label: '合集成员数', actual: cd.length, expected: 2);
  for (final entry in cd) {
    final single = detectBytes(readEntry(bytes, entry), fileName: entry.name);
    _expect(label: '子包 ${entry.name}', actual: single.carrier.code, expected: 'moduleZip', detail: single.reason);
    _expect(
      label: '子包 ${entry.name} 标识',
      actual: single.sourceIds.join(','),
      expected: entry.name.replaceAll('.zip', ''),
      detail: 'manifest.id',
    );
  }
}

void _roundTripXbpq(Directory dir) {
  final batch = jsonDecode(_read(dir, 'xbpq/batch.json')) as Map<String, dynamic>;
  final sites = (batch['sites'] as List).cast<Map<String, dynamic>>();
  final entries = [
    for (final site in sites)
      XbpqExportEntry(
        name: '${site['name']}',
        url: '${site['url']}',
        type: '${site['type'] ?? ''}',
        rule: site['rule']!,
      ),
  ];
  final text = buildXbpqBatch(entries);
  _emitText(xbpqBatchFileName, text);
  final result = detectText(text, fileName: xbpqBatchFileName);
  _expect(label: '导出 XBPQ 再探测', actual: result.carrier.code, expected: 'xbpqBatch', detail: result.reason);
  final decoded = jsonDecode(text) as Map<String, dynamic>;
  _expectCount(label: 'XBPQ 导出条数', actual: (decoded['sites'] as List).length, expected: 3);
  _expect(
    label: 'XBPQ 导出保留 &<> 字面量',
    actual: text.contains('\\u0026') || text.contains('\\u003c') || text.contains('\\u003e') ? 'escaped' : 'literal',
    expected: 'literal',
    detail: '等价于 SetEscapeHTML(false)',
  );
  _expect(
    label: '导出后站点标识稳定',
    actual: result.sourceIds.join(','),
    expected: entries.map((e) => xbpqSourceId(e.url)).join(','),
    detail: 'xbpq:<sha256[0..8]>',
  );
  // 单条规则：以合集格式导出仍要能被识别（guoappxp 的导入端也吃单条）。
  final single = jsonEncode({
    'name': '单条',
    'url': 'https://single.example.com/',
    'rule': sites.first['rule'],
  });
  _expect(
    label: '单条规则判定',
    actual: detectText(single).carrier.code,
    expected: 'xbpqRule',
    detail: '含 rule 对象 + url',
  );
}

void _roundTripScripts(Directory dir, String ext) {
  final bytes = buildScriptSubscription(
    [ScriptExportEntry(name: '演示源', fileName: 'source.$ext', script: _read(dir, '$ext/source.$ext'))],
    extension: ext,
  );
  _emit(ext == 'js' ? jsSubscriptionFileName : pySubscriptionFileName, bytes);
  final expectedCarrier = ext == 'js' ? 'jsSubscriptionZip' : 'pySubscriptionZip';
  final result = detectBytes(bytes, fileName: 'xiaoguo-$ext.zip');
  _expect(label: '导出 $ext 订阅包再探测', actual: result.carrier.code, expected: expectedCarrier, detail: result.reason);

  final cd = readCentralDirectory(bytes);
  _expect(
    label: '$ext 包含 $subscriptionConfigName',
    actual: cd.any((e) => e.name == subscriptionConfigName) ? 'yes' : 'no',
    expected: 'yes',
  );
  final config = readEntryByName(bytes, subscriptionConfigName);
  final decoded = jsonDecode(utf8.decode(config!)) as Map<String, dynamic>;
  final rows = (decoded['sources'] as List).cast<Map<String, dynamic>>();
  _expectCount(label: '$ext 订阅配置条数', actual: rows.length, expected: 1);
  _expect(
    label: '$ext 相对地址写法',
    actual: '${rows.first['url']}'.startsWith('.\\') ? 'relative' : 'other',
    expected: 'relative',
    detail: '${rows.first['url']}',
  );

  final scriptEntry = cd.firstWhere((e) => e.name.toLowerCase().endsWith('.$ext'));
  final scriptText = utf8.decode(readEntry(bytes, scriptEntry));
  final scriptResult = detectText(scriptText, fileName: scriptEntry.name);
  _expect(
    label: '$ext 包内脚本判定',
    actual: scriptResult.carrier.code,
    expected: ext == 'js' ? 'jsScript' : 'pyScript',
    detail: scriptResult.reason,
  );
}

// ------------------------------------------------------------------ 反例

void _negativeCases() {
  final cases = <({String label, String text, String expected})>[
    (label: '只有主页url 不判 XBPQ', text: '{"主页url":"https://a.example.com/"}', expected: 'unknown'),
    (
      label: 'iDuanJu 订阅不被小果订阅抢走',
      text: '{"plugins":[{"id":"x","url":"https://a/x.idjplugin"}]}',
      expected: 'idjSubscription',
    ),
    (
      label: '模块脚本不判成 js 源',
      text: 'module.exports = { catalogPage: function(){return {items:[]}} };',
      expected: 'moduleScript',
    ),
    (label: '空内容', text: '   ', expected: 'unknown'),
    (
      label: 'm3u 保持既有处理',
      text: '#EXTM3U\n#EXTINF:-1,频道一\nhttps://a.example.com/1.m3u8',
      expected: 'm3u',
    ),
    (
      label: '只有清单没有入口脚本',
      text: '{"id":"x","name":"缺入口的模块"}',
      expected: 'unknown',
    ),
    (
      label: 'Legado 单条书源不被订阅吞',
      text: '{"bookSourceName":"n","bookSourceUrl":"https://b.example.com","ruleSearch":{}}',
      expected: 'idjLegadoSource',
    ),
    (
      label: '裸 idj 清单判插件包',
      text: '{"schema":"idj1","id":"p","name":"插件","entry":"main.js"}',
      expected: 'idjPlugin',
    ),
    (
      label: '订阅里没有地址不成立',
      text: '{"sources":[{"name":"空条目"}]}',
      expected: 'unknown',
    ),
  ];
  for (final item in cases) {
    final result = detectText(item.text);
    _expect(label: item.label, actual: result.carrier.code, expected: item.expected, detail: result.reason);
  }
}

// ------------------------------------------------------------------ 断言

void _expect({
  required String label,
  required String actual,
  required String expected,
  String detail = '',
}) {
  checks++;
  final pass = actual == expected;
  if (!pass) failures++;
  stdout.writeln(
    '  [${pass ? 'PASS' : 'FAIL'}] $label：$actual'
    '${detail.isEmpty ? '' : '（$detail）'}'
    '${pass ? '' : ' ≠ 期望 $expected'}',
  );
}

void _expectCount({required String label, required int actual, required int expected}) {
  checks++;
  final pass = actual == expected;
  if (!pass) failures++;
  stdout.writeln('  [${pass ? 'PASS' : 'FAIL'}] $label：$actual${pass ? '' : ' ≠ 期望 $expected'}');
}

// 保留：三端实现里会用到的字节入口占位。
Uint8List bytesEntry(String text) => bytesOf(text);
