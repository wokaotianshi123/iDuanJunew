#!/usr/bin/env python3
"""`stage_assets.py` 的自检：合成各平台产物，验证「只构建了某几个平台」的发布路径。

    python3 scripts/release/test_stage_assets.py

覆盖：全平台 / 单选某个平台 / 两平台组合 / 一个都没有 / 产物缺文件 / 标签非法 /
包内版本与本次发布版本不一致。最后一个特别重要——它是「构建时没写进版本号」的兜底。
"""

from __future__ import annotations

import pathlib
import plistlib
import re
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
# fixture 的包名/应用名/exe 名和校验脚本共用同一个来源（build.gradle.kts、project.yml、
# CMakeLists.txt、Cargo.toml），否则配置一改，测试会「因为 fixture 还写老名字而失败」，指错方向。
import stage_assets as sa  # noqa: E402
from stage_assets import (  # noqa: E402
    BUNDLE_MANIFEST_NAME,
    _manifest_entries,
    expected_android_package,
    expected_ios_app,
    expected_windows_binaries,
    expected_windows_members,
    is_crt_runtime,
    write_bundle_manifest,
)
# fixture 与真实构建配置必须同源。任一处读不到，说明仓库结构变了，
# 这时任何「名字不符」的失败都不可信，先在这里叫停。
_DETECTED_PACKAGE = expected_android_package()
if not _DETECTED_PACKAGE:
    print("读不到 android/app/build.gradle.kts 的 applicationId，无法构造 APK fixture")
    raise SystemExit(2)
ANDROID_PACKAGE = _DETECTED_PACKAGE

IOS_APP, IOS_BUNDLE_ID = expected_ios_app()
if not IOS_APP or not IOS_BUNDLE_ID:
    print("读不到 project.yml 里 iOS application target 的 PRODUCT_BUNDLE_IDENTIFIER，"
          "无法构造 IPA fixture")
    raise SystemExit(2)

WIN_EXE, WIN_DLL = expected_windows_binaries()
if not WIN_EXE or not WIN_DLL:
    print("读不到 Windows 可执行名（CMakeLists.txt BINARY_NAME）或 Rust DLL 名（Cargo.toml），"
          "无法构造 Windows ZIP fixture")
    raise SystemExit(2)

# ZIP 成员也从 CMake install 解析，fixture 不再手抄一份清单。
WIN_MEMBERS, WIN_PREFIXES = expected_windows_members()
if not WIN_MEMBERS or not WIN_PREFIXES:
    print("从 desktop/windows/CMakeLists.txt 解析不出 install 成员，无法构造 Windows ZIP fixture")
    raise SystemExit(2)
# 目录族展开成可写进 fixture 的具体文件（金丝雀放在其中）。
WIN_DIR_MEMBERS = [prefix + "AssetManifest.bin" for prefix in sorted(WIN_PREFIXES)]

# MSVC 运行时不在解析出的成员里（名字由构建机工具链决定），但校验要求
# msvcp/vcruntime 两个家族必须存在。fixture 用一组典型名字代表构建产物。
WIN_CRT_DLLS = ("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll")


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


