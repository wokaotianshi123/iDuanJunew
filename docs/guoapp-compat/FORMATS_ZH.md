# 四类格式与统一探测

> 本文是 [`SPEC_ZH.md`](SPEC_ZH.md) 的格式分册：写清「磁盘/网络上长什么样」以及「凭什么判定成哪一类」。
> 所有字段名与行为都取自实现，不取自动文档。

## 1. 小果模块

### 1.1 单模块包（`*.zip`）

```
beabox.zip
├─ manifest.json     必备
└─ main.js           必备（清单 runtime=js 时）
```

`manifest.json` 必备/常用字段：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `id` | string | 模块标识，小写字母数字，站源 id = `guoapp:<id>` |
| `name` | string | 显示名 |
| `version` | string | `x.y.z`，用于升级比较 |
| `description` | string | 一句话描述 |
| `runtime` | string | 目前只有 `js` |
| `api` | int | 接口版本，1 或 2；2 才有 `dynamicHosts` |
| `hosts` | string[] | **允许访问的域名白名单**，必填且非空 |
| `dynamicHosts` | object | `{mode:"script"\|"discovered", sources:[], max, httpsOnly, includeSubdomains, active:[]}` |
| `capabilities` | string[] | `search` `catalogState` `suggestions` `recommendations` `account` `danmaku` `rankings` `seasons` `cover` 等；`catalog`/`detail`/`media` 是基础三件套，写了也不额外提示 |
| `adult` | bool | 成人内容标记，导入时必须单独勾选 |
| `baseUrl` | string | 站点根；`category`/`family` 决定进入哪个站源分组 |
| `allowEmptyCatalog` | bool | 允许空目录（纯搜索源） |
| `config` | object | 采集站那族模块开脚本就读 `host.manifest().config` |

包内允许一级子目录（`<name>/manifest.json`）；也允许额外的图标/资源文件，但导入只取清单与入口脚本。

### 1.2 合集包

两种布局，导入端都要认：

```
合集A（子 zip 布局）              合集B（文件夹布局，早期导出）
modules.zip                       modules.zip
├─ beabox.zip                     ├─ beabox/manifest.json
├─ huangju.zip                    ├─ beabox/main.js
└─ …                              └─ …
```

判定顺序：先按单模块包解析（根目录直接有 `manifest.json`+`main.js`）；失败则当合集，先展开子 zip（递归，深度上限 2、条目上限 64），再扫一级子目录。

### 1.3 在线仓库

两份文件：

```jsonc
// index.json —— 商店清单
{
  "format": 1,
  "modules": [
    {"id":"beabox","name":"笔盒","version":"1.0.1","description":"…",
     "api":1,"adult":true,"repo":"https://…/beabox.zip",
     "tag":"…","path":"…","sha256":{"beabox.zip":"…"},"bundled":false,
     "manifest":"https://…/manifest.json","idjType":"video"}
  ]
}
```

```jsonc
// 仓库配置（本地保存）
{"items":[{"name":"官方仓库","url":"https://…/index.json"}],"active":0}
```

要点：
- `repo` 是模块 zip 地址；`path` 用于同仓库内相对定位；两者择一。
- `sha256` 里按文件名给摘要，装了就要校验；不匹配按 `fetch_failed` 报。
- 仓库列表可多条，`active` 是当前用于「商店」页的下标。
- 拉取 index.json 与模块 zip 都必须限长（8 MB）且只允许 https（`httpsOnly` 语义）。

## 2. XBPQ 规则

### 2.1 三种落盘形态

```jsonc
// ① 单条规则（粘贴/单文件）
{"name":"某某站","url":"https://a.example/","type":"web",
 "rule":{"主页url":"https://a.example/","分类url":"/list/{cateId}-{catePg}.html", …}}
```

```jsonc
// ② 批量导出格式（guoappxp 的 duanju-custom-sources）
{"format":"duanju-custom-sources","version":1,"count":2,
 "sites":[{"name":"A","url":"https://a.example/","rule":{…},"type":"web"},
          {"name":"B","url":"https://b.example/","rule":"…","type":"json"}]}
```

```text
③ 纯文本清单（每行一个站点）
某某站,https://a.example/
https://b.example/
# 注释行以 # 开头
```

`rule` 允许是对象，也允许是 JSON 字符串（历史上两种写法都在用，导入端都要吃）。`type` ∈ `web` / `json` / 空（自动）。

### 2.2 字段全表（69 个，按层）

完整语义速查见 wrxbpq `docs/字段参考.md`；机器可读字典在 `internal/xbpq/fields.go`。移植时按层实现，别漏层：

