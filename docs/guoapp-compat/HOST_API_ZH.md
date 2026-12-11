# 小果模块 host API 契约

> 模块脚本里那个 `host` 参数的完整成员表。签名取自 guoappxp `native/core/module_script.go`（基础组）与 `module_host.go`（工具组），语义按实现行为写，不按文档猜。
> **P0** = 内置模块实际用到、缺了就跑不起来；**P1** = 商店/第三方模块偶用；**P2** = 内部能力，模块基本不直接调。

## 0. 调用约定

宿主装载脚本时以 `(module, exports, host)` 包装调用；`host` 是纯对象，成员是同步函数，**没有 Promise**（模块自己的函数可以是 async，由宿主 await）。所有字节参数接受 `Uint8Array`（缺失 `concat` 时宿主已补实现），所有返回值都是 JS 值，不做 JSON 包装。

## 1. 基础组（P0 多数）

| 成员 | 签名 | 语义 |
| --- | --- | --- |
| `source` | `string` | 当前模块 id（等于 `manifest.id`） |
| `dramaId` | `(sourceId) => string` | 生成 `drama.id`：`<source>:<sourceId>` |
| `chapterId` | `(sourceId, key) => string` | 生成 `chapter.id`：`<source>:<sourceId>:<key>` |
| `manifest()` | `() => object` | 清单对象（含 `config`、`base`，采集站那族模块开脚本就读） |
| `baseUrl()` | `() => string` | 生效的站点根（清单 `baseUrl`，缺省由 `effectiveBaseURL` 推导） |
| `preferredSite()` | `() => string` | 用户偏好的镜像域名 |
| `cookie.get` | `(address, name) => string` | 按域读 Cookie |
| `cookie.set` | `(address, name, value) => void` | 写 Cookie（`Path=/`） |
| `cookieGet` / `cookieSet` | `(address,name) => string` / `(address,name,value) => bool` | 同上，扁平别名 |
| `loadState(name)` | `(name) => string` | 读模块私有状态（字符串） |
| `saveState(name, value)` | `(name, value) => void` | 写模块私有状态 |
| `log(message)` | `(msg) => void` | 进诊断日志（不进用户界面） |

## 2. 网络组

### `fetch(request) => response`

请求字段（全部可选，除 `url`）：

```
{url, method="GET", headers{}, body|bodyBase64, binary, timeoutMs, limit,
 followRedirects, noRedirect, anyStatus, acceptStatus[int], ticket, background, direct}
```

响应：`{status, headers{name:[v]}, body, blocked, oversized, url}`。`binary:true` 时 `body` 是 `Uint8Array`，否则是字符串；`url` 是跟随跳转后的最终地址（相对路径解析基准）。

- `blocked:true` → 被域名白名单拦下；`oversized:true` → 超过体积上限。这两种情况模块必须自己判，宿主不抛异常。
- `ticket` 是 `reserve()` 返回值，用于把同一批请求归到一条限流通道。

### 其余网络成员

| 成员 | 签名 | 语义 |
| --- | --- | --- |
| `fetchText(request)` | `({url,referer,userAgent,cookie,body,method,headers,anyStatus,noCache,mirrors,…}) => {body,url,status,headers}` | 文本抓取；`mirrors` 依次回退；套用了 `fetch` 的写法也接受 |
| `fetchPlaylist(request)` | `({url,referer,credentials}) => {playlist,url,durationMs}` | 拉 HLS 主播放列表 |
| `resolveRedirects(urls)` | `(string[]|string) => string[]` | 批量解析跳转链，返回最终地址 |
| `reserve(request)` | `({url,lane,background}) => ticket` | 显式占一条限流道（大批量预热用） |
| `sleep(ms)` | `(ms) => void` | 上限 60 s |
| `retries()` / `maxPages()` | `() => number` | 宿主配置的重试次数 / 最大页数 |

## 3. 缓存组

| 成员 | 签名 | 语义 |
| --- | --- | --- |
| `cacheGet(key)` | `(key) => any\|null` | 命中返回值，未命中 `null`；容量 512 项 / 单值 1 MB |
| `cacheSet(key, value, ttlMs)` | `=> void` | `ttlMs<=0` 用默认 TTL |

## 4. 编解码组（P0）

