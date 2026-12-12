#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""校验本次构建产物、改名汇总到发布目录，并生成发布说明。

为什么单独抽成脚本：
  1. 原来这段逻辑嵌在 workflow 的 heredoc 里，本地无法单独跑，改一行就要推一次 CI 才能验；
  2. 支持「只构建部分平台」之后，各平台的断言必须变成可选的 —— 缺哪个目录就跳过哪个，
     而不是像以前那样硬断言"必须正好一个 IPA"，否则单选 Windows 构建会在发布环节必挂。

约定：目录存在即视为该平台本次被构建；目录里没产物则该平台校验失败。
     相对路径都以 --dist 的父目录（workflow 里的工作目录）为基准。
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import pathlib
import plistlib
import re
import sys
import tarfile
import urllib.request
import zipfile

# Windows runner 的 stdout 是本地代码页，中文提示会直接抛 UnicodeEncodeError。
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, OSError, ValueError):
        pass

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent.parent

# 平台键 → 产物目录（相对 --dist）
PLATFORM_DIRS = {
    "ios": "ios",
    "android": "android",
    "macos_arm64": "desktop-macos",
    "macos_intel": "desktop-macos-intel",
    "windows": "desktop-windows",
}

# 发布说明里的安装提示，只输出本次真的构建了的平台。
INSTALL_LINES = {
    "ios": "- **iOS**：包内版本 {version} build {build}（IPA 未签名，最低 iOS 16，请自签或巨魔安装）。",
    "android": "- **Android**：包内版本 {version}-android（versionCode {code}）。使用统一分发证书签名，可直接覆盖同签名旧版。",
    "macos_arm64": "- **macOS (Apple Silicon)**：下载文件名含 `arm64` 的 `.dmg`，将「i短剧」拖入「应用程序」；"
                    "首次启动如提示已损坏，在终端运行一次 `xattr -cr /Applications/i短剧.app`。",
    "macos_intel": "- **macOS (Intel)**：下载文件名含 `x86_64` 的 `.dmg`，安装方式同上。"
                    "请根据芯片选择对应安装包，两者不可混用。",
    "windows": "- **Windows (x64 安装版，推荐)**：下载 `*-windows-x64-setup.exe` 双击安装，支持应用内自动更新与历史版本一键回退。",
    # exe / dll 名从 CMake 与 Cargo 读（expected_windows_binaries），不在文案里写死。
    "windows_zip": "- **Windows (x64 便携版)**：下载 `.zip` 解压后直接双击 `{win_exe}` 运行"
                   "（绿色便携包，内置 Rust 核心 `{win_dll}` 与 `libmpv`）。",
    # 读不到构建配置时的兜底文案，不出现具体文件名，避免写出过期的名字。
    "windows_zip_generic": "- **Windows (x64 便携版)**：下载 `.zip` 解压后直接双击包内的 `.exe` 运行"
                           "（绿色便携包，内置 Rust 核心 DLL 与 `libmpv`）。",
}

# 发布标题里出现的中文平台名
TITLE_NAMES = {
    "ios": "iOS",
    "android": "Android",
    "macos_arm64": "macOS",
    "macos_intel": "macOS Intel",
    "windows": "Windows",
}

def _cmake_expand(text: str, variables: dict[str, str], limit: int = 8) -> str:
    """把 `${VAR}` 按已知变量表展开；`$<...>` 生成表达式保持原样（本函数不解释）。"""
    for _ in range(limit):
        expanded = re.sub(
            r"\$\{([A-Za-z_][\w]*)\}",
            lambda m: variables.get(m.group(1), m.group(0)),
            text,
        )
        if expanded == text:
            break
        text = expanded
    return text


def _cmake_find_sets(text: str) -> dict[str, str]:
    """收集 `set(VAR "value")` 的标量赋值，后写覆盖先写；列表与自引用跳过。

    三个坑（都在这份 CMake 里真实出现过）：
      - `set(FLUTTER_LIBRARY ${FLUTTER_LIBRARY} PARENT_SCOPE)` 是自引用转发，
        照收会把前面 `"${EPHEMERAL_DIR}/flutter_windows.dll"` 的真值冲掉；
      - `... PARENT_SCOPE)` 后缀会跟着进捕获组，必须剥掉；
      - `set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release")` 是列表，不参与路径展开。
    """
    out: dict[str, str] = {}
    for match in re.finditer(r"^\s*set\(\s*([A-Za-z_][\w]*)\s+(.+?)\)\s*$", text, re.MULTILINE):
        name, value = match.group(1), match.group(2).strip()
        value = re.sub(r"\s+PARENT_SCOPE\s*$", "", value).strip()
        if value.startswith('"') and value.endswith('"') and len(value) > 1:
            value = value[1:-1]
        if not value or ";" in value or '"' in value:
            continue
        if value == f"${{{name}}}":
            continue  # 自引用转发，不代表新值
        out[name] = value
    return out



def _cmake_install_calls(text: str) -> list[str]:
    """切出每个 `install(...)` 调用的完整文本。括号要配对，不能按行切。"""
    calls: list[str] = []
    for match in re.finditer(r"\binstall\s*\(", text):
        depth = 0
        for index in range(match.end() - 1, len(text)):
            char = text[index]
            if char == "(":
                depth += 1
            elif char == ")":
                depth -= 1
                if depth == 0:
                    calls.append(text[match.start():index + 1])
                    break
    return calls