def make_ipa(path: pathlib.Path, version: str, bundle_id: str = "") -> None:
    info = {
        "CFBundleIdentifier": bundle_id or IOS_BUNDLE_ID,
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "CFBundleShortVersionString": version,
        "CFBundleVersion": BUILD,
    }
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr(f"Payload/{IOS_APP}.app/Info.plist",
                         plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
        archive.writestr(f"Payload/{IOS_APP}.app/{IOS_APP}", b"\xcf\xfa\xed\xfe" + b"\0" * 1024)


def make_windows(path: pathlib.Path, drop: str = "", exe_name: str = "",
                 extra_dlls: tuple = (), omit_manifest: bool = False,
                 manifest_extra: tuple = (), crt_dlls: tuple | None = None,
                 crt_in_manifest: bool = True, top_dir: str = "iDuanJu",
                 bare_manifest_name: str = "") -> None:
    # 成员表来自 CMake install 解析（WIN_MEMBERS / WIN_DIR_MEMBERS），
    # 只有 exe 名可被 exe_name 覆盖，用来测「名字不符要拦下」。
    members = sorted(m for m in WIN_MEMBERS if m not in (WIN_EXE, WIN_DLL))
    prefix = (top_dir + "/") if top_dir else ""
    written = [prefix + (exe_name or WIN_EXE), prefix + WIN_DLL]
    written += [prefix + m for m in members if m != drop]
    written += [prefix + m for m in WIN_DIR_MEMBERS if m != drop]
    # CRT 运行时：默认带典型名字；crt_dlls 可整体替换（测「整个家族缺失」），
    # extra_dlls 只追加（测工具链换版后的新名字）。
    crt_names = tuple(WIN_CRT_DLLS if crt_dlls is None else crt_dlls)
    written += [prefix + d for d in (crt_names + tuple(extra_dlls))]
    written = sorted(set(written))
    # 构建期清单（build_windows.ps1 会生成）：默认与包内实际文件一致，
    # 这样发布校验的「清单 vs 实包」一项才有意义。
    if not omit_manifest:
        entries = [w[len(prefix):] for w in written]
        if not crt_in_manifest:
            # 模拟「构建脚本在拷 MSVC 运行时之前就生成了清单」。
            entries = [e for e in entries if not is_crt_runtime(e)]
        entries += list(manifest_extra)
        # bare_manifest_name 用来测「清单里的裸名不能命中子目录同名文件」。
        if bare_manifest_name:
            entries.append(bare_manifest_name)
        written.append(prefix + BUNDLE_MANIFEST_NAME)
        body = ("# 合成 fixture\n" + "\n".join(sorted(set(entries))) + "\n").encode()
    else:
        body = b""
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        for item in written:
            if item.endswith(BUNDLE_MANIFEST_NAME):
                archive.writestr(item, body)
            else:
                archive.writestr(item, b"\0" * 64)


def make_apk_badging(path: pathlib.Path, version: str) -> None:
    path.write_text(
        "package: name='%s' versionCode='%s' versionName='%s-android'\n"
        "sdkVersion:'26'\ntargetSdkVersion:'34'\n" % (ANDROID_PACKAGE, BUILD, version),
        encoding="utf-8",
    )


def build_scenario(root: pathlib.Path, platforms: set[str], *, drop_member: str = "",
                   artifact_version: str = VERSION, bad_bundle_id: str = "",
                   wrong_exe: str = "", extra_dlls: tuple = (),
                   omit_manifest: bool = False, manifest_extra: tuple = (),
                   crt_dlls: tuple | None = None,
                   crt_in_manifest: bool = True, top_dir: str = "iDuanJu",
                   bare_manifest_name: str = "") -> pathlib.Path:
    dist = root / "dist"
    if "ios" in platforms:
        directory = dist / "ios"
        directory.mkdir(parents=True)
        make_ipa(directory / "STV.ipa", artifact_version, bad_bundle_id)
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
        make_windows(directory / ("iDuanJu-%s-windows-x64.zip" % VERSION), drop_member,
                     wrong_exe, extra_dlls, omit_manifest, manifest_extra,
                     crt_dlls, crt_in_manifest, top_dir, bare_manifest_name)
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
        # 说明里的 Windows 便携版文案必须点名真实的 exe/dll（来自构建配置），
        # 而不是空的反引号或写死的旧名字。
        if "windows" in platforms:
            _zip_line = next((l for l in notes.splitlines() if "便携版" in l), "")
            check("说明里的便携版 exe 名与构建配置一致",
                  f"`{WIN_EXE}`" in notes and f"`{WIN_DLL}`" in notes, _zip_line[:140])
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
    # 下面两条锁的是「期望值真的来自构建配置」：fixture 里写一个别的名字，
    # 校验必须报错。若有人把 expected_* 退回硬编码，这两条会变绿并暴露它。
    ("IPA bundle id 与 project.yml 不符", {"ios"},
     {"bad_bundle_id": "com.example.wrong"}),
    ("Windows ZIP 的 exe 名与 CMake BINARY_NAME 不符", {"windows"},
     {"wrong_exe": "some_other_app.exe"}),
    # 「目录在、内容没拷」是真实故障模式：只查目录会放过它，金丝雀必须拦下。
    ("Windows ZIP 有 flutter_assets 目录但缺金丝雀文件", {"windows"},
     {"drop_member": "data/flutter_assets/AssetManifest.bin"}),
    # ---- MSVC 运行时：两条互补校验各自的负例 ----
    # 整个 vcruntime 家族都不在包里 → 家族正则拦下。名字随工具链变，所以这里
    # 用「家族为空」而不是「少了某个具体名字」来表达。
    ("Windows ZIP 缺整个 vcruntime 家族", {"windows"},
     {"crt_dlls": ("msvcp140.dll",)}),
    ("Windows ZIP 缺整个 msvcp 家族", {"windows"},
     {"crt_dlls": ("vcruntime140.dll", "vcruntime140_1.dll")}),
    # 包里 CRT 齐全但清单没记 → 说明清单在拷 CRT 之前就生成了，仍要拦。
    ("构建期清单里没有 CRT 记录", {"windows"},
     {"crt_in_manifest": False}),
    # 清单说有的文件包里没有 → 台账与实包不符。
    ("构建期清单记录了包里不存在的文件", {"windows"},
     {"manifest_extra": ("msvcp999.dll",)}),
    # 便携 ZIP 里根本没有清单 → 无法核对，必须拦（构建脚本没接 --write-bundle-manifest）。
    ("Windows ZIP 缺 BUNDLE-MANIFEST.txt", {"windows"},
     {"omit_manifest": True}),
    # 清单里的裸名不得命中子目录里的同名文件。旧的后缀匹配会让清单中的
    # "app.so" 被 data/app.so 满足——那是一条假的通过。
    ("清单里的裸名 app.so 不能被子目录 data/app.so 满足", {"windows"},
     {"bare_manifest_name": "app.so"}),
]
# ZIP 里不带顶层目录时校验仍要能过（历史上 Compress-Archive 的形态变过）。
POSITIVE_EXTRA = [
    ("Windows ZIP 无顶层目录", {"windows"}, {"top_dir": ""}),
]
# fixture 造产物时可接受的键；其余（如 tag）只传给被检脚本。
_FIXTURE_KEYS = ("drop_member", "artifact_version", "bad_bundle_id", "wrong_exe",
                 "extra_dlls", "omit_manifest", "manifest_extra", "crt_dlls",
                 "crt_in_manifest", "top_dir", "bare_manifest_name")
