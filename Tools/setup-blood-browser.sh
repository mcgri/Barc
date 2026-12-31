#!/usr/bin/env bash
# Opt-in setup for the experimental Blood Browser engine helper (Apple Silicon).
#
# Downloads (or copies from --from <path>) the pinned Blood Browser v0.1.13
# macOS arm64 binary, verifies its SHA-256 checksum, and stages it into the
# gitignored `_local/blood-browser/blood-browser` path so `make bundle-blood`
# (or `make bundle BLOOD_ENGINE=1`) can embed and sign it without committing
# any third-party binaries to the repository.
#
# Usage:
#   ./Tools/setup-blood-browser.sh
#   ./Tools/setup-blood-browser.sh --from /path/to/verified/blood-browser
#   ./Tools/setup-blood-browser.sh --dest /custom/path/blood-browser
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="v0.1.13"
DOWNLOAD_URL="https://github.com/context-dot-dev/blood-browser/releases/download/${VERSION}/blood-browser-macos-arm64.gz"
ARCHIVE_SHA256="6674566a99cc9cb6281ff1d41730f16f9cdbfd57c659cea3025d3b0fd34c5c8e"
BINARY_SHA256="abc9d36c7c8b5c6660876173fe86840939603671f94dc669e919f367f98d4dc2"

FROM_PATH=""
DEST_PATH="${ROOT_DIR}/_local/blood-browser/blood-browser"

while [ $# -gt 0 ]; do
  case "$1" in
    --from)
      [ $# -ge 2 ] || { echo "error: --from requires a file path" >&2; exit 2; }
      FROM_PATH="$2"
      shift 2
      ;;
    --dest)
      [ $# -ge 2 ] || { echo "error: --dest requires a file path" >&2; exit 2; }
      DEST_PATH="$2"
      shift 2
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

if [ "$(uname -sm)" != "Darwin arm64" ]; then
  echo "error: experimental Blood Browser engine requires Apple Silicon (Darwin arm64)." >&2
  exit 1
fi

verify_binary() {
  local path="$1"
  local actual
  actual="$(shasum -a 256 "$path" | awk '{print $1}')"
  if [ "$actual" != "$BINARY_SHA256" ]; then
    echo "error: SHA-256 mismatch for Blood Browser binary at $path" >&2
    echo "  expected: $BINARY_SHA256" >&2
    echo "  actual:   $actual" >&2
    exit 1
  fi
}

mkdir -p "$(dirname "$DEST_PATH")"

if [ -f "$DEST_PATH" ] && [ -z "$FROM_PATH" ]; then
  if [ "$(shasum -a 256 "$DEST_PATH" | awk '{print $1}')" = "$BINARY_SHA256" ]; then
    chmod 0755 "$DEST_PATH"
    echo "Blood Browser ${VERSION} already staged and verified at ${DEST_PATH}"
    exit 0
  fi
fi

tmp_base="${TMPDIR:-/tmp}"
tmp_dir="$(mktemp -d "${tmp_base%/}/barc-blood-setup.XXXXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

if [ -n "$FROM_PATH" ]; then
  [ -f "$FROM_PATH" ] || { echo "error: source binary not found: $FROM_PATH" >&2; exit 1; }
  verify_binary "$FROM_PATH"
  cp "$FROM_PATH" "$tmp_dir/blood-browser"
else
  echo "Downloading Blood Browser ${VERSION} (macos-arm64)..."
  curl -fsSL "$DOWNLOAD_URL" -o "$tmp_dir/blood.gz"
  printf '%s  %s\n' "$ARCHIVE_SHA256" "$tmp_dir/blood.gz" | shasum -a 256 -c -
  gzip -dc "$tmp_dir/blood.gz" > "$tmp_dir/blood-browser"
  verify_binary "$tmp_dir/blood-browser"
fi

chmod 0755 "$tmp_dir/blood-browser"
mv -f "$tmp_dir/blood-browser" "$DEST_PATH"
echo "Staged verified Blood Browser ${VERSION} binary at ${DEST_PATH}"
