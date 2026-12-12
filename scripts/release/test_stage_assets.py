#!/usr/bin/env python3
"""`stage_assets.py` 的自检：合成各平台产物，验证「只构建了某几个平台」的发布路径。

    python3 scripts/release/test_stage_assets.py

覆盖：全平台 / 单选某个平台 / 两平台组合 / 一个都没有 / 产物缺文件 / 标签非法 /
包内版本与本次发布版本不一致。最后一个特别重要——它是「构建时没写进版本号」的兜底。
"""

from __future__ import annotations

import os
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile

for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, OSError, ValueError):
        pass

HERE = pathlib.Path(__file__).resolve().parent
SCRIPT = pathlib.Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else HERE / "stage_assets.py"
sys.path.insert(0, str(HERE))
# fixture 的包名和校验脚本共用同一个来源（android/app/build.gradle.kts），
# 否则包名一改，测试会「因为 fixture 还写老包名而失败」，指错方向。
from stage_assets import expected_android_package  # noqa: E402

# fixture 与真实构建配置必须同源。读不到 applicationId 说明仓库结构变了，
# 这时任何「包名不符」的失败都不可信，先在这里叫停。
_DETECTED_PACKAGE = expected_android_package()
if not _DETECTED_PACKAGE:
    print("读不到 android/app/build.gradle.kts 的 applicationId，无法构造 APK fixture")
    raise SystemExit(2)
ANDROID_PACKAGE = _DETECTED_PACKAGE


def first_line(text: str) -> str:
    """取第一行非空输出。子进程可能一个字都没写（自己先崩了），不能直接下标 [0]。"""
    for line in (text or "").splitlines():
        if line.strip():
            return line.strip()[:140]
    return "（无输出）"

VERSION = "1.0.0"
BUILD = "1000000"
TAG = "v" + VERSION
BIG = b"\0" * (6 * 1024 * 1024)
FAILURES = 0


def check(name: str, ok: bool, detail: str = "") -> None:
    global FAILURES
    if not ok:
        FAILURES += 1
    print("  [%s] %s%s" % ("PASS" if ok else "FAIL", name, ("：" + detail) if detail else ""))