def cmake_windows_install_plan(root: pathlib.Path | None = None) -> dict:
    """解析 `desktop/windows/CMakeLists.txt` 的 install 指令，得出便携包应含什么。

    返回值三分类，因为「从 CMake 能读出来」和「Flutter/CMake 配置期才算得出来」
    是两件事，混成一个集合会让人以为 8 项全都校验到了：

      members    —— install 里能确定到文件名的成员（本次 4 项）
      prefixes   —— install(DIRECTORY ...) 的目录族，按前缀断言
      unresolved —— 无法从源码得到文件名，附原因（供报告与测试对齐）
    """
    base = root or REPO_ROOT
    try:
        text = (base / "desktop/windows/CMakeLists.txt").read_text(encoding="utf-8")
    except OSError:
        return {"members": set(), "prefixes": set(), "unresolved": []}

    variables = _cmake_find_sets(text)
    # BINARY_NAME 决定 exe 名；它在 set() 里，上面的正则能覆盖，这里显式兜一层。
    match = re.search(r'^\s*set\(BINARY_NAME\s+"([^"]+)"\)', text, re.MULTILINE)
    if match:
        variables["BINARY_NAME"] = match.group(1)

    # Flutter 子目录用 PARENT_SCOPE 把变量抛上来，普通 set() 正则吃不掉，单独取。
    try:
        flutter_text = (base / "desktop/windows/flutter/CMakeLists.txt").read_text(encoding="utf-8")
    except OSError:
        flutter_text = ""
    # 先把 flutter 侧所有标量 set() 收进来，`set(NAME value PARENT_SCOPE)` 也要吃：
    # 那份文件里 FLUTTER_LIBRARY 是二次赋值（不帶引号）才 PARENT_SCOPE 的。
    variables.update(_cmake_find_sets(flutter_text))
    for name in ("FLUTTER_LIBRARY", "FLUTTER_ICU_DATA_FILE", "PROJECT_BUILD_DIR",
                 "AOT_LIBRARY", "FLUTTER_ASSET_DIR_NAME"):
        found = re.search(rf'^\s*set\(\s*{name}\s+"?([^"\s)]+)"?\s*(?:PARENT_SCOPE\s*)?\)',
                          flutter_text, re.MULTILINE)
        if found and "${" not in found.group(1):
            variables[name] = found.group(1)
    # FLUTTER_ASSET_DIR_NAME 定义在 windows/CMakeLists.txt（不是 flutter 子目录）。
    found = re.search(r'^\s*set\(FLUTTER_ASSET_DIR_NAME\s+"([^"]+)"\)', text, re.MULTILINE)
    if found:
        variables["FLUTTER_ASSET_DIR_NAME"] = found.group(1)

    members: set[str] = set()
    prefixes: set[str] = set()
    unresolved: list[dict] = []

    def data_prefix(destination: str) -> str:
        """install 目标目录属于 `data/` 层就返回 "data/"，否则空（包根目录）。"""
        resolved = _cmake_expand(destination, variables).replace("\\", "/")
        return "data/" if resolved.rstrip("/").endswith("/data") else ""

    def leaf_name(path_expr: str) -> tuple[str, bool]:
        """取路径表达式的最后一段。返回 (名字, 是否本身含未解析的 $)。

        只认 basename 是有意的：`"${EPHEMERAL_DIR}/flutter_windows.dll"` 里前缀
        是构建期才存在的绝对路径，唯一稳定的信息就是文件名本身。
        """
        tail = _cmake_expand(path_expr, variables).replace("\\", "/").rstrip("/")
        tail = pathlib.PurePosixPath(tail).name
        return tail, ("$" in tail)

    def first_arg(call: str) -> str:
        """取 install(TYPE <arg> ...) 里紧跟类型关键字的那一个路径参数（已去引号）。

        不能直接用正则 `\\S+`：`"${VAR}"` 带引号时，`\\S+` 会把带引号的整段连同
        后面的关键字一起咬进来。这里按引号/空白手工切。
        """
        body = re.sub(r"^install\s*\(\s*[A-Z]+\s*", "", call)
        body = body.split("\n", 1)[0] if '"' not in body else body
        if body.startswith('"'):
            end = body.find('"', 1)
            return body[1:end] if end > 0 else ""
        return body.split()[0] if body.split() else ""

    for call in _cmake_install_calls(text):
        head = re.match(r"install\s*\(\s*([A-Z]+)", call)
        if not head:
            continue
        kind = head.group(1)
        dest_match = re.search(r"DESTINATION\s+(\"[^\"]*\"|\S+)", call)
        destination = dest_match.group(1).strip('"') if dest_match else ""

        if kind == "CODE":
            continue  # 只是删除旧 flutter_assets，不产生成员

        if kind == "TARGETS":
            raw = first_arg(call).strip()
            name = variables.get(raw.strip("${}"), raw.strip("${}"))
            if not name or "$" in name:
                unresolved.append({"kind": kind, "arg": raw, "reason": "target 名未解析"})
            else:
                members.add(data_prefix(destination) + name + ".exe")
            continue

        if kind == "FILES":
            raw = first_arg(call)
            name, unresolved_tail = leaf_name(raw)
            if unresolved_tail or not name:
                unresolved.append({"kind": kind, "arg": raw,
                                   "reason": "生成表达式/未定义变量，源码无确定文件名"})
                continue
            members.add(data_prefix(destination) + name)
            continue

        if kind == "PROGRAMS":
            raw = first_arg(call)
            unresolved.append({"kind": kind, "arg": raw,
                               "reason": "InstallRequiredSystemLibraries 运行期展开 MSVC 运行时"})
            continue

        if kind == "DIRECTORY":
            raw = first_arg(call)
            # CMake 语义：`install(DIRECTORY dir)` 拷目录本身；`install(DIRECTORY dir/)`
            # 只拷内容、不建目录。判断必须看**展开后**是否带尾斜杠——
            # native_assets 那行是 `${PROJECT_BUILD_DIR}native_assets/windows/`，
            # 只拷内容，所以产物里根本没有 windows/ 这一层。
            expanded = _cmake_expand(raw, variables).replace("\\", "/")
            if expanded.endswith("/"):
                unresolved.append({"kind": kind, "arg": raw,
                                   "reason": "带尾斜杠=只拷内容不建目录，产物成员名不可静态推断"})
                continue
            name, unresolved_tail = leaf_name(raw)
            if unresolved_tail or not name:
                unresolved.append({"kind": kind, "arg": raw,
                                   "reason": "目录名未解析（构建期目录）"})
                continue
            prefixes.add(data_prefix(destination) + name + "/")
            continue

    return {"members": members, "prefixes": prefixes, "unresolved": unresolved}


# Flutter 插件 DLL 由各插件自己的 windows/CMakeLists.txt 用
# `set(<plugin>_bundled_libraries ...  PARENT_SCOPE)` 声明，再由生成的
# generated_plugins.cmake 收集进 PLUGIN_BUNDLED_LIBRARIES。这些名字在
# **插件包**里，不在本仓库，所以要顺着 pubspec.lock → 包源码去读。
WINDOWS_PLUGIN_PACKAGE = "media_kit_libs_windows_video"

