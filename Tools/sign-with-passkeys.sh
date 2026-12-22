#!/usr/bin/env bash
# Builds and signs Barc with an Apple-approved provisioning profile carrying
# com.apple.developer.web-browser.public-key-credential (iCloud Passkeys / Touch ID).
#
# Usage:
#   ./Tools/sign-with-passkeys.sh [path/to/Barc.provisionprofile] [--install]
#
# If no profile path is given, searches:
#   1. Resources/Barc.provisionprofile
#   2. ~/Downloads/*.provisionprofile
#   3. ~/Library/Developer/Xcode/UserData/Provisioning Profiles/*.provisionprofile
#   4. ~/Library/MobileDevice/Provisioning Profiles/*.provisionprofile
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="io.github.mcgri.Barc"
PROFILE_ARG=""
DO_INSTALL=0

for arg in "$@"; do
  case "$arg" in
    --install) DO_INSTALL=1 ;;
    -h|--help)
      sed -n '2,13p' "$0"
      exit 0
      ;;
    *) PROFILE_ARG="$arg" ;;
  esac
done

find_profile() {
  if [ -n "$PROFILE_ARG" ]; then
    echo "$PROFILE_ARG"
    return 0
  fi

  python3 - "$ROOT_DIR" "$BUNDLE_ID" <<'PY'
import datetime, glob, os, plistlib, subprocess, sys

root_dir, bundle_id = sys.argv[1], sys.argv[2]
candidates = [
    os.path.join(root_dir, "Resources", "Barc.provisionprofile"),
    *glob.glob(os.path.expanduser("~/Downloads/*.provisionprofile")),
    *glob.glob(os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles/*.provisionprofile")),
    *glob.glob(os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles/*.provisionprofile")),
]

now = datetime.datetime.now(datetime.timezone.utc)
matches = []
for path in candidates:
    if not os.path.isfile(path):
        continue
    try:
        raw = subprocess.check_output(
            ["security", "cms", "-D", "-i", path], stderr=subprocess.DEVNULL
        )
        plist = plistlib.loads(raw)
    except Exception:
        continue
    exp = plist.get("ExpirationDate")
    if isinstance(exp, datetime.datetime):
        if exp.tzinfo is None:
            exp = exp.replace(tzinfo=datetime.timezone.utc)
        if exp < now:
            continue
    ent = plist.get("Entitlements", {})
    app_id = ent.get("com.apple.application-identifier", "")
    if not (app_id.endswith("." + bundle_id) or app_id.endswith(".*")):
        continue
    has_passkeys = ent.get("com.apple.developer.web-browser.public-key-credential") is True
    created = plist.get("CreationDate") or datetime.datetime.min
    matches.append((has_passkeys, created, path))

if not matches:
    sys.exit(1)

matches.sort(key=lambda item: (item[0], item[1]), reverse=True)
print(matches[0][2])
PY
}

PROFILE="$(find_profile || true)"
if [ -z "$PROFILE" ] || [ ! -f "$PROFILE" ]; then
  echo "error: No provisioning profile found for $BUNDLE_ID." >&2
  echo "Download your approved macOS provisioning profile from Apple Developer Portal" >&2
  echo "into ~/Downloads or Resources/Barc.provisionprofile, then re-run:" >&2
  echo "  ./Tools/sign-with-passkeys.sh --install" >&2
  exit 1
fi

echo "Using provisioning profile: $PROFILE"

python3 - "$PROFILE" <<'PY'
import plistlib, subprocess, sys

raw = subprocess.check_output(["security", "cms", "-D", "-i", sys.argv[1]])
p = plistlib.loads(raw)
ent = p.get("Entitlements", {})
name = p.get("Name", "(unnamed)")
app_id = ent.get("com.apple.application-identifier", "(unknown)")
has_pk = ent.get("com.apple.developer.web-browser.public-key-credential") is True
print(f"  Profile Name: {name}")
print(f"  App ID:       {app_id}")
print(f"  Passkeys:     {has_pk}")
if not has_pk:
    print("error: This provisioning profile does NOT contain com.apple.developer.web-browser.public-key-credential = true.", file=sys.stderr)
    print("Enable the managed capability on io.github.mcgri.Barc after Apple approves it, regenerate the profile, and re-run.", file=sys.stderr)
    sys.exit(1)
PY

APP_OUT="$ROOT_DIR/build/Barc-CustomWebKit.app"
PROVISIONING_PROFILE="$PROFILE" "$ROOT_DIR/Tools/bundle-custom-webkit.sh" "$APP_OUT"

echo "Verifying deep strict signature..."
codesign --verify --strict --deep "$APP_OUT"
echo "Signed entitlements:"
codesign -d --entitlements - --xml "$APP_OUT" 2>/dev/null

if [ "$DO_INSTALL" = "1" ]; then
  echo "Installing into /Applications/Barc.app..."
  osascript -e 'tell application "Barc" to quit' 2>/dev/null || true
  sleep 1
  rm -rf /Applications/Barc.app
  ditto "$APP_OUT" /Applications/Barc.app
  codesign --verify --strict --deep /Applications/Barc.app
  echo "Installed! Launching /Applications/Barc.app..."
  open /Applications/Barc.app
fi
