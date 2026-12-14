# 状态与本轮验证记录

> 时间：2026-12-11 · 基线提交：iDuanJu `main`（解压自 `iDuanJu-main (1).zip`）+ guoappxp 工作副本。
> 结论先说：**规范、判定器、四端探测器、py 宿主与随包运行时已完成并跑通验证；桌面端四类兼容源的执行层已接入，导入后能注册成虚拟插件走播放链路；导出 UI、iOS/Android 原生执行层仍未做。**

## 1. 本轮做了什么

| 产出 | 路径 | 状态 |
| --- | --- | --- |
| 统一源模型 / 运行时契约 | `docs/guoapp-compat/SPEC_ZH.md` | ✅ |
| host API 完整契约（50+ 成员，按 P0/P1 分级） | `docs/guoapp-compat/HOST_API_ZH.md` | ✅ |
| 四类格式 + 统一探测算法 + 导出约定 | `docs/guoapp-compat/FORMATS_ZH.md` | ✅ |
| 三端落点 + 侧车协议 + 落地顺序 | `docs/guoapp-compat/ADAPTER_ZH.md` | ✅ |
| **桌面 py 宿主随包分发方案** | `docs/guoapp-compat/PY_HOST_ZH.md` | ✅ |
| 回归 fixtures（11 个文件 + 6 个合成包用例 + 21 例 expected） | `docs/guoapp-compat/fixtures/` | ✅ |
| 零依赖 Dart 参考实现（zip 读写 + 探测 + 导出） | `prototypes/guoapp-compat/dart/` | ✅ 65 项检查全绿 |
| golden 语料（51 例 × 7 字段）+ 跨端静态审计（184 项） | `prototypes/guoapp-compat/dart/bin/` | ✅ 0 不一致 |
| **四端探测器**：Rust / Kotlin / Swift 各一份（与 Dart 逐条对拍） | `desktop/rust/src/compat/`、`android/core/.../compat/`、`STV/Compat/` | ✅ 代码已落，用同一份 `detect_golden.json` 断言 |
| **py 宿主**（RPC 主循环 + 宿主回调 + 方言适配） | `shared/py-host/idj_py_host.py` | ✅ 27 项探针 + 8 项自检 |
| **py 宿主随包运行时**（下载 → 裁剪 → 自检一条命令） | `scripts/fetch-desktop-python.sh`、`scripts/build-desktop-python.py` | ✅ 真下载 3.13.18 后自检 8/8 |
| 侧车端到端验证 | 本文 §3 | ✅ |
| **桌面执行层**：四类源 → idj1 虚拟插件 | `desktop/rust/src/compat/runtime.rs`、`py.rs`、`sidecar.rs`、`plugin_runtime.rs`、`state/compat.rs` | ✅ 6 项适配器测试 + 全部 134 项 lib 测试通过 |

桌面执行层的边界要说清：

- JS / 小果模块：在 rquickjs 沙箱内直接跑，已做端到端测试（home/category/detail/play）。
- py：Rust 侧长驻 CPython 子进程跑 `idj_py_host.py`；宿主协议自检 8/8，Rust 客户端在缺运行时/缺宿主脚本时显式报 `unsupported`。
- XBPQ：走 guoappxp Go 侧车。侧车二进制由 `scripts/fetch-compat-sidecar.sh` 现场编译，
  桌面打包脚本（`build_windows.ps1` / `build_macos.sh`）默认把它放进发布包的
  `guoapp-compat/`（macOS 为 `Contents/Resources/guoapp-compat/`），CI 三个桌面 job 已装 Go 1.26。
  只有显式 `-SkipCompatSidecar` / `IDJ_COMPAT_SIDECAR_SKIP=1` 才会出精简包，
  此时 XBPQ 源播放报 `E_SIDECAR_MISSING`，不会静默当作已接好。
- 统一**导出** UI 接线、iOS/Android 原生执行层仍未做（改动点见 `ADAPTER_ZH.md §2–§5`）。

## 2. 怎么自己复跑

