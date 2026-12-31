#!/usr/bin/env bash
# Bundles staged native Chromium (CEF) bridge, versioned framework, and all 5
# sandboxed macOS Helper.app bundles into an existing .app bundle, and signs
# nested components inside-out.
#
# Usage:
#   ./Tools/chromium-native/bundle-chromium-native.sh \
#     --stage-dir ~/AgentWork/scratch/barc-native-chromium/staging \
#     --app /path/to/Barc.app \
#     [--app-name Barc] \
#     [--bundle-id io.github.mcgri.Barc] \
#     [--dev-id "Developer ID Application: ..."] \
#     [--entitlements Resources/Barc.entitlements]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HELPER_ENTITLEMENTS="${SCRIPT_DIR}/entitlements/helper.entitlements"

STAGE_DIR="${BARC_CHROMIUM_WORK_DIR:-$HOME/AgentWork/scratch/barc-native-chromium}/staging"
APP_BUNDLE=""
APP_NAME=""
BUNDLE_ID=""
DEV_ID="${DEV_ID:-}"
APP_ENTITLEMENTS=""
SKIP_APP_RESIGN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --stage-dir)
      [ $# -ge 2 ] || { echo "error: --stage-dir requires a path" >&2; exit 2; }
      STAGE_DIR="$2"
      shift 2
      ;;
    --app)
      [ $# -ge 2 ] || { echo "error: --app requires a .app path" >&2; exit 2; }
      APP_BUNDLE="$2"
      shift 2
      ;;
    --app-name)
      [ $# -ge 2 ] || { echo "error: --app-name requires a name" >&2; exit 2; }
      APP_NAME="$2"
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
    --entitlements)
      [ $# -ge 2 ] || { echo "error: --entitlements requires a path" >&2; exit 2; }
      APP_ENTITLEMENTS="$2"
      shift 2
      ;;
    --skip-app-resign)
      SKIP_APP_RESIGN=1
      shift
      ;;
    -h|--help)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

[ -n "$APP_BUNDLE" ] || { echo "error: --app /path/to/App.app is required" >&2; exit 2; }
[ -d "$APP_BUNDLE/Contents" ] || { echo "error: invalid app bundle: $APP_BUNDLE" >&2; exit 1; }
[ -f "$STAGE_DIR/libbarc_chromium_bridge.dylib" ] || { echo "error: missing staged bridge in $STAGE_DIR; run build-chromium-native.sh first" >&2; exit 1; }
[ -x "$STAGE_DIR/barc_chromium_helper" ] || { echo "error: missing staged helper in $STAGE_DIR; run build-chromium-native.sh first" >&2; exit 1; }
[ -d "$STAGE_DIR/Chromium Embedded Framework.framework" ] || { echo "error: missing staged CEF framework in $STAGE_DIR" >&2; exit 1; }

if [ -z "$APP_NAME" ]; then
  APP_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || basename "$APP_BUNDLE" .app)"
fi
if [ -z "$BUNDLE_ID" ]; then
  BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || echo "io.github.mcgri.Barc")"
fi

FRAMEWORKS_DIR="${APP_BUNDLE}/Contents/Frameworks"
mkdir -p "$FRAMEWORKS_DIR"

echo "Installing native Chromium framework and bridge into ${APP_BUNDLE}..."
rm -rf "${FRAMEWORKS_DIR}/Chromium Embedded Framework.framework"
ditto "${STAGE_DIR}/Chromium Embedded Framework.framework" \
      "${FRAMEWORKS_DIR}/Chromium Embedded Framework.framework"

cp -f "${STAGE_DIR}/libbarc_chromium_bridge.dylib" \
      "${FRAMEWORKS_DIR}/libbarc_chromium_bridge.dylib"
chmod 0755 "${FRAMEWORKS_DIR}/libbarc_chromium_bridge.dylib"

