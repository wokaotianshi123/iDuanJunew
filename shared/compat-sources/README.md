# 内置签名参数的兼容源

这些文件是**上游源 + 注入签名参数**的产物，供内置订阅「官方免费短剧」在无宿主运行时
（桌面端没有内置数据源、Android 未打包签名 profile）时直接可用。

## 官方免费短剧源（内置签名参数）.js

- 上游：`wokaotianshi123/config/xiaoguojs/hongguo.js`（CatPawOpen Spider v1.1.0-dev.26）
- 改动：**仅**替换 `builtInConfiguration` 的两个占位符，其余字节不动
  - `__THL_HONGGUO_SIGNING_ID_BASE64__` → `NjQ2NjM3Nzk0`
  - `__THL_HONGGUO_SIGNING_MATERIAL_BASE64__` → `sjwqRwog0QXcP4xEOPgnLtRtbIn/3N7dUQhpjSbpSJ0=`
  - 这两个值本身**就是 base64**：源码里 `S.from(value,'base64')` 只解码一次，
    `material` 解码后必须 32 字节（实测正好 32）。
- 未注入时源会抛 `SOURCE_CONFIGURATION_MISSING`（「数据源未配置独立签名参数」）。

### 复现

```bash
curl -s "https://ghproxy.net/https://raw.githubusercontent.com/wokaotianshi123/config/refs/heads/main/xiaoguojs/hongguo.js" -o hongguo.js
python - <<'PY'
import io
s = io.open('hongguo.js', encoding='utf-8').read()
s = s.replace('__THL_HONGGUO_SIGNING_ID_BASE64__', 'NjQ2NjM3Nzk0')
s = s.replace('__THL_HONGGUO_SIGNING_MATERIAL_BASE64__', 'sjwqRwog0QXcP4xEOPgnLtRtbIn/3N7dUQhpjSbpSJ0=')
io.open('官方免费短剧源（内置签名参数）.js', 'w', encoding='utf-8', newline='\n').write(s)
PY
```

### 验证（2026-12-14 实测）

在 Node 里 `vm` 加载整份文件，`home → category → detail → play` 全链路：

| 步骤 | 结果 |
| --- | --- |
| 加载 | OK，`__hongguoHasBuiltInSigning === true` |
| `__hongguoLocalSign(...)` | 返回 `x-gorgon / x-khronos / x-ladon / x-argus / x-helios / x-medusa` 六个头 |
| `home()` | 3 个分类：真人剧 / 漫剧 / AI剧 |
| `category('real-drama', 1)` | 6 条，首条《与君朝朝赴明月》 |
| `detail(id)` | `vod_play_from=官方直链`，`vod_play_url` 6152 字节 |
| `play(flag, epId)` | 返回 `qznovelvod.com/...mime_type=video_mp4` 地址 |
| 该地址实测 | `HTTP 206`、`video/mp4`、`ftyp isom` → 真 MP4 |

`device_id` 必须匹配 `^[1-9][0-9]{9,23}$`（10–24 位数字），否则签名抛 `LOCAL_PROFILE_DEVICE`。

### 二次修补：play() 取不到直链 + hosts 未声明（2026-12-14）

上游 `play()` 只接受**以 .mp4/.m3u8 结尾的直链**，而 `detail()` 产出的分集串是播放页路由
`https://hongguoduanju.com/player/<seriesId>/<vid>` —— 于是「有 80 集，一集都播不了」，
返回 `error: MISSING_EPISODE`。

修补两处（其余字节不动）：

1. **`play()` 增加播放页解析**：识别 `/player/<seriesId>/<vid>`，用文件里已有的
   `fetchAppVideoModel(vid)` + `extractStreamFromVideoModel(model)` 取真实直链；
   再兜底把播放页当 HTML 抓一次找内嵌直链。
2. **`meta.hosts` 补声明**：播放地址来自 `*.qznovelvod.com`（字节 CDN），接口来自
   `fqnovel.com`，而脚本里没有这些域名的字面量 → 宿主静态提取不到 → 代理注册被
   白名单拦掉，libmpv 报 `Failed to open http://127.0.0.1:<port>/stream/<token>.mp4`。
   补 `hosts` 后宿主会展开出 `*.qznovelvod.com` 通配规则放行。

实测（Node vm + 真实网络）：

| 步骤 | 结果 |
| --- | --- |
| `home()` | 3 分类：真人剧 / 漫剧 / AI剧 |
| `category('real-drama',1)` | 6 条 |
| `detail()` | 《七零小媳妇，婆家撑腰步步高》83 集 |
| `play()` | 返回 `v95-aw-reading-video.qznovelvod.com/...` 直链，无 error |
| 该直链 curl | `HTTP 206` / `video/mp4` / `ftyp`+`moov`+`mdat` 齐全 |
| 全链路耗时 | 约 3.9 s |

注意：源内部有个 `HEAD` 健康检查，要求 `content-type` 以 `video/` 开头；
宿主实现 `fetch` 时**必须**支持 `headers.get('content-type')` 与 HEAD 方法，
否则会误判成 `MEDIA_TYPE_INVALID`（表现为取流失败，但地址其实是好的）。