# MSVC 运行时（msvcp140 / vcruntime140 / vcruntime140_1 等）由 CMake 的
# InstallRequiredSystemLibraries 按**本机 MSVC 工具链**决定，源码里没有文件名——
# 换 Visual Studio 版本，这组名字就会变。所以不再抄名字，改两条互补的校验：
#
#   1) 家族模式（下面两个正则）：无论工具链怎么换，"必须有 msvcp 家族和
#      vcruntime 家族"这条永远成立，且不需要知道具体版本。
#   2) 构建期清单（BUNDLE_MANIFEST_NAME）：build_windows.ps1 在打包前扫描
#      Release 目录，把实际出现的 CRT DLL 名写进包内清单；发布环节按清单逐项
#      核对。这条能抓住"清单说有、包里没有"。
#
# 为什么不能合成一份"已知正确名字"的静态表：那是把本机工具链的事实当常量，
# 换一台构建机就会误报，或者更糟——把已经消失的名字一直"校验通过"。
WINDOWS_CRT_PATTERNS = (
    re.compile(r"^msvcp\d+.*\.dll$", re.IGNORECASE),
    re.compile(r"^vcruntime\d+.*\.dll$", re.IGNORECASE),
)

# 构建期写进便携 ZIP 的清单文件名（由 build_windows.ps1 生成）。
BUNDLE_MANIFEST_NAME = "BUNDLE-MANIFEST.txt"

# Flutter 资源目录里的金丝雀：目录由 install(DIRECTORY) 保证，
# 但「目录在、内容没拷」是真实故障模式，所以再钉一个 Flutter 长期稳定的文件名。
WINDOWS_FLUTTER_ASSET_CANARY = "data/flutter_assets/AssetManifest.bin"


def _pub_lock_version(lock_text: str, package: str) -> str:
    """从 pubspec.lock 取某个包的版本号（YAML 片段解析，不引第三方依赖）。"""
    lines = lock_text.splitlines()
    for index, line in enumerate(lines):
        # 包名行形如 `  media_kit_libs_windows_video:`
        if re.fullmatch(rf"\s{{2}}{re.escape(package)}:\s*", line):
            for follow in lines[index + 1:index + 8]:
                if re.match(r"^\s{2}\S", follow) and not follow.lstrip().startswith("version:"):
                    break  # 下一个包了
                match = re.match(r'^\s+version:\s*"?([^"\s]+)"?\s*$', follow)
                if match:
                    return match.group(1)
            break
    return ""


def _plugin_cmake_candidates(base: pathlib.Path, package: str, version: str) -> list[pathlib.Path]:
    """插件 windows/CMakeLists.txt 的候选位置，按「不联网」优先排序。"""
    out: list[pathlib.Path] = []
    # 1) Flutter 生成好的 plugin symlink：构建过就一定有，最准。
    symlink = base / "desktop/windows/flutter/ephemeral/.plugin_symlinks" / package
    if symlink.is_dir():
        out.append(symlink / "windows/CMakeLists.txt")
    # 2) pub cache（本地开发机常见，CI 上 flutter pub get 之后也会有）。
    roots = [
        os.environ.get("PUB_CACHE", ""),
        str(pathlib.Path.home() / "AppData/Local/Pub/Cache"),
        str(pathlib.Path.home() / ".pub-cache"),
        str(pathlib.Path.home() / "Library/Caches/Pub"),  # macOS
    ]
    for root in roots:
        if not root:
            continue
        hosted = pathlib.Path(root) / "hosted/pub.dev"
        if version:
            out.append(hosted / f"{package}-{version}" / "windows/CMakeLists.txt")
    return out


def _download_plugin_cmake(package: str, version: str) -> str:
    """最后一条路：从 pub.dev 取包归档，只读其中 windows/CMakeLists.txt。

    CI 上 `flutter pub get` 会把包装进 pub cache，正常走不到这里；但发布脚本
    也可能在没有 pub cache 的环境里被调用，缺这份清单就会静默漏检 6 个 ANGLE DLL，
    所以宁可多一次网络请求，也不退回手抄。
    """
    if not version:
        return ""
    url = f"https://pub.dev/api/archives/{package}-{version}.tar.gz"
    try:
        with urllib.request.urlopen(url, timeout=30) as response:
            payload = response.read()
    except Exception:  # 网络不可用/超时：调用方会记为 unresolved，不静默通过
        return ""
    try:
        with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as archive:
            member = archive.extractfile("windows/CMakeLists.txt")
            if member is None:
                return ""
            return member.read().decode("utf-8", errors="replace")
    except (tarfile.TarError, KeyError, OSError):
        return ""


def is_crt_runtime(name: str) -> bool:
    """判断一个文件名是否属于 MSVC 运行时家族（msvcp / vcruntime）。"""
    base = pathlib.PurePosixPath(name.replace("\\", "/")).name
    return any(pattern.match(base) for pattern in WINDOWS_CRT_PATTERNS)


def write_bundle_manifest(release_dir: pathlib.Path, extra: set[str] | None = None) -> pathlib.Path:
    """扫描构建出的 Release 目录，把包内实际文件清单写进 BUNDLE-MANIFEST.txt。

    为什么要在构建期固化这份清单：
      - MSVC 运行时（msvcp140 / vcruntime140 …）由本机工具链决定，源码里推不出来；
      - 发布环节跑在另一台机器（甚至另一个 OS）上，没法再去"看 Release 目录"；
      - 把事实在能看见的时候记下来，发布时按记录核对，比合成静态常量可靠。

    路径相对 Release 目录、正斜杠、排序，便于 diff。
    """
    release_dir = release_dir.resolve()
    if not release_dir.is_dir():
        raise FileNotFoundError(f"Release 目录不存在：{release_dir}")
    extra = {name.replace("\\", "/").strip("/") for name in (extra or set()) if name.strip()}
    entries: set[str] = set()
    for path in release_dir.rglob("*"):
        if not path.is_file():
            continue
        relative = path.relative_to(release_dir).as_posix()
        # 清单自身不进清单，否则每次写入都改内容。
        if relative == BUNDLE_MANIFEST_NAME:
            continue
        entries.add(relative)
    entries |= extra
    manifest = release_dir / BUNDLE_MANIFEST_NAME
    header = (
        "# 由 build_windows.ps1 在打包前生成：便携包内实际存在的文件清单。\n"
        "# 发布环节按此逐项核对（见 scripts/release/stage_assets.py verify_windows）。\n"
    )
    # 带 BOM 写：Windows 上 PowerShell 5.1 的 Get-Content 默认按 ANSI 解码，
    # 没有 BOM 时这两行中文注释会变乱码。读取侧统一 strip BOM（见 _manifest_entries）。
    manifest.write_text(header + "\n".join(sorted(entries)) + "\n", encoding="utf-8-sig")
    return manifest


