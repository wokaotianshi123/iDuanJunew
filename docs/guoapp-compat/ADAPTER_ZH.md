# 三端适配层与侧车协议

> 本轮交付的是「架构 + 规范 + 可跑基线」。本文给出每条能力在三个代码基里的**确切落点**（文件/类型/函数）、侧车协议（已实测）、落地顺序与验收标准。
> 动代码前的约定见 [`SPEC_ZH.md`](SPEC_ZH.md)，格式细节见 [`FORMATS_ZH.md`](FORMATS_ZH.md)。

## 0. 四层结构

```
┌──────────────────────────────────────────────────────────┐
│ UI：统一导入 / 统一导出（三端各自一套，交互一致）            │
├──────────────────────────────────────────────────────────┤
│ 探测器 + 导出器：detect() / buildExport()（三端同一份判定表） │
├──────────────────────────────────────────────────────────┤
│ 源适配层：guoapp: / xbpq: / js: / py: 四种源 → 本端源模型    │
├──────────────────────────────────────────────────────────┤
│ 执行层：iOS QuickJS+CPython ｜ Android QuickJS+Python      │
│         ｜ 桌面 rquickjs（无 py）｜ 侧车 Go 服务（对照基准） │
└──────────────────────────────────────────────────────────┘
```

探测器与导出器是**纯函数**，是三端唯一必须逐字一致的部分；执行层允许各端用自己已有的引擎。

## 1. 侧车（本轮已跑通的基线）

侧车 = 把 guoappxp 的 `native/server`（Go）编成独立进程，iDuanJu 通过本地回环 HTTP 调它。两端同为 GPL-3.0，许可兼容。

### 1.1 启动

```bash
# 构建（需 Go 1.26+；实测产物 41 MB）
cd <guoappxp>/native && go build -o idj-guoa-compat.exe ./server
# 运行
./idj-guoa-compat.exe -host 127.0.0.1 -port <随机端口> -data <用户数据目录>/guoapp-compat
```

- 端口由宿主选空闲端口后传入，**不要固定 8000**，避免与用户其它服务冲突。
- `-data` 指向 iDuanJu 自己的数据目录下 `guoapp-compat/`，卸载/重置时整目录删除即可。
- 侧车只监听 `127.0.0.1`；不要传 `0.0.0.0`（默认值），否则等于把源暴露到局域网。
- 健康检查：`GET /api/info` → `{"name","version","port","ffmpeg","slug"}`。带 `ffmpeg:""` 表示加密源不可播，属正常。

### 1.2 端点映射（全部实测通过）

统一信封：`POST /api/request`，body `{"action": "...", ...}`，回包 `{"ok": true, "data": ...}` 或 `{"ok": false, "error": "..."}`。

| 兼容层操作 | 侧车调用 | 关键参数 |
| --- | --- | --- |
| 分类列表 | `action=categories` | `source` |
| 目录 | `action=catalog` | `source,page,category,query,force` |
| 搜索 | `action=catalog` | `query` 非空即搜索 |
| 详情 | `action=detail` | `drama:{id,source,sourceId,title,episodes}`（**整对象，不能只给 id**） |
| 取流 | `action=resolve` | `sequence`（见 guoappxp `nativeBeginPlayback`） |
| 自定义源列表 | `action=customSources` | — |
| 新增/改/删 XBPQ | `action=addCustomSource` / `updateCustomSource` / `removeCustomSource` | `name,base,rule,kind` / `source` |
| XBPQ 导入 | `action=importCustomSources` | `content`（正文，支持 URL） |
| XBPQ 导出 | `action=exportCustomSources` | `ids[]`，回 `{content,filename}` |
| 站点反推规则 | `action=analyzeCustomSourceSite` | `base` |
| 模块列表 | `GET /api/modules` | — |
| 仓库清单 | `GET /api/modules/index` | — |
| 仓库配置 | `GET/POST /api/modules/repositories` | `{repositories:[{name,url}],active}` |
| 模块准备（展开、勾选） | `POST /api/modules/prepare` | body 为 zip 字节，回 `items[{token,id,name,version,adult,installed}]` |
| 模块安装 | `POST /api/modules/install-prepared` | `{items:[{token,name}]}` |
| 模块卸载 / 重置 | `POST /api/modules/uninstall` / `reset` | `{id}` / `{ids}` |
| 模块导出 | `POST /api/modules/export` | `{ids}` → `{content(base64 zip), names, count}` |
| JS 源列表/脚本/激活 | `GET /api/js/sources` / `/api/js/source?id=` / `/api/js/active` | — |
| JS 抓取/播放 | `/api/js/fetch`、`/api/js/stream`、`/api/js/playback` | 见 `server/js_sources.go` |

