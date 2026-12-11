#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把一个完整的 CPython 安装裁剪成 iDuanJu 桌面端随包的 Python 运行时。

为什么不是"直接塞一个 python 进去"：完整 CPython 的 `Lib/` 有 97 MB（Windows 实测），
其中 90% 是 test/tkinter/idlelib/ensurepip/zip 数据这类永远用不到的东西。桌面端只要
"能跑 py 源"的运行时：解释器 + 一份**裁剪过的标准库**（打成 `python<XY>.zip`，
解释器启动时自动进 sys.path，不需要 PYTHONPATH）+ 白名单内的 C 扩展。

产物布局（两套，跟着解释器原生布局走）：

    Windows（平铺，python.exe 与依赖同级）
      python/
        python.exe  python3.dll  python313.dll  vcruntime140*.dll
        _socket.pyd _ssl.pyd select.pyd ...      白名单内的扩展
        libssl-3-x64.dll libcrypto-3-x64.dll     _ssl 的依赖
        python313.zip                            裁剪后的标准库（zipimport）
        idj_py_host.py  BUNDLE.json  LICENSE.txt

    macOS / Linux（保留 bin/ + lib/ 原生布局，`bin/python3` 的 getpath 只认这个）
      python/
        bin/python3  bin/python313.zip  bin/idj_py_host.py
        lib/libpython3.13.dylib  lib/python3.13/lib-dynload/*.so

`desktop/lib/core/py_host.dart` 的 `resolvePython` 两套都认：
`<exe目录>/python/python.exe` 与 `<exe目录>/../Resources/python/bin/python3`。

用法（**必须在目标平台上跑**：脚本要执行源解释器取版本、编译 pyc）：

    scripts/fetch-desktop-python.sh          # 取一份固定版本的完整 CPython
    python3 scripts/build-desktop-python.py --src third_party/python-desktop-src/python \\
        --out third_party/python-desktop --verify
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

# Windows 的 stdout 是本地代码页（cp936 / cp1252），打中文进度会 UnicodeEncodeError。
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, OSError, ValueError):
        pass

# 裁掉的东西：测试、GUI、安装器、打包工具、时区库，以及桌面端用不到的重模块。
# 判断依据是"宿主 + shared/tvbox/py + 常见 py 源"的导入闭包，多留一点不心疼，
# 但下面这些是确定不用的。
SKIP_DIRS = {
    "test", "tests", "idlelib", "tkinter", "turtledemo", "ensurepip", "site-packages",
    "lib2to3", "pydoc_data", "distutils", "unittest", "sqlite3", "dbm", "venv", "curses",
    "msilib", "zoneinfo", "tomllib", "wsgiref", "multiprocessing", "asyncio", "__pycache__",
}

EXECUTABLE_NAMES = ("python.exe", "python3.exe", "python3", "python")

# C 扩展白名单，按模块名（不含 .pyd / .cpython-313-x86_64-linux-gnu.so 这类后缀）。
# 用白名单而不是黑名单：黑名单漏一个就是运行期 ImportError，白名单漏的最坏结果
# 只是这段源用不了，报错点还能一眼看出来。
# _test*/winsound/_wmi/_sqlite3/zoneinfo/_multiprocessing 一律不要。
# 注意 _codecs_cn / _multibytecodec 是编进 python313.dll 的内建模块（实测），
# 所以 GBK 解码不需要额外扩展 —— 国内源大量的 GBK 页面靠的就是它。
KEEP_STEMS = {
    "_socket",       # urllib/requests 的地基
    "_ssl",          # https，视频站基本没有纯 http
    "select",        # socket 的 select 轮询
    "_overlapped",   # Windows 异步 socket
    "_hashlib",      # md5/sha1 加速，cookie 签名常用
    "unicodedata",   # 繁简/全角归一
    "_decimal",      # decimal，价格/评分格式化
    "_queue",        # queue 的 C 实现
    "_elementtree",  # xml 源
    "pyexpat",       # xml 解析兜底
    "_ctypes",       # 少数源会直接调系统 API
    "_uuid",         # uuid.uuid4
    "_bz2",          # 少数站用 bz2
    "_lzma",         # 少数站用 xz
}

# _ssl 依赖这两个；不带上就是 "DLL load failed while importing _ssl"。
KEEP_DLL_PREFIXES = ("libssl", "libcrypto")