for label, platforms, options in NEGATIVE:
    root = pathlib.Path(tempfile.mkdtemp(prefix="stage-neg-"))
    try:
        build_scenario(root, platforms, **{k: v for k, v in options.items() if k in _FIXTURE_KEYS})
        proc, _, _, _ = run(root, **{k: v for k, v in options.items() if k == "tag"})
        check("%s → 退出码 1" % label, proc.returncode == 1,
              first_line(proc.stderr or proc.stdout) if proc.returncode else "居然成功了")
    finally:
        shutil.rmtree(root, ignore_errors=True)

for label, platforms, options in POSITIVE_EXTRA:
    root = pathlib.Path(tempfile.mkdtemp(prefix="stage-pos-"))
    try:
        build_scenario(root, platforms, **{k: v for k, v in options.items() if k in _FIXTURE_KEYS})
        proc, _, _, _ = run(root)
        check("%s → 退出码 0" % label, proc.returncode == 0,
              first_line(proc.stderr or proc.stdout) if proc.returncode else "")
    finally:
        shutil.rmtree(root, ignore_errors=True)

print("== 覆盖等价性 ==")
# 换掉手抄清单时最容易出的错是「悄悄少校验了几项」。这里把旧清单的 8 项逐条
# 钉住，但**覆盖它的机制可以换**：精确名 / 目录前缀+金丝雀 / CRT 家族正则+清单。
# 少任何一项都要人工确认是「真的不该再查」，而不是漏了。
_LEGACY_MEMBERS = (
    "flutter_windows.dll", "libmpv-2.dll", "data/icudtl.dat", "data/app.so",
    "data/flutter_assets/AssetManifest.bin",
)
# MSVC 运行时的文件名由构建机的工具链决定，源码里没有，所以不能当精确成员钉。
# 它们改由两条互补校验覆盖：家族正则（名字漂移也能识别）+ 构建期清单（确认真的拷了）。
_LEGACY_CRT_MEMBERS = ("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll")
_got_members, _got_prefixes = expected_windows_members()
for _legacy in _LEGACY_MEMBERS:
    _covered = _legacy in _got_members or any(_legacy.startswith(p) for p in _got_prefixes)
    check(f"旧清单 {_legacy} 仍在校验范围内", _covered,
          "" if _covered else "解析结果与旧清单出现缺口，需人工确认")