def _manifest_entries(text: str) -> set[str]:
    """把清单正文解析成相对路径集合：去 BOM、跳注释、统一正斜杠。

    单独拎出来是因为有三处读它（构建期自检、发布期 verify_windows、测试），
    BOM 处理一旦各写一份，就会出现「注释行被当成一个条目」的隐蔽错误。
    """
    entries: set[str] = set()
    for raw in text.splitlines():
        line = raw.lstrip("\ufeff").strip()
        if not line or line.startswith("#"):
            continue
        entries.add(line.replace("\\", "/").lstrip("./"))
    return entries


def emit_bundle_manifest(release_dir: pathlib.Path, as_json: bool = False) -> int:
    """`--write-bundle-manifest DIR` 的实现：写清单，并在构建机上就确认 CRT 已拷齐。

    构建脚本不该自己再扫一遍目录——那会变成第三份「包里有什么」的定义。
    这里写完立刻复查两个家族，缺了就让构建失败（而不是等发布环节才发现）。
    """
    try:
        manifest = write_bundle_manifest(release_dir)
    except FileNotFoundError as error:
        message = str(error)
        if as_json:
            print(json.dumps({"ok": False, "error": message}, ensure_ascii=False))
        else:
            print(f"FAIL: {message}", file=sys.stderr)
        return 1

    entries = _manifest_entries(manifest.read_text(encoding="utf-8-sig"))
    # 只统计包根层的 DLL：install(PROGRAMS ...) 把 CRT 放在 exe 同级，
    # 子目录里同名文件不算数（便携包只会去根层找）。
    root_dlls = {e for e in entries if "/" not in e and e.lower().endswith(".dll")}
    crt = sorted(n for n in root_dlls if is_crt_runtime(n))
    problems = [
        f"缺 {label}*.dll" for label, family in (
            ("msvcp", r"^msvcp\d+"), ("vcruntime", r"^vcruntime\d+"))
        if not any(re.match(family, n, re.IGNORECASE) for n in root_dlls)
    ]
    if problems:
        message = ("Release 目录根部没有 MSVC 运行时（" + "、".join(problems) + "）。"
                   "便携包在没装 VC++ Redist 的机器上会直接启动失败；"
                   "检查 CMake 是否执行了 install(PROGRAMS ${CMAKE_INSTALL_SYSTEM_RUNTIME_LIBS})。")
        if as_json:
            print(json.dumps({"ok": False, "error": message, "manifest": str(manifest),
                              "crt": crt}, ensure_ascii=False))
        else:
            print(f"FAIL: {message}", file=sys.stderr)
        return 1

    if as_json:
        print(json.dumps({"ok": True, "manifest": str(manifest),
                          "entries": len(entries), "crt": crt}, ensure_ascii=False))
    else:
        print(f"OK: {manifest} ({len(entries)} 项，CRT: {', '.join(crt)})")
    return 0


def read_bundle_manifest(archive: zipfile.ZipFile, names: list[str]) -> tuple[set[str], str]:
    """从便携 ZIP 里读 BUNDLE-MANIFEST.txt，返回（相对路径集合, 错误说明）。

    ZIP 成员通常带一层顶层目录，清单里的路径是相对的，所以先定位清单再按其内容比。
    """
    target = next((name for name in names if name.endswith("/" + BUNDLE_MANIFEST_NAME)
                   or name == BUNDLE_MANIFEST_NAME), "")
    if not target:
        return set(), "包里没有 " + BUNDLE_MANIFEST_NAME
    try:
        raw = archive.read(target).decode("utf-8-sig", errors="replace")
    except (KeyError, OSError) as error:
        return set(), f"读不出 {BUNDLE_MANIFEST_NAME}：{error}"
    return _manifest_entries(raw), ""


def plugin_bundled_dlls(base: pathlib.Path | None = None) -> tuple[set[str], list[dict]]:
    """读出某个 Windows 插件声明的 bundled DLL 文件名集合。

    `media_kit_libs_windows_video` 的 windows/CMakeLists.txt 里有：
        set(media_kit_libs_windows_video_bundled_libraries
          "${LIBMPV_SRC}/libmpv-2.dll"
          "${ANGLE_SRC}/libEGL.dll" ...)
    变量前缀是构建期绝对路径，唯一稳定信息仍是 basename——和主 CMake 解析同一套做法。

    返回 (dll 名集合, 来源诊断)。取不到时返回空集合并带原因，调用方据此决定
    是硬失败还是降级（不能静默当成"没有需要校验的插件 DLL"）。
    """
    base = base or REPO_ROOT
    try:
        lock_text = (base / "desktop/pubspec.lock").read_text(encoding="utf-8")
    except OSError:
        return set(), [{"package": WINDOWS_PLUGIN_PACKAGE, "reason": "读不到 desktop/pubspec.lock"}]

    version = _pub_lock_version(lock_text, WINDOWS_PLUGIN_PACKAGE)
    if not version:
        return set(), [{"package": WINDOWS_PLUGIN_PACKAGE,
                        "reason": "pubspec.lock 里没有该包（可能已从依赖树移除）"}]

    text = ""
    source = ""
    for candidate in _plugin_cmake_candidates(base, WINDOWS_PLUGIN_PACKAGE, version):
        try:
            text = candidate.read_text(encoding="utf-8")
            source = str(candidate)
            break
        except OSError:
            continue
    if not text:
        text = _download_plugin_cmake(WINDOWS_PLUGIN_PACKAGE, version)
        source = f"pub.dev {WINDOWS_PLUGIN_PACKAGE}-{version}"
    if not text:
        return set(), [{"package": WINDOWS_PLUGIN_PACKAGE,
                        "reason": f"版本 {version}，但 pub cache / plugin_symlinks / pub.dev 都取不到源码"}]

    # 该插件把列表设在 `<plugin>_bundled_libraries` 里，且值在同一 set() 内多行。
    match = re.search(
        rf"set\(\s*{re.escape(WINDOWS_PLUGIN_PACKAGE)}_bundled_libraries\b(.*?)\)",
        text, re.DOTALL)
    if not match:
        return set(), [{"package": WINDOWS_PLUGIN_PACKAGE,
                        "reason": f"源码里没有 _bundled_libraries 声明（来源：{source}）"}]

    dlls: set[str] = set()
    for entry in re.findall(r'"([^"]+)"', match.group(1)):
        name = pathlib.PurePosixPath(entry.replace("\\", "/")).name
        if name.lower().endswith(".dll"):
            dlls.add(name)
    if not dlls:
        return set(), [{"package": WINDOWS_PLUGIN_PACKAGE,
                        "reason": f"_bundled_libraries 里没有 .dll（来源：{source}）"}]
    return dlls, [{"package": WINDOWS_PLUGIN_PACKAGE, "reason": f"已解析（来源：{source}）"}]