**侧车没有的东西**（必须在端上自己做）：

- **py 沙箱**：guoappxp 的 Python 走 Flutter 侧的 `py_bridge`（桌面 = 随包 `python/python.exe` + `py_spider_host.py`，移动端 = Chaquopy/内嵌 CPython），不在 Go 服务里。
- **js 订阅的拉取与入库**：在 Flutter/Dart 侧完成（下载、写盘、meta 抽取）。
- 模块/源的「显示分组、成人开关、权限」等产品逻辑。

### 1.3 什么情况下用侧车、什么时候必须原生

| 场景 | 建议 |
| --- | --- |
| 桌面端先跑通四类源（不含 py） | ✅ 侧车，一周内可用 |
| 桌面端要 py 源 | ⚠️ 侧车不带 py，需另配 python 宿主（可移植 `py_spider_host.py`，同许可） |
| iOS / Android | ❌ 不引入侧车（多进程在移动端生命周期管理成本高、审核风险大），直接原生 |
| 行为对照 / 回归 | ✅ 侧车当「标准答案」，原生实现对不上时以它为准 |

## 2. 桌面端（Rust `idj_core` + Flutter）

### 2.1 新增（Rust）

| 文件 | 内容 |
| --- | --- |
| `desktop/rust/src/compat/mod.rs` | 模块入口：`pub mod detect; pub mod guoapp; pub mod xbpq; pub mod sidecar;` |
| `desktop/rust/src/compat/detect.rs` | `pub fn detect(bytes: &[u8], file_name: &str) -> DetectResult`（与 Dart 版逐条等价，含 zip 中央目录判定） |
| `desktop/rust/src/compat/xbpq.rs` | 规则引擎：截取/修饰符/`j:`/Base64/`p:`/模板家族/占位符。可直接对照 wrxbpq `internal/xbpq`（同语言，逻辑可直接搬） |
| `desktop/rust/src/compat/guoapp.rs` | 模块源适配：manifest 解析 + host 对象（P0 组）+ 目录/详情/取流映射到 `PluginDoc`/TVBox 站点模型 |
| `desktop/rust/src/compat/sidecar.rs` | 侧车进程管理：启动/健康检查/端口/优雅退出/崩溃重启（上限 3 次） |
| `desktop/rust/src/compat/export.rs` | 导出器（三种产物 + 固定文件名） |

Rust 侧注意：
- `idj_core` 现为 `rquickjs 0.9`，模块 host 对象要按 JS→Rust 值映射重写，`any` 类型映射是主要工作量。
- 现无 Python：`py:` 源在桌面端第一版应报 `unsupported`（`SPEC_ZH.md §9` 要求显式报错，不静默少装）。
- HTML 解析已有 `scraper`，xbpq 的截取是字符串扫描，不要误用 DOM 解析（语义不同：xbpq 的 `&&` 是纯文本边界）。

### 2.2 新增（Dart/Flutter）

| 文件 | 改动 |
| --- | --- |
| `desktop/lib/core/models.dart` | 加 `CompatSourceKind` 与 `CompatSource` 模型（含 `sourceId` 前缀、`adult`、`enabled`） |
| `desktop/lib/core/controller/app_controller_plugins.dart` | 加 `importUnified(...)` / `exportUnified(...)`，内部先调 `ffi_bridge` 的 detect，再按 carrier 分派 |
| `desktop/lib/screens/plugins_screen.dart` | 现有「导入本地文件 / 备份」按钮（第 187 行附近）改为统一入口；增加类型选择与预检结果弹层 |
| `desktop/lib/screens/plugins_screen_settings.dart` | 导出区（`.idjbackup` 那一组，约 663–674 行）追加「导出小果模块 / XBPQ / JS 订阅 / PY 订阅」四项 |
| `desktop/lib/core/ffi_bridge.dart` | 暴露 `compatDetect`、`compatImport`、`compatExport` 三个 FFI 函数 |