REQUIRED_IMPORTS = (
    "ast", "base64", "json", "os", "queue", "re", "threading", "traceback", "types",
    "urllib.request", "urllib.parse", "email", "http.client", "hashlib", "encodings.gbk",
    "ssl", "xml.etree.ElementTree", "decimal", "uuid",
)


def find_executable(src: str) -> str:
    """完整安装的布局：Windows 平铺在根目录，posix 在 bin/。"""
    for folder in ("", "bin"):
        for name in EXECUTABLE_NAMES:
            path = os.path.join(src, folder, name)
            if os.path.isfile(path):
                return path
    raise SystemExit("在 %s 下找不到 python 可执行文件（试过 %s 与 bin/）"
                     % (src, "、".join(EXECUTABLE_NAMES)))


def find_stdlib(src: str, version: str) -> str:
    """标准库目录：Windows 是 Lib/，posix 是 lib/pythonX.Y/。"""
    short = ".".join(version.split(".")[:2])
    for candidate in ("Lib", os.path.join("lib", "python" + short)):
        path = os.path.join(src, candidate)
        if os.path.isdir(path):
            return path
    raise SystemExit("源目录里找不到标准库（试过 Lib/ 与 lib/pythonX.Y/）")


def python_version(exe: str) -> str:
    result = subprocess.run([exe, "-c", "import sys;print('%d.%d.%d' % sys.version_info[:3])"],
                            capture_output=True, text=True)
    if result.returncode != 0:
        raise SystemExit("无法读取源解释器版本（是不是跨平台跑？脚本必须在目标平台上执行）：%s"
                         % (result.stderr or "").strip()[:200])
    return result.stdout.strip()


def collect_modules(lib: str) -> list[str]:
    items: list[str] = []
    for name in sorted(os.listdir(lib)):
        path = os.path.join(lib, name)
        if os.path.isdir(path):
            if name in SKIP_DIRS:
                continue
            for base, dirs, files in os.walk(path):
                dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
                for file in files:
                    if file.endswith(".py"):
                        items.append(os.path.join(base, file))
        elif name.endswith(".py"):
            items.append(path)
    return items


def build_stdlib_zip(exe: str, lib: str, modules: list[str], target: str) -> tuple[int, int]:
    """用**目标解释器**编译成 .pyc 再打包。

    关键点：pyc 里有 magic number，跨版本不认。若用构建机自己的 py_compile，
    构建机恰好是别的 3.x 就会打出一份目标解释器读不了的 zip（报 "bad magic number"）。
    这里改成 `exe -m compileall`：谁解释谁编译，magic 天然一致。
    编译在临时目录里做，不弄脏源安装（`-b` 会把 pyc 写在 py 旁边）。
    """
    staging = tempfile.mkdtemp(prefix="idj-stdlib-")
    try:
        for path in modules:
            relative = os.path.relpath(path, lib)
            destination = os.path.join(staging, relative)
            os.makedirs(os.path.dirname(destination), exist_ok=True)
            shutil.copy2(path, destination)
        result = subprocess.run([exe, "-m", "compileall", "-q", "-b", "-o", "1", staging],
                                capture_output=True, text=True, encoding="utf-8", errors="replace")
        if result.returncode != 0:
            print("  [warn] compileall 有报错，继续打包已编译部分：%s"
                  % ((result.stdout or result.stderr or "").strip()[:200]), file=sys.stderr)

        compiled = 0
        with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
            for base, _, files in os.walk(staging):
                for file in sorted(files):
                    if not file.endswith(".pyc"):
                        continue
                    full = os.path.join(base, file)
                    archive.write(full, os.path.relpath(full, staging).replace(os.sep, "/"))
                    compiled += 1
        return compiled, os.path.getsize(target)
    finally:
        shutil.rmtree(staging, ignore_errors=True)