def make_ipa(path: pathlib.Path, version: str) -> None:
    info = {
        "CFBundleIdentifier": "com.local.STV",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "CFBundleShortVersionString": version,
        "CFBundleVersion": BUILD,
    }
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("Payload/STV.app/Info.plist", plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
        archive.writestr("Payload/STV.app/STV", b"\xcf\xfa\xed\xfe" + b"\0" * 1024)


def make_windows(path: pathlib.Path, drop: str = "") -> None:
    members = ["flutter_windows.dll", "libmpv-2.dll", "msvcp140.dll", "vcruntime140.dll",
               "vcruntime140_1.dll", "data/icudtl.dat", "data/app.so",
               "data/flutter_assets/AssetManifest.bin"]
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("iDuanJu/iduanju_desktop.exe", b"MZ" + b"\0" * 64)
        archive.writestr("iDuanJu/idj_core.dll", b"\0" * 64)
        for member in members:
            if member != drop:
                archive.writestr("iDuanJu/" + member, b"\0" * 64)


def make_apk_badging(path: pathlib.Path, version: str) -> None:
    path.write_text(
        "package: name='%s' versionCode='%s' versionName='%s-android'\n"
        "sdkVersion:'26'\ntargetSdkVersion:'34'\n" % (ANDROID_PACKAGE, BUILD, version),
        encoding="utf-8",
    )


def build_scenario(root: pathlib.Path, platforms: set[str], *, drop_member: str = "",
                   artifact_version: str = VERSION) -> pathlib.Path:
    dist = root / "dist"
    if "ios" in platforms:
        directory = dist / "ios"
        directory.mkdir(parents=True)
        make_ipa(directory / "STV.ipa", artifact_version)
    if "android" in platforms:
        directory = dist / "android"
        directory.mkdir(parents=True)
        (directory / "app-release.apk").write_bytes(b"PK\3\4apk")
        make_apk_badging(root / "apk-manifest.txt", artifact_version)
    for key, sub, arch in (("macos_arm64", "desktop-macos", "arm64"),
                           ("macos_intel", "desktop-macos-intel", "x86_64")):
        if key in platforms:
            directory = dist / sub
            directory.mkdir(parents=True)
            (directory / ("iDuanJu-%s-macos-%s.dmg" % (VERSION, arch))).write_bytes(BIG)
    if "windows" in platforms:
        directory = dist / "desktop-windows"
        directory.mkdir(parents=True)
        make_windows(directory / ("iDuanJu-%s-windows-x64.zip" % VERSION), drop_member)
        (directory / ("iDuanJu-%s-windows-x64-setup.exe" % VERSION)).write_bytes(b"MZ" + BIG)
    return dist


def run(root: pathlib.Path, *, tag: str = TAG, version: str = VERSION) -> tuple:
    env_file = root / "gh-env.txt"
    env_file.write_text("", encoding="utf-8")
    argv = [sys.executable, str(SCRIPT), "--dist", "dist", "--tag", tag, "--version", version,
            "--notes", "release-notes.md", "--badging", "apk-manifest.txt",
            "--github-env", str(env_file), "--build-sha", "deadbeef",
            "--run-url", "https://example/run"]
    # 子进程被检脚本已强制 UTF-8 输出，这里必须显式按 UTF-8 解码：
    # text=True 会用本地代码页（Windows 上 cp936 / cp1252），中文提示会变乱码。
    proc = subprocess.run(argv, cwd=str(root), capture_output=True, text=True,
                          encoding="utf-8", errors="replace")
    notes_path = root / "release-notes.md"
    release_dir = root / "dist" / "release"
    staged = sorted(item.name for item in release_dir.iterdir()) if release_dir.is_dir() else []
    return (proc, staged, notes_path.read_text(encoding="utf-8") if notes_path.is_file() else "",
            env_file.read_text(encoding="utf-8"))


CASES = [
    ("全平台", {"ios", "android", "macos_arm64", "macos_intel", "windows"}, 0),
    ("只 Windows", {"windows"}, 0),
    ("只 Android", {"android"}, 0),
    ("iOS + macOS arm64", {"ios", "macos_arm64"}, 0),
    ("只 macOS arm64", {"macos_arm64"}, 0),
    ("一个平台都没有", set(), 1),
]

for label, platforms, expected_exit in CASES:
    root = pathlib.Path(tempfile.mkdtemp(prefix="stage-"))
    try:
        build_scenario(root, platforms)
        proc, staged, notes, gh_env = run(root)
        print("== %s ==" % label)
        check("退出码 %d（期望 %d）" % (proc.returncode, expected_exit),
              proc.returncode == expected_exit,
              first_line(proc.stderr or proc.stdout) if proc.returncode else "")
        if expected_exit != 0:
            print("    原因：%s" % first_line(proc.stderr or proc.stdout))
            continue
        check("SHA256SUMS.txt 已生成", "SHA256SUMS.txt" in staged)
        check("发布说明非空且带版本", "i短剧" in notes and notes.startswith("i短剧"))
        wanted = {
            "ios": "- **iOS**", "android": "- **Android**",
            "macos_arm64": "Apple Silicon", "macos_intel": "macOS (Intel)",
            "windows": "windows-x64-setup.exe",
        }
        for key, needle in wanted.items():
            check("说明里%s%s 段" % ("有" if key in platforms else "没有", key),
                  (needle in notes) == (key in platforms))
        check("说明不含未构建平台的安装包名",
              all(needle not in notes for key, needle in wanted.items() if key not in platforms))
        check("GITHUB_ENV 写入标签与标题",
              "RELEASE_TAG=" + TAG in gh_env and "RELEASE_TITLE=" in gh_env)
        # Windows 一个平台出两个包（便携 ZIP + 安装器），其余平台各一个。
        expected_packages = len(platforms) + (1 if "windows" in platforms else 0)
        check("只汇总本次构建的平台（%d 个包）" % expected_packages,
              len([name for name in staged if name != "SHA256SUMS.txt"]) == expected_packages)
    finally:
        shutil.rmtree(root, ignore_errors=True)

print("== 负例 ==")
NEGATIVE = [
    ("Windows ZIP 缺 data/app.so", {"windows"}, {"drop_member": "data/app.so"}),
    ("标签以 -android 结尾", {"ios"}, {"tag": TAG + "-android"}),
    ("标签格式非法", {"ios"}, {"tag": "release-1.0"}),
    ("包内版本与发布版本不一致", {"ios"}, {"artifact_version": "1.0.1"}),
]
for label, platforms, options in NEGATIVE:
    root = pathlib.Path(tempfile.mkdtemp(prefix="stage-neg-"))
    try:
        build_scenario(root, platforms, **{k: v for k, v in options.items()
                                            if k in ("drop_member", "artifact_version")})
        proc, _, _, _ = run(root, **{k: v for k, v in options.items() if k == "tag"})
        check("%s → 退出码 1" % label, proc.returncode == 1,
              first_line(proc.stderr or proc.stdout) if proc.returncode else "居然成功了")
    finally:
        shutil.rmtree(root, ignore_errors=True)

print("\n检查完成，失败 %d" % FAILURES)
sys.exit(1 if FAILURES else 0)