- **站点与请求**：`主页url`（别名 首页url、请求）、`编码`、`请求头`（User-Agent、UA）、`头部集合`、`播放请求头`、`刷新地址`、`刷新令牌`、`令牌路径`、`刷新令牌路径`、`起始页`
- **分类与筛选**：`分类url`（分类Url）、`分类`、`分类值`、`分类二次截取`、`分类数组`、`分类标题`、`分类ID`、`筛选`、`类型`、`剧情`、`地区`、`年份`、`排序`
- **列表层**：`二次截取`、`数组`、`标题`（列表标题）、`链接`（列表链接）、`列表图片`（图片、主图、封面图）、`副标题`（备注）
- **线路层**：`线路二次截取`、`线路数组`、`线路标题`
- **详情层**：`详情url`（详情页url）、`影片名称`（name）、`简介`、`封面`、`状态`、`导演`、`主演`、`影片类型`、`影片年代`、`影片地区`
- **播放层**：`播放二次截取`、`播放数组`、`播放列表`、`播放标题`、`播放链接`、`播放链接前缀`、`播放链接后缀`
- **直链层**：`跳转播放链接`、`免嗅`、`嗅探词`、`过滤词`、`强制解析`、`直接播放`、`短视频`
- **搜索层**：`搜索url`、`搜索模式`、`搜索二次截取`、`搜索数组`、`搜索标题`、`搜索链接`、`搜索图片`、`搜索链接前缀`、`搜索链接后缀`
- **行为开关**：`首页`、`倒序`、`图片代理`、`调试`

### 2.3 截取语法（移植必须逐条实现）

```
start&&end            两串之间
A&&B&&C&&D            链式：先 A→B，再在结果里 C→D
A&& / &&B             到末尾 / 从头
P1||P2||P3            备选，依次尝试
<h*>&&</h             * 为惰性通配（一字段一个）
X+Y&&Z+W              + 拼接：含 && 的段是指令，其余是字面量
"线路标题":"某某线路"    无 && 即字面量（固定标题/图）
```

修饰符（token 尾部方括号，可叠加）：`[包含:a#b]`、`[不包含:a#b]`、`[替换:a>>b#c>>d]`、`[含序号:n]`/`[序号:n]`、`[排序:a>b>c]`。含 `包含:` 的 `数组` 会跳过不满足的条目继续找；`标题`/`链接` 走单次截取，不满足即空。

JSON 模式：`j:` 前缀或纯点路径（`j:data.list[0].name`）；下标 0 起；数组下标 `[n]`、`[]`、`[a,]`；字面拼接用单引号。Base64：`"二次截取":"Base64"`（整页只解码）、`"Base64(a&&b)"`（截取后解码）。选择器：`p:` / `jsoup:` 前缀，支持 `.class`、`#id`、`[attr=val]`、`[attr]`，空格或 `>` 分层。

