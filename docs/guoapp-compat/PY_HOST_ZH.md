# 桌面端 py 宿主：随包分发方案

> 对应 `STATUS_ZH.md §4` 的第 2 号缺口（"桌面端另配 python 宿主"）。
> 结论前置：**随包带一份裁剪过的 CPython**。三平台同一套流程，产物 20.6 MB（安装包内约 9.1 MB），
> 冷启动 559 ms（中位），HTTPS 实测可用；没有运行时就是显式的 `unsupported`，不静默失败。

这份文档只回答一个问题：**`python.exe` + `idj_py_host.py` 怎么跟着应用一起发出去**。
宿主本身的行为契约在 `SPEC_ZH.md §5`，脚本侧一键自检在 `scripts/py-host-selftest.py`。

---

## 1. 三句话结论

| 问题 | 答案 |
| --- | --- |
| 用系统 python 行不行 | 不行，见 §2 |
| 那带什么 | 一份按白名单裁剪的 CPython 3.13（`python-build-standalone` 的 `install_only` 产物），见 §3 |
| 怎么保证装的这份能用 | 下载 sha256 钉死 + 裁剪后自检必须跑通一个真源，见 §5 |

实测口径（Windows 11，**`fetch-desktop-python.sh` 真实下载 CPython 3.13.18 后产出的这份**）：

```
产物     20.6 MB = 运行时 17.2 MB + 标准库 3.4 MB（433 个模块）
压缩后    9.1 MB（44%，Inno Setup 的 lzma2 与 DMG 的 UDZO 都在这个量级）
冷启动    559 ms 中位（5 次：726 / 599 / 506 / 508 / 559）
HTTPS    https://www.baidu.com 200，17143 字节，302 ms，OpenSSL 3.5.10
自检      8/8 通过（握手 / 校验 / 首页 / 中文回包 / 取流 / 卸载 / 日志不污染 / 退出不留僵尸）
```

早期用本机完整安装（CPython 3.13.14）做的对照实验，体积与冷启动同量级，
说明结论不依赖某一个具体小版本：产物 20.7 MB、冷启动 506 ms、OpenSSL 3.5.7。

---

## 2. 为什么不能用系统 python

| 方案 | 具体问题 |
| --- | --- |
| 调系统 `python3` | **有没有**：macOS 12.3 起连 `python2.7` 都移除了，用户没装 Xcode CLT 就没有 `python3`；Windows 默认没有。 |
| | **是不是那个版本**：Linux 发行版自带 3.6～3.13 不等，py 源里一个海象运算符或 `match` 就让 3.6 直接 SyntaxError。 |
| | **环境被污染**：用户 `pip install` 过的包会进 `sys.path`，同名模块顶掉标准库是常见事故；反过来脚本 `import requests` 在本机能跑、换台机器就崩。 |
| | **被安全策略干掉**：企业机常见的 AppLocker / 终端防护会拦"应用去起一个系统解释器"这种行为。 |
| 随包一份**完整** CPython | 官方 Windows 安装器的 `Lib/` 就 97 MB（`du` 口径）/ 88.9 MB（字节和）；即使换成 PBS 的 `install_only`，标准库也有 36.3 MB，其中 test/tkinter/idlelib/ensurepip/`lib2to3` 永远用不到。 |
| 随包一份**裁剪** CPython | 20.6 MB，标准库 36.3 MB → **3.4 MB**（433 个模块打成一个 zip），且版本、模块集合、行为完全可控。**选这个。** |

Windows 上 `_codecs_cn` 与 `_multibytecodec` 是编进 `python313.dll` 的内建模块（实测），
所以 GBK 解码不依赖任何额外 `.pyd` —— 国内源大量的 GBK 页面靠的就是这两个。

---

## 3. 运行时从哪来、钉死到哪一版

