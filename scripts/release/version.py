#!/usr/bin/env python3
"""版本号自动递增与落盘。

版本号的唯一来源是 git 标签（`vX.Y.Z`），人不再手写：

    没有标签                  → 1.0.0
    1.0.0 … 1.0.9             → 1.0.1 … 1.0.9 → 1.1.0
    1.1.0 … 1.1.9             → 1.2.0
    （补丁位满 9 就进次版本，次版本满 9 继续进位到 1.10.0，主版本只在手改时变）

子命令：

    next                                  打印下一个版本号
    build-number --version X.Y.Z          打印对应的构建号（Android versionCode / CFBundleVersion）
    stamp --version X.Y.Z [--check]       把版本写进 project.yml / android / desktop
    show                                  打印当前仓库版本与标签统计，排查用

`stamp` 只改下列四处，其它地方一律不动：

    project.yml            MARKETING_VERSION / CURRENT_PROJECT_VERSION
    android/app/build.gradle.kts   versionCode / versionName
    desktop/pubspec.yaml   version

注意：`stamp` 只在构建过程里用，不需要提交回仓库——标签才是版本号的真相，
仓库里留着的旧数字只影响本地随手构建。
"""

from __future__ import annotations

import argparse
import pathlib
import re
import subprocess
import sys

# Windows 的 stdout 默认用本地代码页（cp1252 / cp936），日志里带中文就会
# UnicodeEncodeError 直接中断构建。统一改成 UTF-8；万一编不出来就退化成替换符
# ——少一个字比整个构建挂掉强。
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, OSError, ValueError):
        pass

TAG_RE = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")

# 补丁位满 9 就进次版本，和「1.0.0-1.0.9 → 1.1.0」的口径一致。
MAX_PATCH = 9

# 构建号 = 主 * 1_000_000 + 次 * 1_000 + 补丁，保证「版本号变大 → 构建号变大」，
# 且远低于 Android versionCode 上限（2_100_000_000）与 iOS 的 18 位限制。
MAJOR_STRIDE = 1_000_000
MINOR_STRIDE = 1_000


class VersionError(Exception):
    """脚本级的可预期错误，统一转成中文提示 + 非零退出。"""


def fail(message: str) -> "NoReturn":  # type: ignore[name-defined]  # noqa: F821
    raise VersionError(message)


def parse_tag(tag: str) -> tuple[int, int, int] | None:
    """`v1.0.2` → (1, 0, 2)；`v1.0.2-ios` 之类一律返回 None（那是单平台发布流用的别名）。"""
    match = TAG_RE.match(tag.strip())
    if not match:
        return None
    return tuple(int(part) for part in match.groups())  # type: ignore[return-value]


def next_version(tags: list[str]) -> tuple[int, int, int]:
    parsed = [value for value in (parse_tag(tag) for tag in tags) if value]
    if not parsed:
        return (1, 0, 0)
    # 元组比较是按数值而不是按字符串，v1.0.9 < v1.0.10 才能判对。
    major, minor, patch = max(parsed)
    if patch < MAX_PATCH:
        return (major, minor, patch + 1)
    return (major, minor + 1, 0)


def build_number(version: tuple[int, int, int]) -> int:
    major, minor, patch = version
    if minor >= MINOR_STRIDE or patch >= MINOR_STRIDE:
        fail("版本号超出构建号编码范围（次版本与补丁都需 < %d）：%d.%d.%d"
             % (MINOR_STRIDE, *version))
    return major * MAJOR_STRIDE + minor * MINOR_STRIDE + patch


def format_version(version: tuple[int, int, int]) -> str:
    return "%d.%d.%d" % version


def parse_version(text: str) -> tuple[int, int, int]:
    match = re.fullmatch(r"\s*(\d+)\.(\d+)\.(\d+)\s*", text)
    if not match:
        fail("版本号必须是 X.Y.Z 三段式数字：%r" % text)
    return tuple(int(part) for part in match.groups())  # type: ignore[return-value]


def read_local_tags(root: pathlib.Path) -> list[str]:
    result = subprocess.run(
        ["git", "tag", "--list"], cwd=str(root), capture_output=True, text=True,
    )
    if result.returncode != 0:
        fail("读不到 git 标签（%s）。需要完整 clone：git fetch --tags --force"
             % (result.stderr.strip() or "git tag 失败"))
    return [line for line in result.stdout.splitlines() if line.strip()]


def read_remote_tags(root: pathlib.Path) -> list[str]:
    """远端标签只作文档/排查用；CI 里先 git fetch --tags，本地标签就是远端标签。"""
    result = subprocess.run(
        ["git", "ls-remote", "--tags", "--refs", "origin"],
        cwd=str(root), capture_output=True, text=True,
    )
    if result.returncode != 0:
        return []
    tags = []
    for line in result.stdout.splitlines():
        _, _, ref = line.partition("\t")
        prefix = "refs/tags/"
        if ref.startswith(prefix):
            tags.append(ref[len(prefix):])
    return tags