转义：`$ # & * [ ]` 用 `\` 表本义。例如取 `href="?cat&token=…"` 里的 token，写 `href="?cat\&&&"`。

占位符：`{cateId}`、`{catePg}`、`{wd}`（自动 URL 编码）、`{id}`、`{handurl}`、`{limit}`；站点换域名时按源地址重写 host，只影响请求模板、不改内容链接。

### 2.4 简写与内置模板

只写 `主页url` + `分类url` + `分类` 就要求能跑（实测样本里 55% 的源是这样）。模板家族按 `分类url` 形态正则匹配，专用族优先、依次合并、已写字段不覆盖：`MacCMS新版mxone`、`MacCMS接口(JSON)`、`MacCMS`（`/index.php/vod/show|type|art/`、`/vodshow/`、`/list/{cateId}-…html`、`vod-list-id-` 短路径）、路径式/`stui` 家族。模板表与 match 正则以 `provider_xbpq_template.go` 为准，改动必须双向同步 wrxbpq `template.go`。

## 3. JS 源与订阅

### 3.1 脚本

```js
var meta = {          // 头部字面量，宿主用正则抽取（不在 JS 侧执行取 meta）
  id: "demo", name: "演示源", version: "1.0.0", type: "video",
  author: "", icon: "", description: "", requiresAuth: false,
  features: ["search"]
};
var spider = {
  home(filter, extend) {…},        // 可选：返回 [{type_id,type_name}]
  category(content, filter, extend) {…},
  search(keyword, quick, page) {…},
  detail(id) {…},
  play(flag, id, flags) {…}
};
```

`meta` 抽取失败时按文件名兜底 id、按首行注释/文件名兜底 name。`play` 返回 `{parse:0|1,url,header}`；`parse:1` 走嗅探链。

### 3.2 订阅 JSON

接受以下全部写法（一层容错，不可再严）：

```jsonc
["https://a.example/x.js", {"name":"Y","url":"https://b.example/y.js"}]
{"sources":[{"name":"A","url":"https://a.example/a.js"},{"name":"B","url":".\\b.js"}]}
{"js":[…] } | {"scripts":[…]} | {"list":[…]} | {"data":[…]} | {"plugins":[…]}
{"name":"单条","url":"https://…/a.js"}
{"源名A":"https://…/a.js","源名B":"https://…/b.js"}      // 映射写法
```

条目 url 键：`url` / `address` / `src` / `path`；名称键：`name` / `title`。相对地址（`.\a.js`、`./a.js`、`a.js`）按**订阅 JSON 自身所在目录**解析，只允许落在该目录内。BOM 与 Windows 反斜杠路径要容错（`\a` 在 JSON 里非法，按字面量补成 `\\a` 重试一次）。

### 3.3 订阅包（`*.zip`）

```
副本.zip
├─ xiaoguo.json        {"sources":[{"name":"A","url":".\\a.js"}, …]}
├─ a.js
└─ b.js
```

导出包即此布局；导入时优先找 `xiaoguo.json`，其次任一能解析出条目的 `*.json`；未被订阅引用的 `.js` 作为独立脚本逐个导入。

### 3.4 HGhubX 源包（`hg.json` / 分享口令）

guoappxp 侧由 `HgxSourcePackage` 实现，iDuanJu 侧必须一并认识，否则从那边导出的源在这里会判成 `unknown`。

```jsonc
// hg.json —— 一个文件就是一个源
{"schemaVersion": 1,
 "manifest": {"id": "hgx.demo", "name": "演示源", "version": "1.2.0",
              "runtime": {"kind": "quickjs", "entry": "inline"},
              "network": {"origins": ["https://api.example.com"]},
              "catalog": {"shortcuts": [{"id": "hot", "label": "热播"}]}},
 "code": "module.exports = { home(){ return []; } };",
 "updateUrls": ["https://api.example.com/hg.json"]}
```

三种入口都算同一类：

| 入口 | 形态 | 处理 |
| --- | --- | --- |
| `hg.json` | JSON 文本（文件或粘贴） | 直接认 |
| `hghubx-src://<base64>` | 分享口令，正文是 base64url（标准 base64 也认），可能是 gzip | 解 base64 →（gzip）→ JSON → 认 |
| 裸 base64 | 口令正文被单独复制（≥80 字符） | 同上；**解不动就不算**，必须回落到其它判定 |

约束与 guoappxp 一致：`manifest.id` 匹配 `^[a-z0-9][a-z0-9._-]{1,95}$`，`code` 非空且 ≤256 KB，解压后 ≤8 MB。
与 iDuanJu 插件包的区别只在于 **带 `code`、不带 `files`**，所以判定顺序必须排在 `idjPlugin` 之前（同一个 `manifest` 键）。

## 4. PY 源与订阅

### 4.1 脚本

```python
# -*- coding: utf-8 -*-
class Spider(object):
    def init(self, extend=""): ...
    def homeContent(self, filter): ...
    def homeVideoContent(self): ...
    def categoryContent(self, tid, pg, filter, extend): ...
    def detailContent(self, ids): ...
    def playerContent(self, flag, id, vipFlags): ...
    def searchContent(self, key, quick, pg="1"): ...
    def getName(self): ...          # 显示名常见来源
```

标识由文件名推导（`§SPEC 3.1`），显示名依次取脚本里的 `return "…"`（`getName`）→ `self.name = "…"` → 文件名。返回值结构：`{class:[…]}`、`{list:[vod]}`、`{parse, playUrl, header}`。

**宿主要提供的 shim**（小果 py 源大量依赖，缺则大面积 ImportError）：`requests`（含 `Session`、`get/post`、`headers`、`cookies`）、`base.spider` 桩、`moyi` HTML 模块、AES/ARC4 纯 Python 实现、`cf` 挑战识别、`json`/`re`/`urllib.parse` 常规用法。

### 4.2 订阅

JSON 结构与 JS 完全一致（同一份解析器），差异只在脚本扩展名与 `xiaoguo.json` 里指向的文件类型。判定「是 js 订阅还是 py 订阅」靠包内脚本扩展名分布，不靠配置文件名。

## 5. iDuanJu 自有格式（不得误判）

统一入口必须**继续认识**、且**不能被上面任何一类抢走**：

