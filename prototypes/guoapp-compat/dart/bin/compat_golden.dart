/// golden 语料生成器：把 Dart 参考实现（唯一的判定标准）的输出落成 JSON，
/// 供 Swift / Kotlin / Rust 三端测试逐字段对拍。
///
/// 为什么要有这一步：三端在本机都没有工具链，彼此无法直接跑；但三端都能读
/// 同一份 JSON。于是"谁能判对"这件事变成一个可离线执行的契约文件。
///
/// 用法（仓库根目录）：
///   dart prototypes/guoapp-compat/dart/bin/compat_golden.dart
///   dart prototypes/guoapp-compat/dart/bin/compat_golden.dart docs/guoapp-compat/fixtures
///
/// 产出：
///   fixtures/_built/*            合成的 zip 包（真实文件，三端直接读，不需要各自再造 zip）
///   fixtures/detect_golden.json  每条用例的输入描述 + 参考输出
library;

import 'dart:convert';
import 'dart:io';

import '../lib/compat_detect.dart';
import '../lib/compat_export.dart';
import '../lib/compat_zip.dart';

late Directory fixtures;

void main(List<String> args) {
  final positional = args.where((a) => !a.startsWith('--')).toList();
  fixtures = Directory(
    positional.isNotEmpty ? positional.first : 'docs/guoapp-compat/fixtures',
  );
  if (!fixtures.existsSync()) {
    stderr.writeln('找不到 fixtures 目录：${fixtures.path}');
    exit(2);
  }
  final built = Directory('${fixtures.path}/_built');
  if (built.existsSync()) built.deleteSync(recursive: true);
  built.createSync(recursive: true);

  final cases = <Map<String, Object?>>[];

  // 1. expected.json 里的用例（含合成包，逐个物化成真实文件）。
  final expected =
      jsonDecode(_read('expected.json')) as Map<String, dynamic>;
  for (final row in (expected['cases'] as List).cast<Map<String, dynamic>>()) {
    final path = row['path'] as String;
    if (path.startsWith('build:')) {
      final name = path.substring(6);
      final bytes = _buildPackage(name);
      final file = File('${built.path}/$name');
      file.writeAsBytesSync(bytes);
      cases.add(_fileCase('_built/$name', name, note: '${row['note'] ?? ''}'));
    } else {
      cases.add(_fileCase(path, _basename(path), note: '${row['note'] ?? ''}'));
    }
  }

  // 2. 反例与边界（纯文本输入，三端不需要文件）。
  for (final row in _textCases()) {
    final result = detectText(row.text, fileName: row.fileName);
    cases.add({
      'id': 'text:${row.id}',
      'input': {'kind': 'text', 'fileName': row.fileName, 'text': row.text},
      'note': row.note,
      'expect': _expectOf(result),
    });
  }

  // 3. 压缩包边界（deflate 成员、空包）——验证三端的 inflate 与坏包分支。
  final deflate = ZipWriter()
    ..addText('manifest.json', _read('modules/hello/manifest.json'), deflate: true)
    ..addText('main.js', _read('modules/hello/main.js'), deflate: true);
  File('${built.path}/module-deflate.zip').writeAsBytesSync(deflate.build());
  cases.add(_fileCase('_built/module-deflate.zip', 'module-deflate.zip',
      note: 'deflate 成员（method=8）'));

  final empty = ZipWriter().build();
  File('${built.path}/empty.zip').writeAsBytesSync(empty);
  cases.add(_fileCase('_built/empty.zip', 'empty.zip', note: '空包'));

  // 4. HGhubX 源包（`hg.json`）：manifest + code 装在一个 JSON 里，与 iDuanJu 插件包区分。
  cases.add(_fileCase('hgx/hg.json', 'hg.json', note: 'HGhubX 源包'));

  // 5. 用导出器现造的包，验证"导出→导入"闭环在四端一致。
  final bundle = buildModuleBundle([
    for (final id in ['hello', 'hello2'])
      ModuleExportEntry(
        id: id,
        manifest: _read('modules/$id/manifest.json'),
        code: _read('modules/$id/main.js'),
      ),
  ]);
  File('${built.path}/exported-modules.zip').writeAsBytesSync(bundle);
  cases.add(_fileCase('_built/exported-modules.zip', 'xiaoguo-modules.zip',
      note: '导出器产物'));

  final jsSub = buildScriptSubscription(
    [
      ScriptExportEntry(
        name: '演示源',
        fileName: 'source.js',
        script: _read('js/source.js'),
      ),
    ],
    extension: 'js',
  );
  File('${built.path}/exported-js.zip').writeAsBytesSync(jsSub);
  cases.add(_fileCase('_built/exported-js.zip', 'xiaoguo-js.zip',
      note: '导出器产物'));

  final payload = <String, Object?>{
    'note': '由 prototypes/guoapp-compat/dart 生成，勿手改；改判定请改 compat_detect.dart 后重跑本脚本',
    'version': 1,
    'inputRule': 'file: 头四字节是 PK\\x03\\x04 走 detectBytes，否则按 UTF-8 文本走 detectText；text: 直接 detectText',
    'fields': ['carrier', 'kind', 'name', 'ids', 'entries', 'score', 'reason'],
    'count': cases.length,
    'cases': cases,
  };
  final out = File('${fixtures.path}/detect_golden.json');
  out.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(payload)}\n');

  stdout.writeln('golden 用例 ${cases.length} 条 → ${out.path}');
  stdout.writeln('合成包 ${built.listSync().length} 个 → ${built.path}');
}

