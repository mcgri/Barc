#!/usr/bin/env bash
# Bundles Barc-CustomWebKit.app with RustCore (libbarc_core.dylib) and custom-compiled WebKit frameworks + XPC services.
# Supports ad-hoc signing (default), Apple Development signing, Developer ID signing,
# and embedding an Apple provisioning profile (for managed entitlements such as
# com.apple.developer.web-browser.public-key-credential).
#
# Keep the Launch Services process identity intact. An exec into a second
# executable leaves NSRunningApplication.processIdentifier at -1 on macOS 27.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WEBKIT_BUILD="${WEBKIT_BUILD:-$ROOT_DIR/../barc-webkit/WebKitBuild/Release}"
RUST_DYLIB="$ROOT_DIR/RustCore/target/release/libbarc_core.dylib"
APP_BUNDLE="${1:-$ROOT_DIR/build/Barc-CustomWebKit.app}"
BASE_ENTITLEMENTS="$ROOT_DIR/Resources/Barc.entitlements"
BUNDLE_ID="io.github.mcgri.Barc"
SIGN_IDENTITY="${SIGN_IDENTITY:-${DEV_ID:-}}"
PROVISIONING_PROFILE="${PROVISIONING_PROFILE:-}"

if [ ! -f "$RUST_DYLIB" ]; then
  echo "Building RustCore..."
  cargo build --release --manifest-path "$ROOT_DIR/RustCore/Cargo.toml"
fi

if [ ! -f "$WEBKIT_BUILD/WebKit.framework/Versions/A/WebKit" ]; then
  echo "error: custom WebKit build not found at $WEBKIT_BUILD/WebKit.framework/Versions/A/WebKit" >&2
  exit 1
fi

unset SDKROOT
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
scratch="$HOME/AgentWork/scratch/barc-bundle"
mkdir -p "$scratch"
TMP_SRC="$(mktemp -d "$scratch/xpc.XXXXXX")"
trap 'rm -rf "$TMP_SRC"' EXIT

# Resolve provisioning profile + signing identity + merged entitlements up front
# so misconfiguration fails fast before building.
EFFECTIVE_ENTITLEMENTS="$BASE_ENTITLEMENTS"
IS_DEV_ID=0
HARDENED_RUNTIME="${HARDENED_RUNTIME:-}"

if [ -n "$PROVISIONING_PROFILE" ]; then
  if [ ! -f "$PROVISIONING_PROFILE" ]; then
    echo "error: PROVISIONING_PROFILE not found: $PROVISIONING_PROFILE" >&2
    exit 1
  fi
  PROFILE_PLIST="$TMP_SRC/profile.plist"
  security cms -D -i "$PROVISIONING_PROFILE" > "$PROFILE_PLIST"

  # Auto-match signing identity from the profile's DeveloperCertificates if unset.
  if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="$(python3 - "$PROFILE_PLIST" <<'PY'
import hashlib, plistlib, subprocess, sys

with open(sys.argv[1], "rb") as f:
    profile = plistlib.load(f)

profile_hashes = {
    hashlib.sha1(cert).hexdigest().upper()
    for cert in profile.get("DeveloperCertificates", [])
}
out = subprocess.check_output(
    ["security", "find-identity", "-v", "-p", "codesigning"], text=True
)
for line in out.splitlines():
    parts = line.strip().split()
    if len(parts) >= 2 and parts[1].upper() in profile_hashes:
        print(parts[1].upper())
        sys.exit(0)
sys.exit(1)
PY
    )" || {
      echo "error: no installed signing certificate in Keychain matches $PROVISIONING_PROFILE" >&2
      echo "Available code signing identities:" >&2
      security find-identity -v -p codesigning >&2 || true
      exit 1
    }
  fi
fi

if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="-"
fi

# Detect whether the resolved identity is a Developer ID Application certificate.
if [ "$SIGN_IDENTITY" != "-" ]; then
  IDENTITY_DESC="$(security find-identity -v -p codesigning | grep -F "$SIGN_IDENTITY" | head -n 1 || true)"
  if echo "$IDENTITY_DESC" | grep -q "Developer ID Application:"; then
    IS_DEV_ID=1
  fi
