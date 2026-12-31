#!/usr/bin/env bash
# Self-contained build & staging script for Barc's native Chromium (CEF) bridge.
#
# Downloads (or reuses cached) pinned official CEF binary distribution from
# Spotify's CEF CDN, verifies both SHA-1 and SHA-256 checksums, builds:
#   - libbarc_chromium_bridge.dylib  (dynamically loaded ObjC++ CEF bridge)
#   - barc_chromium_helper           (sandboxed Chromium subprocess executable)
# and stages a versioned Chromium Embedded Framework.framework + artifacts into
# the staging directory.
#
# Optionally passes --bundle-app /path/to/Barc.app to install and sign directly
# into an existing macOS application bundle.
#
# Usage:
#   ./Tools/chromium-native/build-chromium-native.sh
#   ./Tools/chromium-native/build-chromium-native.sh --bundle-app build/Barc.app
#   ./Tools/chromium-native/build-chromium-native.sh --work-dir ~/AgentWork/scratch/barc-native-chromium
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

CEF_VERSION="156.0.35+gee5e2fa+chromium-156.0.8078.149"
CEF_ARCHIVE_NAME="cef_binary_${CEF_VERSION}_macosarm64_minimal.tar.xz"
CEF_ARCHIVE_URL_ENCODED="cef_binary_156.0.35%2Bgee5e2fa%2Bchromium-156.0.8078.149_macosarm64_minimal.tar.xz"
CEF_DOWNLOAD_URL="https://cef-builds.spotifycdn.com/${CEF_ARCHIVE_URL_ENCODED}"
CEF_EXPECTED_SHA1="14032aaff696366d738ad54868cb7e52f4c610cb"
CEF_EXPECTED_SHA256="0e5581353f2afa0dcc514a11e64a69e3b168da04d5e85d92b8c820b69847d6fd"

WORK_DIR="${BARC_CHROMIUM_WORK_DIR:-$HOME/AgentWork/scratch/barc-native-chromium}"
STAGE_DIR=""
CEF_DIR=""
BUNDLE_APP=""
BUNDLE_APP_NAME=""
BUNDLE_ID="io.github.mcgri.Barc"
DEV_ID="${DEV_ID:-}"
BUILD_TYPE="Release"

while [ $# -gt 0 ]; do
  case "$1" in
    --work-dir)
      [ $# -ge 2 ] || { echo "error: --work-dir requires a path" >&2; exit 2; }
      WORK_DIR="$2"
      shift 2
      ;;
    --stage-dir)
      [ $# -ge 2 ] || { echo "error: --stage-dir requires a path" >&2; exit 2; }
      STAGE_DIR="$2"
      shift 2
      ;;
    --cef-dir)
      [ $# -ge 2 ] || { echo "error: --cef-dir requires a path" >&2; exit 2; }
      CEF_DIR="$2"
      shift 2
      ;;
    --bundle-app)
      [ $# -ge 2 ] || { echo "error: --bundle-app requires a .app path" >&2; exit 2; }
      BUNDLE_APP="$2"
      shift 2
      ;;
    --app-name)
      [ $# -ge 2 ] || { echo "error: --app-name requires a name" >&2; exit 2; }
      BUNDLE_APP_NAME="$2"
      shift 2
      ;;
    --bundle-id)
      [ $# -ge 2 ] || { echo "error: --bundle-id requires an identifier" >&2; exit 2; }
      BUNDLE_ID="$2"
      shift 2
      ;;
    --dev-id)
      [ $# -ge 2 ] || { echo "error: --dev-id requires a signing identity" >&2; exit 2; }
      DEV_ID="$2"
      shift 2
      ;;
    --debug)
      BUILD_TYPE="Debug"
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
  echo "error: Barc native Chromium CEF build currently requires Apple Silicon (Darwin arm64)." >&2
  exit 1
fi

command -v cmake >/dev/null 2>&1 || { echo "error: cmake is required (brew install cmake)" >&2; exit 1; }
command -v clang++ >/dev/null 2>&1 || { echo "error: clang++ / Xcode Command Line Tools required" >&2; exit 1; }

DOWNLOADS_DIR="${WORK_DIR}/downloads"
CEF_EXTRACT_ROOT="${WORK_DIR}/cef"
BUILD_DIR="${WORK_DIR}/build-cmake-${BUILD_TYPE}"
STAGE_DIR="${STAGE_DIR:-${WORK_DIR}/staging}"

mkdir -p "$DOWNLOADS_DIR" "$CEF_EXTRACT_ROOT" "$BUILD_DIR" "$STAGE_DIR"

verify_archive() {
  local archive="$1"
  local actual_sha1 actual_sha256
  actual_sha1="$(shasum -a 1 "$archive" | awk '{print $1}')"
  actual_sha256="$(shasum -a 256 "$archive" | awk '{print $1}')"
  if [ "$actual_sha1" != "$CEF_EXPECTED_SHA1" ]; then
    echo "error: CEF archive SHA-1 mismatch for $archive" >&2
    echo "  expected: $CEF_EXPECTED_SHA1" >&2
    echo "  actual:   $actual_sha1" >&2
    exit 1
  fi
  if [ "$actual_sha256" != "$CEF_EXPECTED_SHA256" ]; then
    echo "error: CEF archive SHA-256 mismatch for $archive" >&2
    echo "  expected: $CEF_EXPECTED_SHA256" >&2
    echo "  actual:   $actual_sha256" >&2
    exit 1
  fi
}