String _read(String rel) => File('${fixtures.path}/$rel').readAsStringSync();

String _basename(String path) => path.split('/').last;

Map<String, Object?> _fileCase(String path, String fileName, {String note = ''}) {
  final bytes = File('${fixtures.path}/$path').readAsBytesSync();
  final result = isZip(bytes)
      ? detectBytes(bytes, fileName: fileName)
      : detectText(utf8.decode(bytes, allowMalformed: true), fileName: fileName);
  return {
    'id': 'file:$path',
    'input': {'kind': 'file', 'path': path, 'fileName': fileName},
    'note': note,
    'expect': _expectOf(result),
  };
}

Map<String, Object?> _expectOf(DetectResult result) => {
      'carrier': result.carrier.code,
      'kind': result.kind.code,
      'name': result.name,
      'ids': result.sourceIds,
      'entries': result.entries,
      'score': result.score,
      'reason': result.reason,
    };

class _TextCase {
  _TextCase(this.id, this.text, {this.fileName = '', this.note = ''});
  final String id;
  final String text;
  final String fileName;
  final String note;
}

List<_TextCase> _textCases() => [
      _TextCase('empty', '   ', note: '空内容'),
      _TextCase('m3u', '#EXTM3U\n#EXTINF:-1,频道一\nhttps://a.example.com/1.m3u8', note: '既有 M3U'),
      _TextCase('homepage-only', '{"主页url":"https://a.example.com/"}',
          note: '残缺 XBPQ：特征不足'),
      _TextCase('idj-subs', '{"plugins":[{"id":"x","url":"https://a/x.idjplugin"}]}',
          note: 'iDuanJu 订阅不被抢'),
      _TextCase('module-script',
          'module.exports = { catalogPage: function(){return {items:[]}} };',
          note: '模块脚本不判 js 源'),
      _TextCase('manifest-no-entry', '{"id":"x","name":"缺入口的模块"}',
          note: '只有清单'),
      _TextCase('legado-single',
          '{"bookSourceName":"n","bookSourceUrl":"https://b.example.com","ruleSearch":{}}',
          note: 'Legado 单条'),
      _TextCase('idj-bare-manifest',
          '{"schema":"idj1","id":"p","name":"插件","entry":"main.js"}',
          note: '裸 idj 清单'),
      _TextCase('subs-no-url', '{"sources":[{"name":"空条目"}]}',
          note: '订阅无地址'),
      _TextCase('xbpq-broken-json',
          '{"主页url":"https://a.example.com/","搜索url":"https:\\a.example.com\\search\\?wd="}',
          note: '反斜杠路径容错：\\a \\s \\? 不是合法转义，修复后应判 xbpqRule'),
      _TextCase('js-spider-no-meta', 'var spider = { init: function(){}, home: function(){} };',
          fileName: 'nometa.js', note: 'js 缺 meta'),
      _TextCase('py-script',
          'class Spider:\n    def categoryContent(self, tid, pg, filter, extend):\n        pass\n    def detailContent(self, ids):\n        pass\n',
          note: 'py 类'),
      _TextCase('bare-urls', 'https://a.example.com/\nhttps://b.example.com/', note: '纯地址行'),
      _TextCase('script-urls', 'https://a.example.com/x.js', note: '地址行指向脚本'),
      _TextCase('not-json-not-code', 'hello world\n这不是源', note: '完全无关文本'),
      _TextCase('json-unknown', '{"foo":1,"bar":2}', note: '无关 JSON'),
      _TextCase('tvbox-inline',
          '{"sites":[{"key":"a","name":"A","type":1,"api":"https://a.example.com/api"}],"lives":[]}',
          note: 'TVBox 无 name 字段'),
      _TextCase('batch-no-sites', '{"format":"duanju-custom-sources"}',
          note: 'format 对但缺 sites'),
      _TextCase('rule-string',
          '{"name":"单条","url":"https://s.example.com/","rule":"{\\"分类url\\":\\"https://s.example.com/list\\"}"}',
          note: 'rule 为字符串'),
      _TextCase('index-no-format', '{"modules":[{"id":"a"}]}', note: 'modules 但 format 不是数字'),
      _TextCase(
        'hgx-share-gzip',
        'hghubx-src://${base64Url.encode(gzip.encode(utf8.encode(_hgxJson(id: 'hgx.share', name: 'HGX 口令源'))))}',
        note: 'HGhubX 分享口令（gzip）',
      ),
      _TextCase(
        'hgx-share-plain',
        'hghubx-src://${base64Url.encode(utf8.encode(_hgxJson(id: 'hgx.plain', name: 'HGX 明文口令')))}',
        note: 'HGhubX 分享口令（未压缩）',
      ),
      _TextCase(
        'hgx-bare-base64-json',
        base64Url.encode(utf8.encode(_hgxJson(id: 'hgx.bare', name: 'HGX 裸 base64'))),
        note: '裸 base64 的源包（口令正文单独复制）',
      ),
      _TextCase('hgx-share-broken', 'hghubx-src://这不是base64',
          note: '分享口令坏包：不能当成别的东西'),
      _TextCase('hgx-manifest-no-code',
          '{"schemaVersion":1,"manifest":{"id":"hgx.x","name":"缺 code"}}',
          note: 'HGX 缺 code → 不是源包'),
    ];

