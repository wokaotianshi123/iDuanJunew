/// 四端静态一致性审计。
///
/// 三端在本机都没有工具链（无 cargo / JDK / Xcode），跑不了各自的测试；
/// 但只要代码是**从同一份参考实现移植**的，就能在文本层面证明三件事：
///   1. 规则序列一致（`@Z01`…`@P04` 出现过且顺序相同）——防"漏移植一条规则"；
///   2. 六组判定键表一致——防"键表少一个词"这种最难发现的漂移；
///   3. 提示文案一致（按静态片段比对）——防"四个端给出不同提示"。
///
/// 它不能代替 golden 对拍（逻辑正确性只有跑起来才知道），但能在没有编译器的
/// 环境里把"抄漏/抄错"这一类错误挡住。
///
/// 用法（仓库根目录）：
///   dart prototypes/guoapp-compat/dart/bin/compat_audit.dart
library;

import 'dart:convert';
import 'dart:io';

const _sources = <String, String>{
  'dart': 'prototypes/guoapp-compat/dart/lib/compat_detect.dart',
  'rust': 'desktop/rust/src/compat/detect.rs',
  'kotlin': 'android/core/src/main/kotlin/com/iduanjunew/app/core/compat/CompatDetect.kt',
  'swift': 'STV/Compat/CompatDetect.swift',
};

const _prefixes = ['T', 'Z', 'A', 'J', 'C', 'P'];

const _setNames = [
  'xbpqStrong',
  'xbpqWeak',
  'xbpqVeto',
  'subscriptionContainer',
  'subscriptionUrl',
  'subscriptionName',
];

int failures = 0;
int checks = 0;

void main(List<String> args) {
  final root = args.isNotEmpty ? Directory(args.first) : Directory.current;
  final texts = <String, String>{};
  for (final entry in _sources.entries) {
    final file = File('${root.path}/${entry.value}');
    if (!file.existsSync()) {
      stderr.writeln('缺文件：${entry.value}');
      exit(2);
    }
    texts[entry.key] = file.readAsStringSync();
  }

  stdout.writeln('== 1. 规则序列（每条规则必须在四端各出现一次、顺序一致）==');
  final rulesByLang = <String, Map<String, List<String>>>{};
  for (final entry in texts.entries) {
    rulesByLang[entry.key] = _rulesOf(entry.value);
  }
  final oracle = rulesByLang['dart']!;
  for (final prefix in _prefixes) {
    final expected = oracle[prefix] ?? const <String>[];
    for (final entry in rulesByLang.entries) {
      final actual = entry.value[prefix] ?? const <String>[];
      _expect(
        label: '$prefix 段规则序列 · ${entry.key}',
        actual: actual.join(' '),
        expected: expected.join(' '),
        detail: '${actual.length} 条',
      );
    }
  }
  final allRules = <String>{};
  for (final list in oracle.values) {
    allRules.addAll(list);
  }
  stdout.writeln('  规则合计 ${allRules.length} 条：${_sorted(allRules).join(' ')}');

  stdout.writeln();
  stdout.writeln('== 2. 判定键表（`@set` 块逐项比）==');
  final setsByLang = <String, Map<String, Set<String>>>{};
  for (final entry in texts.entries) {
    setsByLang[entry.key] = _setsOf(entry.value);
  }
  final oracleSets = setsByLang['dart']!;
  for (final name in _setNames) {
    final expected = oracleSets[name] ?? const <String>{};
    if (expected.isEmpty) {
      _expect(label: '@set $name 存在', actual: '空', expected: '非空', detail: '参考实现缺块');
      continue;
    }
    for (final entry in setsByLang.entries) {
      final actual = entry.value[name] ?? const <String>{};
      final missing = expected.difference(actual).toList();
      final extra = actual.difference(expected).toList();
      _expect(
        label: '键表 $name · ${entry.key}',
        actual: '${actual.length} 项',
        expected: '${expected.length} 项',
        detail: missing.isEmpty && extra.isEmpty
            ? _sorted(actual).join('、')
            : '缺 ${_sorted(missing).join('、')} 多 ${_sorted(extra).join('、')}',
        allow: missing.isEmpty && extra.isEmpty,
      );
    }
  }

  stdout.writeln();
  stdout.writeln('== 3. 提示文案（按静态片段比，动态部分用 ¤ 占位）==');
  final golden = _goldenReasons(root);
  final literalsByLang = <String, List<String>>{};
  for (final entry in texts.entries) {
    literalsByLang[entry.key] = _literalsOf(entry.value);
  }
  for (final reason in golden) {
    final segments = _segmentsOf(reason);
    for (final entry in literalsByLang.entries) {
      final missing = segments.where((segment) => !_containsAny(entry.value, segment)).toList();
      _expect(
        label: '文案「${_ellipsis(reason)}」· ${entry.key}',
        actual: missing.isEmpty ? '命中' : '缺 ${missing.length} 段',
        expected: '命中',
        detail: missing.isEmpty ? '' : missing.join(' / '),
        allow: missing.isEmpty,
      );
    }
  }

  stdout.writeln();
  stdout.writeln('检查项 $checks，失败 $failures');
  if (failures > 0) exit(1);
}

