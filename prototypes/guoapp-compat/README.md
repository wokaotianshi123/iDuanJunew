# 小果兼容层 · 可运行参考实现（Dart）

**这些文件不在任何构建里**（没有 pubspec，也不被 `desktop/` 引用）。它们是判定的**唯一可执行定义**，用于：

- 三端移植时对拍（Swift / Kotlin / Rust 各写一份，行为必须与这里一致）；
- 评审时快速验证「这个文件会被判成什么」；
- 生成导出产物，拿去给小果原版做交叉验证。

## 用法

```bash
# 全量回归（18 用例 + 5 类导出 round-trip + 6 条反例，共 59 项检查）
dart prototypes/guoapp-compat/dart/bin/compat_check.dart docs/guoapp-compat/fixtures

# 看单个文件/URL
dart prototypes/guoapp-compat/dart/bin/compat_inspect.dart docs/guoapp-compat/fixtures/py/source.py

# 导出产物落盘
dart prototypes/guoapp-compat/dart/bin/compat_check.dart docs/guoapp-compat/fixtures --emit /tmp/out
```

零外部依赖（只用 `dart:io` / `dart:convert` / `dart:typed_data`），所以不需要 `pub get`。

## 文件

| 文件 | 职责 | 对应规范 |
| --- | --- | --- |
| `lib/compat_zip.dart` | zip 中央目录读取 + stored 写入 + CRC32 | `FORMATS §6.4` |
| `lib/compat_detect.dart` | 四类探测、`Carrier`/`CompatKind` 枚举、`xbpq:` 标识算法、sha256 | `FORMATS §6`、`SPEC §3.1` |
| `lib/compat_export.dart` | 模块合集 / 单模块 / XBPQ 批量 / 脚本订阅包 + 固定文件名 | `FORMATS §7` |
| `bin/compat_check.dart` | 回归检查器 | — |
| `bin/compat_inspect.dart` | 单输入探测 | — |

## 移植到三端时的注意

1. **只读中央目录**：不要为了判定把 8 MB 的包整体解压。Dart 版只解 `manifest.json`（≤64 KB）与 `xiaoguo.json`。
2. **判定顺序不能重排**：`idjPlugin` 先于 `moduleZip`（两者都用 `manifest.json`，靠清单字段区分）。
3. **订阅映射写法的保护**（`_allowSubscriptionMap`）：XBPQ 字段名出现在键上时不允许走「{源名: 地址}」兜底，否则残缺规则会被当成订阅。
4. **JSON 容错只有一层**：BOM、Windows 反斜杠路径、尾逗号/注释之外，不允许再放宽；否则真实坏文件会被静默装成空源。
5. **导出保持 2 空格缩进、`&<>` 不转义**：否则同一份源在两端 diff 永远不干净。

## 已知取舍

- zip 写入只做 stored（不压缩）：产物比真实 zip 大 2–3 倍，但零依赖、可读、便于交叉验证。三端落地时换平台自带压缩即可，布局不变。
- `xbpqSourceId` 里手写了 sha256：Dart 标准库没有摘要，又不引 `crypto` 包。三端直接用各自的标准库。