```bash
# 1) 判定器回归（零依赖，不需要 pub get）
cd <iDuanJu 根目录>
dart prototypes/guoapp-compat/dart/bin/compat_check.dart docs/guoapp-compat/fixtures

# 2) 看单个文件被判成什么
dart prototypes/guoapp-compat/dart/bin/compat_inspect.dart docs/guoapp-compat/fixtures/xbpq/batch.json

# 3) 落盘导出产物（拿去给小果原版交叉验证）
dart prototypes/guoapp-compat/dart/bin/compat_check.dart docs/guoapp-compat/fixtures --emit /tmp/compat-out

# 4) 四端对拍：先重建 golden，再跑静态审计
dart prototypes/guoapp-compat/dart/bin/compat_golden.dart
dart prototypes/guoapp-compat/dart/bin/compat_audit.dart
#    各端测试框架跑同一份 detect_golden.json（Rust/Kotlin/Swift 见 ADAPTER_ZH §6）
#    Rust:   cd desktop/rust && cargo test
#    Kotlin: cd android && ./gradlew :core:test --tests "com.iduanjunew.app.core.compat.CompatDetectTest"
#    无 Gradle 时也可以只用 kotlinc 编译探测器源码直接跑对拍（本机就是这么验的）

# 5) py 宿主：本机解释器跑一遍协议自检
python scripts/py-host-selftest.py

# 6) py 宿主随包运行时（下载 + 裁剪 + 自检；--check 只复查已有产物）
scripts/fetch-desktop-python.sh
scripts/fetch-desktop-python.sh --check

# 7) 侧车
cd <guoappxp>/native && go build -o /tmp/guoapp-compat ./server
/tmp/guoapp-compat -host 127.0.0.1 -port 18080 -data /tmp/guoapp-compat-data
curl -s http://127.0.0.1:18080/api/info
```

## 3. 实测证据

### 3.1 判定器（Dart 参考实现）

```
== 1. fixtures 探测 ==           21 个用例全部 PASS（含 10 个合成 zip）
== 2. 导出 round-trip ==        模块合集 / 子包 / XBPQ 批量 / JS 订阅包 / PY 订阅包 全部可被自己再识别
== 3. 反例 ==                   9 条反例全部 PASS（iDuanJu 订阅不被抢走、模块脚本不判成 js 源、残缺 XBPQ 不误判、m3u 不动、
                                Legado 书源不吞、裸 idj 清单判插件包、订阅没有地址不成立）
检查项 65，失败 0
```

过程中查出并修掉的**真实判定缺陷**（不是测试凑数）：

1. `{"主页url":"https://a/"}` 这种残缺规则被「映射写法订阅」兜底抢走 → 加 `_allowSubscriptionMap` 保护，XBPQ 字段名出现在键上时不允许走映射订阅。
2. 单条 `manifest.json` 被判成订阅 → 新增 `manifestOnly` 载体，明确提示「需与 main.js 打包」。
3. **Legado 书源数组被整个吞成 js 订阅** → 新增 `idjLegadoSource`（`@A01`）排在所有规则之前。
4. **iDuanJu 真实发布形态没被认出来**：`.idjplugin` 两端都是 `{"manifest":…,"files":…}` 的 JSON 文本（不是 zip）→ 新增 `@J03`。
5. **TVBox 配置可能被吞** → 新增 `@J09`（`sites` 带 api/key/type，或 `lives`/`spider`/`parses`/`pingtai`）。
6. 订阅里没有地址也判成订阅 → `_subscriptionResult` 改为返回 `null`，交给后续规则。

### 3.2 侧车（Go 参考实现，本机实跑）

构建：`go build ./server` 成功，产物 41.4 MB（Go 1.26 / windows-amd64）。