/// 造一份最小 HGhubX 源包 JSON（golden 里用作分享口令的原文）。
String _hgxJson({required String id, required String name}) => JsonEncoder.withIndent('  ').convert({
      'schemaVersion': 1,
      'manifest': {'id': id, 'name': name, 'version': '1.0.0'},
      'code': 'module.exports = { home: function () { return []; } };',
      'updateUrls': ['https://api.example.com/hg.json'],
    });

/// 合成包：与 compat_check.dart 的 build:* 保持一致（这里只负责物化）。
List<int> _buildPackage(String name) {
  switch (name) {
    case 'module-single.zip':
      return buildModulePackage(
        ModuleExportEntry(
          id: 'hello',
          manifest: _read('modules/hello/manifest.json'),
          code: _read('modules/hello/main.js'),
        ),
      );
    case 'module-bundle.zip':
      final bundle = ZipWriter();
      for (final id in ['hello', 'hello2']) {
        bundle.addFile(
          '$id.zip',
          buildModulePackage(
            ModuleExportEntry(
              id: id,
              manifest: _read('modules/$id/manifest.json'),
              code: _read('modules/$id/main.js'),
            ),
          ),
        );
      }
      return bundle.build();
    case 'module-bundle-folder.zip':
      final folder = ZipWriter();
      for (final id in ['hello', 'hello2']) {
        folder.addText('$id/manifest.json', _read('modules/$id/manifest.json'));
        folder.addText('$id/main.js', _read('modules/$id/main.js'));
      }
      return folder.build();
    case 'js-sub.zip':
      return buildScriptSubscription(
        [
          ScriptExportEntry(
            name: '演示 JS 源',
            fileName: 'source.js',
            script: _read('js/source.js'),
          ),
        ],
        extension: 'js',
      );
    case 'py-sub.zip':
      return buildScriptSubscription(
        [
          ScriptExportEntry(
            name: '演示 PY 源',
            fileName: 'source.py',
            script: _read('py/source.py'),
          ),
        ],
        extension: 'py',
      );
    case 'idj-plugin.idjplugin':
      return (ZipWriter()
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
            ..addText('main.js', 'module.exports = { home() { return []; } };'))
          .build();
    default:
      throw StateError('未知的合成用例 $name');
  }
}