def expected_windows_members(root: pathlib.Path | None = None) -> tuple[set[str], set[str]]:
    """便携 ZIP 必须含的成员（精确名）与目录前缀族。

    精确成员 = 主 CMake install 解析 + 插件 bundled DLL + 金丝雀。
    目录前缀 = install(DIRECTORY ...) 推出的族（data/flutter_assets/ 等）。

    MSVC 运行时不在其中：它的名字由构建机工具链决定，无法从源码推出，
    改用 WINDOWS_CRT_PATTERNS（家族）+ BUNDLE-MANIFEST.txt（实际文件）两条校验。

    金丝雀和插件 DLL 都进返回值而不是留在调用方：verify_windows 和
    `--print-windows-members`（build_windows.ps1 的取用口）必须看到同一份定义，
    否则又变成两份清单——这正是本次要消灭的问题。
    """
    plan = cmake_windows_install_plan(root)
    members = set(plan["members"])
    if plan["prefixes"]:
        members.add(WINDOWS_FLUTTER_ASSET_CANARY)
    plugin_dlls, _diag = plugin_bundled_dlls(root)
    members |= plugin_dlls
    return members, plan["prefixes"]



def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)


def only_one(matches: list[pathlib.Path], what: str) -> pathlib.Path:
    if len(matches) != 1:
        fail(f"{what}：期望正好 1 个，实际 {matches}")
    return matches[0]


def expected_ios_app() -> tuple[str, str]:
    """从根 `project.yml`（XcodeGen 输入）读 iOS 应用 target 名和 bundle identifier。

    为什么不能硬编码：IPA 里的路径是 `Payload/<target>.app/...`，bundle id 校验也认
    这条路。target 改名或 bundle id 换前缀时，硬编码恒定失败——和 APK 包名那次一样。
    返回 ("", "") 表示读不到；调用方退回宽松匹配，不因此卡死发布。

    取 `targets:` 下第一个 `type: application` 的 target；`STVTests` /
    `STVUITests` 的 type 是 bundle.unit-test / bundle.ui-testing，天然跳过。
    """
    try:
        text = (REPO_ROOT / "project.yml").read_text(encoding="utf-8")
    except OSError:
        return "", ""

    lines = text.splitlines()
    try:
        start = next(i for i, l in enumerate(lines) if re.match(r"^targets:\s*$", l))
    except StopIteration:
        return "", ""

    def indent_of(s: str) -> int:
        return len(s) - len(s.lstrip())

    block: list[str] = []
    for line in lines[start + 1:]:
        if line.strip() and indent_of(line) == 0:
            break  # 回到顶层，targets 段结束
        block.append(line)

    # 按缩进切出每个 target 块（targets 下一层的键）
    child_indent = next((indent_of(l) for l in block if l.strip()), 0)
    blocks: list[tuple[str, list[str]]] = []
    for line in block:
        header = re.match(r"^\s+([A-Za-z_][\w.-]*):\s*$", line)
        if header and indent_of(line) == child_indent:
            blocks.append((header.group(1), []))
        elif blocks:
            blocks[-1][1].append(line)

    for name, body in blocks:
        if not any(re.match(r"^\s*type:\s*application\s*$", l) for l in body):
            continue
        for line in body:
            match = re.match(r'^\s*PRODUCT_BUNDLE_IDENTIFIER:\s*"?([^"\s]+)"?\s*$', line)
            if match:
                return name, match.group(1)
    return "", ""


def expected_windows_binaries() -> tuple[str, str]:
    """从构建配置读 Windows 可执行文件名与 Rust 核心 DLL 名。

    exe 名来自 `desktop/windows/CMakeLists.txt` 的 `BINARY_NAME`；DLL 名来自
    `desktop/rust/Cargo.toml` 的 `[lib] name`（cdylib 产物在 Windows 上就是
    `<name>.dll`）。两处改名都会让打包出的 ZIP 与这里不同，不能写死。
    读不到就返回 ("", "")，调用方退回宽松匹配。
    """
    exe = dll = ""
    try:
        cmake = (REPO_ROOT / "desktop/windows/CMakeLists.txt").read_text(encoding="utf-8")
    except OSError:
        cmake = ""
    match = re.search(r'^\s*set\(BINARY_NAME\s+"([^"]+)"\)', cmake, re.MULTILINE)
    if match:
        exe = match.group(1) + ".exe"

    try:
        cargo = (REPO_ROOT / "desktop/rust/Cargo.toml").read_text(encoding="utf-8")
    except OSError:
        cargo = ""
    section = re.search(r"^\[lib\]\s*$(.*?)(?=^\[|\Z)", cargo, re.MULTILINE | re.DOTALL)
    if section:
        match = re.search(r'^\s*name\s*=\s*"([^"]+)"', section.group(1), re.MULTILINE)
        if match:
            dll = match.group(1) + ".dll"
    return exe, dll


def verify_ios(directory: pathlib.Path, expect_version: str = "") -> dict:
    app_name, bundle_id = expected_ios_app()
    ipa = only_one(sorted(directory.glob("*.ipa")), "iOS IPA")
    with zipfile.ZipFile(ipa) as archive:
        if archive.testzip() is not None:
            fail(f"IPA 损坏：{ipa.name}")
        # 读不到 project.yml 时就退回包内实际的 .app 名——和 Android 那边同一个原则：
        # 不要因为脚本自己读不到构建配置就把正常发布卡死；bundle id 一致性另有
        # version.py --check 兜底。
        if not app_name:
            prefix = next((n for n in archive.namelist()
                           if n.startswith("Payload/") and n.endswith(".app/Info.plist")), "")
            app_name = prefix[len("Payload/"):-len(".app/Info.plist")] if prefix else ""
            if not app_name:
                fail(f"IPA 里找不到 Payload/*.app/Info.plist：{ipa.name}")
        info = plistlib.loads(archive.read(f"Payload/{app_name}.app/Info.plist"))
        if bundle_id and info["CFBundleIdentifier"] != bundle_id:
            fail(f"IPA bundle identifier 不是 {bundle_id}：{info['CFBundleIdentifier']}")
        if "iPhoneOS" not in info["CFBundleSupportedPlatforms"]:
            fail(f"IPA 不是 iPhoneOS 产物：{info['CFBundleSupportedPlatforms']}")
        if archive.getinfo(f"Payload/{app_name}.app/{app_name}").file_size <= 0:
            fail(f"IPA 里的 {app_name} 可执行文件是空的")
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    if not re.fullmatch(r"\d+\.\d+(?:\.\d+)?", version):
        fail(f"iOS 版本号格式异常：{version}")
    if not re.fullmatch(r"\d+", build):
        fail(f"iOS build 号格式异常：{build}")
    if expect_version and version != expect_version:
        fail(f"包内版本 {version} 与本次发布版本 {expect_version} 不一致：构建时没有写入版本号")
    print(f"iOS: {ipa.name} → {version} build {build}")
    return {"version": version, "build": build, "files": [ipa]}