def copy_runtime(src: str, out: str, exe: str, posix: bool) -> list[str]:
    """解释器 + 动态库 + 白名单内的 C 扩展。

    Windows 平铺到产物根目录：打包脚本、代码签名（签 exe 与 dll 列表）都只扫一层；
    posix 保留 bin/ 与 lib/，因为 CPython 的 getpath 在那边就是按这个布局找的。
    """
    bin_dir = os.path.join(out, "bin") if posix else out
    lib_dir = os.path.join(out, "lib")
    if posix:
        os.makedirs(bin_dir, exist_ok=True)
        os.makedirs(lib_dir, exist_ok=True)

    copied: list[str] = []

    # 1) 解释器本身（连同同目录的 python3 别名/软链）
    exe_dir = os.path.dirname(exe)
    for name in EXECUTABLE_NAMES:
        candidate = os.path.join(exe_dir, name)
        if os.path.isfile(candidate):
            shutil.copy2(candidate, os.path.join(bin_dir, name))
            copied.append(name)

    # 2) 动态库：Windows 全在源根目录（python313.dll / vcruntime / libssl），
    #    posix 在 lib/ 下（libpython3.13.dylib 或 .so）
    if not posix:
        for name in sorted(os.listdir(exe_dir)):
            path = os.path.join(exe_dir, name)
            if not os.path.isfile(path):
                continue
            lowered = name.lower()
            if lowered.endswith(".dll") or lowered.startswith(KEEP_DLL_PREFIXES):
                shutil.copy2(path, os.path.join(out, name))
                copied.append(name)
    else:
        source_lib = os.path.join(src, "lib")
        if os.path.isdir(source_lib):
            for name in sorted(os.listdir(source_lib)):
                path = os.path.join(source_lib, name)
                if not os.path.isfile(path):
                    continue
                if name.startswith(("libpython", "libssl", "libcrypto")) and \
                        (".so" in name or ".dylib" in name):
                    shutil.copy2(path, os.path.join(lib_dir, name))
                    copied.append("lib/" + name)

    # 3) C 扩展：Windows 在 DLLs/，posix 在 lib/pythonX.Y/lib-dynload/
    folders = [os.path.join(src, "DLLs")]
    if posix and os.path.isdir(os.path.join(src, "lib")):
        for name in sorted(os.listdir(os.path.join(src, "lib"))):
            if name.startswith("python3"):
                folders.append(os.path.join(src, "lib", name, "lib-dynload"))
    for folder in folders:
        if not os.path.isdir(folder):
            continue
        for name in sorted(os.listdir(folder)):
            # Windows 的 libssl/libcrypto 跟扩展一起躺在 DLLs/ 里，不在源根目录，
            # 只按扩展名白名单筛会把 _ssl 的依赖漏掉 → "DLL load failed while importing _ssl"。
            if name.split(".")[0] not in KEEP_STEMS and not name.lower().startswith(KEEP_DLL_PREFIXES):
                continue
            if not (name.endswith((".pyd", ".dll", ".so")) or ".so." in name):
                continue
            destination = os.path.join(lib_dir if posix else out, name)
            shutil.copy2(os.path.join(folder, name), destination)
            copied.append(("lib/" if posix else "") + name)
    return copied