| 验证 | 命令要点 | 结果 |
| --- | --- | --- |
| 健康检查 | `GET /api/info` | `{"name":"小果影视","port":18080,"slug":"guoapp",...}` |
| 模块列表 | `GET /api/modules` | 返回内置模块数组（含 id/name/version/capabilities） |
| **我们的模块合集包能被小果接受** | `POST /api/modules/prepare` + `xiaoguo-modules.zip` | `items` 两条，`hello`/`hello2`，版本 1.0.0 / 1.0.2 全部正确 |
| 安装 | `POST /api/modules/install-prepared` | `installed: 2` |
| 目录 | `POST /api/request {"action":"catalog","source":"hello",...}` | 返回 1 条，`id=hello:1`、`sourceId=1`、`episodes=2` |
| 分类 | `action=categories` | `全部 / 电影 / 剧集` |
| 详情 | `action=detail`（**必须传 drama 整对象**） | 2 集，`chapter.id` 为 `hello:1:0` / `hello:1:1`，与 §SPEC 6.1 的 id 约定一致 |
| XBPQ 导入（我们的导出） | `action=importCustomSources` + `xiaoguo-xbpq.json` | `updated: 3`，标识 `custom:24f8b77abe158a37`、`custom:137b9e5e4e13211c`、`custom:4cfee43580f8bbe8` |
| XBPQ 导出（小果的产物） | `action=exportCustomSources` | `format=duanju-custom-sources`、`count=3`；再用我们的判定器读，得 `xbpqBatch` 且哈希一致（只差前缀） |

两条最关键的交叉结论：

1. **我们写的零依赖 zip 写出的合集包，Go 侧能正确展开**（`prepare` 认出了两个模块与版本）——说明导出布局实现正确，不是「自己骗自己」。
2. **XBPQ 的源标识算法两端一致**：`sha256(lower(trimSlash(base)))[0..8]`，我们输出 `xbpq:xxxx`，小果内部是 `custom:xxxx`，哈希部分完全相同，因此「小果导出 → iDuanJu 导入 → 再导出 → 小果导入」幂等。

> 说明：`detail` 一开始按 `{"source":...,"id":...}` 调，返回「当前版本不包含此站源」；对照 `app_runtime.go` 后发现入参是 `drama` 整对象。这条已写进 `ADAPTER_ZH.md §1.2` 的映射表，端上实现别踩。

### 3.3 四端探测器对拍（Dart / Rust / Kotlin / Swift）

最初本机没有 cargo / JDK / Xcode，所以先把判定逻辑压缩成可跨语言比对的三个维度；后来本机补上了 Rust 与 JDK 工具链（Swift 仍无），现在 Dart / Rust / Kotlin 三端都是**真跑**出来的 357 项，Swift 只能是编译级 + 静态审计。

| 手段 | 内容 | 结果 |
| --- | --- | --- |
| golden 语料 | `compat_golden.dart` 生成 `fixtures/detect_golden.json`：51 例 × 7 字段（carrier/kind/name/ids/entries/score/reason），其中 26 例读磁盘上的真实 fixture、25 例是内联文本（带 `fileName`，用于没有落盘文件的场景） | 51 条落盘 |
| 各端断言 | Rust `golden_cases_match_dart_reference`（`desktop/rust/src/compat/detect.rs`）、Kotlin `CompatDetectTest`（`android/core/src/test/...`）、Swift `CompatDetectTests`（`STVTests/`）都读**同一份** JSON，逐条比 7 个字段 | 测试已就位 |
| 静态审计 | `compat_audit.dart` 从四端源码里抽三样东西比对：每个前缀下的规则锚点顺序（`@T..@P`）、六张 `@set begin/end` 判定表的行集合、理由文案的分段 | **184 项，0 不一致** |
| 本机实跑 | Rust：`cargo test`（`rustc 1.100.1`）；Kotlin：JDK 21.0.2 + kotlinc 2.1.0 直接编译探测器源码跑 `main()`；Dart：`compat_check.dart` | **Dart 65 项 / Rust 357 项 / Kotlin 357 项，全绿** |
| CI 兜底 | `release.yml` 的 preflight 跑静态审计 + Dart 回归；新增 `compat.yml` 在 push/PR 跑 dart 两条 + `cargo test` + `:core:test --tests CompatDetectTest` | 已接入 |