## 3. Android（Kotlin）

### 3.1 新增（core 模块）

| 文件 | 内容 |
| --- | --- |
| `android/core/src/main/kotlin/com/iduanjunew/app/core/compat/CompatDetect.kt` | 探测器（纯函数，与 Dart 版等价；zip 用 `java.util.zip.ZipFile` 只读中央目录） |
| `.../compat/CompatExport.kt` | 导出器（`ZipOutputStream`） |
| `.../compat/GuoappModule.kt` | 模块清单模型 + `moduleId → "guoapp:<id>"` |
| `.../compat/GuoappModuleHost.kt` | host 对象（P0 组），接到现有 `ScriptHost.kt` 的 JS 桥 |
| `.../compat/XbpqRule.kt` / `XbpqSpider.kt` | 规则模型 + 引擎（对照 wrxbpq 移植；Kotlin 无现成实现，工作量最大的一块） |
| `.../compat/PyShim.kt` | py 宿主 shim（`requests` / `base.spider` / `moyi` / AES 桩），接到 `ScriptSpiders.kt` |

### 3.2 改动

| 文件 | 改动 |
| --- | --- |
| `android/core/.../plugin/PluginSubscription.kt` | `isSubscription()` 之外加 `CompatDetect` 前置判定；`apply()` 分派到四类导入 |
| `android/core/.../tvbox/TVBoxConfig.kt` | 站点模型加 `kind`（`tvbox`/`guoapp`/`xbpq`/`js`/`py`），避免前缀再靠字符串判断 |
| `android/app/.../ui/profile/PluginsScreen.kt` | 导入入口收敛为一个；选择列表按类型分组，成人项单独勾选 |
| `android/app/.../ui/profile/SourcesScreen.kt` | 源列表按四类分段（复用 `SPEC §3.2` 状态） |
| `android/app/.../data/AppBackupExport.kt` | 导出时追加四类产物选项 |

## 4. iOS（Swift）

### 4.1 新增

| 文件 | 内容 |
| --- | --- |
| `STV/Compat/CompatDetect.swift` | 探测器（`Foundation` + `ZIPFoundation` 或现有 zip 工具；只读中央目录） |
| `STV/Compat/CompatExport.swift` | 导出器 |
| `STV/Compat/GuoappModule.swift` | 清单模型 + ABI 常量 |
| `STV/Compat/GuoappModuleRuntime.swift` | 模块调用：复用 `Packages/QuickJS` 的 `idj_sandbox`，注入 host 对象 |
| `STV/Compat/GuoappHost.swift` | host 对象 P0 组（网络走 `TVBoxNet.swift`，加解密走系统 `CryptoKit`） |
| `STV/Compat/XbpqRule.swift` / `XbpqSpider.swift` | 规则模型 + 引擎 |
| `STV/Compat/PyShim.swift` | 接到 `TVBox/Engine/Python/PythonRuntime.swift` 的 CPython 宿主 |

### 4.2 改动

| 文件 | 改动 |
| --- | --- |
| `STV/Plugins/PluginStore.swift` | `commit(_:)` 之前加分派；`PendingInstall` 加 `kind` |
| `STV/Views/PluginViews.swift` | 导入面板加「自动识别」入口，预检结果就地展示 |
| `STV/Views/SourcesView.swift` | 源列表按四类分段，与 Android/桌面文案一致 |

## 5. 统一导入/导出交互（三端同一套）

**导入**（单入口，四步）：

1. 用户给文本 / URL / 文件（桌面支持拖入）。
2. **立即本地识别**（不等网络）：显示「类型 · 名称 · 数量 · 需要的域名」。
   - 识别为 `manifestOnly` / `moduleScript` → 提示「需要与 main.js 一起打包成 zip」。
   - 识别为 `unknown` → 提示错误码 `unrecognized`，并给出「可能的原因」三条。
3. 远程输入才拉取（≤8 MB），拉完**再识别一次**（订阅可能指向脚本直链）。
4. 确认后逐条安装，进度按条，失败逐条列出（错误码见 `SPEC §4.3`），不中断。

