#!/usr/bin/env bash
# Bundles Barc-CustomWebKit.app with RustCore (libbarc_core.dylib) and custom-compiled WebKit frameworks + XPC services.
# Keep the Launch Services process identity intact. An exec into a second
# executable leaves NSRunningApplication.processIdentifier at -1 on macOS 27.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WEBKIT_BUILD="${WEBKIT_BUILD:-/Volumes/DiskC/browsermigration/barc-webkit/WebKitBuild/Release}"
RUST_DYLIB="$ROOT_DIR/RustCore/target/release/libbarc_core.dylib"
APP_BUNDLE="${1:-$ROOT_DIR/build/Barc-CustomWebKit.app}"
ENTITLEMENTS="$ROOT_DIR/Resources/Barc.entitlements"
BUNDLE_ID="io.github.mcgri.Barc"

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

# Sign strictly inside-out, preserving XPC service entitlements (such as allow-jit on WebContent)
echo "Signing nested dylibs, XPC services, frameworks, executables, and app bundle..."
codesign --force --sign - "$FRAMEWORKS/libbarc_core.dylib"
codesign --force --sign - "$FRAMEWORKS/libbarc_swift_cache.dylib"
for dylib in "$FRAMEWORKS"/libANGLE-shared.dylib "$FRAMEWORKS"/libwebrtc.dylib; do
  [ -f "$dylib" ] && codesign --force --sign - "$dylib"
done

WK_SWIFT="$FRAMEWORKS/WebKit.framework/Versions/A/Frameworks/libWebKitSwift.dylib"
[ -f "$WK_SWIFT" ] && codesign --force --sign - "$WK_SWIFT"

for xpc in "$XPC_DIR"/*.xpc; do
  [ -d "$xpc" ] || continue
  xpc_name="$(basename "$xpc")"
  ent_file="$TMP_SRC/${xpc_name}.entitlements"
  codesign -d --entitlements - --xml "$xpc" > "$ent_file" 2>/dev/null || true
  executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$xpc/Contents/Info.plist")"
  cp "$TMP_SRC/service" "$xpc/Contents/MacOS/$executable"
  if [ -s "$ent_file" ] && grep -q "<plist" "$ent_file"; then
    codesign --force --sign - --entitlements "$ent_file" "$xpc"
  else
    codesign --force --sign - "$xpc"
  fi
done

for name in "${CUSTOM_FRAMEWORKS[@]}"; do
  [ -d "$FRAMEWORKS/${name}.framework" ] && codesign --force --sign - "$FRAMEWORKS/${name}.framework"
done

if [ -n "${VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP_BUNDLE/Contents/Info.plist"
fi
if [ -n "${BUILD_NUMBER:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP_BUNDLE/Contents/Info.plist"
fi

codesign --force --sign - --identifier "$BUNDLE_ID" --entitlements "$ENTITLEMENTS" "$APP_BUNDLE"

echo "Done! Built self-contained custom-WebKit + RustCore bundle at:"
du -sh "$APP_BUNDLE"