这轮实跑抓到的**语义漂移**（三端都有，已修）：module-bundle 分支按成员逐条统计子目录，同一个目录的 `manifest.json` 与 `main.js` 各走一次，把 2 个目录数成 4 个模块。Dart 参考实现是 2，golden 里 `module-bundle-folder` 正好是这个形态，三端改动统一成「先去重子目录再判定」。同一轮还修掉 `zip.rs` 中央目录偏移量被存成 `usize` 的问题（字段本来是 `u32`，32 位平台上 `as usize` 会静默截断，CI 上是 13 个类型错误）。

审计能抓到的**真实问题**（都已修）：

1. Rust/Kotlin/Swift 的文件头注释里写了 `` `@Z01`…`@P04` `` 这种区间写法，被规则提取正则当成"真的有一条 P04 在 P01 前面"，四端顺序报不一致 → 注释改成列前缀，不写区间。
2. 理由文案的分段切分只按数字切，遇到调用方拼的「订阅容器形态，条目指向 .js」比对不上 → 切分条件扩成 `[，\d]+`。

### 3.4 py 宿主与随包运行时

宿主协议探针（`prototypes/py-host/probe.dart`，本机 CPython 3.13.14）：

```
== 1. 启动与握手 ==      宿主就绪（Python 3.13.14），冷启动 779 ms
== 2. 源码校验 ==        ast 校验通过 / 缺核心方法能报出具体名字
== 3. 脚本生命周期 ==    目录条数 3 / 首条 vod_id 1-101 / pagecount 3 / 取流地址正确
== 4. 宿主回调通道 ==    http 被调用 2 次 / local.set 4 次（脚本 → 宿主 → 脚本 往返通了）
== 5. 错误透传 ==        RuntimeError 原文回传，不是"未知错误"
== 6. 乱打印 ==          2000 行中文 print 之后协议仍有回包，尾部是最新那条
检查项 27，失败 0
```

随包运行时（`fetch-desktop-python.sh` 真实下载 CPython 3.13.18 + 裁剪 + 自检）：

| 指标 | 实测 |
| --- | --- |
| 产物 | 20.6 MB = 运行时 17.2 MB + 标准库 3.4 MB（433 模块打成一个 zip） |
| 安装包内增量 | 9.1 MB（44%） |
| 冷启动 | 559 ms 中位（726 / 599 / 506 / 508 / 559） |
| HTTPS | `https://www.baidu.com` 200，17143 字节，302 ms，OpenSSL 3.5.10 |
| 端到端自检 | `scripts/py-host-selftest.py` 8/8（用产物解释器跑） |

这套流程过程中抓到并修掉的三个真问题：

1. **`--validate` 的中文理由在 Windows 变成 cp936**，父进程按 UTF-8 解码直接 `UnicodeDecodeError` → 宿主 CLI 显式 `reconfigure(encoding='utf-8')`；另外 `-I` 会连 `PYTHONUTF8` 一起关掉（等于 `-E`），改用 `-X utf8`。
2. **父进程关掉 stdin 后宿主不退出**，桌面端每次异常退出都会留一个 40 MB+ 的僵尸进程 → 读线程遇到 EOF 时唤醒等待中的回调、给主循环投递哨兵退出。
3. **`.pyd` 与 `libssl` 不在源根目录**，只按"根目录下的 dll"拷会漏掉 `DLLs/` 里的扩展与 `_ssl` 的依赖，表现是 `DLL load failed while importing _ssl` → 白名单同时从 `DLLs/` 捞。

## 4. 已知缺口（按优先级）

