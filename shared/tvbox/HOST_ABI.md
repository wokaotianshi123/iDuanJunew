# Script host ABI (JS and Python spiders)

Both platforms ship the same script libraries (`shared/tvbox/js`, `shared/tvbox/py`). The only native entry point is

- JS: `globalThis.__tv(name: string, argsJson: string): string`
- Python: `_idj_host.call(name: str, args_json: str) -> str`

The return value is JSON text: `{"v": <value>}` or `{"e": "<message>"}`. Calls block the spider's own thread; one spider
instance = one thread = one interpreter. Binary values travel as Base64. Everything below is `name(args) → v`.

| name | args | v |
|---|---|---|
| `http` | `{url, method, headers, body?, bodyB64?, timeout(ms), redirect(bool), verify(bool), out: "text"\|"b64", charset?}` | `{code, url, headers:{k:[v…]}, body}` (text is decoded by charset / content-type / meta, GBK aware) |
| `html.load` | `{html}` | `docId` (freed when the spider call returns) |
| `html.select` | `{ids:[int], css}` | `[nodeId]` (jQuery-style `:eq :first :last :gt :lt :has :contains :not` included) |
| `html.text` / `html.html` / `html.outer` | `{id}` | string |
| `html.attr` | `{id, k}` | string or null |
| `html.rel` | `{id, op:"parent"\|"children"\|"next"\|"prev"\|"siblings"}` | `[nodeId]` |
| `html.xpath` | `{id, q}` | `[{"n":nodeId}\|{"s":string}]` |
| `pdfh` / `pdfa` / `pd` / `pdfl` | `{html, rule, base, list?, url?}` | drpy semantics (`a&&b&&Text`, `\|\|`, `--`, `:eq(n)`, `Html/Text/attr`) |
| `joinUrl` | `{base, ref}` | absolute URL |
| `local.get` / `local.set` / `local.delete` | `{ns, k, v?}` | string / null (persisted per site) |
| `hash` | `{alg:"md5"\|"sha1"\|"sha256"\|"sha512", b64, hmacB64?}` | hex |
| `cipher` | `{alg:"aes"\|"des"\|"3des"\|"rc4", mode:"cbc"\|"ecb"\|"cfb"\|"ofb"\|"ctr"\|"gcm", pad:"pkcs7"\|"none"\|"zero", encrypt, keyB64, ivB64?, dataB64}` | Base64 |
| `rsa` | `{op:"encrypt"\|"decrypt"\|"sign"\|"verify", key(PEM or Base64 DER), public(bool), pad:"pkcs1"\|"oaep"\|"none", hash?, dataB64, sigB64?}` | Base64 / bool |
| `gbk` | `{op:"encode"\|"decode", s?, b64?}` | Base64 / string |
| `inflate` | `{b64, kind:"gzip"\|"zlib"\|"raw"}` | Base64 |
| `json5` | `{s}` | parsed value (lenient JSON parser) |
| `s2t` / `t2s` | `{s}` | string |
| `proxyUrl` | `{local, kind:"js"\|"py", siteKey?}` | `http://127.0.0.1:<port>/proxy?do=py&siteKey=<key>&` (trailing `&`, ready for `ac=list&...`) |
| `log` | `{m}` | null |

## `localProxy` 通道

脚本可以用 `getProxyUrl()`（py: `base.localProxy.Proxy.getUrl()`）拿到本机代理地址，把
参数拼在后面，宿主收到 `/proxy?do=<kind>&siteKey=<key>&<脚本自己的参数>` 后回调脚本的
`localProxy`：

- **Host → 脚本**：py 侧 `dispatch` 的 `proxy` 动作，`request = {action:"proxy", query, siteKey}`。
  参数按签名分流：`localProxy(param)` 里按下标取值（`param.get("vid")`）的源收 dict，
  注解 `param: str` 或纯字符串处理的源收 `?query`。
- **脚本 → Host**：`localProxy` 可返回 `str` / `dict{code,type,content,headers}` /
  `[code, type, body, headers, flag]` / `{"url": ...}`（宿主代拉）。py 侧统一规范成
  `{code, type, b64, headers, fetchUrl?}`。
- 代理层只认识 `LocalProxyHandler` trait，不区分 py/js；具体答话人由插件运行时注册
  （py 在首次拉起宿主时登记 `PyLocalProxyHandler`）。
- `Content-Length` / `Transfer-Encoding` / `Connection` 由 axum 自己算，脚本设了也会被丢掉。

## JS environment

- ES modules. Loader: `assets://js/lib/<f>` and bare `<f>` that exist in `shared/tvbox/js/lib` → bundled file; `http(s)://`
  → downloaded with the config UA and cached on disk; relative → against the importing module's URL. A module whose text
  starts with `//bb` (foreign QuickJS bytecode) is rejected with a readable error.
- Bootstrap `shared/tvbox/js/bootstrap.js` defines the globals scripts expect: `req`, `http`, `fetch`, `pdfh/pdfa/pdfl/pd`,
  `joinUrl`, `local`, `md5X`, `aesX`, `desX`, `rsaX`, `s2t`, `t2s`, `getProxy`, `js2Proxy`, `console`, `setTimeout`,
  `clearTimeout`, `atob`, `btoa`, `TextEncoder`, `TextDecoder`, `URL`, `URLSearchParams`, `gzip/ungzip`, `batchFetch`.
- Entry: the module's `__jsEvalReturn()` result, else its default export, else its named exports (`init, home, homeVod,
  category, detail, play, search, proxy, action`); drpy scripts are wrapped so `init(ext)` receives the site's `ext`.
- Functions may be sync or async; promises are awaited by draining the job queue. Results may be objects or JSON strings.

## Python environment

- `shared/tvbox/py/base/spider.py` provides `Spider` (`fetch`, `post`, `html`, `regStr`, `removeHtmlTags`, `cleanText`,
  `log`, `getCache/setCache/delCache`, `getProxyUrl`, `localProxy`, …). Scripts do `from base.spider import Spider`.
- A script is executed in a fresh module namespace; the class named `Spider` is instantiated, then
  `init(extend)` and the content methods are called; dict results are JSON-encoded by `shared/tvbox/py/idj_runner.py`:
  `load(key, source, ext) / call(key, method, args_json) / unload(key)`.
- Android provides real `requests`, `lxml`, `pycryptodome`, `pyquery`, `bs4`. iOS provides API-compatible modules over this
  ABI in `shared/tvbox/py/ios_site` (`requests`, `lxml.etree`, `lxml.html`, `pyquery`, `bs4`, `Crypto`), no third-party binaries.
