/// 统一导出的参考实现：三种产物 + 固定文件名。
///
/// 布局与命名规则见 `docs/guoapp-compat/FORMATS_ZH.md §7`。
/// 硬性要求：产物必须能被 guoappxp 原样导入（round-trip）。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'compat_zip.dart';

/// 一个待导出的模块。
class ModuleExportEntry {
  const ModuleExportEntry({required this.id, required this.manifest, required this.code});
  final String id;
  final String manifest;
  final String code;
}

/// 一个待导出的脚本源。
class ScriptExportEntry {
  const ScriptExportEntry({required this.name, required this.fileName, required this.script});
  final String name;
  final String fileName;
  final String script;
}

/// 一条待导出的 XBPQ 站点。
class XbpqExportEntry {
  const XbpqExportEntry({required this.name, required this.url, this.type = '', required this.rule});
  final String name;
  final String url;
  final String type;
  final Object rule;
}

const String moduleBundleFileName = 'xiaoguo-modules.zip';
const String xbpqBatchFileName = 'xiaoguo-xbpq.json';
const String jsSubscriptionFileName = 'xiaoguo-js.zip';
const String pySubscriptionFileName = 'xiaoguo-py.zip';
const String subscriptionConfigName = 'xiaoguo.json';

/// 模块合集：`<id>.zip` 成员，每个子包根目录放 manifest.json + main.js。
Uint8List buildModuleBundle(List<ModuleExportEntry> entries) {
  if (entries.isEmpty) {
    throw ArgumentError('没有可导出的模块');
  }
  final bundle = ZipWriter();
  final used = <String>{};
  for (final entry in entries) {
    var id = entry.id.trim().isEmpty ? 'module' : entry.id.trim();
    var fileName = '${_safeFileName(id)}.zip';
    for (var index = 2; !used.add(fileName.toLowerCase()); index++) {
      fileName = '${_safeFileName(id)}-$index.zip';
    }
    final inner = ZipWriter()
      ..addText('manifest.json', entry.manifest)
      ..addText('main.js', entry.code);
    bundle.addFile(fileName, inner.build());
  }
  return bundle.build();
}

/// 单个模块包。
Uint8List buildModulePackage(ModuleExportEntry entry) {
  return (ZipWriter()
        ..addText('manifest.json', entry.manifest)
        ..addText('main.js', entry.code))
      .build();
}

/// XBPQ 批量：`duanju-custom-sources`，字段顺序固定、2 空格缩进、&<> 不转义。
String buildXbpqBatch(List<XbpqExportEntry> entries) {
  if (entries.isEmpty) {
    throw ArgumentError('没有可导出的 XBPQ 规则');
  }
  final sites = <Map<String, Object?>>[];
  for (final entry in entries) {
    sites.add({
      'name': entry.name,
      'url': entry.url,
      if (entry.type.isNotEmpty) 'type': entry.type,
      'rule': entry.rule,
    });
  }
  final payload = <String, Object?>{
    'format': 'duanju-custom-sources',
    'version': 1,
    'count': sites.length,
    'sites': sites,
  };
  final encoded = const JsonEncoder.withIndent('  ').convert(payload);
  return encoded
      .replaceAll('\\u0026', '&')
      .replaceAll('\\u003c', '<')
      .replaceAll('\\u003e', '>');
}

/// 脚本订阅包：`xiaoguo.json` + 脚本，地址写 `.\文件名`。
Uint8List buildScriptSubscription(List<ScriptExportEntry> entries, {required String extension}) {
  final ext = extension.toLowerCase().replaceAll('.', '');
  if (ext != 'js' && ext != 'py') {
    throw ArgumentError('订阅包只支持 js / py，收到 $extension');
  }
  if (entries.isEmpty) {
    throw ArgumentError('没有可导出的脚本源');
  }
  final archive = ZipWriter();
  final rows = <Map<String, String>>[];
  final used = <String>{};
  for (final entry in entries) {
    var name = entry.fileName.trim().isEmpty ? entry.name : entry.fileName;
    name = name.replaceAll('\\', '/');
    if (name.contains('/')) name = name.split('/').last;
    if (!name.toLowerCase().endsWith('.$ext')) {
      final stem = entry.name.trim().isEmpty ? 'source' : entry.name.trim();
      name = '$stem.$ext';
    }
    var unique = _safeFileName(name);
    final stem = unique.substring(0, unique.length - ext.length - 1);
    for (var index = 2; !used.add(unique.toLowerCase()); index++) {
      unique = '$stem-$index.$ext';
    }
    archive.addText(unique, entry.script);
    rows.add({'name': entry.name, 'url': '.\\$unique'});
  }
  archive.addText(subscriptionConfigName, const JsonEncoder.withIndent('  ').convert({'sources': rows}));
  return archive.build();
}

/// 导出文件名建议。
String suggestedFileName({
  required String carrierCode,
  String name = '',
  String id = '',
}) {
  switch (carrierCode) {
    case 'moduleBundle':
    case 'moduleIndex':
    case 'moduleRepositories':
      return moduleBundleFileName;
    case 'moduleZip':
      return '${_safeFileName(id.isEmpty ? name : id)}.zip';
    case 'xbpqBatch':
      return xbpqBatchFileName;
    case 'xbpqRule':
      return '${_safeFileName(name.isEmpty ? 'xbpq' : name)}.json';
    case 'jsSubscription':
    case 'jsSubscriptionZip':
      return jsSubscriptionFileName;
    case 'pySubscription':
    case 'pySubscriptionZip':
      return pySubscriptionFileName;
    case 'jsScript':
      return '${_safeFileName(id.isEmpty ? name : id)}.js';
    case 'pyScript':
      return '${_safeFileName(id.isEmpty ? name : id)}.py';
    default:
      return 'xiaoguo-export.zip';
  }
}

String _safeFileName(String raw) {
  var name = raw.trim().replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
  name = name.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (name.isEmpty) name = 'source';
  if (name.length > 80) name = name.substring(0, 80);
  return name;
}
