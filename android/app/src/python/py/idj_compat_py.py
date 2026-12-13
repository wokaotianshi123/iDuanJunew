# -*- coding: utf-8 -*-
"""Android 内嵌的 py 兼容源宿主（Chaquopy 进程内）。

桌面端 py 源由 `shared/py-host/idj_py_host.py` 以 stdio JSON-RPC 子进程运行；Android
没有可起的 python 子进程（Chaquopy 已把解释器嵌进 App），但这个文件的核心是
`handle(path, request_json)`，只要给它一个宿主回调就能在本进程内跑。

所以这里只做三件事：

1. 导入 `idj_py_host`（构建时由 `copyTVBoxPython` 拷进 Chaquopy 的 source set）；
2. 用 Kotlin 传来的 bridge 覆盖宿主回调 —— HTTP/加解密走 App 自己的实现，
   UA、Referer、Cookie 共享、SSRF 白名单、Cloudflare 处理都与 js 源一致；
3. 暴露 Chaquopy 能直接 `callAttr` 的 `call` / `available` / `dispose`。

注意：不要在模块导入期就 import `idj_py_host`。它在 import 时读 `IDJ_TVBOX_PY`
环境变量并改 `sys.path`，而 Chaquopy 的 source set 已经是 sys.path 根，提前 import
会让 `base.spider` 解析到错误位置。
"""

import json
import traceback

_bridge = None
_host = None


def _load_host():
    global _host
    if _host is None:
        import idj_py_host  # noqa: WPS433 (延迟导入，见模块注释)
        _host = idj_py_host
    return _host


def _dispatch(name, args_json):
    """`_idj_http` / `Crypto` shim 的宿主回调：→ Kotlin → App 的 HTTP/加密实现。"""
    if _bridge is None:
        return {"e": "py 宿主未绑定"}
    try:
        text = args_json if isinstance(args_json, str) else json.dumps(args_json, ensure_ascii=False)
        raw = _bridge.call(str(name), text)
    except Exception as error:  # noqa: BLE001
        return {"e": "宿主调用失败：%s" % error}
    try:
        reply = json.loads(raw) if raw else {}
    except ValueError:
        return {"e": "宿主返回了非 JSON 内容"}
    if not isinstance(reply, dict):
        return {"e": "宿主返回了无效结果"}
    if reply.get("ok") is True:
        return {"v": reply.get("data")}
    return {"e": str(reply.get("error") or "宿主调用失败")}


def bind(bridge):
    """绑定 Kotlin 侧的 HostBridge（需提供 `call(name, argsJson) -> String`）。"""
    global _bridge
    _bridge = bridge
    _load_host().set_host_handler(_dispatch)
    return True


def available():
    try:
        _load_host()
        return True
    except Exception:  # noqa: BLE001
        return False


def call(path, request_json):
    """执行一次 py 源动作，返回 `{"ok":true,"data":…}` / `{"ok":false,"error":…}` 的 JSON 文本。"""
    try:
        return _load_host().handle(str(path), request_json or "{}")
    except Exception as error:  # noqa: BLE001
        detail = "".join(traceback.format_exception_only(type(error), error)).strip()
        return json.dumps({"ok": False, "error": "py: %s" % detail}, ensure_ascii=False)


def dispose(path):
    try:
        _load_host().dispose(str(path))
        return True
    except Exception:  # noqa: BLE001
        return False


def dispose_all():
    try:
        _load_host().dispose_all()
        return True
    except Exception:  # noqa: BLE001
        return False
