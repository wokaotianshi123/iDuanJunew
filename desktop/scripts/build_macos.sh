#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Homebrew lives at /opt/homebrew on Apple Silicon and /usr/local on Intel.
# Detect the actual prefix instead of hardcoding the Apple Silicon one, so the
# same script works on both runners and on a local Intel Mac.
if [[ -x /opt/homebrew/bin/brew ]]; then
  export PATH="/opt/homebrew/bin:$PATH"
elif [[ -x /usr/local/bin/brew ]]; then
  export PATH="/usr/local/bin:$PATH"
fi

HOST_ARCH="$(uname -m)"

# Fail fast when a native dylib only carries the opposite architecture. This is
# the classic symptom of reusing an arm64-only libmpv/idj_core on an Intel Mac.
# Universal (x86_64 + arm64) binaries contain the host slice and pass.
assert_host_arch() {
  local dylib="$1"
  local label="$2"
  local archs
  archs="$(lipo -archs "$dylib" 2>/dev/null || true)"
  if [[ -z "$archs" ]]; then
    echo "WARNING: cannot read architectures from ${label} (${dylib}); skipping check" >&2
    return 0
  fi
  if [[ " ${archs} " != *" ${HOST_ARCH} "* ]]; then
    echo "ERROR: ${label} (${dylib}) has archs [${archs}] but this build needs '${HOST_ARCH}'." >&2
    echo "       Use an Intel/x86_64 or universal (x86_64+arm64) build of the native library." >&2
    exit 1
  fi
  echo "       ${label}: ${archs} (host ${HOST_ARCH}) OK"
}

