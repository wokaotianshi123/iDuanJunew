#!/usr/bin/env python3
"""`version.py` 的自检：递增规则、构建号单调、落盘只改该改的行。

    python3 scripts/release/test_version.py
"""

from __future__ import annotations

import pathlib
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import version as v  # noqa: E402

for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, OSError, ValueError):
        pass

FAILURES = 0


def check(name: str, ok: bool, detail: str = "") -> None:
    global FAILURES
    if not ok:
        FAILURES += 1
    print("  [%s] %s%s" % ("PASS" if ok else "FAIL", name, ("：" + detail) if detail else ""))


def test_next() -> None:
    print("== 1. 递增规则 ==")
    cases = [
        ([], "1.0.0", "空仓库从 1.0.0 起"),
        (["v1.0.0"], "1.0.1", "1.0.0 → 1.0.1"),
        (["v1.0.8"], "1.0.9", "1.0.8 → 1.0.9"),
        (["v1.0.9"], "1.1.0", "补丁满 9 进次版本"),
        (["v1.1.9"], "1.2.0", "次版本满 9 继续进位"),
        (["v1.0.2", "v1.0.9", "v1.1.0"], "1.1.1", "取最大值而不是最后创建的那个"),
        (["v1.0.2", "v1.0.10"], "1.1.0", "数值比较而不是字符串比较（1.0.10 > 1.0.9）"),
        (["v1.2.0", "v1.10.0"], "1.10.1", "次版本 10 大于 2"),
        (["v1.0.21-ios", "v1.0.21-hgfix-android"], "1.0.0", "带后缀的单平台标签不占版本号"),
        (["v1.0.0", "beta-1"], "1.0.1", "非版本标签忽略"),
    ]
    for tags, expected, why in cases:
        got = v.format_version(v.next_version(tags))
        check("%-34s %s" % (why, expected), got == expected, "拿到 " + got)


def test_build_number() -> None:
    print("== 2. 构建号单调 ==")
    chain = ["1.0.0", "1.0.1", "1.0.9", "1.1.0", "1.1.9", "1.2.0", "1.9.9", "2.0.0"]
    numbers = [v.build_number(v.parse_version(item)) for item in chain]
    check("整条链严格递增", all(b > a for a, b in zip(numbers, numbers[1:])),
          " → ".join(str(n) for n in numbers))
    check("1.0.0 的构建号高于旧版 121", numbers[0] > 121, "拿到 %d" % numbers[0])
    check("构建号在 Android 上限内", numbers[-1] < 2_100_000_000, "拿到 %d" % numbers[-1])
    bad = False
    try:
        v.build_number((1, 1000, 0))
    except v.VersionError:
        bad = True
    check("次版本越界时报错而不是静默进位", bad)


def test_stamp(root: pathlib.Path) -> None:
    print("== 3. 落盘只改该改的行 ==")
    work = pathlib.Path(tempfile.mkdtemp(prefix="idj-stamp-"))
    try:
        for rel in ("project.yml", "android/app/build.gradle.kts", "desktop/pubspec.yaml"):
            target = work / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(root / rel, target)

        before = (work / "project.yml").read_text(encoding="utf-8")
        code = v.main(["--root", str(work), "stamp", "--version", "1.0.1"])
        check("stamp 返回 0", code == 0)

        project = (work / "project.yml").read_text(encoding="utf-8")
        check('project.yml MARKETING_VERSION → "1.0.1"',
              'MARKETING_VERSION: "1.0.1"' in project)
        check("project.yml CURRENT_PROJECT_VERSION → 1000001",
              'CURRENT_PROJECT_VERSION: "1000001"' in project)
        check("project.yml 行数不变", len(project.splitlines()) == len(before.splitlines()))
        check("CFBundleShortVersionString 仍然是变量引用",
              "CFBundleShortVersionString: $(MARKETING_VERSION)" in project)

        gradle = (work / "android/app/build.gradle.kts").read_text(encoding="utf-8")
        check("Android versionCode → 1000001", "versionCode = 1000001" in gradle)
        check('Android versionName → "1.0.1-android"', 'versionName = "1.0.1-android"' in gradle)

        pubspec = (work / "desktop/pubspec.yaml").read_text(encoding="utf-8")
        check("desktop pubspec → 1.0.1+1000001", "\nversion: 1.0.1+1000001\n" in "\n" + pubspec)

        again = v.main(["--root", str(work), "stamp", "--version", "1.0.1"])
        check("重复 stamp 是幂等的", again == 0)
        check("幂等后内容不变",
              (work / "project.yml").read_text(encoding="utf-8") == project)

        check("--check 对已落盘的版本返回 0",
              v.main(["--root", str(work), "stamp", "--version", "1.0.1", "--check"]) == 0)
        check("--check 对不一致的版本返回 1",
              v.main(["--root", str(work), "stamp", "--version", "1.0.2", "--check"]) == 1)

        # 匹配不到该报错，而不是悄悄什么都不做
        (work / "desktop/pubspec.yaml").write_text("name: x\n", encoding="utf-8")
        failed = False
        try:
            v.stamp_plan("1.0.2", 1000002, work)
        except v.VersionError:
            failed = True
        check("格式变了会明确报错", failed)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def test_git_integration(repo_root: pathlib.Path) -> None:
    """真起一个临时仓库，验证 `next` 是从 git 标签读出来的，不是靠参数喂。"""
    print("== 4. 从真 git 仓库读标签 ==")
    if not shutil.which("git"):
        print("  [SKIP] 本机没有 git")
        return
    work = pathlib.Path(tempfile.mkdtemp(prefix="idj-tags-"))
    script = str(repo_root / "scripts" / "release" / "version.py")

    def git(*argv: str) -> None:
        subprocess.run(["git", *argv], cwd=str(work), check=True, capture_output=True)

    def next_version() -> str:
        result = subprocess.run([sys.executable, script, "--root", str(work), "next"],
                                capture_output=True, text=True)
        if result.returncode != 0:
            return "ERR:" + result.stderr.strip()
        return result.stdout.strip()

    try:
        git("init", "-q")
        git("config", "user.email", "ci@example.invalid")
        git("config", "user.name", "ci")
        git("commit", "-q", "--allow-empty", "-m", "init")

        check("空仓库 → 1.0.0", next_version() == "1.0.0", next_version())

        for name in ("v1.0.0", "v1.0.1", "v1.0.2"):
            git("tag", name)
        check("v1.0.2 之后 → 1.0.3", next_version() == "1.0.3", next_version())

        git("tag", "v1.0.9")
        check("v1.0.9 之后 → 1.1.0", next_version() == "1.1.0", next_version())

        git("tag", "v1.1.0")
        git("tag", "v1.0.21-ios")
        git("tag", "v1.0.21-hgfix-android")
        check("单平台别名标签不干扰 → 1.1.1", next_version() == "1.1.1", next_version())
    finally:
        shutil.rmtree(work, ignore_errors=True)


def main() -> int:
    root = pathlib.Path(__file__).resolve().parents[2]
    print("仓库根目录：%s" % root)
    test_next()
    test_build_number()
    test_stamp(root)
    test_git_integration(root)
    print("\n检查项失败数：%d" % FAILURES)
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