for _legacy in _LEGACY_CRT_MEMBERS:
    # 机制一：家族正则必须认得这个名字（verify_windows 用它判断「缺了哪一家」）。
    if not is_crt_runtime(_legacy):
        check(f"旧清单 {_legacy} 仍在校验范围内", False,
              "WINDOWS_CRT_PATTERNS 认不出这个 CRT 名，CRT 家族校验会漏检")
        continue
    # 机制二：这种名字出现在构建期清单里时，必须被原样记下来（清单里没有任何
    # CRT 记录就会被 verify_windows 判失败）。真跑一遍 write_bundle_manifest 来验。
    _manifest_dir = pathlib.Path(tempfile.mkdtemp(prefix="stage-crt-"))
    try:
        (_manifest_dir / "app.exe").write_bytes(b"MZ")
        (_manifest_dir / _legacy).write_bytes(b"MZ")
        write_bundle_manifest(_manifest_dir)
        _manifest_lines = (_manifest_dir / BUNDLE_MANIFEST_NAME).read_text(
            encoding="utf-8").splitlines()
        _recorded = {line.strip() for line in _manifest_lines if not line.startswith("#")}
        _covered = _legacy in _recorded and is_crt_runtime(_legacy)
        check(f"旧清单 {_legacy} 仍在校验范围内", _covered,
              "" if _covered else "CRT 家族正则与构建期清单都没有覆盖它，MSVC 运行时会漏检")
    finally:
        shutil.rmtree(_manifest_dir, ignore_errors=True)


print("== 构建配置解析 ==")
# 这一段锁的是「期望值来自构建配置，不是写死在脚本里」。
# 造一棵临时仓库，把 applicationId / target 名 / bundle id / BINARY_NAME / Rust lib 名
# 全改掉，解析必须跟着走。若哪天有人把字面量写回 stage_assets.py，这里立刻变红——
# 而上面的场景测试做不到这一点（场景测试的 fixture 也用解析值，两边一起错就看不见）。
FAKE = pathlib.Path(tempfile.mkdtemp(prefix="stage-conf-"))
try:
    (FAKE / "project.yml").write_text(
        "name: Renamed\n"
        "targets:\n"
        "  RenamedApp:\n"
        "    type: application\n"
        "    platform: iOS\n"
        "    settings:\n"
        "      PRODUCT_BUNDLE_IDENTIFIER: org.renamed.app\n"
        "  RenamedAppTests:\n"
        "    type: bundle.unit-test\n"
        "    settings:\n"
        "      PRODUCT_BUNDLE_IDENTIFIER: org.renamed.app.tests\n",
        encoding="utf-8",
    )
    (FAKE / "android/app").mkdir(parents=True)
    (FAKE / "android/app/build.gradle.kts").write_text(
        '    applicationId = "org.renamed.app"\n', encoding="utf-8")
    (FAKE / "desktop/windows").mkdir(parents=True)
    (FAKE / "desktop/windows/CMakeLists.txt").write_text(
        'set(BINARY_NAME "renamed_app")\n', encoding="utf-8")
    (FAKE / "desktop/rust").mkdir(parents=True)
    (FAKE / "desktop/rust/Cargo.toml").write_text(
        '[package]\nname = "renamed_core"\n\n[lib]\nname = "renamed_core"\n'
        'crate-type = ["cdylib"]\n\n[dependencies]\nserde = "1"\n',
        encoding="utf-8")

    _saved_root = sa.REPO_ROOT
    sa.REPO_ROOT = FAKE
    try:
        check("iOS 应用名跟随 project.yml 的 target 名",
              sa.expected_ios_app()[0] == "RenamedApp", str(sa.expected_ios_app()))
        check("iOS bundle id 跟随 PRODUCT_BUNDLE_IDENTIFIER",
              sa.expected_ios_app()[1] == "org.renamed.app", str(sa.expected_ios_app()))
        check("Android 包名跟随 applicationId",
              sa.expected_android_package() == "org.renamed.app",
              sa.expected_android_package())
        check("Windows exe 名跟随 CMake BINARY_NAME",
              sa.expected_windows_binaries()[0] == "renamed_app.exe",
              str(sa.expected_windows_binaries()))
        check("Windows DLL 名跟随 Cargo [lib] name（不是 package name）",
              sa.expected_windows_binaries()[1] == "renamed_core.dll",
              str(sa.expected_windows_binaries()))
        # 成员表必须跟着 CMake 的 install 指令走：换 target 名、换文件名、换
        # DESTINATION（包根 vs data/ 层），解析结果都要跟着变。
        (FAKE / "desktop/windows").mkdir(parents=True, exist_ok=True)
        (FAKE / "desktop/windows/flutter").mkdir(parents=True, exist_ok=True)
        (FAKE / "desktop/windows/flutter/CMakeLists.txt").write_text(
            'set(FLUTTER_LIBRARY "${EPHEMERAL_DIR}/renamed_flutter.dll")\n'
            'set(FLUTTER_LIBRARY ${FLUTTER_LIBRARY} PARENT_SCOPE)\n'
            'set(FLUTTER_ICU_DATA_FILE "${EPHEMERAL_DIR}/renamed_icu.dat" PARENT_SCOPE)\n'
            'set(AOT_LIBRARY "${PROJECT_DIR}/build/windows/renamed_aot.so" PARENT_SCOPE)\n',
            encoding="utf-8")
        (FAKE / "desktop/windows/CMakeLists.txt").write_text(
            'set(BINARY_NAME "renamed_app")\n'
            'set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")\n'
            'set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")\n'
            'set(FLUTTER_ASSET_DIR_NAME "flutter_assets")\n'
            'install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}")\n'
            'install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}")\n'
            'install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}")\n'
            'install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"\n'
            '  CONFIGURATIONS Profile;Release)\n'
            'install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"\n'
            '  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}")\n',
            encoding="utf-8")

        _members, _prefixes = sa.expected_windows_members()
        check("Windows 成员跟随 install(TARGETS) 的 target 名",
              "renamed_app.exe" in _members, str(sorted(_members)))
        check("成员跟随 flutter/CMakeLists.txt 的 PARENT_SCOPE 变量（覆盖自引用那条）",
              "renamed_flutter.dll" in _members, str(sorted(_members)))
        check("DESTINATION 落到 data/ 的成员带 data 前缀",
              {"data/renamed_icu.dat", "data/renamed_aot.so"} <= _members,
              str(sorted(_members)))
        check("install(DIRECTORY) 收成目录前缀而不是成员",
              _prefixes == {"data/flutter_assets/"}, str(sorted(_prefixes)))
    finally:
        sa.REPO_ROOT = _saved_root
