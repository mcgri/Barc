#!/usr/bin/env bash
# Reproducible local builder for Barc's window-only native Blood Browser helper.
#
# Builds a dedicated macOS arm64 `barc-blood-native-engine` binary from the
# pinned Blood Browser v0.1.13 source tree with the checked-in shared-memory
# surface patch (`Tools/blood-native/patches/0001-barc-native-surface.patch`).
#
# Guarantees:
# - Never overwrites `_local/blood-browser/blood-browser` or any headless binary.
# - Stores all toolchain downloads, package fetches, and intermediate build
#   artifacts strictly under SCRATCH_DIR (default: ~/AgentWork/scratch/barc-native-blood).
# - Never modifies ~/.blood, ~/.local, or user shell profiles.
#
# Usage:
#   ./Tools/blood-native/build-blood-native.sh
#   ./Tools/blood-native/build-blood-native.sh --source /path/to/blood-browser-0.1.13
#   ./Tools/blood-native/build-blood-native.sh --dest /custom/path/barc-blood-native-engine
#   ./Tools/blood-native/build-blood-native.sh --clean
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
PROFILE_PATCH="${ROOT_DIR}/Tools/blood-native/patches/0002-barc-persistent-profiles.patch"
PATCH_FILE="${ROOT_DIR}/Tools/blood-native/patches/0001-barc-native-surface.patch"

BLOOD_TOOLCHAIN_VERSION="0.0.21"
BLOOD_INSTALLER_URL="https://raw.githubusercontent.com/anomalyco/blood/v${BLOOD_TOOLCHAIN_VERSION}/tools/install/install.sh"
BLOOD_INSTALLER_SHA256="56f2d69efbca86a911f67daf073b426152a68a7cae29757f5aa83f20b8008a10"

SOURCE_DIR="${BLOOD_SOURCE_DIR:-$HOME/AgentWork/scratch/barc-review/blood-browser-0.1.13}"
SCRATCH_DIR="${BLOOD_NATIVE_SCRATCH:-$HOME/AgentWork/scratch/barc-native-blood}"
DEST_PATH="${ROOT_DIR}/_local/blood-native/barc-blood-persistent-engine"
SIGN_ID="${DEV_ID:-}"
CLEAN_BUILD=0

while [ $# -gt 0 ]; do
  case "$1" in
    --source)
      [ $# -ge 2 ] || { echo "error: --source requires a directory path" >&2; exit 2; }
      SOURCE_DIR="$2"
      shift 2
      ;;
    --scratch)
      [ $# -ge 2 ] || { echo "error: --scratch requires a directory path" >&2; exit 2; }
      SCRATCH_DIR="$2"
      shift 2
      ;;
    --dest)
      [ $# -ge 2 ] || { echo "error: --dest requires a file path" >&2; exit 2; }
      DEST_PATH="$2"
      shift 2
      ;;
    --sign)
      [ $# -ge 2 ] || { echo "error: --sign requires a signing identity" >&2; exit 2; }
      SIGN_ID="$2"
      shift 2
      ;;
    --clean)
      CLEAN_BUILD=1
      shift
      ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

if [ "$(uname -sm)" != "Darwin arm64" ]; then
  echo "error: Blood native window engine requires Apple Silicon (Darwin arm64)." >&2
  exit 1
fi

if [ ! -f "$PATCH_FILE" ]; then
  echo "error: missing patch file: $PATCH_FILE" >&2
  exit 1
fi

if [ ! -f "${SOURCE_DIR}/workspace.blood" ] || [ ! -f "${SOURCE_DIR}/pkg/app/main.blood" ]; then
  echo "error: pinned Blood Browser source not found at ${SOURCE_DIR}" >&2
  echo "  Pass --source /path/to/blood-browser-0.1.13" >&2
  exit 1
fi

# Refuse to overwrite the original headless helper path.
HEADLESS_PATH="${ROOT_DIR}/_local/blood-browser/blood-browser"
if [ "$DEST_PATH" = "$HEADLESS_PATH" ]; then
  echo "error: refusing to overwrite headless helper at ${HEADLESS_PATH}" >&2
  exit 1
fi

TOOLCHAIN_DIR="${SCRATCH_DIR}/toolchain"
FAKE_HOME="${SCRATCH_DIR}/fakehome"
WORK_SRC="${SCRATCH_DIR}/patched-src"
STAGE_OUT="${SCRATCH_DIR}/barc-blood-native-engine.stage"

