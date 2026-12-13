# -*- coding: utf-8 -*-
"""兼容层 py runner：把 `idj_py_host.handle` 暴露成内嵌运行时的 load / call 协议。

iOS 的 `PythonEngine` 只认 `load(key, source, ext, siteKey, url)` / `call(key, method, args_json)`；
兼容层 py 源需要的是 `handle(path, request_json)`。两边语义一一对应，所以这里只做转接，
不在 Swift 里重写一份 Spider 装载逻辑（三端统一走 `shared/py-host/idj_py_host.py`）。

宿主回调（HTTP / 加解密）不需要在这里接：iOS 的 `_idj_host` 是原生模块，`idj_py_host._host_call`
在没有注入 handler 时会先走 RPC、再走原生模块，因此自动回到 App 的网络与加解密实现。
"""

import idj_py_host

_paths = {}


def load(key, path, ext='', site_key='', url=''):
    """`source` 参数在这里是**脚本文件路径**（CompatStore 落盘后的绝对路径）。"""
    if not path:
        raise RuntimeError('兼容源路径为空')
    _paths[key] = path
    # 重新装载同一路径时丢掉旧实例，避免沿用上一轮的 spider 状态。
    idj_py_host.dispose(path)
    return '{"ok":true}'


def call(key, method, args_json='{}'):
    path = _paths.get(key)
    if not path:
        raise RuntimeError('兼容源未装载')
    if method != 'handle':
        raise RuntimeError('不支持的方法：%s' % method)
    return idj_py_host.handle(path, args_json or '{}')


def unload(key):
    path = _paths.pop(key, None)
    if path:
        idj_py_host.dispose(path)
    return True
