#!/usr/bin/env bash
# Builds an installable arm64 release (Barc.app, .pkg, .dmg, SHA256SUMS.txt)
# containing RustCore (libbarc_core.dylib) and custom-compiled WebKit frameworks.
set -euo pipefail
cd "$(dirname "$0")/.."

version="${1:-}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Usage: Tools/package-custom-webkit-release.sh X.Y.Z [output-directory]" >&2
  exit 2
fi

out="${2:-build/releases/$version}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
app="$out/Barc.app"
stem="Barc-$version-arm64"
build_number="${BUILD_NUMBER:-$(( $(git rev-list --count HEAD 2>/dev/null || echo 303) + 1 ))}"

# Package a tested combined app, or build one from the local framework tree.
unset RAM_LOG
if [[ -n "${BARC_STAGED_APP:-}" ]]; then
  test ! -e "$app"
  codesign --verify --deep --strict "$BARC_STAGED_APP"
  ditto --noextattr --norsrc "$BARC_STAGED_APP" "$app"
else
  BLOOD_ENGINE=1 BLOOD_NATIVE_BINARY="$PWD/_local/blood-native/barc-blood-persistent-engine" \
    ./Tools/bundle-custom-webkit.sh "$app"
  ./Tools/chromium-native/bundle-chromium-native.sh --stage-dir "$HOME/AgentWork/scratch/barc-native-chromium/staging" \
    --app "$app" --app-name Barc --bundle-id io.github.mcgri.Barc --entitlements Resources/Barc.entitlements
fi
test -x "$app/Contents/MacOS/barc-blood-native-engine"
test -d "$app/Contents/Frameworks/Chromium Embedded Framework.framework"
test -f "$app/Contents/Frameworks/WebKit.framework/Versions/A/WebKit"
otool -l "$app/Contents/MacOS/Barc" | grep -F 'DYLD_FRAMEWORK_PATH=@executable_path/../Frameworks' >/dev/null
plist="$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" -c "Set :CFBundleVersion $build_number" -c "Set :LSMinimumSystemVersion 26.5" "$plist"
licenses="$app/Contents/Resources/LICENSES"
blood="${BLOOD_SOURCE_DIR:-$HOME/AgentWork/scratch/barc-review/blood-browser-0.1.13}"
cp "$blood/LICENSE" "$licenses/Blood.txt"
cp "$blood/THIRD-PARTY.md" "$licenses/Blood-dependencies.md"
cp "$blood/UNICODE-LICENSE.txt" "$licenses/Blood-Unicode.txt"
cp "$HOME"/AgentWork/scratch/barc-native-chromium/cef/cef_binary_*/LICENSE.txt "$licenses/CEF.txt"
cp ../barc-webkit/Source/WebCore/LICENSE-* ../barc-webkit/Source/WTF/LICENSE* "$licenses/"
cp ../barc-webkit/Source/WebKitLegacy/LICENSE "$licenses/WebKitLegacy.txt"
cp Tools/webkit-patches/barc-minimal-ram.patch "$licenses/"
echo "WebKit aa9b09cf670187495dc2426b0c06e5f3c86e52d7 from https://github.com/WebKit/WebKit with the enclosed patch." > "$licenses/WebKit-source.txt"
python3 Tools/prepare-custom-release.py "$app"

if grep -q "barc-local-ram-log" "$app/Contents/MacOS/Barc"; then
  echo "error: local RAM history log found in release binary; refusing to package." >&2
  exit 1
fi
echo "Verifying strict deep code signature..."
codesign --verify --strict --deep "$app"
python3 Tools/check-release-paths.py "$app"

echo "Building installer package ($stem.pkg)..."
COPYFILE_DISABLE=1 pkgbuild \
  --component "$app" \
  --install-location /Applications \
  --identifier io.github.mcgri.Barc \
  --version "$version" \
  "$out/$stem.pkg"

pkgutil --payload-files "$out/$stem.pkg" > "$out/package-files.txt"
if grep -E '(^|/)(\.git|_local|session\.json|History|Cookies|Login Data)(/|$)' "$out/package-files.txt"; then
  echo "error: unexpected private working data in installer payload." >&2
  exit 1
fi

echo "Building disk image ($stem.dmg)..."
stage="$(mktemp -d "$out/.dmg-staging.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
ditto --noextattr --norsrc "$app" "$stage/Barc.app"
ln -s /Applications "$stage/Applications"
cat > "$stage/INSTALL.txt" <<INSTALL
Barc $version (Apple Silicon, Custom WebKit + RustCore)

Requires macOS 26.5 or later on Apple Silicon (arm64).
Drag Barc.app onto Applications, then open Barc from Applications.

Custom WebKit is the default. Blood and Chromium are experimental per-tab options.
Logins are separate for each engine. Keep the app and its frameworks together.
The app is ad-hoc signed and unnotarized. The installer package is unsigned.

INSTALL

hdiutil create -ov -volname "Barc $version" -fs HFS+ -format UDZO -srcfolder "$stage" "$out/$stem.dmg"
hdiutil verify "$out/$stem.dmg"

(
  cd "$out"
  shasum -a 256 "$stem.dmg" "$stem.pkg" > SHA256SUMS.txt
)

echo "Installable release $version (build $build_number) ready in $out:"
ls -lh "$out/$stem.dmg" "$out/$stem.pkg" "$out/SHA256SUMS.txt"