fi

if [ -z "$HARDENED_RUNTIME" ]; then
  if [ "$IS_DEV_ID" = "1" ]; then
    HARDENED_RUNTIME=1
  else
    HARDENED_RUNTIME=0
  fi
fi

SIGN_FLAGS=(--force --sign "$SIGN_IDENTITY")
if [ "$HARDENED_RUNTIME" = "1" ] && [ "$SIGN_IDENTITY" != "-" ]; then
  SIGN_FLAGS+=(--options runtime)
fi
if [ "$IS_DEV_ID" = "1" ]; then
  SIGN_FLAGS+=(--timestamp)
fi

if [ -n "$PROVISIONING_PROFILE" ] || [ "$HARDENED_RUNTIME" = "1" ]; then
  EFFECTIVE_ENTITLEMENTS="$TMP_SRC/Barc.merged.entitlements"
  python3 - "$BASE_ENTITLEMENTS" "${PROFILE_PLIST:-}" "$BUNDLE_ID" "$IS_DEV_ID" "$HARDENED_RUNTIME" "$EFFECTIVE_ENTITLEMENTS" <<'PY'
import plistlib, sys

base_path, profile_path, bundle_id, is_dev_id, hardened, out_path = sys.argv[1:]
with open(base_path, "rb") as f:
    ent = plistlib.load(f)

if profile_path:
    with open(profile_path, "rb") as f:
        profile = plistlib.load(f)
    p_ent = profile.get("Entitlements", {})
    team_id = p_ent.get("com.apple.developer.team-identifier") or (profile.get("TeamIdentifier") or [""])[0]
    app_id = p_ent.get("com.apple.application-identifier", "")
    if team_id:
        ent["com.apple.developer.team-identifier"] = team_id
        if app_id.endswith(".*") or not app_id:
            ent["com.apple.application-identifier"] = f"{team_id}.{bundle_id}"
        else:
            ent["com.apple.application-identifier"] = app_id
    if p_ent.get("com.apple.developer.web-browser.public-key-credential") is True:
        ent["com.apple.developer.web-browser.public-key-credential"] = True
    if "keychain-access-groups" in p_ent:
        groups = []
        for g in p_ent["keychain-access-groups"]:
            if g.endswith(".*") and team_id:
                groups.append(f"{team_id}.{bundle_id}")
            else:
                groups.append(g)
        ent["keychain-access-groups"] = groups
    if is_dev_id != "1" and p_ent.get("com.apple.security.get-task-allow") is True:
        ent["com.apple.security.get-task-allow"] = True

if hardened == "1":
    # Custom WebKit is loaded via LC_DYLD_ENVIRONMENT (DYLD_FRAMEWORK_PATH).
    # Hardened Runtime strips DYLD_* env vars unless this entitlement is present.
    ent["com.apple.security.cs.allow-dyld-environment-variables"] = True

with open(out_path, "wb") as f:
    plistlib.dump(ent, f)
PY
fi

# Linked weakly: Barc still launches, only slower, if this file is ever missing.
SWIFT_CACHE_DYLIB="$TMP_SRC/libbarc_swift_cache.dylib"
xcrun --sdk macosx clang -O2 -arch arm64 -mmacosx-version-min=14.0 -dynamiclib \
  -install_name "@executable_path/../Frameworks/libbarc_swift_cache.dylib" \
  "$ROOT_DIR/Tools/launch-support/swift-conformance-cache.c" -o "$SWIFT_CACHE_DYLIB"

echo "Building fresh base Barc bundle into $APP_BUNDLE..."
make -C "$ROOT_DIR" bundle APP_BUNDLE="$APP_BUNDLE" \
    WEBKIT_LINK_FLAGS="-Xlinker -weak_library -Xlinker $SWIFT_CACHE_DYLIB "'-Xlinker -dyld_env -Xlinker DYLD_FRAMEWORK_PATH=@executable_path/../Frameworks -Xlinker -dyld_env -Xlinker DYLD_LIBRARY_PATH=@executable_path/../Frameworks'

FRAMEWORKS="$APP_BUNDLE/Contents/Frameworks"
mkdir -p "$FRAMEWORKS"

