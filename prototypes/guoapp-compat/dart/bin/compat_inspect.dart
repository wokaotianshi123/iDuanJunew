/// 单个输入文件的探测结果（调试用）。
///
/// 用法：
///   dart prototypes/guoapp-compat/dart/bin/compat_inspect.dart <文件路径>
///   dart prototypes/guoapp-compat/dart/bin/compat_inspect.dart <URL>
library;

import 'dart:convert';
import 'dart:io';

import '../lib/compat_detect.dart';
import '../lib/compat_export.dart';
import '../lib/compat_zip.dart';

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('用法：compat_inspect.dart <文件路径|URL>');
    exit(2);
  }
  final target = args.first;
  final DetectResult result;
  if (target.startsWith('http://') || target.startsWith('https://')) {
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse(target));
      final response = await request.close();
      final bytes = await response.fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk));
      result = detect(bytes: bytes.length > 8 * 1024 * 1024 ? bytes.sublist(0, 8 * 1024 * 1024) : (bytes as dynamic), fileName: target);
    } finally {
      client.close(force: true);
    }
  } else {
    final file = File(target);
    if (!file.existsSync()) {
      stderr.writeln('文件不存在：$target');
      exit(2);
    }
    final bytes = file.readAsBytesSync();
    result = isZip(bytes)
        ? detectBytes(bytes, fileName: file.uri.pathSegments.last)
        : detectText(utf8.decode(bytes, allowMalformed: true), fileName: file.uri.pathSegments.last);
  }

  stdout.writeln('carrier   ${result.carrier.code}');
  stdout.writeln('kind      ${result.kind.code}（${result.kind.label}）');
  stdout.writeln('name      ${result.name}');
  stdout.writeln('reason    ${result.reason}');
  stdout.writeln('score     ${result.score}');
  if (result.sourceIds.isNotEmpty) {
    stdout.writeln('ids       ${result.sourceIds.join(', ')}');
  }
  stdout.writeln(
    'suggested ${suggestedFileName(carrierCode: result.carrier.code, name: result.name, id: result.sourceIds.isEmpty ? '' : result.sourceIds.first)}',
  );
}