finally:
    shutil.rmtree(FAKE, ignore_errors=True)

print("== --print-windows-members 契约 ==")
# build_windows.ps1 靠这个输出取代自己手抄的清单，所以输出格式是被依赖的契约：
#   - 一行一个成员，目录族以 "/" 结尾
#   - 含金丝雀（否则「目录在、内容没拷」在构建期漏掉）
#   - 解析失败必须退出码 1，而不是吐出 4 个常量 DLL 装作正常


def run_members(cwd: pathlib.Path, *extra: str, script: pathlib.Path | None = None) -> tuple[int, str, str]:
    """跑 `--print-windows-members`。`script` 必须显式给，才能跑临时仓库里的副本——
    只改 cwd 不会改变执行哪个文件，那样测的仍是真实仓库。"""
    proc = subprocess.run([sys.executable, str(script or SCRIPT), "--print-windows-members", *extra],
                          cwd=str(cwd), capture_output=True, text=True,
                          encoding="utf-8", errors="replace")
    return proc.returncode, proc.stdout, proc.stderr


_code, _out, _err = run_members(HERE.parent.parent)
_lines = [l for l in _out.splitlines() if l.strip()]
check("真实仓库里退出码 0", _code == 0, _err.strip()[:140])
check("输出里每一行都是成员（没有 FAIL 混进来）",
      all(not l.startswith("FAIL") for l in _lines), str(_lines[:3]))
check("输出含 exe", WIN_EXE in _lines, str(_lines))
check("输出含 Rust DLL", WIN_DLL in _lines, str(_lines))
check("输出含金丝雀 AssetManifest.bin", any("AssetManifest.bin" in l for l in _lines))
check("目录族以 / 结尾（便于调用方区分文件与目录）",
      any(l.endswith("/") for l in _lines), str(_lines))
check("pip 式文件行不带尾斜杠",
      all(not l.endswith("/") for l in _lines if "AssetManifest" in l))

# 解析失败路径：造一个没有 install(...) 的 CMakeLists.txt。
_BROKEN = pathlib.Path(tempfile.mkdtemp(prefix="stage-broken-"))
try:
    (_BROKEN / "scripts/release").mkdir(parents=True)
    shutil.copy(SCRIPT, _BROKEN / "scripts/release/stage_assets.py")
    (_BROKEN / "desktop/windows").mkdir(parents=True)
    (_BROKEN / "desktop/windows/CMakeLists.txt").write_text(
        "# 故意没有任何 install(...)\n", encoding="utf-8")
    _code, _out, _err = run_members(_BROKEN, script=_BROKEN / "scripts/release/stage_assets.py")
    check("解析不出 install 成员时退出码 1", _code == 1, f"exit={_code} out={_out[:80]!r}")
    check("失败时不往 stdout 吐半份清单",
          "libmpv-2.dll" not in _out, _out[:120])
    check("失败信息说明会漏检哪些项",
          "flutter_windows.dll" in _err or "install" in _err, _err.strip()[:120])
    _code, _out, _err = run_members(_BROKEN, "--json",
                                   script=_BROKEN / "scripts/release/stage_assets.py")
    check("--json 失败时输出 ok=false",
          _code == 1 and '"ok": false' in _out, _out[:120])