# ---------------------------------------------------------------- 落盘

def _sub_once(text: str, pattern: str, replacement: str, where: str) -> str:
    new_text, count = re.subn(pattern, replacement, text, flags=re.MULTILINE)
    if count != 1:
        fail("%s 里匹配到 %d 处（应为 1 处）：/%s/" % (where, count, pattern))
    return new_text


def stamp_plan(version: str, number: int, root: pathlib.Path) -> dict[pathlib.Path, tuple[str, str]]:
    """返回 {文件: (原内容, 新内容)}；任何一处匹配不到直接抛错，不写半个文件。"""
    plan: dict[pathlib.Path, tuple[str, str]] = {}

    project = root / "project.yml"
    text = project.read_text(encoding="utf-8")
    new = _sub_once(text, r'^(\s*MARKETING_VERSION:\s*)"[^"]*"', r'\1"%s"' % version, "project.yml")
    new = _sub_once(new, r'^(\s*CURRENT_PROJECT_VERSION:\s*)"[^"]*"', r'\1"%d"' % number, "project.yml")
    plan[project] = (text, new)

    android = root / "android/app/build.gradle.kts"
    text = android.read_text(encoding="utf-8")
    new = _sub_once(text, r'^(\s*)versionCode = \d+\s*$', r'\g<1>versionCode = %d' % number,
                    "android/app/build.gradle.kts")
    new = _sub_once(new, r'^(\s*)versionName = "[^"]*"\s*$', r'\g<1>versionName = "%s-android"' % version,
                    "android/app/build.gradle.kts")
    plan[android] = (text, new)

    pubspec = root / "desktop/pubspec.yaml"
    text = pubspec.read_text(encoding="utf-8")
    new = _sub_once(text, r'^version: .*$', r'version: %s+%d' % (version, number), "desktop/pubspec.yaml")
    plan[pubspec] = (text, new)

    return plan


def command_next(args: argparse.Namespace) -> int:
    if args.tags is not None:
        tags = args.tags.replace(",", " ").split()
    else:
        tags = read_local_tags(pathlib.Path(args.root))
    print(format_version(next_version(tags)))
    return 0


def command_build_number(args: argparse.Namespace) -> int:
    print(build_number(parse_version(args.version)))
    return 0


def command_stamp(args: argparse.Namespace) -> int:
    root = pathlib.Path(args.root)
    version = format_version(parse_version(args.version))
    number = build_number(parse_version(args.version))
    plan = stamp_plan(version, number, root)

    changed = [path for path, (old, new) in plan.items() if old != new]
    if args.check:
        for path, (old, new) in plan.items():
            if old == new:
                print("已一致 %s" % path.relative_to(root))
            else:
                print("需要更新 %s（期望 %s）" % (path.relative_to(root), version))
        return 0 if not changed else 1

    for path in changed:
        old, new = plan[path]
        path.write_text(new, encoding="utf-8", newline="\n")
        print("已写入 %s" % path.relative_to(root))
    if not changed:
        print("三处版本号已经是 %s（构建号 %d），无需改动" % (version, number))
    print("版本 %s，构建号 %d" % (version, number))
    return 0


def command_show(args: argparse.Namespace) -> int:
    root = pathlib.Path(args.root)
    local = read_local_tags(root)
    parsed = sorted(value for value in (parse_tag(tag) for tag in local) if value)
    print("本地标签 %d 个，其中版本标签 %d 个" % (len(local), len(parsed)))
    if parsed:
        print("最新版本标签：v%s" % format_version(parsed[-1]))
        print("历史：" + "、".join("v" + format_version(item) for item in parsed[-8:]))
    else:
        print("还没有版本标签，下一个发布就是 v%s" % format_version(next_version(local)))
    print("下一个版本：v" + format_version(next_version(local)))
    others = [tag for tag in local if not parse_tag(tag)]
    if others:
        print("被忽略的非版本标签：" + "、".join(sorted(others)[:10]))
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="版本号自动递增与落盘")
    parser.add_argument("--root", default=".", help="仓库根目录（默认当前目录）")
    sub = parser.add_subparsers(dest="command", required=True)

    p_next = sub.add_parser("next", help="打印下一个版本号")
    p_next.add_argument("--tags", default=None,
                        help='直接给标签列表（逗号或空格分隔），不给则读 git tag')
    p_next.set_defaults(func=command_next)

    p_build = sub.add_parser("build-number", help="打印构建号")
    p_build.add_argument("--version", required=True)
    p_build.set_defaults(func=command_build_number)

    p_stamp = sub.add_parser("stamp", help="把版本号写进三端工程文件")
    p_stamp.add_argument("--version", required=True)
    p_stamp.add_argument("--check", action="store_true", help="只检查，不写文件")
    p_stamp.set_defaults(func=command_stamp)

    p_show = sub.add_parser("show", help="打印当前版本状态")
    p_show.set_defaults(func=command_show)

    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except VersionError as exc:
        print("::error::%s" % exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