mkdir -p "$SCRATCH_DIR" "$TOOLCHAIN_DIR" "$FAKE_HOME" "$(dirname "$DEST_PATH")"

# 1. Install pinned Blood toolchain strictly inside SCRATCH_DIR/toolchain.
BLOOD_BIN="${TOOLCHAIN_DIR}/bin/blood"
if [ ! -x "$BLOOD_BIN" ] || ! "$BLOOD_BIN" --version 2>/dev/null | grep -Fq "blood ${BLOOD_TOOLCHAIN_VERSION} "; then
  echo "Installing pinned Blood ${BLOOD_TOOLCHAIN_VERSION} toolchain into ${TOOLCHAIN_DIR}..."
  INSTALLER="${SCRATCH_DIR}/blood-install-${BLOOD_TOOLCHAIN_VERSION}.sh"
  curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --max-time 60 \
    -o "$INSTALLER" "$BLOOD_INSTALLER_URL"
  printf '%s  %s\n' "$BLOOD_INSTALLER_SHA256" "$INSTALLER" | shasum -a 256 -c -
  sh "$INSTALLER" --version "$BLOOD_TOOLCHAIN_VERSION" --root "$TOOLCHAIN_DIR"
fi
"$BLOOD_BIN" --version | grep -Fq "blood ${BLOOD_TOOLCHAIN_VERSION} "

# 2. Prepare clean patched source tree (preserving .blood build cache unless --clean).
if [ "$CLEAN_BUILD" -eq 1 ]; then
  rm -rf "$WORK_SRC"
fi
mkdir -p "$WORK_SRC"
rsync -a --delete --exclude='.git' --exclude='.blood' "${SOURCE_DIR}/" "${WORK_SRC}/"

echo "Applying Barc native surface patch..."
(cd "$WORK_SRC" && patch -p1 --batch --forward < "$PATCH_FILE")

(cd "$WORK_SRC" && patch -p1 --batch --forward < "$PROFILE_PATCH")

# 3. Resolve matching macOS SDK for Xcode's clang/ld so TAPI versions match.
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
CLANG_BIN="$(xcrun --find clang)"
echo "Using SDK:   ${SDK_PATH}"
echo "Using Clang: ${CLANG_BIN}"

# 4. Fetch verified Blood dependencies and build app.main.
(
  cd "$WORK_SRC"
  export SDKROOT="$SDK_PATH"
  export BLOOD_HOME="$TOOLCHAIN_DIR"
  export BLOOD_TOOLCHAIN="local"
  export BLOOD_TOOLCHAIN_AUTO="0"
  export HOME="$FAKE_HOME"
  export BLOOD_CC="$CLANG_BIN"
  xcrun swiftc -target arm64-apple-macosx15.0 -O -parse-as-library -emit-object pkg/app/barc_profile_crypto.swift -o "$SCRATCH_DIR/barc_profile_crypto.o"
  xcrun libtool -static -o pkg/app/libbarc_profile_crypto.a "$SCRATCH_DIR/barc_profile_crypto.o"
  "$BLOOD_BIN" pkg fetch
  "$BLOOD_BIN" build app.main -o "$STAGE_OUT"
)

chmod 0755 "$STAGE_OUT"

# 5. Sign the helper binary.
if [ -n "$SIGN_ID" ]; then
  codesign --force --sign "$SIGN_ID" \
    --identifier "io.github.mcgri.Barc.blood-native-engine" \
    --options runtime --timestamp "$STAGE_OUT"
else
  codesign --force --sign - \
    --identifier "io.github.mcgri.Barc.blood-native-engine" \
    "$STAGE_OUT"
fi
codesign --verify --strict "$STAGE_OUT"

# 6. Smoke-verify binary executes and enforces --remote-debugging-pipe gate.
"$STAGE_OUT" version >/dev/null
if "$STAGE_OUT" serve --cdp --barc-native-surface --port=0 >/dev/null 2>&1; then
  echo "error: --barc-native-surface must fail without --remote-debugging-pipe" >&2
  rm -f "$STAGE_OUT"
  exit 1
fi

mv -f "$STAGE_OUT" "$DEST_PATH"
SHA="$(shasum -a 256 "$DEST_PATH" | awk '{print $1}')"
echo "Built verified Barc Blood native window helper:"
echo "  Path:   ${DEST_PATH}"
echo "  SHA256: ${SHA}"