**导出**（并入现有导出项）：

```
导出 → 选择范围（全部 / 所选源 / 单源）
     → 选择形态（模块合集 / XBPQ / JS 订阅 / PY 订阅 / 单文件）
     → 落盘（文件名固定，见 FORMATS §7）
```

成人源导出前必须二次确认（内容会被带走）。

## 6. 落地顺序与验收

| 步骤 | 内容 | 验收（可执行） | 状态 |
| --- | --- | --- | --- |
| S1 | 探测器 + 导出器四端落地（纯函数） | 四端各跑 `fixtures/detect_golden.json`（51 例 × 7 字段：26 例真实文件 + 25 例内联文本），与 `prototypes/guoapp-compat/dart` 输出逐条一致 | **代码已落**：Dart / Rust / Kotlin / Swift 四份探测器 + 跨端静态审计 184 项 |
| S2 | 统一导入/导出 UI 接通（先只做「识别 + 分流到既有安装流程」，不接执行） | 导入四类文件都能被分到正确入口；导出产物能被自己再导入 | **桌面端已接**：拖入/直链/粘贴三条入口先 `compat.detect` 再分流，兼容域落库到「兼容源」面板；导出 UI 未接 |
| S3 | 侧车接通（桌面） | `/api/info` 健康；模块安装→目录→详情→取流跑通；XBPQ 导入→目录跑通 | **桌面已接**：`compat/sidecar.rs` 管理进程、`/api/info` 健康、注册自定义源并转发 categories/catalog/detail/resolve；侧车二进制由 `scripts/fetch-compat-sidecar.sh` 编译、打包脚本随包分发（`guoapp-compat/`），CI 三个桌面 job 已装 Go 1.26 |
| S4 | 原生执行层替换（iOS → Android → 桌面，逐类） | 同一 fixture 源在「侧车」与「原生」两边返回的目录条数、id、分集数一致（抽样 20 条） | **桌面 JS/模块已落**：转译成 idj1 虚拟插件并有端到端测试；iOS/Android 未开始，未做 20 条抽样对拍 |
| S5 | py 沙箱 | `fixtures/py/source.py` 能出分类/目录/详情/直链；缺 shim 时报的错要能指向具体缺失模块 | **宿主 + 随包分发 + 桌面接线已落**：`shared/py-host/` + `scripts/fetch-desktop-python.sh` + `compat/py.rs`；宿主自检 8/8，缺运行时显式 `unsupported` |

S1 现在的验证方式（三端都缺工具链时也能跑）：

```bash
# 1) 生成 golden（Dart 是唯一真相）
dart prototypes/guoapp-compat/dart/bin/compat_golden.dart
# 2) 四端静态一致性审计（规则顺序 / 判定表 / 理由文本）
dart prototypes/guoapp-compat/dart/bin/compat_audit.dart
# 3) 各端用本语言的测试框架跑同一份 detect_golden.json
#    Rust:   cargo test -p idj_core golden_cases_match_dart_reference
#    Kotlin: ./gradlew :core:test --tests '*CompatDetectTest'
#    Swift:  xcodebuild test -only-testing:STVTests/CompatDetectTests
```

## 7. 风险与红线

| 风险 | 处理 |
| --- | --- |
| 一端口径不一致导致「这台能装那台不能」 | 探测器只允许一份判定表（本文 + `fixtures`）；实现差异必须回到规范改，不许端上私改 |
| 前缀冲突（`custom:` 与 TVBox 自定义站） | 统一用 `xbpq:`，入库时只换前缀不改哈希（§SPEC 3.1） |
| 模块 host 面太大，先全实现会拖死进度 | 严格按 P0 → P1 分两批，P0 未齐不接第三方模块 |
| py 宿主的体积与安全 | 体积：白名单裁剪 + 标准库打 zip（20.6 MB，安装包内 9.1 MB）；安全：独立子进程 + 调用超时 + 协议通道与脚本输出分离，能力边界见 `PY_HOST_ZH.md §11` |
| 侧车被当成长期方案 | 侧车只做基线；S4 完成后桌面端默认走原生，侧车降级为诊断开关 |
| 导出泄漏凭证 | 导出前剔除 cookie/账号字段（`SPEC §7` 最后一行） |