| 成员 | 签名 | 备注 |
| --- | --- | --- |
| `utf8Encode(text)` / `utf8Decode(bytes)` | `string=>Uint8Array` / `bytes=>string` | 无效 UTF-8 用替换符兜底 |
| `hexEncode(bytes)` / `hexDecode(text)` | | 小写 hex |
| `base64Encode(bytes)` / `base64Decode(text)` | | 标准字母表，容忍换行与 URL 变体（实现侧需容错） |
| `md5(bytes)` | `=> Uint8Array` | |
| `sha256(bytes)` / `sha512(bytes)` | `=> Uint8Array` | |
| `hmacSha256(key, data)` | `=> Uint8Array` | |
| `randomBytes(n)` | `=> Uint8Array` | 每实例预取 1 KB 池 |
| `gzip(bytes)` / `gunzip(bytes)` | | |
| `preserveIntegers(value)` | `(any) => any` | 走 goja 的整数保真序列化，避免大数被转 float |

## 5. 加密组

| 成员 | 签名 | 备注 |
| --- | --- | --- |
| `aesCbcEncrypt(key, iv, data)` / `aesCbcDecrypt(...)` | `=> Uint8Array` | PKCS#7 补齐 |
| `aesGcmSeal(key, nonce, plain, aad)` / `aesGcmOpen(key, nonce, sealed, aad)` | `=> Uint8Array` | |
| `ecdhP256KeyPair()` | `=> {privateKey, publicKey}` | |
| `ecdhP256(privateKey, publicKey)` | `=> Uint8Array` | 共享密钥 |
| `hkdfSha256(secret, salt, info, len)` | `=> Uint8Array` | |

## 6. HTML / URL 组

| 成员 | 签名 | 语义 |
| --- | --- | --- |
| `parseHtml(text)` | `(html) => node` | 产出 `{tag, attrs, text, children[]}` 树（超 8 MB 拒收） |
| `resolveUrl(base, ref)` | `=> string` | 标准 URL 合并 |
| `parseUrl(url)` | `=> {scheme,host,path,query,fragment,…}` | 模块自己也常调 |

## 7. 媒体组

| 成员 | 签名 | 语义 |
| --- | --- | --- |
| `prepareWebMedia(media, sourceName)` | `(Media, string) => Media` | 给小果网页源补 referer/UA/Cookie 与鉴权凭证，播放页入口 |
| `finishMedia(media)` | `(Media) => Media` | 落成最终可播形态（含 HLS 密钥、清晰度、变体） |

`Media` 结构见 `SPEC_ZH.md §6.1`。

## 8. 进度与上下文组

| 成员 | 签名 | 语义 |
| --- | --- | --- |
| `catalogContext()` | `=> {more, background}` | 当前是否续拉 / 是否后台预热 |
| `isKnown(id)` | `(dramaId) => bool` | 该条是否已在库中（后台预热去重） |
| `reportProgress(items)` | `(Drama[]) => void` | 分片上报目录进度（首屏不等全量） |
| `exclusive(call)` | `(fn) => any` | 同一模块串行执行（防实例池互踩） |

## 9. 移植优先级建议

1. **第一周**：§1 全量 + `fetch/fetchText` + §3 缓存 + §4 全部 + `resolveUrl/parseUrl` + `prepareWebMedia`。这套能让商店里约 8 成模块的「分类 / 搜索 / 详情 / 取流」跑通。
2. **第二周**：§5 加密（部分站点登录态与签名依赖）、`parseHtml`、`fetchPlaylist`、`finishMedia`、§8。
3. 可以长期缺：`ecdhP256*`、`hkdfSha256`、`gzip/gunzip`（只有极少数模块用）。

## 10. 三端实现注意

- **iOS/Android（QuickJS）**：QuickJS 没有 `Uint8Array.prototype.concat`，宿主必须像 guoappxp 那样补一个，否则多段拼密钥的模块直接报 `Object has no member 'concat'`。
- **桌面（rquickjs）**：`ArrayBuffer` 与外部内存要显式管理，别把 Rust `Vec<u8>` 零拷贝借给 JS 后又改它。
- **命名**：成员名大小写敏感，`resolveUrl` 与 `resolveURL` 不是同一个；照本表逐字实现。
- **异常语义**：解码类函数（`hexDecode`/`base64Decode`）在 guoappxp 里返回 `(值, error)`，JS 侧拿到的仍然是值（错误被记录）；移植时按「输入非法 → 返回空字节数组 + 记诊断」处理，别抛异常打断模块流程。