| 格式 | 判别键 | 归宿 |
| --- | --- | --- |
| `.idjplugin` 插件包 | zip 内含 `manifest.json` 且有 `script`/`main.js` + `idj` 版本字段 | 既有插件安装 |
| 插件订阅 | JSON 含顶层 `plugins` 或 `cms` | 既有订阅选装 |
| TVBox 配置 | JSON 含 `sites` 且元素有 `key`/`api`/`type`（0/1/3/4） | 既有 TVBox |
| Legado 书源 | JSON 数组元素含 `bookSourceUrl`/`ruleSearch` | 既有小说 |
| M3U 频道 | 文本以 `#EXTM3U` 开头 | 既有直播导入 |
| `.idjbackup` | zip 含 `backup.json` | 既有备份恢复 |

**冲突点**：`manifest.json` 两边都用。判别顺序固定为——先看 zip 里是否有 `main.js` 且 `manifest.id` 存在且无 `idj`/`script` 字段 → **小果模块**；再看是否有 `idj` 版本或 `script` 字段 → **iDuanJu 插件**。两者都不命中才报 `layout_unknown`。这条顺序必须三端一致。

## 6. 统一探测

### 6.1 输入归一

先按来源把输入归成两种：**文本**（UTF-8，去 BOM）与**字节**（可能 zip）。URL 输入先拉取（≤8 MB）再归到这两种。扩展名只作**末位加权**，不作判定依据。

### 6.2 签名表

`score` 为命中权重，取最高者；同分按 `priority` 列（小→大）。`strong` 命中即锁定，不再比分数。

| carrier | 输入 | 签名（任一 strong 即命中） | score | priority |
| --- | --- | --- | --- | --- |
| `moduleZip` | zip | 根有 `manifest.json` 且根有 `main.js`，manifest 有 `id` | strong | 1 |
| `moduleBundle` | zip | 根无 manifest，但成员是 `*.zip` 或一级子目录含 `manifest.json`+`main.js` | strong | 2 |
| `manifestOnly` | 文本 JSON | 有 `id` 且（`hosts`/`runtime`/`capabilities` 任一）；**不是可导入载体**，提示「需与 main.js 打包」 | 30 | 6.5 |
| `moduleIndex` | 文本 JSON | 含 `format`(数字) 且 `modules` 是数组 | 90 | 3 |
| `moduleRepositories` | 文本 JSON | 含 `items` 数组且元素有 `name`+`url`，且**不含** `sites`/`plugins` | 60 | 4 |
| `idjPlugin` | zip | 成员含 `manifest.json` 且清单有 `idj`/`script`/`engine` 字段 | 95 | 0 |
| `idjSubscription` | 文本 JSON | 顶层含 `plugins` 或 `cms`（数组） | 95 | 0 |
| `m3u` | 文本 | 以 `#EXTM3U` 开头 | strong | 0 |
| `xbpqBatch` | 文本 JSON | `format=="duanju-custom-sources"` 且 `sites` 是数组 | strong | 5 |
| `xbpqRule` | 文本 JSON | 含 ≥2 个 XBPQ 特征键（见 6.3），或含 `rule` + `url` | 80 | 6 |
| `xbpqList` | 文本 | 无 `{`/`[` 开头，多行里 ≥1 行符合「名称,http(s)://…」或裸 http(s) 站点地址，且无 JS/PY 特征 | 50 | 7 |
| `jsSubscription` | 文本 JSON | 顶层是数组/对象且摊平后有 `url` 条目（条目指向 `.js` 或无扩展名） | 85 | 8 |
| `jsSubscriptionZip` | zip | 含 `xiaoguo.json` 且包内脚本为 `.js` | strong | 8 |
| `hgxPackage` | 文本 JSON / 口令 | 有 `manifest.id`+`manifest.name`+`code`（字符串，≤256 KB），id 符合 `^[a-z0-9][a-z0-9._-]{1,95}$`；或 `hghubx-src://<base64>` 口令、裸 base64 解出的同类 JSON | 100 | 4.5 |
| `jsScript` | 文本 | 含 `spider` 定义（`var spider`/`spider =`/`spider.`）+ 含 `meta`；或含 `function home(`/`homeContent` JS 版特征 | 88 | 9 |
| `pyScript` | 文本 | 含 `class Spider` 或 (`def categoryContent(` 且 `def detailContent(`) | 88 | 9 |
| `pySubscription` | 文本 JSON | 同订阅结构，但条目指向 `.py` | 85 | 10 |
| `pySubscriptionZip` | zip | 含 `xiaoguo.json` 且包内脚本为 `.py` | strong | 10 |
| `urlList` | 文本 | 纯地址行，且无法判定脚本类型 | 40 | 11 |

