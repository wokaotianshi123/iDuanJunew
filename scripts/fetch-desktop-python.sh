#!/usr/bin/env bash
# 取一份固定版本的 CPython，裁剪后放进 third_party/python-desktop（桌面端 py 沙箱的宿主运行时）。
#
#   scripts/fetch-desktop-python.sh            # 下载 + 校验 + 裁剪 + 自检
#   scripts/fetch-desktop-python.sh --check    # 只校验已有产物，不联网
#   IDJ_PYTHON=0 scripts/fetch-desktop-python.sh   # 显式跳过（打包出不含 py 的应用）
#
# 设计的两个要点：
#   1) **要么全对，要么明确失败**。下载断了、sha256 不符、产物跑不起来，都直接 exit 1。
#      静默降级成"应用没有 py 支持"最难排查 —— 用户只会看到"py 源加载失败"。
#   2) **不依赖本机的 python**。裁剪脚本由刚下下来的那份解释器自己执行，
#      于是版本天然一致（pyc magic 也是它自己写的），CI 机器不需要预装 python。
#
# 版本与校验和是钉死的。升级 = 改下面 TAG/PY/SHA_* 三处，然后重跑。
set -euo pipefail
cd "$(dirname "$0")/.." || exit 1

# python-build-standalone（astral-sh），PSF-2.0 许可。挑 install_only：
# 只有解释器 + 标准库，没有头文件、静态库、测试套件。
TAG=20261210
PY=3.13.18

# 各平台 install_only 产物的 sha256（取自该 release 的资产 digest）。
# 注意 bash 变量名不能带 `-`，所以用 case 查表，而不是 SHA_<triple>。
sha_for() {
  case "$1" in
    aarch64-apple-darwin)       echo 0456916ef8313e4d40a058d37220d164f74826c2cae6f519d0b4329a8474c902 ;;
    x86_64-apple-darwin)        echo 0507f9185a86ce1178326d63eb55464fc042e27fcdcafab3c0cbbcb3d9adf5b4 ;;
    aarch64-pc-windows-msvc)    echo 4f9e42ccb80836338c958e5b076e86b5fa50a130290ac88d1ee54c4812c8a79b ;;
    x86_64-pc-windows-msvc)     echo 574ba73ee3938dca850fa6962721f4a4fb93b40c837c7fae8ea09e6a35598ee3 ;;
    aarch64-unknown-linux-gnu)  echo a0f158111561cb8d9d4b6dcfc28713cc2027d81606b3ff0691b0888f801fbef5 ;;
    x86_64-unknown-linux-gnu)   echo 68dec75089e0cf3614071671a383e26ea5b7b76cf803da893f1b2b2fb1f832ea ;;
    *) echo "" ;;
  esac
}

SRC_DIR=third_party/python-desktop-src
OUT_DIR=third_party/python-desktop
CACHE="${IDJ_PYTHON_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/idj-python}"
CHECK_ONLY=0
# 不能写成 `[ x ] && CHECK_ONLY=1`：条件为假时整条命令返回 1，set -e 会直接退出脚本。
if [ "${1:-}" = "--check" ]; then CHECK_ONLY=1; fi

# IDJ_PYTHON=0 = 明确表示"这次打包不要 py 支持"。跟"下载失败"区分开：
# 前者是决定，后者是事故，事故必须红着脸失败（见下面的 fail）。
if [ "${IDJ_PYTHON:-1}" = 0 ]; then
  echo "[python-desktop] IDJ_PYTHON=0，跳过随包运行时并清掉旧产物" >&2
  rm -rf "$OUT_DIR"
  exit 0
fi

warn() { echo "warning: [python-desktop] $*" >&2; }
fail() { echo "error: [python-desktop] $*" >&2; exit 1; }
digest() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d ' ' -f 1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d ' ' -f 1
  else
    fail "找不到 sha256sum / shasum，无法校验下载内容"
  fi
}

# ---------------------------------------------------------------- 0. 产物复查

check_result() {
  local missing=0
  if [ -f "$OUT_DIR/python.exe" ]; then
    # Windows 平铺布局
    for f in python.exe python3.dll python313.zip idj_py_host.py BUNDLE.json; do
      [ -f "$OUT_DIR/$f" ] || { warn "产物缺少 $f"; missing=1; }
    done
  else
    # posix bin+lib 布局
    for f in bin/python3 bin/python313.zip bin/idj_py_host.py BUNDLE.json; do
      [ -f "$OUT_DIR/$f" ] || { warn "产物缺少 $f"; missing=1; }
    done
  fi
  [ "$missing" -eq 0 ] || fail "产物不完整，删掉 $OUT_DIR 重跑"
  local ver size
  ver="$(grep -o '"pythonVersion": *"[^"]*"' "$OUT_DIR/BUNDLE.json" | grep -o '[0-9][0-9.]*')"
  size="$(du -sh "$OUT_DIR" | awk '{print $1}')"
  echo "[python-desktop] 产物就绪：$size，CPython $ver（$OUT_DIR）"
}

if [ "$CHECK_ONLY" = 1 ]; then
  [ -d "$OUT_DIR" ] || fail "还没有产物，先不带 --check 跑一次"
  check_result
  exit 0
fi

# ---------------------------------------------------------------- 1. 平台

case "$(uname -s)" in
  Darwin) OS_SUFFIX=apple-darwin ;;
  Linux)  OS_SUFFIX=unknown-linux-gnu ;;
  MINGW*|MSYS*|CYGWIN*) OS_SUFFIX=pc-windows-msvc ;;
  *) fail "不支持的平台：$(uname -s)" ;;