def expected_android_package(root: pathlib.Path | None = None) -> str:
    """从 `android/app/build.gradle.kts` 读 applicationId，别在脚本里硬编码。

    包名改过一次（`app.iduanju` → `com.iduanjunew.app`），当时这个正则没跟着改，
    校验恒定失败。读构建配置是唯一不会漂的来源。
    """
    build = (root or REPO_ROOT) / "android/app/build.gradle.kts"
    try:
        text = build.read_text(encoding="utf-8")
    except OSError:
        return ""
    match = re.search(r'^\s*applicationId\s*=\s*"([^"]+)"', text, re.MULTILINE)
    return match.group(1) if match else ""


def verify_android(directory: pathlib.Path, badging_path: pathlib.Path,
                   expect_version: str = "") -> dict:
    if not badging_path.is_file():
        fail(f"缺少 aapt badging 输出：{badging_path}（发布环节的 APK 校验步骤必须先跑）")
    badging = badging_path.read_text(encoding="utf-8", errors="replace")
    package = expected_android_package()
    # 包名读不到就退回「任意合法 applicationId」——不要因为脚本自身读不到
    # 构建配置就把正常发布卡死，包名一致性另有 version.py --check 兜。
    name_pattern = rf"{re.escape(package)}" if package else r"[A-Za-z][\w.]*"
    match = re.search(
        rf"package: name='{name_pattern}' versionCode='(\d+)' versionName='([\d.]+)-android'",
        badging,
    )
    if not match:
        hint = f"（期望包名 {package}）" if package else ""
        fail(f"APK 包名/版本不符合预期{hint}：{badging[:300]}")
    code, version = match.groups()
    if expect_version and version != expect_version:
        fail(f"包内版本 {version} 与本次发布版本 {expect_version} 不一致：构建时没有写入版本号")
    apk = only_one(sorted(directory.glob("*.apk")), "APK")
    print(f"Android: {apk.name} → {version}-android (versionCode {code})")
    return {"version": version, "code": code, "files": [apk]}


def verify_macos(directory: pathlib.Path, arch: str) -> dict:
    dmg = only_one(sorted(directory.glob("*.dmg")), f"macOS {arch} DMG")
    if f"-macos-{arch}.dmg" not in dmg.name:
        fail(f"期望 {arch} DMG，实际拿到 {dmg.name}")
    if dmg.stat().st_size <= 5 * 1024 * 1024:
        fail(f"DMG 体积异常（{dmg.stat().st_size} 字节）：{dmg.name}")
    print(f"macOS {arch}: {dmg.name} ({dmg.stat().st_size / 1048576:.1f} MB)")
    return {"files": [dmg]}


def verify_windows(directory: pathlib.Path) -> dict:
    win_exe_name, win_dll_name = expected_windows_binaries()
    required, required_prefixes = expected_windows_members()
    plugin_dlls, plugin_diag = plugin_bundled_dlls()
    # Rust 核心 DLL 不在 CMake 的 install 里（由 build_windows.ps1 拷到 exe 同级），
    # 所以它不是"从 CMake 解析"得来的，但要校验。读不到配置就不加这条断言。
    if win_dll_name:
        required = required | {win_dll_name}

    # 插件 DLL 取不到就必须硬失败，不能当作"这个包没有插件 DLL"。
    # 缺 ANGLE 那几个的表现是视频窗口黑屏，在开发机上永远复现不了——
    # 正是那种"发布校验通过但用户装完用不了"的故障，必须在这里卡住。
    if not plugin_dlls:
        reason = plugin_diag[0]["reason"] if plugin_diag else "未知原因"
        fail(f"解析不出 {WINDOWS_PLUGIN_PACKAGE} 声明的 bundled DLL（{reason}）。"
             "发布环节无法确认 libmpv/ANGLE 是否在包里，拒绝放行。")

    win_zip = only_one(sorted(directory.glob("*.zip")), "Windows 便携 ZIP")
    with zipfile.ZipFile(win_zip) as archive:
        if archive.testzip() is not None:
            fail(f"Windows ZIP 损坏：{win_zip.name}")
        names = archive.namelist()

        # 便携包里会有上千个成员（python/ 运行时、tvbox-py/ 脚本库…），
        # 逐个线性扫会退化成 O(n·m)。清单里的路径都相对包根，所以先把 ZIP 成员
        # 统一剥成同样的相对形式，再用集合精确比对：
        #   - 单层顶层目录（Compress-Archive -Path <dir> 的产物）→ 剥掉那一层；
        #   - 没有顶层目录 → 原样，本身已经是相对路径。
        # 「是不是顶层目录」必须要求**每个**成员都以它开头：只看有斜杠的成员会
        # 把无顶层目录包里的 data/ 误当成顶层目录，于是 data/app.so 变成 app.so。
        # 也不能用「后缀匹配」：那会让清单里的 "app.so" 被 data/app.so 满足，
        # 「清单说有、包里放错了位置」就成了假通过。
        firsts = {name.split("/", 1)[0] for name in names if "/" in name}
        top = next(iter(firsts)) if len(firsts) == 1 else ""
        if top and not all(name == top or name.startswith(top + "/") for name in names):
            top = ""
        stripped = {
            (name[len(top) + 1:] if name.startswith(top + "/") else name)
            for name in names
        }

        def has(member: str) -> bool:
            return member in stripped

        for member in sorted(required):
            if not has(member):
                fail(f"Windows ZIP 缺 {member}")

        # 目录族来自 install(DIRECTORY ...)。金丝雀文件已在 required 里（见
        # expected_windows_members），所以「目录在、内容没拷」会被上面那条拦下。
        # 注意不能用 "/" + prefix 子串找：ZIP 不带顶层目录时 "data/flutter_assets/"
        # 出现在开头，前面没有斜杠，会误报缺目录。
        for prefix in sorted(required_prefixes):
            if not any(name.startswith(prefix) or ("/" + prefix) in name for name in names):
                fail(f"Windows ZIP 缺目录 {prefix}"
                     f"（或该目录下没有文件，例如 {WINDOWS_FLUTTER_ASSET_CANARY}）")
        if required_prefixes and not has(WINDOWS_FLUTTER_ASSET_CANARY):
            fail(f"Windows ZIP 缺 {WINDOWS_FLUTTER_ASSET_CANARY}")

        # ---- MSVC 运行时：两条互补的校验 ----
        # 名字随工具链变，源码推不出来，所以不抄名字。
        archive_files = {pathlib.PurePosixPath(n).name for n in names}

        # 1) 家族必须有：换 VS 版本只会改具体名字，不会整个家族消失。
        for family, label in ((r"^msvcp\d+", "msvcp"), (r"^vcruntime\d+", "vcruntime")):
            if not any(re.match(family, n, re.IGNORECASE) for n in archive_files):
                fail(f"Windows ZIP 缺 MSVC 运行时家族 {label}*.dll"
                     "（便携包在没装 VC++ Redist 的机器上会直接启动失败）")

        # 2) 构建期清单必须与包内实际文件一致：清单说有的，包里就得有。
        manifest, manifest_error = read_bundle_manifest(archive, names)
        if manifest_error:
            fail(f"Windows ZIP {manifest_error}；无法核对构建时记录的文件清单"
                 "（便携包可能少了 MSVC 运行时）")
        missing_from_zip = sorted(e for e in manifest if not has(e))
        if missing_from_zip:
            shown = "、".join(missing_from_zip[:6])
            more = f" 等 {len(missing_from_zip)} 项" if len(missing_from_zip) > 6 else ""
            fail(f"Windows ZIP 与构建期清单不符，缺：{shown}{more}")
        crt_declared = {e for e in manifest if is_crt_runtime(e)}
        if not crt_declared:
            fail(f"Windows ZIP 的 {BUNDLE_MANIFEST_NAME} 里没有 msvcp/vcruntime 记录；"
                 "构建脚本可能在拷 MSVC 运行时之前就生成了清单")
    win_exe = only_one(sorted(directory.glob("*-setup.exe")), "Windows 安装包 EXE")
    if win_exe.stat().st_size <= 5 * 1024 * 1024:
        fail(f"安装包体积异常（{win_exe.stat().st_size} 字节）：{win_exe.name}")
    with win_exe.open("rb") as handle:
        if handle.read(2) != b"MZ":
            fail(f"安装包不是 PE 文件：{win_exe.name}")
    print(f"Windows: {win_zip.name} + {win_exe.name}")
    return {"files": [win_exe, win_zip], "zip": win_zip,
            "win_exe": win_exe_name, "win_dll": win_dll_name}