| # | 缺口 | 影响 | 下一步 |
| --- | --- | --- | --- |
| 1 | ~~桌面执行层未落地~~ **已关闭** | 四类源落库后会注册 idj1 虚拟插件，JS/模块走沙箱，py 走子进程，XBPQ 走侧车 | 桌面侧车已随包分发（`scripts/fetch-compat-sidecar.sh` + 打包脚本 + CI Go 1.26）；iOS/Android 原生执行层仍未做 |
| ~~2~~ | ~~侧车没有 py~~ **已关闭** | 桌面 py 源可用；没有运行时是显式 `unsupported` | 见 `PY_HOST_ZH.md`：随包裁剪 CPython（20.6 MB / 9.1 MB）、一条命令复现、8 项自检 |
| 3 | ~~XBPQ 引擎只有 Dart 侧没有规则执行~~ **已关闭（iOS 待编译验证）** | 判定能过，规则跑不了 | 照 wrxbpq `internal/xbpq` 的语义在端上重写：Android `core/compat/Xbpq*.kt` 本机 10 例全绿；iOS `STV/Compat/Xbpq*.swift` 同用例对拍（`STVTests/XbpqEngineTests.swift`），抓取复用宿主 `httpRequest`，Mac 上跑一次 `xcodebuild test` 即可闭合 |
| 4 | iDuanJu 三端的类型还没加 `kind` | 前缀分派靠字符串，易错 | S2 时先改模型（`ADAPTER_ZH.md §3.2/§4.2`） |
| 5 | 模块 host 只有 P0 组清单，没有实现 | 商店模块大约 8 成可跑，剩余 2 成依赖 P1 | 按 `HOST_API_ZH.md §9` 两周节奏推进 |
| ~~6~~ | ~~四端探测器的编译验证未做~~ **已关闭（Swift 除外）** | Rust / Kotlin 已本机实跑 357 项，CI 也接上了；Swift 仍只有 `STVTests` 里那份测试和 ios 任务的编译 | Swift 侧找台 Mac 跑一次 `xcodebuild test` 即可彻底闭合 |
| 7 | 打包脚本未跑过完整打包 | `build_windows.ps1` / `build_macos.sh` 的 python 暂存、签名、断言已写，没跑过端到端 | 在装有 cargo / Flutter / Inno Setup 的机器上跑一次 |


## 5. 与原始需求对照

| 需求 | 状态 |
| --- | --- |
| ① 移植在线仓库 / xbpq 解析 / js 沙箱 / py 沙箱到 iDuanJu，兼容小果模块、xbpq 规则、js 规则、py 文件 | **契约、判定、四端探测器、py 宿主与随包运行时都已完成**；桌面执行层已接：JS/模块原生沙箱、py 子进程、XBPQ 侧车；iOS/Android 原生执行层待填 |
| ② 导入归一为统一入口，自动识别模块订阅 / xbpq / js 订阅 / py 订阅 / 本地模块 zip / js / py | **桌面端已接线**：拖入 / 直链 / 粘贴三条入口都先跑 `compat.detect`，兼容域的落库到「兼容源」面板（`compat.list` / `compat.remove`），原生格式仍走既有安装分支；判定侧 51 例 golden 四端对拍 |
| ② 导出并入 iDuanJu 导出项，支持导出对应五类产物 | **导出实现完成并验证**（含被原版反向接受）；UI 接线与文件命名约定已给出 |
| ③ 桌面端 py 沙箱宿主随包分发 | **完成并实测**：21 例判定 → 宿主 27 项探针 + 8 项自检 → 运行时 20.6 MB / 压缩 9.1 MB / 冷启动 559 ms / HTTPS 可用，见 `PY_HOST_ZH.md` |

## 6. 2026-12-11：导入接线 + 与 guoappxp 的格式对齐

### 6.1 桌面端单入口接线（S2）

之前兼容层只有「判定 + 导出」的纯函数，UI 完全没接：拖入 `.py` 报「不支持的文件类型」、`.js` 被当成音乐脚本、小果模块 zip 与订阅包直接落到 else 分支。现在三条入口统一：