echo "Copying RustCore (libbarc_core.dylib)..."
cp -f "$RUST_DYLIB" "$FRAMEWORKS/libbarc_core.dylib"
install_name_tool -id "@rpath/libbarc_core.dylib" "$FRAMEWORKS/libbarc_core.dylib"
cp -f "$SWIFT_CACHE_DYLIB" "$FRAMEWORKS/"

CUSTOM_FRAMEWORKS=(
  JavaScriptCore
  WebGPU
  WebInspectorUI
  WebCore
  WebKitLegacy
  WebKit
)

echo "Copying custom WebKit frameworks from $WEBKIT_BUILD..."
for name in "${CUSTOM_FRAMEWORKS[@]}"; do
  fw="${name}.framework"
  if [ -d "$WEBKIT_BUILD/$fw" ]; then
    rm -rf "$FRAMEWORKS/$fw"
    ditto "$WEBKIT_BUILD/$fw" "$FRAMEWORKS/$fw"
    # Strip Headers / PrivateHeaders / Modules to keep app size compact
    rm -rf "$FRAMEWORKS/$fw/Headers" "$FRAMEWORKS/$fw/PrivateHeaders" "$FRAMEWORKS/$fw/Modules" \
           "$FRAMEWORKS/$fw/Versions/A/Headers" "$FRAMEWORKS/$fw/Versions/A/PrivateHeaders" "$FRAMEWORKS/$fw/Versions/A/Modules" 2>/dev/null || true
  fi
done

# Materialize XPCServices inside WebKit.framework (in WebKitBuild they are symlinks to ../../../../com.apple.WebKit.*.xpc)
XPC_DIR="$FRAMEWORKS/WebKit.framework/Versions/A/XPCServices"
mkdir -p "$XPC_DIR"
echo "Materializing custom WebKit XPC services..."
for xpc_src in "$WEBKIT_BUILD"/com.apple.WebKit.*.xpc; do
  [ -d "$xpc_src" ] || continue
  xpc_name="$(basename "$xpc_src")"
  rm -rf "$XPC_DIR/$xpc_name"
  ditto "$xpc_src" "$XPC_DIR/$xpc_name"
done

