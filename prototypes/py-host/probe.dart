// ignore_for_file: avoid_print
/// Python 宿主端到端探针：真的起一个 python 子进程，跑 `spider_demo.py`。
///
/// 它导入的是**生产代码** `desktop/lib/core/py_host.dart`，不是另写一份客户端，
/// 所以这里跑绿就等于「客户端 + 协议 + 宿主脚本 + shared/tvbox/py 脚本库」这条链通了。
///
/// 用法（仓库根目录）：
///   dart prototypes/py-host/probe.dart
///   dart prototypes/py-host/probe.dart --python C:/path/to/python.exe
///
/// 宿主回调（`_idj_host.call`）在这里用**固定假数据**回答，不联网：探针要证明的是
/// 通道，不是某个站点的可用性。
library;

import 'dart:convert';
import 'dart:io';

import '../../desktop/lib/core/py_host.dart';

int checks = 0;
int failures = 0;

void check(String label, Object? actual, Object? expected) {
  checks++;
  final ok = '$actual' == '$expected';
  if (!ok) failures++;
  print('  [${ok ? 'PASS' : 'FAIL'}] $label：$actual${ok ? '' : ' ≠ 期望 $expected'}');
}

void checkTrue(String label, bool ok, [String detail = '']) {
  checks++;
  if (!ok) failures++;
  print('  [${ok ? 'PASS' : 'FAIL'}] $label${detail.isEmpty ? '' : '（$detail）'}');
}

