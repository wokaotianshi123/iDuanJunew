/// 导入文件选择器的扩展名清单。
///
/// 之前每个调用点各写一份 `allowedExtensions`，已经漂移：**全都没有 `py` 和 `zip`**，
/// 于是 Windows 端在文件选择框里看不到 `.py` 源和小果模块 `.zip` —— 用户以为
/// 「不支持导入」，其实是选择器把它们过滤掉了。
///
/// 桌面端兼容层（`rust/src/compat/detect.rs`）本来就支持 `pyScript` / `pySubscription` /
/// `moduleZip` / `moduleBundle`，所以这里按**后端真实能力**列全，而不是按历史习惯。
library;

import 'package:file_picker/file_picker.dart' show FileType;

/// 兼容源 + 插件 + 配置的完整扩展名集合（插件页 / 首页 / 引导页共用）。
const List<String> kImportExtensions = [
  // idj1 插件与备份
  'idjplugin',
  'idjbackup',
  // 兼容源：脚本
  'js',
  'py',
  // 兼容源：订阅清单 / 规则 / TVBox 配置
  'json',
  // 兼容源：小果模块包（zip）
  'zip',
  // 频道列表
  'm3u',
  'm3u8',
  // 本地媒体
  'mp4',
  'mkv',
  // 纯文本规则
  'txt',
];

/// 只导备份时的清单（保持原有语义，别把一堆源文件混进备份恢复流程）。
const List<String> kBackupExtensions = ['idjbackup'];

/// 只导 M3U 频道列表时的清单。
const List<String> kM3uExtensions = ['m3u', 'm3u8', 'json', 'txt'];

/// `file_picker` 在 Windows 上用 `COMDLG_FILTERSPEC` 拼 `*.js;*.py;*.zip` 过滤器，
/// 只要扩展名在清单里就能看到，不受系统文件关联影响。
///
/// 但有两种情况下清单会漏：
/// - 用户把源文件改名成别的后缀（`.js.txt`、`.py.bak`）
/// - 上游发的是 `.7z` / `.rar` 之类我们没列的压缩包
///
/// 所以导入入口额外提供一个「显示所有文件」的开关，选不到时能兜底。
/// 默认 false：保持清单过滤，避免把图片/视频混进源导入。
const bool kShowAllFilesByDefault = false;

/// 传给 `FilePicker.platform.pickFiles` 的 `type`：
/// 开关打开时用 [FileType.any]（Windows 上不过滤），否则用 [FileType.custom]。
FileType pickerTypeFor(bool showAll) =>
    showAll ? FileType.any : FileType.custom;

/// 与 [pickerTypeFor] 配套的扩展名参数（any 模式下必须传 null）。
List<String>? pickerExtensionsFor(List<String> extensions, bool showAll) =>
    showAll ? null : extensions;

