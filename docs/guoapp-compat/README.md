# 小果兼容层（guoapp compat）

把 [guoappxp / 小果影视](https://github.com/Xanerix/guoapp) 的四类数据源接进 iDuanJu：在线仓库 + 小果模块、XBPQ 规则、JS 沙箱源、PY 沙箱源；导入归一到一个入口，导出并入既有导出项。

## 从这里读起

| 文档 | 讲什么 | 谁该读 |
| --- | --- | --- |
| [`STATUS_ZH.md`](STATUS_ZH.md) | 本轮做到哪、验证证据、已知缺口 | 所有人（先看这个） |
| [`SPEC_ZH.md`](SPEC_ZH.md) | 统一源模型、ID 命名空间、运行时契约、安全边界 | 架构 / 评审 |
| [`HOST_API_ZH.md`](HOST_API_ZH.md) | 模块 host 对象 50+ 成员签名与分级 | 实现模块运行时的人 |
| [`FORMATS_ZH.md`](FORMATS_ZH.md) | 四类格式、探测签名表、导出命名 | 写导入/导出的人 |
| [`ADAPTER_ZH.md`](ADAPTER_ZH.md) | 三端落点（文件/类型/行号）、侧车协议、落地顺序 | 落三端的人 |
| [`PY_HOST_ZH.md`](PY_HOST_ZH.md) | 桌面 py 宿主（`python.exe` + `idj_py_host.py`）随包分发：版本钉死、裁剪规则、体积账、签名、降级、排错 | 打桌面包 / 排查 py 源的人 |

可运行参考实现：[`../../prototypes/guoapp-compat/dart/`](../../prototypes/guoapp-compat/dart/)。

## fixtures 说明

`fixtures/` 是本目录的**回归基线**，三端实现必须对同一份清单得出同一结论。

| 路径 | 判定 | 作用 |
| --- | --- | --- |
| `modules/hello/{manifest.json,main.js}` | `manifestOnly` / `moduleScript` | 最小可用模块（离线、静态数据），单独文件不是载体 |
| `modules/hello2/…` | 同上 | 合集布局的第二个模块，api=2 + dynamicHosts |
| `module-index/index.json` | `moduleIndex` | 在线仓库清单 |
| `module-repos.json` | `moduleRepositories` | 仓库配置 |
| `xbpq/single.json` | `xbpqRule` | 单条规则（web 家族，含线路/搜索） |
| `xbpq/batch.json` | `xbpqBatch` | `duanju-custom-sources`，3 条（web / json / 字符串规则） |
| `xbpq/list.txt` | `xbpqList` | 纯文本清单（名称,网址 / 裸地址） |
| `js/source.js` | `jsScript` | 最小 CatPawOpen 脚本 |
| `js/subscription.json` | `jsSubscription` | 相对地址 + 远程地址混合 |
| `py/source.py` | `pyScript` | 最小 TVBox 方言蜘蛛 |
| `py/subscription.json` | `pySubscription` | 单条 .py |
| `idj/subscription.json` | `idjSubscription` | **反例**：iDuanJu 既有订阅，不能被小果订阅抢走 |
| `expected.json` | — | 用例清单；`build:` 前缀表示运行时合成的包 |

`expected.json` 字段：`path`（fixture 路径或 `build:<name>`）、`carrier`（期望载体）、`kind`（期望源类型，可选）、`note`（为什么有这条）。

## 加用例的规矩

1. 单文件用例：放进对应目录，在 `expected.json` 加一行。
2. 合成包用例：在 `prototypes/guoapp-compat/dart/bin/compat_check.dart :: _buildAndDetect` 里加分支，命名与 `expected.json` 的 `build:` 对齐。
3. 改判定规则 → 同步改 `FORMATS_ZH.md §6`，否则这处分册失效。

## 许可

小果（guoappxp）与本项目同为 GPL-3.0；fixtures 里的源样例是本仓库自写的合成数据，不含任何真实站点内容。
