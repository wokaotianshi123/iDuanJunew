#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""用"客户端那套协议"驱动一个 py 宿主，确认它能起来、能校验、能真跑一个源。

跟 `prototypes/py-host/probe.dart` 是同一个思路，但刻意用 Python 写：
构建脚本要能在**没有 Dart 环境**的机器上验证随包运行时是否可用，
而 dart probe 会顺带验证 Flutter 端实现，两者互补。

用法：
    python scripts/py-host-selftest.py \\
        --python third_party/python-desktop/python.exe \\
        --host   third_party/python-desktop/idj_py_host.py

不传 --python 就用当前解释器（也就是验证 shared/py-host/idj_py_host.py 本身）。
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
import threading

# Windows 的 stdout 是本地代码页，中文检查项会 UnicodeEncodeError。
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, OSError, ValueError):
        pass

TIMEOUT = 60

SAMPLE = '''# -*- coding: utf-8 -*-
from base.spider import Spider


class Spider(Spider):
    # homeVideoContent 是上游认定的核心方法（缺了 validate 会判不可用），
    # 所以自检样本必须带上它——这正是"能过校验的最小源"。
    def getName(self):
        return "自检源"

    def init(self, extend=""):
        self.extend = extend

    def homeContent(self, filter):
        return {"class": [{"type_id": "1", "type_name": "电影"}],
                "list": [{"vod_id": "1", "vod_name": "中文片名"}]}

    def homeVideoContent(self):
        return {"list": []}

    def categoryContent(self, tid, pg, filter, extend):
        return {"list": [], "page": pg, "pagecount": 1}

    def detailContent(self, ids):
        return {"list": []}

    def searchContent(self, key, quick, pg="1"):
        return {"list": []}

    def playerContent(self, flag, pid, vip=None):
        return {"parse": 0, "url": "https://cdn.example.com/%s.m3u8" % pid}
'''


class Client:
    """最小 RPC 客户端：一行一个 JSON，UTF-8。"""

    def __init__(self, argv: list[str], env: dict | None = None):
        self.proc = subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env={**os.environ, **(env or {})},
        )
        self.seq = 0
        self.pending: dict[int, dict] = {}
        self.cond = threading.Condition()
        self.stderr_lines: list[str] = []
        threading.Thread(target=self._read_stdout, daemon=True).start()
        threading.Thread(target=self._read_stderr, daemon=True).start()

    def _read_stdout(self):
        for raw in self.proc.stdout:
            try:
                message = json.loads(raw.decode("utf-8", "replace"))
            except Exception:
                continue  # 协议外的脏行直接丢（宿主已经把脚本 print 转到 stderr 了）
            with self.cond:
                self.pending[message.get("id")] = message
                self.cond.notify_all()

    def _read_stderr(self):
        for raw in self.proc.stderr:
            self.stderr_lines.append(raw.decode("utf-8", "replace"))

    def request(self, method: str, params: dict | None = None) -> dict:
        with self.cond:
            self.seq += 1
            request_id = self.seq
        line = json.dumps({"id": request_id, "method": method, "params": params or {}},
                          ensure_ascii=False) + "\n"
        self.proc.stdin.write(line.encode("utf-8"))
        self.proc.stdin.flush()
        with self.cond:
            ok = self.cond.wait_for(lambda: request_id in self.pending, timeout=TIMEOUT)
            if not ok:
                raise TimeoutError("等 %s 的回包超时（%ds）" % (method, TIMEOUT))
            return self.pending.pop(request_id)

    def close(self) -> bool:
        """关 stdin 就该退出。返回 True 表示真的退了（没留下僵尸进程）。"""
        try:
            self.proc.stdin.close()
        except Exception:  # noqa: BLE001
            pass
        try:
            self.proc.wait(timeout=10)
            return True
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=10)
            return False


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--python", default=sys.executable)
    parser.add_argument("--host", default=os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "shared", "py-host", "idj_py_host.py"))
    args = parser.parse_args()

    if not os.path.isfile(args.python):
        print("[FAIL] 找不到解释器：%s" % args.python)
        return 1
    if not os.path.isfile(args.host):
        print("[FAIL] 找不到宿主脚本：%s" % args.host)
        return 1

    sample = os.path.join(tempfile.gettempdir(), "idj-selftest-source.py")
    with open(sample, "w", encoding="utf-8") as handle:
        handle.write(SAMPLE)

    # `from base.spider import Spider` 是 TVBox 方言的入口，宿主靠 IDJ_TVBOX_PY
    # 把 shared/tvbox/py 挂到 sys.path。桌面端真实启动时也是这么传的。
    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    tvbox_py = os.path.join(repo, "shared", "tvbox", "py")
    env = {"IDJ_TVBOX_PY": tvbox_py} if os.path.isdir(os.path.join(tvbox_py, "base")) else {}

    failures = 0

    def report(name: str, ok: bool, detail: str = ""):
        nonlocal failures
        if not ok:
            failures += 1
        print("  [%s] %s%s" % ("PASS" if ok else "FAIL", name, ("：" + detail) if detail else ""))

    client = Client([args.python, args.host, "--rpc"], env=env)
    exited = True
    try:
        status = client.request("status")
        data = status.get("data") or {}
        report("宿主就绪（Python %s）" % data.get("python"), status.get("ok") is True,
               str(data.get("executable") or ""))

        validate = client.request("validate", {"source": open(sample, encoding="utf-8").read()})
        info = validate.get("data") or {}
        report("源码校验通过", validate.get("ok") is True and info.get("ok") is True,
               "缺方法：" + "、".join(info.get("missing") or []) if info.get("missing") else "")

        ping = client.request("call", {"path": sample, "request": {"action": "ping"}})
        report("拿到源信息（%s）" % (ping.get("data") or {}).get("name"),
               ping.get("ok") is True)

        home = client.request("call", {"path": sample, "request": {"action": "categories"}})
        home_data = home.get("data") or {}
        names = [item.get("vod_name") for item in (home_data.get("list") or [])]
        report("中文回包没被编码搞坏（%s）" % "、".join(names), names == ["中文片名"])

        resolve = client.request("call", {"path": sample,
                                          "request": {"action": "resolve", "flag": "1", "playId": "9-8-7"}})
        url = (resolve.get("data") or {}).get("url")
        report("取流地址：%s" % url, url == "https://cdn.example.com/9-8-7.m3u8")

        dispose = client.request("dispose", {"path": sample})
        report("卸载源", dispose.get("ok") is True)
    finally:
        exited = client.close()

    noisy = "".join(client.stderr_lines)
    report("协议通道没被日志污染", "\rpc" not in noisy and '"id"' not in noisy,
           "%d 行 stderr" % len(client.stderr_lines))
    report("父进程关 stdin 后宿主自行退出（不留僵尸）", exited)

    checks = 8
    print("检查项 %d，失败 %d" % (checks, failures))
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