// ------------------------------------------------------------------ 规则序列

/// 抽出 `@X01` 形式的规则锚点，按段落分组。
Map<String, List<String>> _rulesOf(String text) {
  final result = <String, List<String>>{};
  for (final match in RegExp(r'@([A-Z])(\d{2})').allMatches(text)) {
    final prefix = match.group(1)!;
    final id = '$prefix${match.group(2)}';
    final list = result.putIfAbsent(prefix, () => <String>[]);
    if (!list.contains(id)) list.add(id); // 同一段里重复引用只算一次
  }
  return result;
}

// ------------------------------------------------------------------ 键表

/// 抽 `@set begin NAME` 与 `@set end` 之间的字符串字面量。
Map<String, Set<String>> _setsOf(String text) {
  final result = <String, Set<String>>{};
  final pattern = RegExp(
    r'@set begin (\w+)(.*?)//[^\n]*@set end',
    dotAll: true,
  );
  for (final match in pattern.allMatches(text)) {
    final name = match.group(1)!;
    result[name] = _literalsOf(match.group(2)!).toSet();
  }
  return result;
}

// ------------------------------------------------------------------ 文案

/// 从 golden 里取出去重后的 reason 列表。
List<String> _goldenReasons(Directory root) {
  final file = File('${root.path}/docs/guoapp-compat/fixtures/detect_golden.json');
  if (!file.existsSync()) return const <String>[];
  final decoded = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  final seen = <String>{};
  for (final row in (decoded['cases'] as List).cast<Map<String, dynamic>>()) {
    final expect = row['expect'] as Map<String, dynamic>;
    seen.add('${expect['reason']}');
  }
  return seen.toList();
}

/// 把 golden 的 reason 切成静态片段（≥2 字才算数）。
///
/// 切开的两处：数字（计数是动态的）、全角逗号（`"$reason，条目指向 .js"` 这种
/// 前半句由调用方传入的写法，只有切段才比得出来）。
List<String> _segmentsOf(String reason) {
  return reason
      .split(RegExp(r'[，\d]+'))
      .map((s) => s.trim())
      .where((s) => s.length >= 2)
      .toList();
}

/// 源码里的字符串字面量（去重，含转义与插值原样）。
List<String> _literalsOf(String text) {
  final literals = <String>{};
  for (final match in RegExp('''["']([^"'\n]{2,200})["']''').allMatches(text)) {
    literals.add(match.group(1)!);
  }
  return literals.toList();
}

/// 片段是否出现在任一字面量里；源码插值（`$x` / `{x}` / `\(x)`）会被抹成 ¤，
/// 所以这里对"片段被插值打断"的情况也在插值两侧各比一次。
bool _containsAny(List<String> literals, String segment) {
  for (final literal in literals) {
    if (literal.contains(segment)) return true;
    // Swift 的 `\(x)` 与 Kotlin 的 `$x` 会把一句文案切成多段，逐段比已覆盖；
    // 这里额外处理"片段里带插值占位"的写法。
    final normalized = _stripInterpolation(literal);
    if (normalized.contains(segment)) return true;
  }
  return false;
}

String _stripInterpolation(String literal) => literal
    .replaceAll(RegExp(r'\$[A-Za-z_][A-Za-z0-9_]*'), '¤')
    .replaceAll(RegExp(r'\{[^}]{0,40}\}'), '¤')
    .replaceAll(RegExp(r'\\\([^)]{0,40}\)'), '¤');

String _ellipsis(String text) => text.length <= 22 ? text : '${text.substring(0, 22)}…';

List<String> _sorted(Iterable<String> items) => items.toList()..sort();

// ------------------------------------------------------------------ 断言

void _expect({
  required String label,
  required String actual,
  required String expected,
  String detail = '',
  bool? allow,
}) {
  checks++;
  final pass = allow ?? (actual == expected);
  if (!pass) failures++;
  final head = pass ? 'PASS' : 'FAIL';
  stdout.writeln(
    '  [$head] $label：$actual'
    '${detail.isEmpty ? '' : '（$detail）'}'
    '${pass ? '' : ' ≠ 期望 $expected'}',
  );
}