def tag_suffix(pushed_tag: str) -> str:
    match = re.match(r"^v\d+(?:\.\d+)*(?:b\d+)?-([a-zA-Z0-9][a-zA-Z0-9._-]*)$", pushed_tag)
    return match.group(1) if match else ""


def build_notes(pushed_tag: str, built: dict, version_label: str, build_sha: str,
                run_url: str, notes_src: pathlib.Path | None) -> str:
    detail = {}
    for key in ("ios", "android", "windows"):
        if key in built:
            detail.update({k: v for k, v in built[key].items() if k != "files"})
    for key in ("macos_arm64", "macos_intel"):
        if key in built:
            detail.setdefault("version", version_label)

    platforms = [p for p in ("ios", "android", "macos_arm64", "macos_intel", "windows") if p in built]
    title_platforms = " / ".join(
        sorted({TITLE_NAMES[p] for p in platforms}, key=lambda n: list(TITLE_NAMES.values()).index(n))
    )
    headline_version = detail.get("version") or version_label
    title = f"i短剧 {headline_version} ({title_platforms} · {pushed_tag})"

    lines = [INSTALL_LINES[p].format(**detail) for p in platforms]
    if "windows" in built:
        # exe / dll 名读得到就写进文案，读不到就换成不带名字的说法——
        # 不要为了凑模板再往脚本里塞一份字面量。
        if detail.get("win_exe") and detail.get("win_dll"):
            lines.append(INSTALL_LINES["windows_zip"].format(**detail))
        else:
            lines.append(INSTALL_LINES["windows_zip_generic"])

    footer = (
        "\n请选择 Assets 中的对应平台安装包（IPA / APK / DMG / EXE / ZIP），不要下载 Source code。SHA-256 见附件。\n"
        f"构建源码：{build_sha}\n自动构建：{run_url}\n"
    )

    body = notes_src.read_text(encoding="utf-8") if notes_src and notes_src.is_file() else ""
    if body:
        return body + "\n---\n" + "\n".join(lines) + "\n" + footer, title
    return title + "\n\n" + "\n".join(lines) + "\n" + footer, title