esac

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64|AMD64) ARCH=x86_64 ;;
  arm64|aarch64) ARCH=aarch64 ;;
  *) fail "不支持的架构：$ARCH" ;;
esac

TRIPLE="$ARCH-$OS_SUFFIX"
FILE="cpython-$PY+$TAG-$TRIPLE-install_only.tar.gz"
EXPECT="$(sha_for "$TRIPLE")"
[ -n "$EXPECT" ] || fail "没有 $TRIPLE 的钉死校验和，先在 sha_for 里补一行"

STAMP="$TAG $FILE $EXPECT"

if [ "$(cat "$SRC_DIR/.stamp" 2>/dev/null || true)" = "$STAMP" ] && \
   [ -f "$OUT_DIR/BUNDLE.json" ] && \
   grep -q "\"$PY\"" "$OUT_DIR/BUNDLE.json" 2>/dev/null; then
  check_result
  exit 0
fi

# ---------------------------------------------------------------- 2. 下载

mkdir -p "$CACHE" || fail "建不了缓存目录 $CACHE"
ARCHIVE="$CACHE/$FILE"
URL="https://github.com/astral-sh/python-build-standalone/releases/download/$TAG/${FILE/+/%2B}"

if [ -f "$ARCHIVE" ] && [ "$(digest "$ARCHIVE")" = "$EXPECT" ]; then
  echo "[python-desktop] 命中缓存 $ARCHIVE"
else
  command -v curl >/dev/null 2>&1 || fail "需要 curl 来下载 CPython 运行时"
  PART="$ARCHIVE.part.$$"
  trap 'rm -f "$PART"' EXIT
  echo "[python-desktop] 下载 $URL"
  CURL_ARGS=(--fail --location --silent --show-error --retry 3 --retry-delay 2
             --connect-timeout 20 --max-time 1800)
  # 失败信息用变量接，不落临时文件：本机安全钩子对 mktemp 出来的绝对路径
  # 会拒绝 rm（embedded drive prefix），用文件反而多一个失败点。
  CURL_ERR="$(curl "${CURL_ARGS[@]}" -o "$PART" "$URL" 2>&1 >/dev/null)" && CURL_OK=1 || CURL_OK=0
  if [ "$CURL_OK" != 1 ]; then
    # Windows 的 schannel 会做证书吊销检查（CRYPT_E_NO_REVOCATION_CHECK），
    # 内网/离线/部分企业代理下这一步必然失败，但证书链本身是好的。
    # 关掉吊销检查不降低本流程的安全边界：真正的信任锚是上面钉死的 sha256，
    # 传下来的东西对不上一个字节都不会被解包。
    if printf '%s' "$CURL_ERR" | grep -qi "revocation\|CRYPT_E_NO_REVOCATION"; then
      warn "证书吊销检查不可用，重试（仅关闭吊销检查，仍校验 sha256）"
      curl "${CURL_ARGS[@]}" --ssl-no-revoke -o "$PART" "$URL" || {
        printf '%s\n' "$CURL_ERR" >&2
        fail "下载失败（内网环境可以手动把 $FILE 放到 $CACHE 再重跑）"; }
    else
      printf '%s\n' "$CURL_ERR" >&2
      fail "下载失败（内网环境可以手动把 $FILE 放到 $CACHE 再重跑）"
    fi
  fi
  GOT="$(digest "$PART")"
  [ "$GOT" = "$EXPECT" ] || fail "sha256 不符：期望 $EXPECT 实际 $GOT（拒绝使用未经验证的运行时）"
  mv "$PART" "$ARCHIVE"
  trap - EXIT
fi

# ---------------------------------------------------------------- 3. 解包

rm -rf "$SRC_DIR" "$SRC_DIR.tmp.$$"
mkdir -p "$SRC_DIR.tmp.$$"
trap 'rm -rf "$SRC_DIR.tmp.$$"' EXIT
tar -xzf "$ARCHIVE" -C "$SRC_DIR.tmp.$$" || fail "解包失败"
[ -d "$SRC_DIR.tmp.$$/python" ] || fail "压缩包结构与预期不符（没有 python/ 顶层目录）"
mv "$SRC_DIR.tmp.$$/python" "$SRC_DIR"
rmdir "$SRC_DIR.tmp.$$"
echo "$STAMP" > "$SRC_DIR/.stamp"

# ---------------------------------------------------------------- 4. 裁剪 + 自检

if [ -x "$SRC_DIR/python.exe" ]; then
  HOST_PY="$SRC_DIR/python.exe"
elif [ -x "$SRC_DIR/bin/python3" ]; then
  HOST_PY="$SRC_DIR/bin/python3"
else
  fail "解包后找不到解释器（$SRC_DIR/python.exe 或 $SRC_DIR/bin/python3）"
fi

echo "[python-desktop] 用 $("$HOST_PY" -c 'import sys;print(sys.version.split()[0])') 裁剪标准库"
"$HOST_PY" scripts/build-desktop-python.py \
  --src "$SRC_DIR" --out "$OUT_DIR" \
  --host shared/py-host/idj_py_host.py --verify

check_result
echo "[python-desktop] 完成。桌面端会从应用目录下的 python/ 加载它（见 py_host.dart 的 resolvePython）"