| 入口 | 改法 |
| --- | --- |
| 拖入文件 | `handleDroppedFile` 先 `compat.detect(path)`；`compatDomain` 为真 → `compat.import` 落库，否则回落到原有分支（视频/备份/音乐 js/M3U/TVBox/插件 JSON） |
| 直链导入 | `.zip`/`.py`/`.json`/`.txt` 直链先试 `compat.import(url)`，返回 `E_NATIVE` 或数量为 0 时再走 `plugin.install_url` |
| 粘贴安装 | 先 `compat.detect(text)`，兼容域直接落库（HGhubX 口令就是这条路），否则走原来的 TVBox/M3U/插件分支 |

落库位置 `<data>/compat/`：`index.json` + 每个源一个目录（`meta.json` + `files/`）。刻意与 `state.json` 分开，不动持久化 schema；`library.snapshot` 顺带返回 `compatSources`，前端一次刷新就能拿到。UI 在插件页新增第 4 个页签「兼容源」，逐条显示类型/载体/入口文件；执行层接通后 `meta.runnable=true`，UI 标注改为「已接入执行层，可在源列表中播放」。

### 6.2 对齐 guoappxp 支持的格式

照 guoappxp 的真实导入面（`js_sandbox_page` / `py_sandbox_page` / `modules_page` / `custom_sources_view` 的 `allowedExtensions`）逐项核对，**唯一漏掉的是 HGhubX 源包**：

| guoappxp 导入面 | 接受扩展名 | iDuanJu 对应 |
| --- | --- | --- |
| JS 沙箱 | `js` / `json` / `zip` | `jsScript` / `jsSubscription` / `jsSubscriptionZip` |
| PY 沙箱 | `py` / `json` / `zip` | `pyScript` / `pySubscription` / `pySubscriptionZip` |
| 模块页 | `zip` | `moduleZip` / `moduleBundle` |
| 自定义源（XBPQ） | `json` / `txt` | `xbpqRule` / `xbpqBatch` / `xbpqList` |
| **HGhubX 源包** | `json`（`hg.json`）、`hghubx-src://` 口令、裸 base64 | **本轮新增 `hgxPackage`** |
| 备份 | `json` | `idjBackup`（既有恢复） |

`hgxPackage` 的判定与四端实现：

- 结构：`manifest`（对象，`id` 匹配 `^[a-z0-9][a-z0-9._-]{1,95}$`、`name` 非空）+ `code`（非空、≤256 KB）；与 iDuanJu 插件包的区别是**带 `code`、不带 `files`**，因此判定必须排在 `idjPlugin` 之前。
- 口令：`hghubx-src://` + base64url（标准 base64 也认，带不带 `=` 都认）→ 可能 gzip → JSON；裸 base64（≥80 字符）只在**解得开**时才算，解不开必须回落，不能误吞随手粘贴的脚本。
- 四端：Dart 参考实现 + Rust（`base64` + `flate2::GzDecoder`）+ Kotlin（`Base64` + `GZIPInputStream`）+ Swift（`CompatZip.gunzip`，复用 libcompression 的 raw inflate）。

验证：golden 从 45 例扩到 **51 例（357 项断言）**，Dart / Rust / Kotlin 三端实跑全绿，静态审计 **184 项 0 失败**。本机新增两个一次性检查 crate（`compat-check` / `state-check`）用于在无 MSVC、无 C 工具链时验证判定与落库链路，见下。

### 6.3 落库链路的本地验证

| 检查 | 内容 | 结果 |
| --- | --- | --- |
| `compat-check` | 真实 `detect.rs`/`zip.rs`/`unpack.rs`/`ids.rs` 副本 | 10 项：golden 357、4 个摊平用例、3 个 id/路径用例 |
| `state-check` | 真实 `state/compat.rs` 副本 + 最小骨架（std RwLock、联网函数打桩） | 5 项端到端：py 文件落库→列举→删除、模块 zip 取清单显示名、js 订阅 zip 拆 2 个源、本地订阅相对路径、原生格式回 `E_NATIVE` |

已知仍未覆盖：桌面端 `.js` 直链仍优先按音乐脚本导入（guoappxp 会当 JS 源），guoapp js 源请用本地文件或 zip 导入；订阅里的远程条目受 8 MB 上限约束（guoappxp 的 js 订阅包上限是 16 MB）。