MAKE_DMG=0
OUT_DIR="$ROOT/dist"
VERSION_LABEL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dmg)
      MAKE_DMG=1
      shift
      if [[ $# -gt 0 && "$1" != --* ]]; then
        OUT_DIR="$1"
        shift
      fi
      if [[ $# -gt 0 && "$1" != --* ]]; then
        VERSION_LABEL="$1"
        shift
      fi
      ;;
    --out)
      OUT_DIR="$2"
      shift 2
      ;;
    --version)
      VERSION_LABEL="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

if [[ -z "$VERSION_LABEL" ]]; then
  VERSION_LABEL="$(awk '/^version:/{print $2; exit}' "$ROOT/pubspec.yaml" | cut -d+ -f1)"
  VERSION_LABEL="${VERSION_LABEL:-1.0.0}"
fi
VERSION_LABEL="${VERSION_LABEL#v}"

echo "==> [1/3] Building Rust idj_core (release) on ${HOST_ARCH}..."
(cd "$ROOT/rust" && cargo build --locked --release)

echo "==> [2/3] Staging libidj_core.dylib for macOS..."
mkdir -p "$ROOT/macos/Frameworks"
cp "$ROOT/rust/target/release/libidj_core.dylib" "$ROOT/macos/Frameworks/libidj_core.dylib"
assert_host_arch "$ROOT/rust/target/release/libidj_core.dylib" "libidj_core.dylib"

echo "==> [3/3] Building Flutter macOS desktop app..."
(cd "$ROOT" && flutter pub get && flutter build macos --release)

APP_BUNDLE="$ROOT/build/macos/Build/Products/Release/iduanju_desktop.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "ERROR: Expected app bundle not found at $APP_BUNDLE" >&2
  exit 1
fi

# Verify every native binary bundled by Flutter (notably libmpv from
# media_kit_libs_macos_video) contains a slice for this architecture. Some
# frameworks (e.g. *.framework/Versions/A/Foo) are Mach-O binaries without a
# `.dylib` suffix, so `.framework` contents are checked too and non-Mach-O
# resources (plists, headers) are skipped.
while IFS= read -r -d '' _bin; do
  if file -b "$_bin" | grep -q 'Mach-O'; then
    assert_host_arch "$_bin" "$(basename "$_bin")"
  fi
done < <(find "$APP_BUNDLE/Contents" \( -type f -o -type L \) \( -name '*.dylib' -o -path '*.framework/*' \) -print0)

mkdir -p "$APP_BUNDLE/Contents/Frameworks"
cp "$ROOT/rust/target/release/libidj_core.dylib" "$APP_BUNDLE/Contents/Frameworks/libidj_core.dylib"
install_name_tool -id "@rpath/libidj_core.dylib" "$APP_BUNDLE/Contents/Frameworks/libidj_core.dylib" || true

# py 沙箱的宿主运行时。没有它 py 源只能报 unsupported —— 合法状态，但要人明确选择：
#   IDJ_PYTHON=0 desktop/scripts/build_macos.sh
if [[ "${IDJ_PYTHON:-1}" == "0" ]]; then
  echo "==> IDJ_PYTHON=0：本次构建不含 Python 运行时，py 源将报 unsupported"
  rm -rf "$APP_BUNDLE/Contents/Resources/python"
else
  echo "==> Staging Python runtime (bin/python3 + idj_py_host.py)..."
  (cd "$ROOT/.." && scripts/fetch-desktop-python.sh)
  PY_SRC="$ROOT/../third_party/python-desktop"
  PY_DST="$APP_BUNDLE/Contents/Resources/python"
  [[ -x "$PY_SRC/bin/python3" ]] || { echo "ERROR: bundled Python runtime not found at $PY_SRC/bin/python3" >&2; exit 1; }
  rm -rf "$PY_DST"
  mkdir -p "$APP_BUNDLE/Contents/Resources"
  cp -R "$PY_SRC" "$PY_DST"
  for f in bin/python3 bin/python313.zip bin/idj_py_host.py BUNDLE.json; do
    [[ -f "$PY_DST/$f" ]] || { echo "ERROR: bundled Python runtime is incomplete, missing $f" >&2; exit 1; }
  done
  # TVBox py 脚本库 + requests/lxml/Crypto shim：py 源 `import requests` 靠它。
  SHIM_SRC="$ROOT/../shared/tvbox/py"
  SHIM_DST="$APP_BUNDLE/Contents/Resources/tvbox-py"
  [[ -d "$SHIM_SRC/ios_site" ]] || { echo "ERROR: TVBox py shim not found at $SHIM_SRC/ios_site" >&2; exit 1; }
  rm -rf "$SHIM_DST"
  cp -R "$SHIM_SRC" "$SHIM_DST"
  for f in base/spider.py ios_site/requests/__init__.py ios_site/Crypto/Cipher/__init__.py; do
    [[ -f "$SHIM_DST/$f" ]] || { echo "ERROR: bundled Python shim is incomplete, missing $f" >&2; exit 1; }
  done
fi

# XBPQ 源的原生执行层：guoappxp Go 侧车，单文件可执行程序。
# 没有它，XBPQ 规则/订阅导入后能落库，但播放时报 E_SIDECAR_MISSING。
#   IDJ_COMPAT_SIDECAR_SKIP=1 desktop/scripts/build_macos.sh   # 明确出精简包
if [[ "${IDJ_COMPAT_SIDECAR_SKIP:-0}" == "1" ]]; then
  echo "==> IDJ_COMPAT_SIDECAR_SKIP=1：本次构建不含 XBPQ 侧车，XBPQ 源将报 E_SIDECAR_MISSING"
  rm -rf "$APP_BUNDLE/Contents/Resources/guoapp-compat"
else
  echo "==> Building guoappxp compat sidecar (idj-guoa-compat)..."
  (cd "$ROOT/.." && scripts/fetch-compat-sidecar.sh)
  SIDECAR_SRC="$ROOT/../third_party/guoapp-compat/idj-guoa-compat"
  [[ -f "$SIDECAR_SRC" ]] || { echo "ERROR: compat sidecar not found at $SIDECAR_SRC" >&2; exit 1; }
  SIDECAR_DST="$APP_BUNDLE/Contents/Resources/guoapp-compat"
  rm -rf "$SIDECAR_DST"
  mkdir -p "$SIDECAR_DST"
  cp "$SIDECAR_SRC" "$SIDECAR_DST/idj-guoa-compat"
  chmod +x "$SIDECAR_DST/idj-guoa-compat"
fi

# 签名顺序：内层二进制 → 整个 bundle。开着 Hardened Runtime 就有 Library Validation，
# bin/python3 dlopen 自己目录下的 .so 时，那些 .so 必须是同一个 Team ID 签的，
# 所以每个 .so/.dylib 都要单独签，不能只靠最后的 --deep（Apple 也明确不建议 --deep）。
SIGN_IDENTITY="${IDJ_CODESIGN_IDENTITY:--}"
if [[ -d "$APP_BUNDLE/Contents/Resources/python" ]]; then
  find "$APP_BUNDLE/Contents/Resources/python" \( -name '*.so' -o -name '*.dylib' -o -name '*.so.*' \) -print0 |
    while IFS= read -r -d '' _lib; do
      codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$_lib" 2>/dev/null ||
        codesign --force --sign "$SIGN_IDENTITY" "$_lib"
    done
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Resources/python/bin/python3" 2>/dev/null ||
    codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Resources/python/bin/python3"
fi
codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Frameworks/libidj_core.dylib" || true
# 侧车是子进程，Hardened Runtime 下同样要签，否则 spawn 直接被拦。
if [[ -f "$APP_BUNDLE/Contents/Resources/guoapp-compat/idj-guoa-compat" ]]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" \
    "$APP_BUNDLE/Contents/Resources/guoapp-compat/idj-guoa-compat" 2>/dev/null ||
    codesign --force --sign "$SIGN_IDENTITY" "$APP_BUNDLE/Contents/Resources/guoapp-compat/idj-guoa-compat"
fi
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE" || true
echo "==> Built macOS bundle cleanly: $APP_BUNDLE"

if [[ "$MAKE_DMG" -eq 1 ]]; then
  # uname -m yields x86_64 on Intel and arm64 on Apple Silicon, so the artifact
  # name automatically distinguishes the two builds.
  ARCH="$(uname -m)"
  mkdir -p "$OUT_DIR"
  STAGE_DIR="$(mktemp -d)"
  trap 'rm -rf "$STAGE_DIR"' EXIT

  # Present cleanly as `i短剧.app` inside the DMG with drag-to-Applications shortcut
  cp -R "$APP_BUNDLE" "$STAGE_DIR/i短剧.app"
  ln -s /Applications "$STAGE_DIR/Applications"

  DMG_NAME="iDuanJu-${VERSION_LABEL}-macos-${ARCH}.dmg"
  DMG_PATH="$OUT_DIR/$DMG_NAME"
  rm -f "$DMG_PATH"

  echo "==> [4/4] Creating compressed macOS DMG: $DMG_PATH ..."
  for attempt in 1 2 3; do
    if hdiutil create \
      -volname "i短剧 ${VERSION_LABEL}" \
      -srcfolder "$STAGE_DIR" \
      -ov \
      -format UDZO \
      "$DMG_PATH"; then
      break
    fi
    if [[ "$attempt" -eq 3 ]]; then
      echo "ERROR: hdiutil create failed after 3 attempts" >&2
      exit 1
    fi
    sleep $((attempt * 5))
  done

  (cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
  echo "==> Created DMG cleanly: $DMG_PATH ($(du -h "$DMG_PATH" | awk '{print $1}'))"
fi