if [ -z "$CEF_DIR" ]; then
  CEF_DIR="${CEF_EXTRACT_ROOT}/cef_binary_${CEF_VERSION}_macosarm64_minimal"
  ARCHIVE_PATH="${DOWNLOADS_DIR}/${CEF_ARCHIVE_NAME}"

  if [ ! -f "$ARCHIVE_PATH" ]; then
    echo "Downloading pinned official CEF ${CEF_VERSION} (macosarm64 minimal)..."
    tmp_dl="${ARCHIVE_PATH}.partial.$$"
    trap 'rm -f "$tmp_dl"' EXIT
    curl -fsSL "$CEF_DOWNLOAD_URL" -o "$tmp_dl"
    verify_archive "$tmp_dl"
    mv -f "$tmp_dl" "$ARCHIVE_PATH"
    trap - EXIT
  else
    echo "Verifying cached CEF archive at ${ARCHIVE_PATH}..."
    verify_archive "$ARCHIVE_PATH"
  fi

  if [ ! -d "${CEF_DIR}/Release/Chromium Embedded Framework.framework" ]; then
    echo "Extracting CEF distribution into ${CEF_EXTRACT_ROOT}..."
    tar -xJf "$ARCHIVE_PATH" -C "$CEF_EXTRACT_ROOT"
  fi
fi

[ -d "${CEF_DIR}/Release/Chromium Embedded Framework.framework" ] || {
  echo "error: CEF framework not found under ${CEF_DIR}/Release" >&2
  exit 1
}

echo "Configuring CMake build in ${BUILD_DIR}..."
DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
XCODE_SDK="${DEV_DIR}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
if [ -d "$XCODE_SDK" ]; then
  SDK_PATH="$XCODE_SDK"
else
  SDK_PATH="$(xcrun --show-sdk-path)"
fi
CC_BIN="$(xcrun --find clang)"
CXX_BIN="$(xcrun --find clang++)"

if [ ! -f "$BUILD_DIR/CMakeCache.txt" ]; then
  cmake -S "$SCRIPT_DIR" -B "$BUILD_DIR" \
    -DCEF_ROOT="$CEF_DIR" \
    -DCMAKE_BUILD_TYPE="$BUILD_TYPE" \
    -DPROJECT_ARCH=arm64 \
    -DCMAKE_C_COMPILER="$CC_BIN" \
    -DCMAKE_CXX_COMPILER="$CXX_BIN" \
    -DCMAKE_OSX_SYSROOT="$SDK_PATH"
fi

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
echo "Building libcef_dll_wrapper, libbarc_chromium_bridge.dylib, and barc_chromium_helper (-j${JOBS})..."
cmake --build "$BUILD_DIR" --target barc_chromium_bridge barc_chromium_helper -- -j"$JOBS"

BRIDGE_DYLIB="${BUILD_DIR}/libbarc_chromium_bridge.dylib"
HELPER_BIN="${BUILD_DIR}/barc_chromium_helper"
[ -f "$BRIDGE_DYLIB" ] || { echo "error: missing built bridge dylib at ${BRIDGE_DYLIB}" >&2; exit 1; }
[ -x "$HELPER_BIN" ] || { echo "error: missing built helper binary at ${HELPER_BIN}" >&2; exit 1; }

echo "Staging native Chromium artifacts into ${STAGE_DIR}..."
rm -rf "${STAGE_DIR}/Chromium Embedded Framework.framework"
mkdir -p "${STAGE_DIR}/Chromium Embedded Framework.framework/Versions/A"

ditto "${CEF_DIR}/Release/Chromium Embedded Framework.framework" \
      "${STAGE_DIR}/Chromium Embedded Framework.framework/Versions/A"

(
  cd "${STAGE_DIR}/Chromium Embedded Framework.framework"
  ln -sfn "Versions/A/Chromium Embedded Framework" "Chromium Embedded Framework"
  ln -sfn "Versions/A/Libraries" "Libraries"
  ln -sfn "Versions/A/Resources" "Resources"
  cd Versions
  ln -sfn "A" "Current"
)

cp -f "$BRIDGE_DYLIB" "${STAGE_DIR}/libbarc_chromium_bridge.dylib"
install_name_tool -id "@rpath/libbarc_chromium_bridge.dylib" "${STAGE_DIR}/libbarc_chromium_bridge.dylib"
chmod 0755 "${STAGE_DIR}/libbarc_chromium_bridge.dylib"

cp -f "$HELPER_BIN" "${STAGE_DIR}/barc_chromium_helper"
chmod 0755 "${STAGE_DIR}/barc_chromium_helper"

cat > "${STAGE_DIR}/manifest.json" <<EOF
{
  "cef_version": "${CEF_VERSION}",
  "arch": "arm64",
  "archive_sha1": "${CEF_EXPECTED_SHA1}",
  "archive_sha256": "${CEF_EXPECTED_SHA256}",
  "sandbox_enabled": true,
  "bridge_library": "libbarc_chromium_bridge.dylib",
  "helper_binary": "barc_chromium_helper"
}
EOF

echo "Staged native Chromium CEF artifacts:"
echo "  Bridge:    ${STAGE_DIR}/libbarc_chromium_bridge.dylib"
echo "  Helper:    ${STAGE_DIR}/barc_chromium_helper"
echo "  Framework: ${STAGE_DIR}/Chromium Embedded Framework.framework"

if [ -n "$BUNDLE_APP" ]; then
  BUNDLE_ARGS=(--stage-dir "$STAGE_DIR" --app "$BUNDLE_APP" --bundle-id "$BUNDLE_ID")
  if [ -n "$BUNDLE_APP_NAME" ]; then
    BUNDLE_ARGS+=(--app-name "$BUNDLE_APP_NAME")
  fi
  if [ -n "$DEV_ID" ]; then
    BUNDLE_ARGS+=(--dev-id "$DEV_ID")
  fi
  "${SCRIPT_DIR}/bundle-chromium-native.sh" "${BUNDLE_ARGS[@]}"
fi