finally:
    shutil.rmtree(_BROKEN, ignore_errors=True)

_code, _out, _err = run_members(HERE.parent.parent, "--json")
check("--json 成功时带 ok=true 与 unresolved 说明",
      _code == 0 and '"ok": true' in _out and "unresolved" in _out, _out[:120])


print("== --write-bundle-manifest 契约 ==")
# build_windows.ps1 在打包前调这个，把「包里实际有什么」固化成台账；发布环节
# verify_windows 按台账逐项核对。所以这里锁三件事：
#   1) 清单只记真实存在的文件（相对路径、正斜杠、不含自己）；
#   2) 目录根部缺 CRT 家族时退出码 1——构建期就拦住，而不是等发布；
#   3) 子目录里的同名 DLL 不算数（便携包只去根层找 msvcp/vcruntime）。


def run_manifest(release_dir: pathlib.Path, *extra: str) -> tuple[int, str, str]:
    proc = subprocess.run(
        [sys.executable, str(SCRIPT), "--write-bundle-manifest", str(release_dir), *extra],
        capture_output=True, text=True, encoding="utf-8", errors="replace")
    return proc.returncode, proc.stdout, proc.stderr


_MAN = pathlib.Path(tempfile.mkdtemp(prefix="stage-man-"))
try:
    (_MAN / "data/flutter_assets").mkdir(parents=True)
    (_MAN / "iduanju_desktop.exe").write_bytes(b"MZ")
    (_MAN / "flutter_windows.dll").write_bytes(b"MZ")
    for _name in WIN_CRT_DLLS:
        (_MAN / _name).write_bytes(b"MZ")
    (_MAN / "data/flutter_assets/AssetManifest.bin").write_bytes(b"bin")

    _code, _out, _err = run_manifest(_MAN)
    check("Release 目录齐备时退出码 0", _code == 0, f"exit={_code} {_err.strip()[:120]}")
    _written = (_MAN / BUNDLE_MANIFEST_NAME)
    check("写出 BUNDLE-MANIFEST.txt", _written.is_file())
    check("清单带 BOM（Windows PowerShell 5.1 才不会把中文注释读成乱码）",
          _written.read_bytes().startswith(b"\xef\xbb\xbf"))
    _entries = _manifest_entries(_written.read_text(encoding="utf-8-sig"))
    check("清单只记真实文件", _entries == {
        "iduanju_desktop.exe", "flutter_windows.dll",
        "data/flutter_assets/AssetManifest.bin", *WIN_CRT_DLLS}, str(sorted(_entries)))
    check("清单不把自己写进去", BUNDLE_MANIFEST_NAME not in _entries)
    check("路径是正斜杠相对路径（跨机器可比对）",
          "data/flutter_assets/AssetManifest.bin" in _entries
          and not any("\\" in e or e.startswith("./") for e in _entries), str(sorted(_entries))[:140])

    # 幂等：再写一次，内容和项数都不变（否则每次构建都产生 diff 噪音）。
    _before = _written.read_bytes()
    run_manifest(_MAN)
    check("重复写入结果不变", _written.read_bytes() == _before)

    # 负例一：根层缺 vcruntime 家族。注意 vcruntime140_1.dll 也匹配 ^vcruntime\d+，
    # 只藏一个不算「家族缺失」，必须整个家族都藏起来才触发校验。
    _moved: list[tuple[pathlib.Path, pathlib.Path]] = []
    for _name in WIN_CRT_DLLS:
        if re.match(r"^vcruntime\d+", _name, re.IGNORECASE):
            _from = _MAN / _name
            _to = _MAN / (_name + ".bak")
            _from.rename(_to)
            _moved.append((_from, _to))
    try:
        check("负例真的藏掉了 vcruntime 家族", len(_moved) >= 1, str(_moved))
        _code, _out, _err = run_manifest(_MAN)
        check("根层缺 vcruntime 家族时退出码 1", _code == 1, f"exit={_code} {_out[:100]}")
        check("缺 CRT 时报错点名家族与后果",
              "vcruntime" in _err and ("VC++" in _err or "启动失败" in _err), _err.strip()[:160])
        _code, _out, _err = run_manifest(_MAN, "--json")
        check("缺 CRT 时 --json 输出 ok=false",
              _code == 1 and '"ok": false' in _out, _out[:120])
    finally:
        for _from, _to in _moved:
            _to.rename(_from)

    # 负例二：CRT 只在子目录里——便携包根层找不到，Qualified as 缺失。
    _nested = pathlib.Path(tempfile.mkdtemp(prefix="stage-man-nested-"))
    try:
        (_nested / "sub").mkdir()
        (_nested / "iduanju_desktop.exe").write_bytes(b"MZ")
        for _name in WIN_CRT_DLLS:
            (_nested / "sub" / _name).write_bytes(b"MZ")
        _code, _out, _err = run_manifest(_nested)
        check("CRT 只在子目录时退出码 1（包根层找不到）", _code == 1, f"exit={_code} {_out[:100]}")
    finally:
        shutil.rmtree(_nested, ignore_errors=True)

    # 负例三：目录不存在——不能让构建脚本以为「清单写好了」。
    _code, _out, _err = run_manifest(_MAN / "does-not-exist")
    check("Release 目录不存在时退出码 1", _code == 1, f"exit={_code} {_out[:100]}")