来源：[`astral-sh/python-build-standalone`](https://github.com/astral-sh/python-build-standalone)（PSF-2.0）。
选它的理由：官方 CPython 只发 Windows 安装器/源码，不提供三平台一致的可解包产物；PBS 提供
`install_only` 变体（只有解释器 + 标准库 + 扩展，没有头文件、静态库、测试套件），且每个资产带 SHA256。

钉死的一组（`scripts/fetch-desktop-python.sh` 里的 `TAG` / `PY` / `sha_for()`）：

| 平台 | 三元组 | 资产 | SHA256 |
| --- | --- | --- | --- |
| Windows x64 | `x86_64-pc-windows-msvc` | `cpython-3.13.18+20261210-x86_64-pc-windows-msvc-install_only.tar.gz` (46.4 MB) | `574ba73e…98ee3` |
| Windows arm64 | `aarch64-pc-windows-msvc` | 同名 aarch64 (43.8 MB) | `4f9e42cc…c8a79b` |
| macOS arm64 | `aarch64-apple-darwin` | (22.0 MB) | `0456916e…74c902` |
| macOS x64 | `x86_64-apple-darwin` | (21.6 MB) | `0507f918…adf5b4` |
| Linux x64 | `x86_64-unknown-linux-gnu` | (64.5 MB) | `68dec750…f832ea` |
| Linux arm64 | `aarch64-unknown-linux-gnu` | (50.1 MB) | `a0f15811…fbef5` |

升级方式：改 `TAG` / `PY` / `sha_for()` 三处 → 重跑 `scripts/fetch-desktop-python.sh` → 自检必须绿。
**sha256 不符就 `exit 1`**，不存在"验证失败也继续"的分支。

---

## 4. 产物布局与加载顺序

两套布局，跟着解释器原生结构走（`desktop/lib/core/py_host.dart` 的 `resolvePython` 两套都认）：

```
Windows（平铺）                          macOS / Linux（bin+lib）
python/                                  python/
  python.exe                               bin/python3
  python3.dll  python313.dll               bin/python313.zip
  vcruntime140.dll  vcruntime140_1.dll     bin/idj_py_host.py
  _socket.pyd  _ssl.pyd  select.pyd …      lib/libpython3.13.dylib
  libssl-3-x64.dll  libcrypto-3-x64.dll    lib/python3.13/lib-dynload/*.so
  python313.zip                          BUNDLE.json
  idj_py_host.py  BUNDLE.json  LICENSE.txt
```

为什么要两套：`bin/python3` 的 `getpath` 只按 `bin/` + `lib/pythonX.Y/` 找东西；
而 Windows 的 `python.exe` 是"所有东西摊在同一层"的语义。硬把它们统一成一套，另一套就得靠
`PYTHONHOME` 去骗，副作用（比如把用户的 `PYTHONHOME` 一起带进来）比多一个分支更麻烦。

`resolvePython` 的搜索顺序（`desktop/lib/core/py_host.dart:290`）：

| 顺序 | 路径 | 命中场景 |
| --- | --- | --- |
| 0 | `$IDJ_PYTHON` | 开发机调试 / 用户指定 |
| 1 | `<exe目录>/python/python.exe` 或 `python3` | **Windows 随包**（`ReleaseDir\python\`） |
| 2 | `<exe目录>/python/bin/python3` | Linux 随包 |
| 3 | `<exe目录>/../Resources/python/bin/python3` | **macOS 随包**（`Contents/Resources/python`） |
| 4 | `<exe目录>/../Frameworks/python/bin/python3` | 备选（framework 布局） |
| 5 | `PATH` 里的 `python3` | 最后兜底，开发机常见 |

宿主脚本 `idj_py_host.py` 与 `python313.zip` 放在**解释器同目录**：这样"换运行时"和"换宿主"
必须同时发生，不会出现"新宿主 + 老运行时"的半新半旧组合。

各平台落点：

| 平台 | 落地命令 | 产物位置 |
| --- | --- | --- |
| Windows | `desktop/scripts/build_windows.ps1` | `Copy-Item third_party\python-desktop → ReleaseDir\python`（zip 与 installer 都由既有逻辑递归包含） |
| macOS | `desktop/scripts/build_macos.sh` | `cp -R third_party/python-desktop "$APP_BUNDLE/Contents/Resources/python"` |
| Linux | 同上脚本的 linux 分支 | 同 macOS（`<exe目录>/python`） |

> `installer.iss` 已经是 `Source: "{#SourceDir}\*"; Flags: recursesubdirs`，
> 所以 Windows 侧只要把目录拷进 `ReleaseDir`，便携 zip 和安装器都会自动带上，不需要改 `.iss`。

---

## 5. 构建流水线

```bash
# 一条命令：下载 → 校验 → 解包 → 裁剪 → 自检（三平台同一条）
scripts/fetch-desktop-python.sh

# 只复查产物（不联网，CI 缓存命中时用）
scripts/fetch-desktop-python.sh --check

# 明确表示"这次不要 py 支持"（会清掉旧产物，不出半成品）
IDJ_PYTHON=0 scripts/fetch-desktop-python.sh
```

内部两步，第二步由**刚下下来的那份解释器自己**执行：

```bash
<src>/python.exe scripts/build-desktop-python.py \
    --src third_party/python-desktop-src --out third_party/python-desktop --verify
```

"用目标解释器跑裁剪脚本"不是洁癖，是必须：`.pyc` 里带 magic number，跨版本不认。
若用构建机自己的 python 去 `py_compile`，构建机恰好是 3.12 就会打出一份 3.13 读不了的 zip
（报 `bad magic number`）。现在改成 `exe -m compileall -b -o 1`，谁解释谁编译，magic 天然一致。

`--verify` 跑两件事，任何一项失败整个构建 `exit 1`：

1. **导入闭包**：`-I`（隔离环境变量与 user site）下 import 19 个宿主与常见源要用的模块，
   并打印 `json.__file__` 确认标准库**确实来自产物里的 zip**，而不是恰好命中本机装的 CPython。
2. **端到端跑源**：`scripts/py-host-selftest.py` 用客户端那套 RPC 真跑一遍
   （握手 → `validate` → 首页 → 中文回包 → 取流 → 卸载 → 关 stdin 后退出）。

第 2 条是唯一能抓住"标准库裁过头"和"`.pyd` 少拷一个"的检查：只 import 一下发现不了
`urllib.request → http.client → email.parser → quopri` 这种链式依赖，也发现不了
`_ssl.pyd` 依赖的 `libssl-3-x64.dll` 没跟着进来（表现为 `DLL load failed while importing _ssl`）。

接线已经在两个打包脚本里落地（要点如下，细节见脚本本身）：

```powershell
# desktop/scripts/build_windows.ps1 —— 新增 [4/6] 步骤，紧跟 idj_core.dll 暂存之后
#   & bash scripts/fetch-desktop-python.sh      失败就 throw
#   Copy-Item third_party\python-desktop → ReleaseDir\python -Recurse
#   归档前断言 python\python.exe / python313.zip / idj_py_host.py / BUNDLE.json 都在
#   -SkipPython 是唯一合法的"这次不要 py"开关
```

```bash
# desktop/scripts/build_macos.sh —— flutter build 之后、codesign 之前
scripts/fetch-desktop-python.sh
cp -R third_party/python-desktop "$APP_BUNDLE/Contents/Resources/python"
# 然后按 §8 的顺序签名
```

> 已在 `$RequiredFiles` / 断言清单里补 `python\python.exe`、`python\python313.zip`、
> `python\idj_py_host.py`（Windows）与 `Contents/Resources/python/bin/python3`（macOS）。
> 理由同现有注释：开发机与 CI 上的成功构建会掩盖缺文件，必须在打包阶段拦下来。

---

## 6. 裁剪规则与体积账

黑名单（整目录不要）：`test` `tests` `idlelib` `tkinter` `turtledemo` `ensurepip` `site-packages`
`lib2to3` `pydoc_data` `distutils` `unittest` `sqlite3` `dbm` `venv` `curses` `msilib` `zoneinfo`
`tomllib` `wsgiref` `multiprocessing` `asyncio`。

C 扩展用**白名单**（`KEEP_STEMS`）：`_socket` `_ssl` `select` `_overlapped` `_hashlib` `unicodedata`
`_decimal` `_queue` `_elementtree` `pyexpat` `_ctypes` `_uuid` `_bz2` `_lzma`。
白名单而不是黑名单：黑名单漏一个就是运行期 `ImportError`（用户只看到"源加载失败"），
白名单漏的最坏结果是"某个源用不了"，报错点还能一眼看出来。

体积账（Windows x64，`fetch-desktop-python.sh` 产出的真产物）：

| 文件 | 大小 | 为什么留 |
| --- | --- | --- |
| `libcrypto-3-x64.dll` | 7.5 MB | `_ssl.pyd` 的硬依赖，**HTTPS 的全部代价** |
| `python313.dll` | 5.9 MB | 解释器本体 |
| `python313.zip` | 3.4 MB | 433 个模块的 pyc（裁剪前标准库 36.3 MB） |
| `libssl-3-x64.dll` | 1.5 MB | 同上 |
| `.pyd` 14 个 | 约 1.9 MB | 网络 / 哈希 / 编码 / XML / decimal |
| 其余（`python.exe` / `vcruntime` / `python3.dll`） | 约 0.3 MB | 缺了起不来 |
| **合计** | **20.6 MB** | |

两个可选的减法，只有在确定不要时才做：

- **不要 HTTPS**（省 9.0 MB）：py 源一律走宿主回调 `_idj_host.call("http", …)`，由 Rust 侧
  reqwest 发包。风险是任何 `urllib`/`requests` 直连的源都会失败。默认**不做**这个减法。
- **不要 XML**（省 0.5 MB）：`pyexpat` + `_elementtree`。

---

## 7. 性能

| 场景 | 冷启动 |
| --- | --- |
| 完整 CPython（`Lib/` 97 MB 原地跑，3.13.14） | 676 / 677 / 690 ms |
| 裁剪后（zipimport，3.13.14） | 577 / 662 / 659 ms |
| **随包真产物（3.13.18，§1）** | **726 / 599 / 506 / 508 / 559 ms，中位 559** |

优化方向按性价比排：

1. **一个宿主进程服务所有源**。`_instances` 已按路径缓存 `Spider` 实例，切换源不需要重启进程。
2. **首帧不阻塞**。py 源首次调用才 spawn 宿主，不要放在应用启动路径上。
3. **别用 `-S`/`-E` 省启动时间**：`-S` 会跳过 `site`，某些源依赖 `site` 设好的编码与路径。

---

## 8. 签名与公证

这块是最容易"本地能跑、用户装完打不开"的地方，顺序不能错。

### macOS

`python/` 下每个 `.so`/`.dylib` 都要**单独签**，然后才签整个 bundle：

```bash
IDENTITY="Developer ID Application: …"
find "$APP/Contents/Resources/python" \( -name '*.so' -o -name '*.dylib' \) -print0 |
  xargs -0 -n1 codesign --force --options runtime --timestamp --sign "$IDENTITY"
codesign --force --options runtime --timestamp --sign "$IDENTITY" \
         "$APP/Contents/Resources/python/bin/python3"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
```

两个必须点：

- **`--options runtime`（Hardened Runtime）**：`bin/python3` 会 `dlopen` 自己目录下的 `.so`。
  开了 Hardened Runtime 就有 Library Validation，只允许加载"同一 Team ID 签名"或"系统"的库 ——
  所以上面每一层都得签，不能只签 app。
- **不要用 `--deep` 当唯一手段**。`--deep` 只能凑合签，Apple 明确不建议，且会漏掉
  `lib/python3.13/lib-dynload` 这种深目录。`build_macos.sh` 里已按上面的显式顺序落地：
  先 `find` 签每个 `.so`/`.dylib`，再签 `bin/python3`，最后签整个 bundle（`--deep` 只留作兜底）。
  `IDJ_CODESIGN_IDENTITY` 可覆盖签名身份，默认 `-`（ad-hoc，开发构建用）。

公证（notarization）时如果撞上"某个 `.so` 不被允许加载"，按下面顺序在**只作用于
`bin/python3`** 的 entitlement 里加，不要给整个 app 开：

| entitlement | 什么时候需要 | 代价 |
| --- | --- | --- |
| `com.apple.security.cs.disable-library-validation` | 选择不给每个 `.so` 单独签名时的退路 | 允许加载任意签名的库，安全性明显下降；**不推荐**，优先把 `.so` 全签 |
| `com.apple.security.cs.allow-unsigned-executable-memory` | 源里出现 `mmap(PROT_EXEC)` / 自解释字节码这类用法（纯 py 抓取源用不到） | 放开可写可执行内存 |

这两条的具体取舍必须在真机上实测一次再固化（本机没有 macOS，无法验证）。

### Windows

- Authenticode 签 **`iduanju_desktop.exe` + `python.exe` + `python313.dll` + 每个 `.pyd` + `libssl/libcrypto`**。
  只签主 exe 的话，SmartScreen 会在"应用要启动一个未签名子进程"这一步提高拦截概率。
- Inno Setup 的 `SignTool` 可以在打包时批量签 `SourceDir` 下的可执行文件，比手写 `signtool` 列表可靠。
- 便携 zip 里的同名文件也要是已签名的版本（先签再压）。

---

## 9. 降级路径（没有运行时怎么办）

桌面 Rust 引擎这半边已经接线（`desktop/rust/src/compat/py.rs` + `plugin_runtime.rs` 的
`compat.pyCall`）。Dart 的 `desktop/lib/core/py_host.dart` 仍是独立参考实现，目前没有调用方：

```
compat::py::resolve_python() == null
  → compat.pyCall 返回 E_PY_UNSUPPORTED
  → 虚拟插件已注册，但分类/目录/详情/取流调用显式失败，错误文案指向 IDJ_PYTHON
  → 不影响 JS / 模块 / XBPQ 源
```

下面三条是已经生效的行为约束：

三条硬要求：

1. **不影响其它源**。一个 py 源不可用，不能让 xbpq/js/模块源的导入与播放受影响。
2. **不静默**。判定器照样把它识别为 `kind: py`，只是执行层报 `unsupported` —— 用户能分清
   "这文件坏了"和"这个构建没带 python"。
3. **可诊断**。`IDJ_PYTHON` 环境变量可指向任意解释器（开发机排查用），
   且 `BUNDLE.json` 里记着实际版本，用户反馈时能一眼看出带的是哪份运行时。

`IDJ_PYTHON=0 scripts/fetch-desktop-python.sh` 是唯一合法的"故意不带"的方式，
它会把旧产物删掉，避免出现"目录里留着上一版的 python"这种更难受的状态。

---

## 10. 网络与 TLS

py 源发包有两条路，能力边界不同：

| 路径 | 谁发包 | 代理 / 证书 | 推荐度 |
| --- | --- | --- | --- |
| `_idj_host.call("http", …)` | Rust 侧（reqwest） | 继承应用的代理与证书策略，与模块/xbpq 源完全一致 | **首选** |
| 脚本自己 `urllib.request` | Python 子进程 | 代理：环境变量优先（`HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY`），Windows 上还会读注册表里的 IE 代理（`urllib.request.getproxies_registry`，实测存在）、macOS 上读 SystemConfiguration；证书：`ssl.create_default_context()`，Windows 从系统证书存储加载 | 兼容老源 |

实测（随包 3.13.18 产物）：`urllib.request.urlopen('https://www.baidu.com')` 返回 200（17143 字节，302 ms），
`ssl.OPENSSL_VERSION = OpenSSL 3.5.10`，`hashlib.md5` 正常 —— 证书链、`_hashlib`、`_ssl`
三者在裁剪后都还活着。

已知差异：**代理配置的来源不完全一致**。env 变量两边都认；"用户在系统设置里改了代理但没设环境变量"
这种情况，Rust 侧（走系统策略）通常生效，Python 侧要看平台的 `getproxies()` 分支（Windows 读注册表、
macOS 读 system config、Linux 只读 env）。同一台机器上两条路可能给出不同结果，排查时先看这一条。

---

## 11. 安全边界（说清楚，别假装有沙箱）

py 源是**可信度未知的第三方代码**。当前隔离做到：

| 做了 | 没做 |
| --- | --- |
| 独立子进程，崩溃不带走应用（`maxRestarts` 有上限） | 文件系统限制（脚本能读写用户能读写的一切） |
| 只通过 stdin/stdout 的 JSON 行通信，协议通道与脚本 `print` 用 `dup(1)` 分开 | 网络限制（脚本能任意连网） |
| 每次调用有超时（`IDJ_HOST_CALL_TIMEOUT`，默认 60 s），超时杀进程重启 | 能力白名单（`os.system` / `subprocess` 都能用） |
| 供应链：运行时 sha256 钉死，宿主脚本随仓库走 | 内存/CPU 配额 |

因此"导入 py 源"在产品语义上应当等同于"运行一个本地程序"，UI 上要有对应提示。
真要收紧，下一步是 Windows 的 AppContainer / macOS 的 `sandbox_init` 或干脆
把 py 源放到独立低权限进程里跑 —— 都不在本轮范围。

---

## 12. 排错表

| 症状 | 原因 | 处理 |
| --- | --- | --- |
| `DLL load failed while importing _ssl` | `libssl-3-x64.dll` / `libcrypto-3-x64.dll` 没拷进来 | 白名单里 `KEEP_DLL_PREFIXES` 也要从 `DLLs/` 里捞；已修 |
| `bad magic number` / `ImportError: cannot import name` | 打包的 pyc 与解释器版本不一致 | 必须用目标解释器 `compileall`（§5），不要用构建机的 python |
| 协议错乱 / 读到半行 JSON | 脚本 `print` 冲进了 RPC 通道 | 已用 `dup(1)` 分离：真 stdout 给 RPC，fd 1 指向 stderr |
| `ModuleNotFoundError: No module named 'base'` | 没设 `IDJ_TVBOX_PY` | `PyHost.start(tvboxPy: …)` 传 `shared/tvbox/py` |
| 中文理由变乱码 / 父进程解码炸 | Windows 控制台默认 cp936 | 宿主 RPC 通道显式 UTF-8；`--validate` CLI 也显式 `reconfigure(utf-8)`；启动加 `-X utf8` |
| 任务管理器里越攒越多 `python.exe` | 父进程退出后子进程没退 | 已修：stdin EOF 时唤醒等待中的回调并退出主循环 |
| 调用超时 / 卡在某个源 | 脚本死循环或阻塞网络 | 超时后杀进程重启；日志保留最后 500 行 stderr |

---

## 13. 小果 py 方言适配表

宿主同时吃两种叫法，映射关系：

| 宿主 RPC `action` | 小果 py（`base.spider.Spider`） | TVBox 系 py |
| --- | --- | --- |
| `categories` | `homeContent(filter)` | `homeContent(filter)` |
| `catalog`（无 query 无 category） | `homeContent` + `homeVideoContent()` | 同 |
| `catalog`（有 category） | `categoryContent(tid, pg, filter, extend)` | `categoryContent` |
| `catalog`（有 query） | `searchContent(key, quick, pg)` | `searchContent` |
| `detail` | `detailContent([ids])` | `detailContent(ids)` |
| `resolve` | `playerContent(flag, id, vip)` | `playerContent` |
| `ping` | `getName()` | `getName()` |

已经在宿主里处理掉的方言差异：

- **`homeVideoContent` 是上游的核心方法**（缺了 `validate` 判不可用），但很多 TVBox 源只有
  `homeContent`。`validate` 保持上游语义不变；`catalog` 的取值改成 `getattr` 兜底，
  避免"首页没列表时 AttributeError"（`idj_py_host.py` `dispatch` → `catalog`）。
- **方法签名不齐**：`_arity` 按签名长度试调（`_arity(spider.searchContent, (q, False, pg))`）。
- **返回值可能是 `dict` 也可能是 JSON 字符串**：两条都收。
- **缺省方法**：`getDependence` / `destroy` / `localProxy` / `isVideoFormat` / `manualVideoCheck` /
  `action` 由 `_fill_defaults` 补空实现，不因为缺它们拒绝导入。
- **`print`**：一律进 stderr，永远不进协议通道。

没做的：`getDependence` 的动态依赖下载。遇到这类源报 `unsupported` 的具体原因，而不是"加载失败"。

`localProxy` 已接通（原先"没做"）：`getProxyUrl()` 由宿主 `proxyUrl` 回调返回
`http://127.0.0.1:<port>/proxy?do=py&siteKey=<key>&`，宿主收到 `/proxy` 后经
`dispatch` 的 `proxy` 动作回调脚本，脚本的四种返回形式（`str` / `dict` /
五元组 / `{"url"}` 代拉）统一规范成 `{code, type, b64, headers}` 写回 HTTP 响应。
参数按签名分流：按下标取值的源收 dict，`param: str` 的源收 `?query`。

---

## 14. 复跑

```bash
# 全量（下载 + 裁剪 + 自检）
scripts/fetch-desktop-python.sh

# 只自检（已经有产物）
scripts/fetch-desktop-python.sh --check
python scripts/py-host-selftest.py \
    --python third_party/python-desktop/python.exe \
    --host   third_party/python-desktop/idj_py_host.py

# 用系统 python 验证宿主本身（不需要产物）
python scripts/py-host-selftest.py

# 手工核对产物是否自包含（不应该出现本机 CPython 的路径）
third_party/python-desktop/python.exe -I -c \
  "import sys,json,ssl,urllib.request;print(json.__file__);print(ssl.OPENSSL_VERSION)"
```

---

## 15. 仍未做

| # | 缺口 | 说明 |
| --- | --- | --- |
| 1 | macOS / Linux 分支未在本机实跑 | 本机只有 Windows。`bin+lib` 布局与 `copy_runtime` 的 posix 分支按 PBS 的 `install_only` 结构写，但必须在 mac 上跑一次 `fetch-desktop-python.sh` 才能算数。**已确认的结构差异**：PBS 的 macOS 产物里标准库是 `lib/python3.13/` 目录、**没有任何 zip**，而裁剪器在 posix 分支把标准库打成 `bin/python313.zip`——这一步能不能被 CPython 的 getpath 认到尚未证实。真跑时 `--verify` 的导入闭包会直接失败并打印路径，不会静默出一个"能起但 py 源全废"的应用；修法是在 mac 上按实测位置落盘（大概率是 `lib/python313.zip`，否则改用 `PYTHONPATH`）。 |
| 2 | 打包脚本已接线但未跑过完整打包 | `build_windows.ps1` / `build_macos.sh` 的暂存、签名、缺文件断言都写好了，本机缺 cargo / flutter / Inno Setup / macOS，只能做静态检查。CI 的 `with_python` 因此默认关闭 |
| 3 | 安装器签名未自动化 | §8 的签名清单需要 CI 的证书与 `signtool`/`codesign` 凭据 |
| 4 | 未做进程级沙箱 | §11，属于后续独立议题 |