### 6.3 XBPQ 特征键

强特征（命中 1 个 + 另一弱特征即 80）：`分类url`、`分类`、`播放数组`、`数组`、`跳转播放链接`。
弱特征：`主页url`、`首页url`、`标题`、`链接`、`列表图片`、`搜索url`、`详情url`、`二次截取`、`请求头`、`类型`、`线路数组`。
**否决**：出现 `bookSourceUrl`、`sites`+`key`、`plugins`+`engine`、`loginUrl`+`bookSource` 时一律不判为 XBPQ。

### 6.4 判定算法（伪代码，三端照抄）

```
detect(input):
  if input.bytes: return detectZip(bytes)
  text = stripBom(utf8(input))
  if not looksLikeJson(text) and not looksLikeCode(text):
      if text startsWith '#EXTM3U': m3u
      if text has ≥1 站点地址行: xbpqList or urlList
  if text startsWith 'hghubx-src://':        # HGhubX 分享口令
      obj = decodeShare(text)                # base64 →（gzip）→ JSON
      if obj != null: return classifyJson(obj)
  if isJson(text):
      obj = repairThenParse(text)            # 容错：注释、尾逗号、反斜杠路径
      if obj == null: script fallback
      carrier = classifyJson(obj)            # 按 6.2 表逐条测，先 strong 后 score
  else: carrier = classifyCode(text)         # js / py
  return carrier
```

`detectZip(bytes)`：

```
entries = centralDirectory(bytes)            # 只读中央目录，不解压
if any entry endsWith '.idjbackup' / 'backup.json': idjBackup（交给既有恢复）
if root manifest.json + main.js:
     manifest = readManifest()               # 只解压这两个小文件
     if manifest has idj|script|engine: idjPlugin
     if manifest has id: moduleZip
if root xiaoguo.json: subscription(zip)      # 扩展名分布决定 js / py
if members all *.zip: moduleBundle
if one-level folders contain manifest.json+main.js: moduleBundle
else layout_unknown
```

### 6.5 反例（必须判错得对）

| 输入 | 期望 | 说明 |
| --- | --- | --- |
| `{"plugins":[{"id":"x","url":"…"}]}` | `idjSubscription` | 不是小果订阅（键名撞车点是 `sources`/`plugins`） |
| `{"sources":[{"name":"小说","url":"…/rule.json"}]}` | `jsSubscription`（后续按条目内容再分派） | 名字里带「小说」不影响判定 |
| 只有 `{"主页url":"https://a/"}` | **不判 XBPQ**（缺 `分类url`） | 特征不足 → `unrecognized` |
| `manifest.json` + `main.js` 但 manifest 无 `id` 有 `script` | `idjPlugin` | 二选一顺序见 §5 |
| 脚本里出现 `module.exports` 但没有 `meta`/`spider` | **不判 js**（可能是模块 main.js） | 交给 zip 路径或报 `script_invalid` |
| `{"schemaVersion":1,"manifest":{"id":"x","name":"y"}}` | **不判 HGX 源包**（缺 `code`） | 少了可执行体就不是源 |
| `hghubx-src://这不是base64` | **不判 HGX 源包**（明确报口令解不动） | 有协议头就说明用户想导入口令，不能静默当成文本 |
| 裸 base64 但解出来不是 JSON | **不判 HGX 源包** | 可能是脚本/配置的 base64，必须回落到原判定 |

## 7. 导出约定

文件名固定（不带平台/时间后缀，跨端互导才不重复）：

| 形态 | 文件名 | 内容 |
| --- | --- | --- |
| 模块合集 | `xiaoguo-modules.zip` | 成员 `<id>.zip`（每个含 `manifest.json`+`main.js`） |
| 单模块 | `<id>.zip` | 同上结构 |
| XBPQ 批量 | `xiaoguo-xbpq.json` | `duanju-custom-sources` 格式，字段顺序固定（按 fields.go 顺序） |
| XBPQ 单条 | `<名称>.json` | 单条规则对象 |
| JS 订阅包 | `xiaoguo-js.zip` | `xiaoguo.json` + `*.js` |
| PY 订阅包 | `xiaoguo-py.zip` | `xiaoguo.json` + `*.py` |
| 单脚本 | `<id>.js` / `<id>.py` | 原文，保留 meta/头注释 |

字段顺序、缩进（2 空格）、`&<>` 不转义（`SetEscapeHTML(false)`）三条固定，否则同一份源在两端的 diff 永远不干净。
