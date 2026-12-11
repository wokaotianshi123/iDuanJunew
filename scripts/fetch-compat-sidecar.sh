#!/usr/bin/env bash
# 构建 guoappxp Go 侧车（XBPQ 源的原生执行层），产物落到
# third_party/guoapp-compat/idj-guoa-compat[.exe]，打包脚本再把它拷进
# <发布包>/guoapp-compat/。
#
# 用法：
#   scripts/fetch-compat-sidecar.sh              # 拉源码 + 编译
#   IDJ_GUOAPP_OFFLINE=1 scripts/fetch-compat-sidecar.sh   # 用已有源码，不联网
#   IDJ_COMPAT_SIDECAR_SKIP=1 scripts/fetch-compat-sidecar.sh  # 显式跳过（打包时不含 XBPQ）
#
# 环境变量：
#   IDJ_GUOAPP_REPO  默认 https://github.com/wokaotianshi123/guoappxp.git
#   IDJ_GUOAPP_REF   默认 master
#   IDJ_GUOAPP_SRC   默认 <repo>/third_party/guoappxp-src
#   IDJ_COMPAT_OUT   默认 <repo>/third_party/guoapp-compat
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GUOAPP_REPO="${IDJ_GUOAPP_REPO:-https://github.com/wokaotianshi123/guoappxp.git}"
GUOAPP_REF="${IDJ_GUOAPP_REF:-master}"
SRC_DIR="${IDJ_GUOAPP_SRC:-$REPO_ROOT/third_party/guoappxp-src}"
OUT_DIR="${IDJ_COMPAT_OUT:-$REPO_ROOT/third_party/guoapp-compat}"

if [[ "${IDJ_COMPAT_SIDECAR_SKIP:-0}" == "1" ]]; then
  echo "==> IDJ_COMPAT_SIDECAR_SKIP=1：本次构建不含 XBPQ 侧车，XBPQ 源将报 E_SIDECAR_MISSING"
  exit 0
fi

# --- 找 Go -----------------------------------------------------------------
GO_BIN="${IDJ_GO:-}"
if [[ -z "$GO_BIN" ]]; then
  if command -v go >/dev/null 2>&1; then
    GO_BIN="$(command -v go)"
  else
    for candidate in \
      "/c/Users/高潮/.workbuddy/binaries/go/1.26.0/go/bin/go.exe" \
      "/c/Users/高潮/tools/go/bin/go.exe" \
      "/usr/local/go/bin/go" \
      "/opt/homebrew/bin/go"; do
      if [[ -x "$candidate" ]]; then GO_BIN="$candidate"; break; fi
    done
  fi
fi
if [[ -z "$GO_BIN" ]]; then
  echo "ERROR: 找不到 Go 工具链。侧车需要 Go 1.26+ 才能编译。" >&2
  echo "       安装 Go，或用 IDJ_GO 指向 go 可执行文件，或传 IDJ_COMPAT_SIDECAR_SKIP=1 跳过。" >&2
  exit 1
fi
echo "==> Go: $("$GO_BIN" version)"

# --- 拉源码 ----------------------------------------------------------------
mkdir -p "$REPO_ROOT/third_party"
# 本地开发时如果旁边就有 guoappxp 工作副本，直接用它，省一次网络往返，
# 也避免离线/证书吊销检查失败时卡住。
LOCAL_GUOAPP="${IDJ_GUOAPP_LOCAL:-$(dirname "$REPO_ROOT")/guoappxp}"
if [[ -d "$SRC_DIR/native" ]]; then
  if [[ "${IDJ_GUOAPP_OFFLINE:-0}" != "1" ]]; then
    echo "==> 更新已有源码到 $GUOAPP_REF ..."
    git -C "$SRC_DIR" -c http.schannelCheckRevoke=false fetch --depth 1 origin "$GUOAPP_REF" || \
      echo "WARNING: 更新失败，继续用现有源码"
    git -C "$SRC_DIR" checkout --detach FETCH_HEAD 2>/dev/null || true
  else
    echo "==> IDJ_GUOAPP_OFFLINE=1：复用已有源码 $SRC_DIR"
  fi
elif [[ -f "$LOCAL_GUOAPP/native/go.mod" ]]; then
  echo "==> 复用本地 guoappxp 工作副本：$LOCAL_GUOAPP"
  SRC_DIR="$LOCAL_GUOAPP"
else
  echo "==> 克隆 guoappxp ($GUOAPP_REF) 到 $SRC_DIR ..."
  rm -rf "$SRC_DIR"
  # schannelCheckRevoke=false：Windows 上部分网络环境的证书吊销检查会直接失败，
  # 与仓库可信度无关，只是让 git 能把源码拉下来。
  git -c http.schannelCheckRevoke=false clone --depth 1 --branch "$GUOAPP_REF" "$GUOAPP_REPO" "$SRC_DIR"
fi

MOD_DIR="$SRC_DIR/native"
[[ -f "$MOD_DIR/go.mod" ]] || { echo "ERROR: 侧车源码缺少 go.mod：$MOD_DIR" >&2; exit 1; }

# go.mod 里声明的 Go 版本必须被本地工具链满足，否则编译错误晦涩难查。
REQ_GO="$(awk '/^go[[:space:]]+[0-9]/{print $2; exit}' "$MOD_DIR/go.mod")"
if [[ -n "$REQ_GO" ]]; then
  echo "==> 侧车要求 Go >= $REQ_GO"
fi

# --- 编译 ------------------------------------------------------------------
mkdir -p "$OUT_DIR"
EXE_SUFFIX=""
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) EXE_SUFFIX=".exe" ;;
esac
TARGET="$OUT_DIR/idj-guoa-compat$EXE_SUFFIX"

echo "==> 编译侧车 -> $TARGET ..."
(
  cd "$MOD_DIR"
  CGO_ENABLED=0 "$GO_BIN" build \
    -trimpath \
    -ldflags "-s -w" \
    -o "$TARGET" \
    ./server
)

if [[ ! -s "$TARGET" ]]; then
  echo "ERROR: 侧车编译产物为空：$TARGET" >&2
  exit 1
fi

SIZE="$(du -h "$TARGET" | awk '{print $1}')"
echo "==> 侧车就绪：$TARGET ($SIZE)"
echo "    （打包脚本会把它拷到发布包的 guoapp-compat/ 目录）"
