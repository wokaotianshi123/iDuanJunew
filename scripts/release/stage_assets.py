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
import os
import pathlib
import plistlib
import re
import sys
import zipfile

# Windows runner 的 stdout 是本地代码页，中文提示会直接抛 UnicodeEncodeError。
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, OSError, ValueError):
        pass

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
    "windows_zip": "- **Windows (x64 便携版)**：下载 `.zip` 解压后直接双击 `iduanju_desktop.exe` 运行"
                   "（绿色便携包，内置 Rust 核心 `idj_core.dll` 与 `libmpv`）。",
}

# 发布标题里出现的中文平台名
TITLE_NAMES = {
    "ios": "iOS",
    "android": "Android",
    "macos_arm64": "macOS",
    "macos_intel": "macOS Intel",
    "windows": "Windows",
}

WINDOWS_REQUIRED_MEMBERS = (
    "flutter_windows.dll",
    "libmpv-2.dll",
    "msvcp140.dll",
    "vcruntime140.dll",
    "vcruntime140_1.dll",
    "data/icudtl.dat",
    "data/app.so",
    "data/flutter_assets/AssetManifest.bin",
)


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)


def only_one(matches: list[pathlib.Path], what: str) -> pathlib.Path:
    if len(matches) != 1:
        fail(f"{what}：期望正好 1 个，实际 {matches}")
    return matches[0]


def verify_ios(directory: pathlib.Path, expect_version: str = "") -> dict:
    ipa = only_one(sorted(directory.glob("*.ipa")), "iOS IPA")
    with zipfile.ZipFile(ipa) as archive:
        if archive.testzip() is not None:
            fail(f"IPA 损坏：{ipa.name}")
        info = plistlib.loads(archive.read("Payload/STV.app/Info.plist"))
        if info["CFBundleIdentifier"] != "com.local.STV":
            fail(f"IPA bundle identifier 不是 com.local.STV：{info['CFBundleIdentifier']}")
        if "iPhoneOS" not in info["CFBundleSupportedPlatforms"]:
            fail(f"IPA 不是 iPhoneOS 产物：{info['CFBundleSupportedPlatforms']}")
        if archive.getinfo("Payload/STV.app/STV").file_size <= 0:
            fail("IPA 里的 STV 可执行文件是空的")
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
    build = (root or pathlib.Path(__file__).resolve().parent.parent.parent) / "android/app/build.gradle.kts"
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
    win_zip = only_one(sorted(directory.glob("*.zip")), "Windows 便携 ZIP")
    with zipfile.ZipFile(win_zip) as archive:
        if archive.testzip() is not None:
            fail(f"Windows ZIP 损坏：{win_zip.name}")
        names = archive.namelist()
        for required in ("iduanju_desktop.exe", "idj_core.dll"):
            if not any(name.endswith(required) for name in names):
                fail(f"Windows ZIP 缺 {required}")
        for required in WINDOWS_REQUIRED_MEMBERS:
            if not any(name.endswith("/" + required) for name in names):
                fail(f"Windows ZIP 缺 {required}")
    win_exe = only_one(sorted(directory.glob("*-setup.exe")), "Windows 安装包 EXE")
    if win_exe.stat().st_size <= 5 * 1024 * 1024:
        fail(f"安装包体积异常（{win_exe.stat().st_size} 字节）：{win_exe.name}")
    with win_exe.open("rb") as handle:
        if handle.read(2) != b"MZ":
            fail(f"安装包不是 PE 文件：{win_exe.name}")
    print(f"Windows: {win_zip.name} + {win_exe.name}")
    return {"files": [win_exe, win_zip], "zip": win_zip}


def tag_suffix(pushed_tag: str) -> str:
    match = re.match(r"^v\d+(?:\.\d+)*(?:b\d+)?-([a-zA-Z0-9][a-zA-Z0-9._-]*)$", pushed_tag)
    return match.group(1) if match else ""


def build_notes(pushed_tag: str, built: dict, version_label: str, build_sha: str,
                run_url: str, notes_src: pathlib.Path | None) -> str:
    detail = {}
    for key in ("ios", "android"):
        if key in built:
            detail.update(built[key])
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
        lines.append(INSTALL_LINES["windows_zip"].format(**detail))

    footer = (
        "\n请选择 Assets 中的对应平台安装包（IPA / APK / DMG / EXE / ZIP），不要下载 Source code。SHA-256 见附件。\n"
        f"构建源码：{build_sha}\n自动构建：{run_url}\n"
    )

    body = notes_src.read_text(encoding="utf-8") if notes_src and notes_src.is_file() else ""
    if body:
        return body + "\n---\n" + "\n".join(lines) + "\n" + footer, title
    return title + "\n\n" + "\n".join(lines) + "\n" + footer, title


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
    args = parser.parse_args()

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