# Create all 5 macOS CEF helper bundles expected by Chromium's process launcher.
HELPER_SPECS=(
  "::helper"
  " (Alerts):Alerts:.alerts"
  " (GPU):GPU:.gpu"
  " (Plugin):Plugin:.plugin"
  " (Renderer):Renderer:.renderer"
)

for spec in "${HELPER_SPECS[@]}"; do
  suffix="${spec%%:*}"
  rest="${spec#*:}"
  plist_suffix="${rest#*:}"
  if [ "$plist_suffix" = "helper" ]; then
    helper_id="${BUNDLE_ID}.helper"
  else
    helper_id="${BUNDLE_ID}.helper${plist_suffix}"
  fi

  helper_name="${APP_NAME} Helper${suffix}"
  helper_app="${FRAMEWORKS_DIR}/${helper_name}.app"
  rm -rf "$helper_app"
  mkdir -p "${helper_app}/Contents/MacOS" "${helper_app}/Contents/Resources"
  cp -f "${STAGE_DIR}/barc_chromium_helper" "${helper_app}/Contents/MacOS/${helper_name}"
  chmod 0755 "${helper_app}/Contents/MacOS/${helper_name}"
  printf 'APPL????' > "${helper_app}/Contents/PkgInfo"

  cat > "${helper_app}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>${helper_name}</string>
	<key>CFBundleExecutable</key>
	<string>${helper_name}</string>
	<key>CFBundleIdentifier</key>
	<string>${helper_id}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${helper_name}</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSBackgroundOnly</key>
	<true/>
	<key>LSUIElement</key>
	<true/>
	<key>NSSupportsAutomaticGraphicsSwitching</key>
	<true/>
</dict>
</plist>
EOF
done

sign_item() {
  local target="$1"
  local entitlements="${2:-}"
  if [ -n "$DEV_ID" ]; then
    if [ -n "$entitlements" ] && [ -f "$entitlements" ]; then
      codesign --force --sign "$DEV_ID" --options runtime --timestamp --entitlements "$entitlements" "$target"
    else
      codesign --force --sign "$DEV_ID" --options runtime --timestamp "$target"
    fi
  else
    if [ -n "$entitlements" ] && [ -f "$entitlements" ]; then
      codesign --force --sign - --entitlements "$entitlements" "$target"
    else
      codesign --force --sign - "$target"
    fi
  fi
}

echo "Code-signing Chromium framework, bridge, and helper bundles inside-out..."
CEF_FW="${FRAMEWORKS_DIR}/Chromium Embedded Framework.framework"
for dylib in "${CEF_FW}/Versions/A/Libraries/"*.dylib; do
  [ -f "$dylib" ] && sign_item "$dylib"
done
sign_item "${CEF_FW}/Versions/A/Chromium Embedded Framework"
sign_item "$CEF_FW"
sign_item "${FRAMEWORKS_DIR}/libbarc_chromium_bridge.dylib"

for spec in "${HELPER_SPECS[@]}"; do
  suffix="${spec%%:*}"
  helper_app="${FRAMEWORKS_DIR}/${APP_NAME} Helper${suffix}.app"
  if [ -n "$DEV_ID" ]; then
    sign_item "$helper_app" "$HELPER_ENTITLEMENTS"
  else
    sign_item "$helper_app"
  fi
done

if [ "$SKIP_APP_RESIGN" -eq 0 ]; then
  if [ -n "$APP_ENTITLEMENTS" ] && [ -f "$APP_ENTITLEMENTS" ]; then
    sign_item "$APP_BUNDLE" "$APP_ENTITLEMENTS"
  else
    sign_item "$APP_BUNDLE"
  fi
fi

codesign --verify --strict "$CEF_FW"
codesign --verify --strict "${FRAMEWORKS_DIR}/libbarc_chromium_bridge.dylib"
codesign --verify --strict "${FRAMEWORKS_DIR}/${APP_NAME} Helper.app"
echo "Bundled and verified native Chromium CEF inside ${APP_BUNDLE}"
