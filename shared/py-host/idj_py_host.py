#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""iDuanJu 桌面端 Python 宿主（stdio JSON-RPC）。

为什么要有这个文件：桌面端没有内嵌 CPython（iOS 有 `Packages/PythonHost`，Android
有 Chaquopy），`py:` 源要跑起来只有两条路——引 pyo3/rustpython，或者**起一个 python
子进程**。第二条是 guoappxp 已经验证过的做法，许可同为 GPL-3.0，所以这里把它的
宿主协议对齐后重写了一份，只做 iDuanJu 需要的部分。

协议（与 guoappxp `py_spider_host.py --rpc` 逐字节兼容，宿主可互换）：

    请求  {"id": 1, "method": "call", "params": {"path": "...", "request": {...}}}
    回包  {"id": 1, "ok": true, "data": ...} / {"id": 1, "ok": false, "error": "..."}
    method: status | validate | call | dispose | disposeAll

宿主回调（本文件的扩展，iDuanJu 的 `_idj_host` ABI 需要；guoappxp 的源不会触发）：

    子进程 → 父进程  {"host": 7, "call": "http", "args": "{...}"}
    父进程 → 子进程  {"hostResult": 7, "ok": true, "data": ...}

两处必须照抄的工程细节（都是真机上踩出来的）：

1. **stdout 与日志分流**：脚本 `print` 和 RPC 共用 stdout 时，中文 Windows 的 cp936
   会让父进程按 UTF-8 解码失败并中断整个 stream；匿名管道只有几 KB，脚本打满就
   死在 print 里。所以先把真 stdout 复制一份专给 RPC，再把 fd 1 指向 stderr。
2. **stdin 按字节读**：中文 Windows 文本模式会把请求里的中文路径解成乱码，
   蜘蛛文件直接找不到。