finally:
    shutil.rmtree(_MAN, ignore_errors=True)


print("== 插件 DLL 推导 ==")
# libmpv-2.dll 及 6 个 ANGLE DLL 不再手抄，而是从插件包自己的
# windows/CMakeLists.txt（_bundled_libraries）读。这里锁两件事：
#   1) 真实仓库能解析出这 7 个，一个不少（少 = 便携包在干净机器上黑屏）；
#   2) 解析器真的在读那份文件，不是返回常量——用合成源码验证。
_EXPECTED_PLUGIN_DLLS = {
    "libmpv-2.dll", "d3dcompiler_47.dll", "libEGL.dll", "libGLESv2.dll",
    "vk_swiftshader.dll", "vulkan-1.dll", "zlib.dll",
}
_real_dlls, _real_diag = sa.plugin_bundled_dlls()
check("解析出 7 个插件 DLL", _real_dlls == _EXPECTED_PLUGIN_DLLS, str(sorted(_real_dlls)))
check("libmpv-2.dll 已从常量改为推导",
      "libmpv-2.dll" in _real_dlls and not hasattr(sa, "WINDOWS_UNDERIVABLE_MEMBERS"),
      "仍在常量里" if hasattr(sa, "WINDOWS_UNDERIVABLE_MEMBERS") else "已推导")
check("诊断说明了来源", bool(_real_diag and "来源" in _real_diag[0]["reason"]),
      str(_real_diag))
# MSVC 运行时不再有任何硬编码名字，改由家族正则识别。
check("CRT 家族正则识别 msvcp/vcruntime",
      sa.is_crt_runtime("msvcp140.dll") and sa.is_crt_runtime("vcruntime140_1.dll")
      and not sa.is_crt_runtime("flutter_windows.dll"),
      "msvcp140/vcruntime140_1 应命中，flutter_windows 不该")
check("CRT 家族正则能跟上工具链换版（msvcp143 等）",
      sa.is_crt_runtime("msvcp143u.dll") and sa.is_crt_runtime("vcruntime143.dll"),
      "msvcp143u / vcruntime143")