def verify(out: str, bundled: str, host_path: str, bin_dir: str) -> bool:
    """跑两件事：导入闭包不越界 + 用客户端协议真跑一遍源。

    后者是为了抓"标准库裁过头"和"缺 C 扩展"：只 import 一下发现不了
    urllib 内部 http.client → email.parser → quopri 这类链式导入，
    也发现不了 _ssl 依赖的 libssl 没拷进来。
    """
    probe = (
        "import sys, json;"
        "import " + ", ".join(REQUIRED_IMPORTS) + ";"
        # -I 已经隔离了环境变量，但 Windows 还有注册表；这里直接验模块来源，
        # 确认标准库确实来自产物里的 zip，而不是恰好命中本机装的那个 CPython。
        "print('imports-ok', sys.version.split()[0], '|', json.__file__)"
    )
    # -I = -E -s：忽略 PYTHONHOME/PYTHONPATH/user site，否则本机环境会把裁剪漏掉的模块补上
    result = subprocess.run([bundled, "-I", "-c", probe], capture_output=True, text=True,
                            encoding="utf-8", errors="replace")
    ok = result.returncode == 0
    tail = (result.stdout or result.stderr or "").strip().splitlines()
    line = tail[-1] if tail else "(无输出)"
    print("  导入闭包：%s %s" % ("PASS" if ok else "FAIL", line))
    if ok and ".zip" not in line:
        print("      [warn] 标准库似乎不是从产物里的 zip 加载的，请确认 bundle 完整", file=sys.stderr)

    # 用"客户端那套 RPC"真跑一遍源（校验 → 首页 → 取流 → 卸载 → 退出）。
    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    selftest = os.path.join(repo, "scripts", "py-host-selftest.py")
    if ok and os.path.isfile(selftest):
        result = subprocess.run([sys.executable, selftest, "--python", bundled, "--host", host_path],
                                capture_output=True, text=True, encoding="utf-8", errors="replace")
        lines = (result.stdout or "").strip().splitlines()
        tail = lines[-1] if lines else "(无输出)"
        passed = result.returncode == 0
        print("  端到端跑源：%s %s" % ("PASS" if passed else "FAIL", tail))
        if not passed:
            print("\n".join(lines[-9:]), file=sys.stderr)
            print((result.stderr or "").strip()[:800], file=sys.stderr)
        ok = ok and passed
    return ok


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--src", required=True,
                        help="完整 CPython 安装目录（python-build-standalone 解包后，含 python.exe 或 bin/python3）")
    parser.add_argument("--out", required=True, help="产物目录，例如 third_party/python-desktop")
    parser.add_argument("--host", default="shared/py-host/idj_py_host.py", help="宿主脚本路径")
    parser.add_argument("--verify", action="store_true", help="用产物跑导入闭包与端到端跑源")
    args = parser.parse_args()

    src = os.path.abspath(args.src)
    out = os.path.abspath(args.out)
    exe = find_executable(src)
    version = python_version(exe)
    short = ".".join(version.split(".")[:2])
    lib = find_stdlib(src, version)
    # posix 安装把解释器放在 bin/ 下，产物也保留 bin/ + lib/
    posix = os.path.basename(os.path.dirname(exe)) == "bin"

    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(out, exist_ok=True)

    print("[1/4] 复制解释器、动态库与 C 扩展 → %s（%s 布局）"
          % (out, "bin+lib" if posix else "平铺"))
    runtime_files = copy_runtime(src, out, exe, posix)
    runtime_bytes = sum(os.path.getsize(os.path.join(base, f))
                        for base, _, files in os.walk(out) for f in files)
    print("      %d 个文件，%.1f MB：%s" % (len(runtime_files), runtime_bytes / 1048576,
                                        "、".join(runtime_files)))

    print("[2/4] 裁剪标准库并用目标解释器编译")
    modules = collect_modules(lib)
    stdlib_name = "python%s.zip" % short.replace(".", "")
    bin_dir = os.path.join(out, "bin") if posix else out
    compiled, stdlib_size = build_stdlib_zip(exe, lib, modules, os.path.join(bin_dir, stdlib_name))
    print("      %d/%d 个模块，%s = %.1f MB（完整标准库 %.1f MB）" % (
        compiled, len(modules), stdlib_name, stdlib_size / 1048576,
        sum(os.path.getsize(os.path.join(base, f)) for base, _, files in os.walk(lib) for f in files)
        / 1048576,
    ))

    print("[3/4] 放宿主脚本与许可")
    host_name = os.path.basename(args.host)
    if os.path.isfile(args.host):
        shutil.copy2(args.host, os.path.join(bin_dir, host_name))
    else:
        print("      [warn] 没找到宿主脚本 %s，产物不自包含" % args.host, file=sys.stderr)
    for name in ("LICENSE.txt", "LICENSE", "LICENSE.md"):
        candidate = os.path.join(src, name)
        if os.path.isfile(candidate):
            shutil.copy2(candidate, os.path.join(out, name))
            break

    total = sum(os.path.getsize(os.path.join(base, f))
                for base, _, files in os.walk(out) for f in files)
    metadata = {
        "pythonVersion": version,
        "stdlibZip": stdlib_name,
        "modules": compiled,
        "bytes": total,
        "layout": "bin+lib" if posix else "flat",
        "host": host_name,
        "skippedDirs": sorted(SKIP_DIRS),
        "keepExtensions": sorted(KEEP_STEMS),
        "note": "由 scripts/build-desktop-python.py 生成；改裁剪规则请改该脚本并重跑",
    }
    with open(os.path.join(out, "BUNDLE.json"), "w", encoding="utf-8") as handle:
        json.dump(metadata, handle, ensure_ascii=False, indent=2)

    print("[4/4] 完成：共 %.1f MB（%.1f MB 运行时 + %.1f MB 标准库）" % (
        total / 1048576,
        (total - stdlib_size) / 1048576,
        stdlib_size / 1048576,
    ))

    if args.verify:
        print("[verify] 用产物自检")
        bundled = os.path.join(bin_dir, os.path.basename(exe))
        if not verify(out, bundled, os.path.join(bin_dir, host_name), bin_dir):
            print("产物自检失败", file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