def emit_windows_members(as_json: bool = False) -> int:
    """把便携 ZIP 必须含的成员打到 stdout，供 build_windows.ps1 取用。

    存在的意义是消除第二份清单：PowerShell 侧原先自己手抄了一份
    `$RequiredFiles`，和这里各改各的就会漂移。构建脚本改成读这个输出后，
    「便携包里该有什么」只有一份定义。

    `--print-windows-members` 输出纯行（一行一个成员），方便 PowerShell 直接
    用 `Where-Object` 过滤；`--json` 输出机器可读的完整三分类，包含无法推导项
    的原因，便于排查。
    """
    plan = cmake_windows_install_plan()
    members, prefixes = expected_windows_members()
    exe, dll = expected_windows_binaries()
    plugin_dlls, plugin_diag = plugin_bundled_dlls()
    if dll:
        members = members | {dll}

    # 解析不出 install 成员 = CMake 结构变了或文件读不到。这时 members 里只剩
    # 常量和插件 DLL，看起来"非空"，会让调用方以为校验通过，实际漏掉
    # exe / flutter_windows.dll / data/*。必须硬失败。
    if not plan["members"]:
        message = ("从 desktop/windows/CMakeLists.txt 解析不出任何 install 成员"
                   "（exe / flutter_windows.dll / data/* 都会漏检）。"
                   "检查该文件是否仍用 install(TARGETS/FILES/DIRECTORY)，"
                   "或脚本的 REPO_ROOT 是否指对了仓库。")
        if as_json:
            print(json.dumps({"ok": False, "error": message}, ensure_ascii=False))
        else:
            print(f"FAIL: {message}", file=sys.stderr)
        return 1

    # 插件 DLL 取不到同样是静默漏检：ANGLE 那几个缺了，视频窗口会黑屏，
    # 而这种缺文件在开发机上永远复现不了。宁可硬失败也不吐半份清单。
    if not plugin_dlls:
        reason = plugin_diag[0]["reason"] if plugin_diag else "未知原因"
        message = (f"解析不出 {WINDOWS_PLUGIN_PACKAGE} 声明的 bundled DLL（{reason}）。"
                   "libmpv/ANGLE 相关 DLL 会漏检，便携包在干净机器上可能黑屏。")
        if as_json:
            print(json.dumps({"ok": False, "error": message, "plugin": plugin_diag},
                             ensure_ascii=False))
        else:
            print(f"FAIL: {message}", file=sys.stderr)
        return 1

    if as_json:
        payload = {
            "ok": True,
            "members": sorted(members),
            "prefixes": sorted(prefixes),
            "unresolved": [
                {"kind": u["kind"], "arg": u["arg"], "reason": u["reason"]}
                for u in plan["unresolved"]
            ],
            "plugin_dlls": sorted(plugin_dlls),
            "plugin_source": plugin_diag,
            "exe": exe,
            "dll": dll,
        }
        print(json.dumps(payload, ensure_ascii=False))
        return 0

    for member in sorted(members):
        print(member)
    # 目录族用尾斜杠标记，调用方据此区分「文件」与「目录」。
    for prefix in sorted(prefixes):
        print(prefix)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="校验并汇总发布产物")
    parser.add_argument("--dist", default="dist", help="构建产物根目录")
    parser.add_argument("--out", default="", help="汇总目录，默认 <dist>/release")
    parser.add_argument("--tag", default="", help="发布标签，例如 v1.0.22")
    parser.add_argument("--version", default="", help="版本标签（不含 v），默认从 tag 推导")
    parser.add_argument("--notes", default="release-notes.md", help="发布说明输出路径")
    parser.add_argument("--badging", default="apk-manifest.txt", help="aapt badging 输出")
    parser.add_argument("--github-env", default="", help="往这个文件追加 Release 用的环境变量")
    parser.add_argument("--build-sha", default="", help="构建源码提交")
    parser.add_argument("--run-url", default="", help="本次 Actions 运行地址")
    # 查询模式：不校验产物、不需要 --tag，只把「便携 ZIP 该含什么」打到 stdout。
    # build_windows.ps1 用它取代原先自己手抄的那份清单。
    parser.add_argument("--print-windows-members", action="store_true",
                        help="只打印 Windows 便携包必须含的成员后退出（供构建脚本取用）")
    parser.add_argument("--write-bundle-manifest", default="", metavar="RELEASE_DIR",
                        help="扫描该目录并写 BUNDLE-MANIFEST.txt 后退出（供 build_windows.ps1 取用）")
    parser.add_argument("--json", action="store_true",
                        help="与 --print-windows-members / --write-bundle-manifest 连用：输出 JSON")
    args = parser.parse_args()

    if args.print_windows_members:
        return emit_windows_members(as_json=args.json)

    if args.write_bundle_manifest:
        return emit_bundle_manifest(pathlib.Path(args.write_bundle_manifest), as_json=args.json)

    dist = pathlib.Path(args.dist)
    if not dist.is_dir():
        fail(f"找不到产物目录：{dist}")

    pushed_tag = args.tag.strip()
    if not pushed_tag:
        fail("发布必须指定 tag（--tag）；只构建不发布时不要调用本脚本")
    if not re.fullmatch(r"v[0-9][0-9A-Za-z._-]{0,60}", pushed_tag):
        fail(f"标签格式不符合预期：{pushed_tag}")
    if pushed_tag.endswith("-android"):
        fail("触发标签不能以 -android 结尾（那是给 Android 单独发布流用的）")

    version_label = (args.version or pushed_tag.lstrip("v")).strip()
    stage = pathlib.Path(args.out) if args.out else dist / "release"
    stage.mkdir(parents=True, exist_ok=True)

    built: dict = {}
    if (dist / PLATFORM_DIRS["ios"]).is_dir():
        built["ios"] = verify_ios(dist / PLATFORM_DIRS["ios"], version_label)
    if (dist / PLATFORM_DIRS["android"]).is_dir():
        built["android"] = verify_android(dist / PLATFORM_DIRS["android"],
                                       pathlib.Path(args.badging), version_label)
    if (dist / PLATFORM_DIRS["macos_arm64"]).is_dir():
        built["macos_arm64"] = verify_macos(dist / PLATFORM_DIRS["macos_arm64"], "arm64")
    if (dist / PLATFORM_DIRS["macos_intel"]).is_dir():
        built["macos_intel"] = verify_macos(dist / PLATFORM_DIRS["macos_intel"], "x86_64")
    if (dist / PLATFORM_DIRS["windows"]).is_dir():
        built["windows"] = verify_windows(dist / PLATFORM_DIRS["windows"])

    if not built:
        fail("一个平台的产物都没有，无可发布内容")

    suffix_dash = f"-{tag_suffix(pushed_tag)}" if tag_suffix(pushed_tag) else ""
    staged: list[pathlib.Path] = []
    for platform, info in built.items():
        for source in info["files"]:
            if platform == "android":
                target = stage / f"iDuanJu-{info['version']}{suffix_dash}-android.apk"
            else:
                target = stage / source.name
            source.rename(target)
            staged.append(target)

    sums = []
    for package in staged:
        digest = hashlib.sha256(package.read_bytes()).hexdigest()
        sums.append(f"{digest}  {package.name}\n")
        print(f"Verified {package.name}: SHA256 {digest}")
    (stage / "SHA256SUMS.txt").write_text("".join(sums), encoding="utf-8")

    notes_text, title = build_notes(
        pushed_tag, built, version_label, args.build_sha, args.run_url,
        pathlib.Path(f"docs/releases/{pushed_tag}.md"),
    )
    pathlib.Path(args.notes).write_text(notes_text, encoding="utf-8")

    print(f"发布平台：{', '.join(built)}")
    print(f"汇总目录：{stage}（{len(staged)} 个包 + SHA256SUMS.txt）")

    if args.github_env:
        detail = {}
        for key in ("ios", "android"):
            if key in built:
                detail.update(built[key])
        entries = {
            "RELEASE_TAG": pushed_tag,
            "RELEASE_TITLE": title,
            "IOS_VERSION": detail.get("version", ""),
            "IOS_BUILD": detail.get("build", ""),
            "ANDROID_VERSION": detail.get("version", ""),
            "ANDROID_CODE": detail.get("code", ""),
        }
        with open(args.github_env, "a", encoding="utf-8") as handle:
            for key, value in entries.items():
                handle.write(f"{key}={value}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