Future<void> main(List<String> args) async {
  final root = Directory.current.path;
  final pythonOverride = _flag(args, '--python');
  final python = pythonOverride ?? resolvePython() ?? _fallbackPython(root);
  final script = '$root/shared/py-host/idj_py_host.py';
  final tvboxPy = '$root/shared/tvbox/py';
  final spiderPath = '$root/prototypes/py-host/spider_demo.py';

  print('python  = ${python ?? '(未找到)'}');
  print('host    = $script');
  print('spider  = $spiderPath');
  if (python == null || !File(script).existsSync() || !File(spiderPath).existsSync()) {
    stderr.writeln('缺 python 运行时或脚本，先看 docs/guoapp-compat/PY_HOST_ZH.md §3');
    exit(2);
  }

  // ABI 回调：只实现探针要用的几个，全部确定性回答。
  final cache = <String, Object?>{};
  final calls = <String>[];

  print('\n== 1. 启动与握手 ==');
  final stopwatch = Stopwatch()..start();
  final host = await PyHost.start(
    python: python,
    script: script,
    tvboxPy: tvboxPy,
    onHostCall: (String name, Map<String, Object?> callArgs) async {
      calls.add(name);
      switch (name) {
        case 'http':
          final url = '${callArgs['url']}';
          final path = Uri.parse(url).path;
          if (path.startsWith('/list/')) {
            return <String, Object?>{
              'code': 200,
              'url': url,
              'headers': <String, Object?>{
                'content-type': <String>['text/html; charset=utf-8'],
              },
              'body': '<html><body>'
                  '<a href="/v/101">示例影片一</a>'
                  '<a href="/v/102">示例影片二</a>'
                  '<a href="/v/103">示例影片三</a>'
                  '</body></html>',
            };
          }
          return <String, Object?>{
            'code': 200,
            'url': url,
            'headers': <String, Object?>{},
            'body': '<html><head><title>示例影片一</title></head><body></body></html>',
          };
        case 'local.set':
          cache['${callArgs['ns']}/${callArgs['k']}'] = callArgs['v'];
          return 'succeed';
        case 'local.get':
          return cache['${callArgs['ns']}/${callArgs['k']}'];
        case 'local.delete':
          cache.remove('${callArgs['ns']}/${callArgs['k']}');
          return 'succeed';
        case 'log':
          return null;
        default:
          throw StateError('探针未实现的宿主调用：$name');
      }
    },
  );
  stopwatch.stop();
  checkTrue('宿主就绪', host.alive, '${host.info}');
  print('  冷启动 ${stopwatch.elapsedMilliseconds} ms');

  print('\n== 2. 静态校验（宿主内 ast 解析）==');
  final validate = await host.validate(File(spiderPath).readAsStringSync());
  check('ok', validate['ok'], true);
  final methods = (validate['methods'] as List?)?.map((m) => '$m').toList() ?? const [];
  checkTrue('识别到核心方法', methods.contains('categoryContent') && methods.contains('playerContent'),
      methods.join(','));
  final badValidate = await host.validate('class Spider:\n  def homeContent(self, f):\n    return 1\n');
  check('缺核心方法要报错', badValidate['ok'], false);

  print('\n== 3. 脚本生命周期 ==');
  final categories = await host.call(spiderPath, <String, Object?>{'action': 'categories'});
  final classes = (categories['class'] as List?)?.cast<Map>() ?? const [];
  check('分类数', classes.length, 2);
  check('分类名', classes.isNotEmpty ? classes.first['type_name'] : '', '电影');

  final catalog = await host.call(
    spiderPath,
    <String, Object?>{'action': 'catalog', 'category': '1', 'page': 1},
  );
  final items = (catalog['list'] as List?)?.cast<Map>() ?? const [];
  check('目录条数', items.length, 3);
  check('首条 vod_id', items.isNotEmpty ? items.first['vod_id'] : '', '1-101');
  check('首条标题', items.isNotEmpty ? items.first['vod_name'] : '', '示例影片一');
  check('pagecount', catalog['pagecount'], 3);

  final search = await host.call(
    spiderPath,
    <String, Object?>{'action': 'search', 'query': '测试', 'page': 1},
  );
  final hits = (search['list'] as List?)?.cast<Map>() ?? const [];
  check('搜索结果', hits.isNotEmpty ? hits.first['vod_name'] : '', '搜索结果：测试');

  final detail = await host.call(spiderPath, <String, Object?>{'action': 'detail', 'vodId': '1-101'});
  final episodes = (detail['list'] as List?)?.cast<Map>() ?? const [];
  check('详情条数', episodes.length, 1);
  check('标题来自详情页', episodes.isNotEmpty ? episodes.first['vod_name'] : '', '示例影片一');
  check('播放串', episodes.isNotEmpty ? episodes.first['vod_play_url'] : '',
      r'第1集$1-101-0#第2集$1-101-1');

  final play = await host.call(
    spiderPath,
    <String, Object?>{'action': 'resolve', 'flag': '演示线路', 'playId': '1-101-0'},
  );
  check('取流地址', play['playUrl'], 'https://cdn.example.com/1-101-0/index.m3u8');
  check('取流 header', (play['header'] as Map?)?['Referer'], 'https://demo.example.com/');

  print('\n== 4. 宿主回调通道（脚本 → 宿主 → 脚本）==');
  checkTrue('http 被调用过', calls.contains('http'), calls.where((c) => c == 'http').length.toString());
  checkTrue('local.set 被调用过', calls.contains('local.set'), calls.length.toString());
  check('缓存写入探针侧可见', cache['py-demo/last-page-1'], 1);
  check('取流后缓存更新', cache['py-demo/last-play'], '1-101-0');

  print('\n== 5. 错误不吞（脚本抛错要带原文回传）==');
  final brokenPath = '$root/prototypes/py-host/_broken.py';
  File(brokenPath).writeAsStringSync(
    'from base.spider import Spider\n\n\nclass Spider(Spider):\n'
    '    def getName(self): return "坏源"\n'
    '    def init(self, extend=""): pass\n'
    '    def homeContent(self, filter): return {}\n'
    '    def categoryContent(self, tid, pg, filter, extend):\n'
    '        raise RuntimeError("故意炸一个")\n'
    '    def detailContent(self, ids): return {}\n'
    '    def searchContent(self, key, quick, pg="1"): return {}\n'
    '    def playerContent(self, flag, pid, vipFlags=None): return {}\n',
  );
  try {
    await host.call(brokenPath, <String, Object?>{'action': 'catalog', 'category': '1', 'page': 1});
    check('脚本异常应上抛', '没有抛', '应抛 PyHostException');
  } on PyHostException catch (error) {
    checkTrue('脚本异常已上抛', error.message.contains('故意炸一个'), error.message);
  }

  print('\n== 6. 脚本乱打印不许污染协议（中文 Windows cp936 + 管道缓冲）==');
  final noisyPath = '$root/prototypes/py-host/_noisy.py';
  File(noisyPath).writeAsStringSync(
    'from base.spider import Spider\n\n\nclass Spider(Spider):\n'
    '    def getName(self): return "吵闹源"\n'
    '    def init(self, extend=""): pass\n'
    '    def homeContent(self, filter): return {"class": [], "list": []}\n'
    '    def categoryContent(self, tid, pg, filter, extend):\n'
    '        for i in range(2000):\n'
    '            print("红果-第%d步-中文日志" % i)\n'
    '        return {"list": [{"vod_id": "x", "vod_name": "打印之后仍然能返回"}]}\n'
    '    def detailContent(self, ids): return {}\n'
    '    def searchContent(self, key, quick, pg="1"): return {}\n'
    '    def playerContent(self, flag, pid, vipFlags=None): return {}\n',
  );
  final noisy = await host.call(
    noisyPath,
    <String, Object?>{'action': 'catalog', 'category': '1', 'page': 1},
    timeout: const Duration(seconds: 30),
  );
  final noisyItems = (noisy['list'] as List?)?.cast<Map>() ?? const [];
  check('打印 2000 行后仍有回包', noisyItems.isNotEmpty ? noisyItems.first['vod_name'] : '', '打印之后仍然能返回');
  final noisyLogs = host.logs.where((line) => line.startsWith('红果-')).toList();
  // 客户端只留最后 500 行（内存上限），所以这里比"尾部完整"而不是"全量"。
  checkTrue('日志按 UTF-8 落到 stderr 且保留尾部', noisyLogs.length >= 500, '${noisyLogs.length} 行');
  checkTrue('尾部是最新的那条', noisyLogs.isNotEmpty && noisyLogs.last.contains('第1999步'),
      noisyLogs.isEmpty ? '无' : noisyLogs.last);
  checkTrue('中文没被 cp936 打坏', noisyLogs.isNotEmpty && noisyLogs.every((l) => l.contains('中文日志')),
      noisyLogs.isEmpty ? '无' : noisyLogs.first);
  await host.dispose(noisyPath);
  File(noisyPath).deleteSync();

  print('\n== 7. 关闭 ==');
  await host.dispose(spiderPath);
  await host.dispose(brokenPath);
  await host.close();
  checkTrue('进程已结束', !host.alive);
  File(brokenPath).deleteSync();
  final logs = host.logs.where((line) => line.trim().isNotEmpty).toList();
  checkTrue('脚本/宿主日志走 stderr（不污染协议）', logs.isEmpty || logs.every((l) => !l.contains('"ok"')),
      logs.isEmpty ? '无日志' : '${logs.length} 行');

  print('\n检查项 $checks，失败 $failures');
  if (failures > 0) exit(1);
}

String? _flag(List<String> args, String name) {
  final index = args.indexOf(name);
  if (index >= 0 && index + 1 < args.length) return args[index + 1];
  return null;
}

/// 兜底：本机 PATH 上找不到 `python3` 时，探 Windows 常见的 `python` 别名。
String? _fallbackPython(String root) {
  for (final name in <String>['python', 'python3', 'py']) {
    try {
      final result = Process.runSync(name, <String>['-c', 'import sys;print(sys.executable)']);
      if (result.exitCode == 0) return '${result.stdout}'.trim();
    } catch (_) {
      // 继续试下一个
    }
  }
  return null;
}

/// 让 dart analyze 不抱怨未使用的 jsonEncode（探针里保留一段可视化输出用）。
String debugJson(Object? value) => jsonEncode(value);