# Copy companion dylibs built by WebKit (libwebrtc.dylib, libANGLE-shared.dylib)
for dylib in "$WEBKIT_BUILD"/*.dylib; do
  [ -e "$dylib" ] || continue
  base="$(basename "$dylib")"
  case "$base" in
    *TestSupport*|*TestingInterop*|*DumpRenderTree*|*TestRunner*) continue ;;
  esac
  cp -f "$dylib" "$FRAMEWORKS/$base"
done

# dyld load commands are local to each process. Link the same WKXPCServiceMain
# stub as WebKit's AuxiliaryProcessMain.cpp with paths relative to each XPC.
# Otherwise the services load the system WebKit into a custom WebKit session.
xpc_frameworks='@executable_path/../../../../../../..'
xcrun clang -O2 -arch arm64 -isysroot "$(xcrun --sdk macosx --show-sdk-path)" \
  -F"$FRAMEWORKS" -framework WebKit \
  "-Wl,-dyld_env,DYLD_FRAMEWORK_PATH=$xpc_frameworks,-dyld_env,DYLD_LIBRARY_PATH=$xpc_frameworks" \
  -x c - -o "$TMP_SRC/service" <<'EOF'
extern int WKXPCServiceMain(int, const char **);
int main(int argc, const char **argv) { return WKXPCServiceMain(argc, argv); }
EOF

# Local symbols are 130 MB of the bundle and only serve crash reports, which the
# build in $WEBKIT_BUILD can still decode: stripping keeps each image's UUID.
if [ "${KEEP_SYMBOLS:-0}" != 1 ]; then
  echo "Stripping local symbols..."
  for name in JavaScriptCore WebCore WebGPU WebKit WebKitLegacy; do
    xcrun strip -x "$FRAMEWORKS/$name.framework/Versions/A/$name" 2>/dev/null
  done
  for dylib in "$FRAMEWORKS"/libANGLE-shared.dylib "$FRAMEWORKS"/libwebrtc.dylib; do
    [ -f "$dylib" ] && xcrun strip -x "$dylib" 2>/dev/null
  done
fi

if [ -n "$PROVISIONING_PROFILE" ]; then
  echo "Embedding provisioning profile..."
  cp -f "$PROVISIONING_PROFILE" "$APP_BUNDLE/Contents/embedded.provisionprofile"
fi

# Sign strictly inside-out, preserving XPC service entitlements (such as allow-jit on WebContent)
echo "Signing nested dylibs, XPC services, frameworks, executables, and app bundle (identity: $SIGN_IDENTITY, hardened=$HARDENED_RUNTIME)..."
codesign "${SIGN_FLAGS[@]}" "$FRAMEWORKS/libbarc_core.dylib"
codesign "${SIGN_FLAGS[@]}" "$FRAMEWORKS/libbarc_swift_cache.dylib"
for dylib in "$FRAMEWORKS"/libANGLE-shared.dylib "$FRAMEWORKS"/libwebrtc.dylib; do
  [ -f "$dylib" ] && codesign "${SIGN_FLAGS[@]}" "$dylib"
done

WK_SWIFT="$FRAMEWORKS/WebKit.framework/Versions/A/Frameworks/libWebKitSwift.dylib"
[ -f "$WK_SWIFT" ] && codesign "${SIGN_FLAGS[@]}" "$WK_SWIFT"

for xpc in "$XPC_DIR"/*.xpc; do
  [ -d "$xpc" ] || continue
  xpc_name="$(basename "$xpc")"
  raw_ent="$TMP_SRC/${xpc_name}.raw.entitlements"
  ent_file="$TMP_SRC/${xpc_name}.entitlements"
  codesign -d --entitlements - --xml "$xpc" > "$raw_ent" 2>/dev/null || true
  executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$xpc/Contents/Info.plist")"
  cp "$TMP_SRC/service" "$xpc/Contents/MacOS/$executable"

  python3 - "$raw_ent" "$ent_file" "$IS_DEV_ID" "$HARDENED_RUNTIME" "$SIGN_IDENTITY" <<'PY'
import os, plistlib, sys

raw_path, out_path, is_dev_id, hardened, sign_id = sys.argv[1:]
ent = {}
if os.path.exists(raw_path) and os.path.getsize(raw_path) > 0:
    try:
        with open(raw_path, "rb") as f:
            ent = plistlib.load(f)
    except Exception:
        ent = {}

if sign_id != "-":
    # Drop Apple-internal fatal-exceptions entitlement not permitted in non-Apple certs.
    ent.pop("com.apple.security.fatal-exceptions", None)
    # Strip get-task-allow for Developer ID notarization (and non-debug XPC signing).
    if is_dev_id == "1":
        ent.pop("com.apple.security.get-task-allow", None)

if hardened == "1":
    ent["com.apple.security.cs.allow-dyld-environment-variables"] = True

if ent:
    with open(out_path, "wb") as f:
        plistlib.dump(ent, f)
PY

  if [ -s "$ent_file" ]; then
    codesign "${SIGN_FLAGS[@]}" --entitlements "$ent_file" "$xpc"
  else
    codesign "${SIGN_FLAGS[@]}" "$xpc"
  fi
done

for name in "${CUSTOM_FRAMEWORKS[@]}"; do
  [ -d "$FRAMEWORKS/${name}.framework" ] && codesign "${SIGN_FLAGS[@]}" "$FRAMEWORKS/${name}.framework"
done

if [ -f "$APP_BUNDLE/Contents/MacOS/barc-control" ]; then
  codesign "${SIGN_FLAGS[@]}" "$APP_BUNDLE/Contents/MacOS/barc-control"
fi

if [ -n "${VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP_BUNDLE/Contents/Info.plist"
fi
if [ -n "${BUILD_NUMBER:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP_BUNDLE/Contents/Info.plist"
fi

codesign "${SIGN_FLAGS[@]}" --identifier "$BUNDLE_ID" --entitlements "$EFFECTIVE_ENTITLEMENTS" "$APP_BUNDLE"

echo "Done! Built self-contained custom-WebKit + RustCore bundle at:"
du -sh "$APP_BUNDLE"