# 合成一份插件源码，验证解析跟随内容而非常量。
_SYNTH = pathlib.Path(tempfile.mkdtemp(prefix="stage-plugin-"))
try:
    (_SYNTH / "scripts/release").mkdir(parents=True)
    shutil.copy(SCRIPT, _SYNTH / "scripts/release/stage_assets.py")
    (_SYNTH / "desktop").mkdir(parents=True)
    (_SYNTH / "desktop/pubspec.lock").write_text(
        "packages:\n"
        "  media_kit_libs_windows_video:\n"
        "    dependency: transitive\n"
        "    description:\n"
        "      name: media_kit_libs_windows_video\n"
        "      url: \"https://pub.dev\"\n"
        "    source: hosted\n"
        "    version: \"9.9.9\"\n"
        "sdks:\n  dart: \">=3.0.0\"\n",
        encoding="utf-8")
    # 优先命中 .plugin_symlinks（离线、最准）
    sym = _SYNTH / "desktop/windows/flutter/ephemeral/.plugin_symlinks/media_kit_libs_windows_video"
    (sym / "windows").mkdir(parents=True)
    (sym / "windows/CMakeLists.txt").write_text(
        'set(LIBMPV_SRC "${CMAKE_BINARY_DIR}/libmpv")\n'
        'set(ANGLE_SRC "${CMAKE_BINARY_DIR}/ANGLE")\n'
        'set(\n  media_kit_libs_windows_video_bundled_libraries\n'
        '  "${LIBMPV_SRC}/renamed_mpv.dll"\n'
        '  "${ANGLE_SRC}/renamed_egl.dll"\n'
        '  PARENT_SCOPE\n)\n',
        encoding="utf-8")

    _saved = sa.REPO_ROOT
    sa.REPO_ROOT = _SYNTH
    try:
        _dlls, _diag = sa.plugin_bundled_dlls()
        check("插件 DLL 跟随 _bundled_libraries 的内容",
              _dlls == {"renamed_mpv.dll", "renamed_egl.dll"}, str(sorted(_dlls)))
        check("优先读 plugin_symlinks（离线路径）",
              "plugin_symlinks" in (_diag[0]["reason"] if _diag else ""),
              str(_diag))
        # 包装名改掉 → 读不到就该报原因，而不是静默返回空集当作"没有插件 DLL"
        (_SYNTH / "desktop/pubspec.lock").write_text(
            "packages:\n  other_package:\n    version: \"1.0.0\"\n", encoding="utf-8")
        _dlls2, _diag2 = sa.plugin_bundled_dlls()
        check("依赖树里没有该包时返回空并说明原因",
              _dlls2 == set() and "没有该包" in _diag2[0]["reason"], str(_diag2))
    finally:
        sa.REPO_ROOT = _saved
finally:
    shutil.rmtree(_SYNTH, ignore_errors=True)


# 插件解析失败时发布必须拒绝放行，而不是少查 7 个 DLL 后"通过"。
# 缺 ANGLE 的表现是视频黑屏，开发机上复现不了，只能在发布环节卡。
_plug = pathlib.Path(tempfile.mkdtemp(prefix="stage-noplugin-"))
try:
    (_plug / "scripts/release").mkdir(parents=True)
    shutil.copy(SCRIPT, _plug / "scripts/release/stage_assets.py")
    (_plug / "desktop").mkdir(parents=True)
    # pubspec.lock 里没有该包 → 解析不出插件 DLL
    (_plug / "desktop/pubspec.lock").write_text("packages:\n  other:\n    version: \"1.0.0\"\n",
                                                encoding="utf-8")
    shutil.copy(HERE.parent.parent / "project.yml", _plug / "project.yml")
    for _sub in ("android/app", "desktop/windows", "desktop/rust"):
        shutil.copytree(HERE.parent.parent / _sub, _plug / _sub)
    # 造一个「成员齐全但没插件 DLL」的 ZIP
    _win = _plug / "dist/desktop-windows"
    _win.mkdir(parents=True)
    _m, _p = [], []
    (_win / "iDuanJu-1.0.0-windows-x64.zip").write_bytes(b"PK\3\4")
    with zipfile.ZipFile(_win / "iDuanJu-1.0.0-windows-x64.zip", "w") as _z:
        for _f in ("iduanju_desktop.exe", "idj_core.dll", "flutter_windows.dll",
                   "msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll",
                   "data/icudtl.dat", "data/app.so",
                   "data/flutter_assets/AssetManifest.bin"):
            _z.writestr("x/" + _f, b"\0" * 32)
    (_win / "iDuanJu-1.0.0-windows-x64-setup.exe").write_bytes(b"MZ" + b"\0" * (6 * 1024 * 1024))
    _proc = subprocess.run(
        [sys.executable, str(_plug / "scripts/release/stage_assets.py"),
         "--dist", "dist", "--tag", "v1.0.0", "--version", "1.0.0",
         "--notes", "n.md", "--badging", "apk-manifest.txt"],
        cwd=str(_plug), capture_output=True, text=True, encoding="utf-8", errors="replace")
    check("插件 DLL 解析失败时发布拒绝放行（退出码 1）", _proc.returncode == 1,
          first_line(_proc.stderr or _proc.stdout))
    check("拒绝理由点名插件包",
          "media_kit_libs_windows_video" in (_proc.stderr + _proc.stdout),
          (_proc.stderr or _proc.stdout).strip()[:140])
finally:
    shutil.rmtree(_plug, ignore_errors=True)


print("\n检查完成，失败 %d" % FAILURES)
sys.exit(1 if FAILURES else 0)
