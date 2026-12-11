# 小果兼容层规范（SPEC）

> 目标读者：落三端（iOS Swift / Android Kotlin / 桌面 Rust+Flutter）的实现者。
> 状态：架构与契约spec，2026-12-11 定稿第一版。格式细节见 [`FORMATS_ZH.md`](FORMATS_ZH.md)，三端落点见 [`ADAPTER_ZH.md`](ADAPTER_ZH.md)。

## 1. 范围

把 [guoappxp](https://github.com/Xanerix/guoapp)（小果影视，Flutter + Go 核心）的四类数据源接进 iDuanJu，并让导入/导出收敛成一个入口：

| # | 能力 | 产出形态 | 在 iDuanJu 里的落地位置 |
| --- | --- | --- | --- |
| 1 | 在线仓库（模块商店） | `index.json` + 模块 zip | 新增「小果仓库」清单，复用现有插件页 |
| 2 | 小果模块 | `manifest.json` + `main.js`（js 运行时，api 1/2） | 新站源类型 `guoapp:` |
| 3 | XBPQ 规则 | 规则 JSON（HTML 截取 / JSON 路径模式） | 新站源类型 `xbpq:` |
| 4 | JS 沙箱源 | CatPawOpen / CatVodOpen 脚本 `.js` | 新站源类型 `js:` |
| 5 | PY 沙箱源 | TVBox 方言 `class Spider` 的 `.py` | 新站源类型 `py:` |

导入/导出必须与 iDuanJu 原有能力共存：`.idjplugin`、TVBox 配置、Legado 书源、Telegram 频道、`.idjbackup` 备份都不改动语义，只多认识上面五类。

**不在本轮范围**：小果的账号登录（`account` 能力）、弹幕、下载管线、直播、网盘、红果签名。这些能力在兼容层里一律降级为「源可用，但对应按钮置灰」，不做半成品。

## 2. 名词

- **源（source）**：一个可出目录、可搜索、可出详情、可取流的数据源。
- **载体（carrier）**：源在磁盘/网络上的形态——单脚本、规则 JSON、模块 zip、订阅 JSON、订阅 zip、仓库 index。
- **订阅（subscription）**：一份 JSON，列出若干载体的名称与地址；导入时逐条拉取。
- **宿主（host）**：执行脚本/规则的一侧（QuickJS、CPython、Rust 侧 rquickjs、Go 侧 goja 都算）。
- **侧车（sidecar）**：把 guoappxp 的 Go 核心单独编译成进程，通过本地回环 HTTP 提供服务，作为兼容层的对照基准。

## 3. 统一源模型

三端各自有自己的类型（Swift `DramaSource`/`PluginManifest`、Kotlin `PluginManifest`、Rust `PluginDoc`）。兼容层不替换它们，只在**入口处**把五类载体归一成同一份 `CompatDraft`，再各自转成本端的原生源对象。

```
CompatDraft
├─ carrier     载体枚举：moduleZip | moduleBundle | moduleIndex | xbpqRule | xbpqBatch
│              | jsScript | jsSubscription | pyScript | pySubscription | urlList | idjSubscription
├─ kind        源类型枚举：guoappModule | xbpq | js | py        （仓库/订阅本身不是源）
├─ sourceId    归一后的站源标识，带命名空间前缀（见 §3.1）
├─ name        显示名（用户可改）
├─ version     版本（模块取 manifest.version，js 取脚本 meta.version，py 取空）
├─ origin      来源（本地文件名 / URL / 仓库名），仅用于报错与去重提示
├─ content     载体正文（脚本源码、规则 JSON 文本，或 zip 字节）
├─ entries     订阅/仓库展开后的子条目（每条自带 carrier 与 content）
└─ warnings    非致命提示（跳过项、被裁剪的字段等）
```

### 3.1 标识命名空间

必须有前缀，否则会和 iDuanJu 现有源（`plugin:…`、TVBox 站点、`custom:`）撞车。前缀与 guoappxp 自身规则保持一一对应，便于互导：

| 类型 | 前缀 | 规则 | 出处 |
| --- | --- | --- | --- |
| 小果模块 | `guoapp:` | `guoapp:` + `manifest.id`（模块 id 本身无前缀） | `native/core/module_install.go` |
| XBPQ / MacCMS 站点 | `xbpq:` | `xbpq:` + `sha256(lower(trimSlash(base)))[0..8]` 的 hex（16 字符）；同域多规则站追加 `#2`、`#3` | `provider_custom_maccms.go:customMaccmsID`（原名 `custom:`，入库时改名以免与 TVBox 自定义站冲突） |
| JS 沙箱 | `js:` | `js:` + 脚本 `meta.id` | `lib/js_source/js_source_models.dart` |
| PY 沙箱 | `py:` | `py:` + 文件名归一键（小写、非 `[a-z0-9_-]` 折叠成 `-`，超长截 64，空则 FNV-1a 兜底） | `lib/py_source/py_source_models.dart:pyIdFromFileName` |

**注意**：改名只发生在 iDuanJu 入库这一层；`guoapp:` 去掉前缀后必须仍是原始 `manifest.id`，否则同一模块在两端的标识不可比，导出再导入会对不上。`xbpq:` 的哈希算法与 guoappxp 的 `custom:` 完全一致（只换前缀），保证「小果导出 → iDuanJu 导入 → 再导出 → 小果导入」幂等。

### 3.2 源状态

```
pending → importing → installed → (disabled) → removed
                    ↘ failed(reason)
```

对同一 `sourceId` 的重复导入按「同 id 视为升级」处理：版本更高则替换并保留用户设置（启停、代理、分类缓存）；版本不高于已装版本时提示「已安装更高版本」，不静默覆盖。判定用两端同一套三段式语义版本比较（`x.y.z`，缺失段按 0，非法版本号视为「无法比较 → 不覆盖」）。

## 4. 统一导入

### 4.1 单一入口

三端只保留一个入口文案：**「导入 / Import」**，接受：粘贴文本、输入 URL、选本地文件、拖入文件（桌面）、系统分享（移动端）。识别顺序见 `FORMATS_ZH.md §6`，**内容优先于扩展名**。

入口内部固定三段，便于三端对齐行为：

1. **识别**（纯函数，无 IO）：得到 `carrier` + `kind` + 建议名。三端必须给出**同一个**判定结果，用 `fixtures/` 做回归。
2. **预检**（有 IO）：远程只做 HEAD/首字节或限长 GET（≤ 8 MB）；zip 只读中央目录；脚本只做语法级校验（模块读 manifest 必备字段、js 读 `meta`/`spider`、py 读 `class Spider`）。预检不落盘。
3. **确认 + 安装**：向用户展示「将导入 N 个源 · 类型 · 名称 · 需要访问的域名」，确认后逐个安装，进度按条上报，失败逐条列出不中断。

### 4.2 批量与订阅

- 订阅/仓库展开成**可勾选列表**（沿用 iDuanJu 现有订阅选装弹层的交互），默认全选非成人项；成人项必须单独勾选（模块 `manifest.adult`、xbpq `adult`、js/py 由名称/域名启发式判定，判不准时按「未知」处理，不强行归入成人）。
- 单次导入上限：条目 64、单文件 8 MB、总字节 64 MB，超出即截断并在 `warnings` 里写明细（不做静默丢弃）。
- 去重键：`sourceId`。同批内重复直接并成一条，跨批重复走 §3.2。

### 4.3 错误分类

| code | 含义 | 用户可见文案 |
| --- | --- | --- |
| `unrecognized` | 五类签名都不命中 | 无法识别这个文件/地址 |
| `fetch_failed` | 远程拉取失败（DNS/超时/非 200） | 下载失败：<原因> |
| `too_large` | 超过限额 | 文件超过 8 MB |
| `bad_zip` | zip 结构坏 / 无中央目录 | 压缩包已损坏 |
| `layout_unknown` | zip 合法但不是模块/订阅布局 | 包里没有找到可导入的内容 |
| `manifest_invalid` | 模块清单缺 id/name/api 或 host 非法 | 模块清单不完整 |
| `script_invalid` | js 语法错 / 无 `spider`；py 无 `class Spider` | 脚本不是可用的源 |
| `duplicate` | 同 id 且版本不更高 | 已安装更高版本：<v> |

## 5. 统一导出

导出合并进 iDuanJu 现有导出项，按用户选择的范围与形态产出文件。单一入口「导出 → 选择范围 → 选择形态」，形态与文件名见 `FORMATS_ZH.md §7`：

| 形态 | 扩展名 | 内容 |
| --- | --- | --- |
| 小果模块合集 | `.zip` | 每个模块一个 `<id>.zip`（根放 `manifest.json` + `main.js`） |
| XBPQ 规则 | `.json` | `{"format":"duanju-custom-sources","version":1,"count":n,"sites":[…]}` |
| JS 订阅包 | `.zip` | `xiaoguo.json`（`sources:[{name,url}]`）+ 脚本 |
| PY 订阅包 | `.zip` | 同上，脚本为 `.py` |
| 单文件 | `.js` / `.py` / `.json` | 只导出一个源时直接给正文 |

硬性要求：**导出产物必须能被 guoappxp 原样导入**（round-trip），否则视为实现不合格。`fixtures/` 里有 round-trip 用例。

## 6. 运行时契约

四类源的执行契约不同，注意别混用模型。

### 6.1 小果模块 ABI

模块是 `main.js` 里的一个 `module.exports` 对象（api=1），或 `exports`（api=2 允许 `dynamicHosts`）。宿主以 `(module, exports, host)` 三个参数调用脚本外层包装，然后按需调用导出函数，参数与返回值都走 JSON 序列化；函数可返回 `Promise`，宿主负责等到 resolve。

**导出函数表**（全部可选，按 `manifest.capabilities` 声明；缺函数时按表中「缺省行为」降级）：

| 函数 | 入参 | 返回 | 缺省行为 |
| --- | --- | --- | --- |
| `categories(force)` | 布尔 | `[{id,name}]` 或 `{items:[…],incomplete}` | 返回空 → 源无可选分类 |
| `catalogPage(page, category)` | 页码（1 起）、分类 id | `{items:[Drama], more:bool, warning?:string}` | 源不出目录 |
| `search(page, query)` | 页码、关键词 | 同上 | 源不可搜 |
| `detail(sourceId)` | 源内 id | `{drama:Drama, chapters:[Chapter]}` | 源不可详情 |
| `resolveMedia(task)` | `Task` | `Media`；若模块未导出此函数，宿主回退到 `chapter.videoUrl` | 无直链则报错 |
| `account(command, payload)` | 命令、载荷 | 任意 | 本轮不支持（降级） |

**数据模型**（只列必须实现的字段，别名一律接受）：

```
Drama    id(必), source, sourceId, title/name, desc/intro,
         cover|coverUrl|pic|poster|image…（任一同义字段，字符串或 {url}）,
         episodes|episodeCount|totalEpisode|chapterCount|total（任一同义，数字）,
         category/channelName, tags[], vip(bool|null), onlineDate, metadataSchema
Chapter  id(必), title, videoUrl, pageUrl, referer, routes[], vip, vertical, currentEpisode
Task     dramaId, dramaTitle, chapter{…}, index, total
Media    url(必), referer, playlist, hlsKey(bytes), cencKey(bytes), quality,
         durationMs, variants[Media], credentials{cookie,origin,referer,userAgent}
```

**id 约定**（模块写错会直接导致「无权访问」，宿主需补全）：
- `Drama.id` = `<source>:<sourceId>`；`Drama.source` = 模块 id；`Drama.sourceId` = 源内 id。
- `Chapter.id` = `host.chapterId(sourceId, key)`，形如 `<source>:<sourceId>:<key>`。

**host 对象**是这个契约里最容易被低估的部分：商店模块几乎每个都会用到其中十几项。完整成员分 12 组（网络、Cookie、缓存、编解码、加密、HTML、URL、时间、文本、媒体、进度、宿主信息），清单与语义见 [`HOST_API_ZH.md`](HOST_API_ZH.md)。实现优先级：**P0** `fetch/fetchText/fetchJSON/cookie*/cacheGet/cacheSet/sleep/retries/maxPages/utf8Encode/utf8Decode/base64*/hexDecode/hexEncode/md5/sha*/aes*/jsonParse/url*/html*/source/dramaId/chapterId/manifest/baseUrl/prepareWebMedia`；**P1** 其余（`parseHTML`、`domText`、`hmac`、`rsa*`、`randomBytes`、`reportProgress`、`reserve`、`finishMedia`）。

### 6.2 XBPQ 规则

规则是**声明式 HTML/JSON 截取**，不执行脚本，因此三端都能用同一套纯函数实现（无需 JS 引擎）。核心语义：

- 字段值形态：截取串 `start&&end`、多备选 `a||b`、修饰符 `[n]`/`p:`、JSON 路径 `j:`、纯 URL 模板（含 `{host}{cateId}{catePg}{wd}{id}` 占位符）、开关 `1/0`。
- 层：站点 → 分类 → 列表 → 线路 → 详情 → 播放 → 直链 → 搜索。
- 简写：只写 `分类url` 时可套内置模板（MacCMS / mxone / JSON 接口家族），模板按 `分类url` 形态正则匹配、**依次合并、已写字段不覆盖**。
- 直链层要么由规则给出（`播放链接` → 播放页 → `跳转播放链接`），要么判定为「需要嗅探」，交给播放器侧的嗅探链。

字段全表见 `FORMATS_ZH.md §3.2`；测试基线用 `fixtures/xbpq/` 下的样例（离线、可重复）。

### 6.3 JS 源（CatPawOpen / CatVodOpen）

脚本全局定义 `meta` 与 `spider`；宿主调用：

| 函数 | 入参 | 返回 |
| --- | --- | --- |
| `spider.home(filter, extend)` | 可选 | 分类数组 `[{type_id,type_name}]` |
| `spider.category(content, filter, extend)` | 分类 id、页码 | `{list:[vod], page, pagecount, total}` |
| `spider.search(keyword, quick, page)` | 关键词、快速标志 | 同上 |
| `spider.detail(id)` | id | `{list:[vod]}` |
| `spider.play(flag, id, flags)` | 线路、id | `{parse:0|1, url, header?}` |

`vod_*` 字段与 iDuanJu 现有 TVBox JS 站点同构（`vod_id/vod_name/vod_pic/vod_remarks/vod_play_from/vod_play_url`，`$$$` 分线路、`#` 分集、`$` 分标题与编号）。**差分点**（移植时必须加上）：`meta` 承担源的显示名/版本/图标/能力声明；`spider.play` 返回 `parse:1` 时要走嗅探链；iDuanJu 现有 drpy/CatVod 站点不读 `meta`，需要一层适配补齐。

### 6.4 PY 源（TVBox Python 蜘蛛）

契约与 iDuanJu 现有 TVBox Python 站点一致：`class Spider` + `init(self, extend)` + `homeContent/homeVideoContent/categoryContent/detailContent/playerContent/searchContent`，返回 `{class:[…]}`、`{list:[vod]}`、`{parse,playUrl,header}`。

**差分点**：小果的 py 宿主脚本（1502 行）额外提供了 `requests` 桩、`base.spider` 桩、`moyi` HTML 模块、AES/ARC4 纯 Python 实现与 `cf` 校验识别。iDuanJu 三端已有的 Python 宿主**不自带**这些桩，直接跑小果的 py 源会大面积 `ImportError`。因此 py 适配层必须自带一份等价的 shim（可移植 guoappxp 的 `py_spider_host.py` 中 `_ensure_*` 系列函数，GPL-3.0 同许可）。

## 7. 安全与限制

移植时不许放宽 iDuanJu 现有沙箱底线：

| 项 | 要求 |
| --- | --- |
| 网络白名单 | 模块只能访问 `manifest.hosts` + `dynamicHosts.active`；xbpq 只能访问规则里的站点域；js/py 只能访问脚本声明的域（未声明则仅限首次导航页域） |
| 内网/裸 IP | 一律拒绝（含 `127.*`、`10.*`、`192.168.*`、`::1`、十进制 IP、`nip.io` 之类解析后回环） |
| 明文 HTTP | 仅当 `httpsOnly:false` 且用户显式同意 |
| 体积 | 单响应 20 MB、单文件 8 MB、脚本 1 MB、模块 zip 8 MB、订阅 64 条目 |
| 时间 | 单次调用 15 s（详情/取流 30 s）、单批导入 5 min、脚本首次装载 5 s |
| 并发 | 每源同时执行实例 ≤ 4（模块实例池同 guoappxp 的 4），搜索并发 ≤ 8 |
| 脚本能力 | 无文件系统、无进程、无原生 FFI；py 禁用 `os.system/subprocess/socket/ctypes/importlib` 白名单之外的一切 |
| 密钥 | 模块导出/导入不得携带用户 Cookie 与账号凭证（`account` 能力本轮不实现，导出时剔除） |

## 8. 与 iDuanJu 现有能力的映射

**直接复用**（不写新代码，只接适配）：

| 兼容层需要 | iDuanJu 已有 | 位置 |
| --- | --- | --- |
| JS 执行（iOS） | QuickJS 沙箱 + `idj_sandbox.c` 域名/体积限制 | `Packages/QuickJS`、`STV/TVBox/Engine/Runtime` |
| JS 执行（Android） | QuickJS + `ScriptHost.kt` | `android/core/.../tvbox/ScriptHost.kt` |
| JS 执行（桌面） | `rquickjs` + `plugin_runtime.rs` | `desktop/rust/src/plugin_runtime.rs` |
| Python 执行（iOS/Android） | `PythonRuntime.swift` / `ScriptSpiders.kt` | `STV/TVBox/Engine/Python`、`android/core/.../tvbox/ScriptSpiders.kt` |
| 播放器/嗅探链 | 统一详情页 + 播放器 + `ParseChain` | 三端 player 目录 |
| 订阅选装弹层 | 插件订阅 `{plugins,cms}` 选装 | `STV/Plugins/PluginStore.swift`、`PluginSubscription.kt` |
| HTML 解析 | `scraper`(Rust) / `HtmlQuery.kt` / `PluginHTML.swift` | — |
| 备份与导出 | `.idjbackup` | 三端 backup 模块 |

**必须新增**：

1. 四类源的原生源对象 + 路由（`guoapp:`/`xbpq:`/`js:`/`py:` 前缀分派）。
2. 模块 host 对象（P0 组，§6.1）。
3. XBPQ 规则引擎（纯函数，无脚本）。
4. 统一探测器与导出器（§4/§5，三端同一份判定表）。
5. 在线仓库客户端（`index.json` 拉取、签名校验 `sha256`、版本比较）。
6. py shim（§6.4）。

## 9. 三端一致性

- 判定表与优先级必须逐条一致；`fixtures/` 里每个用例都带 `expected.carrier`，三端单测都跑同一份清单。
- 导出产物文件名固定（§5、`FORMATS_ZH.md §7`），不得带平台后缀，否则跨端互导会重复。
- 错误码复用 §4.3 表，文案可本地化，`code` 不可改。
- 任一端实现落后于规范时，入口处按 `unsupported` 报错，不许「静默少装」。