用法：`python idj_py_host.py --rpc`，父进程负责写请求、读回包。
"""

import ast
import base64
import importlib.util
import json
import os
import queue
import sys
import threading
import traceback
import types

# 桌面端脚本库：`shared/tvbox/py` 放到 sys.path，TVBox 方言的 `from base.spider import Spider`
# 才能导入；`ios_site/` 那套 requests/lxml/Crypto shim 是纯 Python，桌面端同样可用。
_TVBOX_PY = os.environ.get("IDJ_TVBOX_PY") or ""
if _TVBOX_PY:
    for _entry in (_TVBOX_PY, os.path.join(_TVBOX_PY, "ios_site")):
        if os.path.isdir(_entry) and _entry not in sys.path:
            sys.path.insert(0, _entry)

# 小果 py 源的核心方法（缺失即不可用）。缺省方法由 _fill_defaults 补空实现。
CORE_METHODS = (
    "getName",
    "init",
    "homeContent",
    "homeVideoContent",
    "categoryContent",
    "detailContent",
    "searchContent",
    "playerContent",
)
DEFAULTED_METHODS = (
    "getDependence",
    "destroy",
    "localProxy",
    "isVideoFormat",
    "manualVideoCheck",
    "action",
)
REQUIRED_METHODS = CORE_METHODS + DEFAULTED_METHODS

HOST_CALL_TIMEOUT = float(os.environ.get("IDJ_HOST_CALL_TIMEOUT") or 60)

_instances = {}
_instances_lock = threading.Lock()
_rpc_out = None
_write_lock = threading.Lock()
_inbox = queue.Queue()
_pending = {}
_pending_lock = threading.Lock()
_host_seq = 0
_host_key = ""
# 内嵌宿主（Android Chaquopy / iOS CPython）注入的同步回调，签名 fn(name, args_json) -> {"v":…}|{"e":…}。
# 桌面端为 None：走 stdio RPC；单测/无父进程时走 `_host_call_local` 的 urllib 直连。
_host_handler = None


def set_host_handler(fn):
    """注入宿主回调；传 None 恢复默认（stdio RPC / 本地直连）。

    两个移动端都没有 `python` 子进程可起，但 Spider 源码里 `_idj_http` / `Crypto` shim
    仍会 `call("http"|"inflate"|"cipher"|"hash"|"rsa", …)`。把回调接到它们各自的
    Kotlin/Swift HTTP+加密实现上，py 源才真正可用（否则只会出分类、列表全空）。
    """
    global _host_handler
    _host_handler = fn


# ---------------------------------------------------------------- 通道

def _write(message):
    with _write_lock:
        _rpc_out.write(json.dumps(message, ensure_ascii=False) + "\n")
        _rpc_out.flush()


def _reader():
    """单独一个线程读 stdin：蜘蛛发起宿主回调时，主线程要能阻塞等回包。"""
    stream = getattr(sys.stdin, "buffer", sys.stdin)
    for raw in stream:
        if isinstance(raw, bytes):
            line = raw.decode("utf-8", "replace")
        else:
            line = raw
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except Exception:  # noqa: BLE001 坏行直接丢，不拖累后续请求
            continue
        if not isinstance(message, dict):
            continue
        if "hostResult" in message:
            with _pending_lock:
                entry = _pending.get(message["hostResult"])
                if entry is not None:
                    entry["reply"] = message
                    entry["event"].set()
            continue
        _inbox.put(message)

    # stdin 关闭 = 父进程没了。必须主动收尾，否则桌面端每次异常退出都会留下
    # 一个 40MB+ 的 python 僵尸进程（任务管理器里越攒越多）。
    with _pending_lock:
        entries = list(_pending.values())
    for entry in entries:
        entry["reply"] = {"ok": False, "error": "宿主已关闭"}
        entry["event"].set()
    _inbox.put(None)


def _host_call(name, args_json):
    """同步宿主回调：发请求、等父进程回包。"""
    global _host_seq
    handler = _host_handler
    if handler is not None:
        result = handler(name, args_json)
        return result if isinstance(result, dict) else {"e": "宿主返回了无效结果"}
    # 非 RPC 模式（被 `handle()` 直接调用 / 单元测试）没有父进程通道，
    # 用本地直连兜底，否则蜘蛛一发请求就死在 _rpc_out 为 None 上。
    if _rpc_out is None:
        # iOS 的 `_idj_host` 是 CPythonHost 注册的原生模块（App 的 HTTP/加解密实现）。
        # 它不是本文件装的 shim，所以这一步能自动把回调接回宿主，不用 Swift 侧再包一层。
        native = sys.modules.get("_idj_host")
        if native is not None and native is not _host_module:
            try:
                return json.loads(native.call(str(name), str(args_json or "{}")))
            except Exception as error:  # noqa: BLE001
                return {"e": "宿主调用失败：%s" % error}
        return _host_call_local(name, args_json)
    with _pending_lock:
        _host_seq += 1
        request_id = _host_seq
        entry = {"event": threading.Event(), "reply": None}
        _pending[request_id] = entry
    try:
        _write({"host": request_id, "call": name, "args": args_json})
        if not entry["event"].wait(HOST_CALL_TIMEOUT):
            raise TimeoutError("宿主无响应：%s" % name)
        reply = entry["reply"] or {}
        if reply.get("ok") is True:
            return {"v": reply.get("data")}
        return {"e": str(reply.get("error") or "宿主调用失败")}
    finally:
        with _pending_lock:
            _pending.pop(request_id, None)


def _host_call_local(name, args_json):
    """没有父进程时的直连实现，只覆盖 `_idj_http.exchange` 用到的 `http` / `inflate`。

    桌面端永远走 RPC，这里只保证 `handle()` 可独立测试、可被其它宿主复用。
    """
    import gzip as _gzip
    import urllib.error
    import urllib.request

    try:
        args = json.loads(args_json or "{}")
    except Exception:  # noqa: BLE001
        args = {}
    if not isinstance(args, dict):
        args = {}

    if name == "inflate":
        kind = str(args.get("kind") or "gzip")
        raw = base64.b64decode(args.get("b64") or "")
        if kind == "gzip":
            return {"v": base64.b64encode(_gzip.decompress(raw)).decode("ascii")}
        if kind == "deflate":
            import zlib

            return {"v": base64.b64encode(zlib.decompress(raw)).decode("ascii")}
        return {"e": "不支持的压缩格式：%s" % kind}

    if name != "http":
        return {"e": "本地模式不支持宿主调用：%s" % name}

    url = str(args.get("url") or "")
    method = str(args.get("method") or "GET").upper()
    headers = args.get("headers") or {}
    if not isinstance(headers, dict):
        headers = {}
    body = None
    if args.get("bodyB64"):
        body = base64.b64decode(args["bodyB64"])
    timeout_ms = args.get("timeout")
    timeout = (float(timeout_ms) / 1000.0) if timeout_ms else 30.0

    request = urllib.request.Request(url, data=body, method=method)
    for key, value in headers.items():
        request.add_header(str(key), str(value))

    class _NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *_a, **_k):
            return None

    opener = urllib.request.build_opener(
        *([] if args.get("redirect") else [_NoRedirect()])
    )
    try:
        with opener.open(request, timeout=timeout) as resp:
            status = resp.status
            final_url = resp.geturl()
            pairs = {}
            for key, value in resp.headers.items():
                pairs.setdefault(key, []).append(value)
            payload = resp.read()
    except urllib.error.HTTPError as err:
        status = err.code
        final_url = url
        pairs = {}
        for key, value in (err.headers or {}).items():
            pairs.setdefault(key, []).append(value)
        payload = err.read() if err.fp else b""
    except Exception as error:  # noqa: BLE001
        return {"e": "%s：%s" % (type(error).__name__, error)}

    return {
        "v": {
            "status": status,
            "url": final_url,
            "headers": pairs,
            "body": base64.b64encode(payload).decode("ascii"),
        }
    }


class Interrupted(Exception):
    """脚本超时被打断（与内嵌宿主的语义对齐，脚本可以捕获）。"""


_host_module = types.ModuleType("_idj_host")
_host_module.call = lambda name, args_json="{}": json.dumps(
    _host_call(str(name), str(args_json)), ensure_ascii=False
)
_host_module.get_key = lambda: _host_key
_host_module.set_key = lambda key: _set_key(key)
_host_module.Interrupted = Interrupted
sys.modules.setdefault("_idj_host", _host_module)


def _set_key(key):
    global _host_key
    _host_key = str(key or "")


# ---------------------------------------------------------------- 校验

def validate_source(text):
    """静态校验：语法能否通过、有没有可用方法。返回手机与桌面同一套结果结构。"""
    try:
        tree = ast.parse(text)
    except SyntaxError as error:
        return {"ok": False, "error": "语法错误：%s（第 %s 行）" % (error.msg, error.lineno)}
    methods = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.ClassDef):
            for item in node.body:
                if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    methods.setdefault(item.name, node.name)
        elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.col_offset == 0:
            methods.setdefault(node.name, "")
    missing = [name for name in CORE_METHODS if name not in methods]
    if missing:
        return {
            "ok": False,
            "error": "缺少核心方法：%s" % "、".join(missing),
            "methods": sorted(methods),
        }
    return {"ok": True, "methods": sorted(methods)}


# ---------------------------------------------------------------- 加载与调用

def _load_spider(path):
    with _instances_lock:
        cached = _instances.get(path)
    if cached is not None:
        return cached[1]
    if not os.path.isfile(path):
        raise FileNotFoundError("蜘蛛文件不存在：%s" % path)
    module_name = "idj_spider_%d" % (abs(hash(path)) % 10 ** 8)
    spec = importlib.util.spec_from_file_location(module_name, path)
    if spec is None or spec.loader is None:
        raise ImportError("无法加载脚本：%s" % path)
    module = importlib.util.module_from_spec(spec)
    module.__file__ = path
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    spider_class = getattr(module, "Spider", None)
    if spider_class is None:
        # 兼容"直接写函数"的老壳方言：用模块本身当实例容器。
        spider = module
    else:
        spider = spider_class()
    _fill_defaults(spider)
    with _instances_lock:
        _instances[path] = (module, spider)
    return spider


def _fill_defaults(spider):
    filled = []
    for name in DEFAULTED_METHODS:
        if callable(getattr(spider, name, None)):
            continue

        def stub(*_args, **_kwargs):
            return None

        setattr(spider, name, stub)
        filled.append(name)
    spider._idj_filled = filled


def _arity(fn, args):
    """脚本作者常把方法签名少写参数，按 arity 回退，别让 TypeError 冒到用户面前。"""
    try:
        return fn(*args)
    except TypeError:
        for count in range(len(args) - 1, -1, -1):
            try:
                return fn(*args[:count])
            except TypeError:
                continue
        raise


def _norm_pg(value):
    try:
        page = int(value)
    except (TypeError, ValueError):
        return 1
    return page if page > 0 else 1


# 脚本 localProxy 的返回值约定（与 shared/tvbox/py/idj_runner.py 的 _proxy 一致）：
#   str                                  -> 200 text/plain
#   dict {code, type, content, headers}  -> 对应字段
#   [code, type, body, headers, flag]    -> TVBox 五元组
#   (body, headers)                      -> 常见二元组简写
# body 可以是 bytes / str / {'url': ...}（交给宿主去拉）。
_PROXY_DEFAULT_TYPE = "application/octet-stream"


def _proxy_wants_text(spider):
    """`localProxy` 收 str 还是 dict？

    两种写法在 TVBox 生态里都存在：
      * 主流：`def localProxy(self, param)` + `param.get("vid")`  —— 要 dict
      * 老壳：`def localProxy(self, param)` 直接当 query 串用      —— 要 str

    判据用注解优先（`param: str` / `param: dict`），其次看方法体里有没有
    `.get(` / `["` 这种明确的下标取值。都判不出来就按 dict —— 主流写法。
    """
    fn = getattr(spider, "localProxy", None)
    if fn is None:
        return False
    try:
        import inspect

        sig = inspect.signature(fn)
        names = [n for n in sig.parameters if n != "self"]
        if names:
            ann = sig.parameters[names[0]].annotation
            if ann is str:
                return True
            if ann is dict:
                return False
    except Exception:  # noqa: BLE001
        pass
    try:
        import inspect

        body = inspect.getsource(fn)
    except Exception:  # noqa: BLE001
        return False
    # 源码里出现 `param.get(` 或 `param[` = 明确按下标取值 = 要 dict。
    for token in (".get(", "['", '["'):
        if token in body:
            return False
    return False


def _proxy_body(value):
    """把 body 归一到 bytes；返回 (bytes, 要不要宿主代拉 url)。"""
    if value is None:
        return b"", None
    if isinstance(value, (bytes, bytearray, memoryview)):
        return bytes(value), None
    if isinstance(value, str):
        return value.encode("utf-8"), None
    if isinstance(value, dict) and value.get("url"):
        # `{'url': ...}` 是 TVBox 的「宿主代拉」写法。宿主侧已把 localProxy 的
        # 网络出口收敛到自己的 HTTP 栈，这里只需要把地址交出去。
        return b"", value
    return json.dumps(value, ensure_ascii=False, default=str).encode("utf-8"), None


def _proxy_reply(result):
    """把 localProxy 的返回规范成 `{code, type, b64, headers, fetchUrl?}`。"""
    code = 200
    mime = _PROXY_DEFAULT_TYPE
    headers = {}
    body = result
    flag = None

    if isinstance(result, dict):
        code = result.get("code", result.get("status", 200))
        mime = result.get("type") or result.get("mime") or _PROXY_DEFAULT_TYPE
        headers = result.get("headers") or {}
        # 有的源把「宿主代拉」直接写在顶层：{"url": ..., "headers": ...}
        if result.get("url") and not any(
            k in result for k in ("content", "body", "data")
        ):
            body = {"url": result["url"], "headers": result.get("headers") or {}}
        else:
            body = result.get("content", result.get("body", result.get("data")))
    elif isinstance(result, (list, tuple)):
        items = list(result) + [None] * 5
        code, mime, body, headers, flag = items[:5]
        code = code if code is not None else 200
        mime = mime or _PROXY_DEFAULT_TYPE

    if isinstance(headers, str):
        try:
            headers = json.loads(headers) if headers else {}
        except ValueError:
            headers = {}
    headers = {str(k): str(v) for k, v in dict(headers or {}).items()}

    try:
        code = int(code)
    except (TypeError, ValueError):
        code = 200

    fetch_url = None
    if isinstance(body, dict) and body.get("url"):
        fetch_url = str(body["url"])
        data = b""
        if isinstance(body.get("headers"), dict):
            for key, value in body["headers"].items():
                headers.setdefault(str(key), str(value))
    elif flag == 1 and isinstance(body, str):
        # 老壳的 dataURL 写法：data:...;base64,XXXX
        raw = body.split("base64,", 1)[-1]
        try:
            data = base64.b64decode(raw)
        except Exception:  # noqa: BLE001
            data = body.encode("utf-8")
    else:
        data, nested = _proxy_body(body)
        if nested:
            fetch_url = str(nested["url"])

    out = {
        "code": code,
        "type": str(mime or _PROXY_DEFAULT_TYPE),
        "b64": base64.b64encode(data).decode("ascii"),
        "headers": headers,
    }
    if fetch_url:
        out["fetchUrl"] = fetch_url
    return out


def _home(spider, request):
    result = _arity(spider.homeContent, (True,))
    if isinstance(result, dict):
        return result
    if isinstance(result, str):
        try:
            return json.loads(result)
        except Exception:  # noqa: BLE001
            return {"list": []}
    return {"list": result or []}


def dispatch(spider, request):
    action = str(request.get("action") or "")
    if action == "ping":
        return {
            "name": str(spider.getName() or ""),
            "methods": [n for n in REQUIRED_METHODS if callable(getattr(spider, n, None))],
            "filled": list(getattr(spider, "_idj_filled", [])),
        }
    if action == "categories":
        return _home(spider, request)
    if action == "catalog":
        query = str(request.get("query") or "").strip()
        page = _norm_pg(request.get("page") or 1)
        category = str(request.get("category") or "")
        extend = request.get("extend") or {}
        if query:
            result = _arity(spider.searchContent, (query, False, page))
        elif category:
            flag = request.get("filter")
            if flag is None:
                flag = bool(extend)
            result = _arity(spider.categoryContent, (category, page, flag, extend))
        else:
            home = _home(spider, request)
            items = home.get("list") or []
            if not items:
                # TVBox 方言的源大多只有 homeContent，没有 homeVideoContent；
                # 上游把它列为核心方法，但这里不能直接取属性，否则一个能正常
                # 出首页的源会在"首页没列表"时炸掉。
                video_method = getattr(spider, "homeVideoContent", None)
                video = _arity(video_method, ()) if callable(video_method) else None
                if isinstance(video, dict):
                    items = video.get("list") or []
                    home = dict(home)
                    home["list"] = items
            return home
        if isinstance(result, dict):
            return result
        if isinstance(result, str):
            try:
                return json.loads(result)
            except Exception:  # noqa: BLE001
                return {"list": []}
        return {"list": result or []}
    if action == "detail":
        vod_id = str(request.get("vodId") or "")
        result = _arity(spider.detailContent, ([vod_id],))
        if isinstance(result, dict):
            return result
        if isinstance(result, str):
            try:
                return json.loads(result)
            except Exception:  # noqa: BLE001
                return {"list": []}
        return {"list": []}
    if action == "resolve":
        flag = str(request.get("flag") or "")
        play_id = str(request.get("playId") or "")
        result = _arity(spider.playerContent, (flag, play_id, []))
        return result if isinstance(result, dict) else {}
    if action == "search":
        query = str(request.get("query") or "").strip()
        page = _norm_pg(request.get("page") or 1)
        result = _arity(spider.searchContent, (query, False, page))
        return result if isinstance(result, dict) else {"list": result or []}
    if action == "proxy":
        # 宿主收到 /proxy?do=py&... 后回调这里，把参数交给脚本的 localProxy。
        #
        # 参数形态按源的实际写法选：TVBox 方言的老源 `localProxy(param)` 收的是
        # dict（`param.get("vid")` / `param.get("q")`），但 `getProxyUrl()` 拼出来的
        # 是 query 串。所以这里两种都给：`param` 是解析后的 dict，
        # `query` 是原始串 —— 按签名挑，取不到再退另一种。
        raw_query = str(request.get("query") or "")
        if not raw_query and request.get("param") is not None:
            raw_query = str(request.get("param"))
        query = raw_query[1:] if raw_query.startswith("?") else raw_query
        params = {}
        for pair in query.split("&"):
            if not pair:
                continue
            key, _, value = pair.partition("=")
            if not key:
                continue
            # 未编码的值也要能取到（脚本常直接拼中文 / 裸 id）。
            try:
                from urllib.parse import unquote_plus

                params[unquote_plus(key)] = unquote_plus(value)
            except Exception:  # noqa: BLE001
                params[key] = value

        # 参数形态看签名决定，别靠「先试 dict 再试 str」：源在方法体里
        # 一旦因为类型不符抛异常（真源就是 `param.get(...)` 打 AttributeError），
        # 试错式的回退会把真实错误吞掉或误判。
        if _proxy_wants_text(spider):
            result = _arity(spider.localProxy, ("?" + query,))
        else:
            result = _arity(spider.localProxy, (params,))
        return _proxy_reply(result)
    raise ValueError("不支持的动作：%s" % action)


def handle(path, request_json):
    try:
        request = json.loads(request_json) if request_json else {}
        if not isinstance(request, dict):
            raise ValueError("请求格式不正确")
        spider = _load_spider(path)
        if not getattr(spider, "_idj_inited", False):
            extend = request.get("extend")
            extend_text = extend if isinstance(extend, str) else json.dumps(
                extend or "", ensure_ascii=False, sort_keys=True
            )
            _set_key(request.get("siteKey") or "")
            try:
                spider.init(extend_text)
            except TypeError:
                spider.init()
            spider._idj_inited = True
            spider._idj_extend = extend_text
        data = dispatch(spider, request)
        return json.dumps({"ok": True, "data": _jsonable(data)}, ensure_ascii=False)
    except Exception as error:  # noqa: BLE001
        detail = "".join(traceback.format_exception_only(type(error), error)).strip()
        return json.dumps({"ok": False, "error": "py: %s" % detail}, ensure_ascii=False)


def _jsonable(value):
    if isinstance(value, (bytes, bytearray)):
        return base64.b64encode(bytes(value)).decode("ascii")
    if isinstance(value, dict):
        return {str(k): _jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_jsonable(v) for v in value]
    return value


def dispose(path):
    with _instances_lock:
        cached = _instances.pop(path, None)
    if cached is not None:
        try:
            cached[1].destroy()
        except Exception:  # noqa: BLE001
            pass
    return {"ok": True}


def dispose_all():
    with _instances_lock:
        paths = list(_instances.keys())
    for path in paths:
        dispose(path)
    return {"ok": True}


def _status():
    return {"available": True, "python": sys.version.split()[0], "executable": sys.executable}


# ---------------------------------------------------------------- 主循环

def _rpc_main():
    global _rpc_out

    # 1) 把 RPC 通道与脚本输出彻底分开（见文件头）。
    try:
        sys.stdout.flush()
        rpc_fd = os.dup(1)
        os.dup2(2, 1)
        _rpc_out = os.fdopen(rpc_fd, "w", encoding="utf-8", newline="\n", buffering=1)
        sys.stdout = sys.stderr
        try:
            sys.stderr.reconfigure(encoding="utf-8", errors="replace")
        except Exception:  # noqa: BLE001
            pass
    except Exception:  # noqa: BLE001 复制失败就退回原 stdout（至少还能用）
        _rpc_out = sys.stdout

    threading.Thread(target=_reader, name="idj-rpc-reader", daemon=True).start()

    while True:
        request = _inbox.get()
        if request is None:
            break
        reply = None
        try:
            request_id = request.get("id")
            method = request.get("method")
            params = request.get("params") or {}
            if method == "status":
                reply = {"id": request_id, "ok": True, "data": _status()}
            elif method == "validate":
                reply = {
                    "id": request_id,
                    "ok": True,
                    "data": validate_source(params.get("source") or ""),
                }
            elif method == "call":
                raw = handle(params.get("path") or "", json.dumps(params.get("request") or {}, ensure_ascii=False))
                parsed = json.loads(raw)
                reply = {"id": request_id, "ok": parsed.get("ok") is True, "data": parsed.get("data")}
                if parsed.get("ok") is not True:
                    reply["error"] = parsed.get("error") or "py_exec"
            elif method == "dispose":
                reply = {"id": request_id, "ok": True, "data": dispose(params.get("path") or "")}
            elif method == "disposeAll":
                reply = {"id": request_id, "ok": True, "data": dispose_all()}
            elif method == "setKey":
                _set_key(params.get("key"))
                reply = {"id": request_id, "ok": True, "data": {"key": True}}
            else:
                reply = {"id": request_id, "ok": False, "error": "unknown method %s" % method}
        except Exception as error:  # noqa: BLE001
            reply = {
                "id": request.get("id") if isinstance(request, dict) else None,
                "ok": False,
                "error": str(error),
            }
        try:
            _write(reply)
        except Exception:  # noqa: BLE001 写不出去说明父进程没了
            break


if __name__ == "__main__":
    # Windows 中文系统的 stdout/stderr 默认 cp936，父进程按 UTF-8 读会在中文上炸掉。
    # 统一改成 UTF-8；编不出来的字符退化成替换符，别因为日志字符中断协议。
    for _stream in (sys.stdout, sys.stderr):
        try:
            _stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, OSError, ValueError):
            pass

    if "--rpc" in sys.argv:
        _rpc_main()
    elif "--validate" in sys.argv:
        target = sys.argv[sys.argv.index("--validate") + 1]
        with open(target, encoding="utf-8") as handle_in:
            print(json.dumps(validate_source(handle_in.read()), ensure_ascii=False))
    else:
        print("用法：python idj_py_host.py --rpc（父进程通过 stdio 驱动）", file=sys.stderr)
        sys.exit(2)
