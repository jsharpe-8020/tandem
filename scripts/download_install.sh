#!/bin/sh
# Remote DMG installer for Tandem on Apple silicon macOS 14+:
#   curl -fsSL https://raw.githubusercontent.com/jsharpe-8020/tandem/main/scripts/download_install.sh | sh
# Optional env vars: TANDEM_REF=v3.4.0, TANDEM_APP=/path/Tandem.app, TANDEM_NO_START=1
set -eu

REPO_URL="https://github.com/jsharpe-8020/tandem"
REF="${TANDEM_REF:-}"
APP="${TANDEM_APP:-$HOME/Applications/Tandem.app}"

if [ "$(uname)" != Darwin ] || [ "$(uname -m)" != arm64 ]; then
  echo "Tandem requires macOS on Apple silicon (arm64)." >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'hdiutil detach -quiet "$tmp/mnt" 2>/dev/null || true; rm -rf "$tmp"' EXIT

if [ -n "$REF" ]; then
  URL="$REPO_URL/releases/download/$REF/Tandem.dmg"
else
  URL="$REPO_URL/releases/latest/download/Tandem.dmg"
fi

echo "Downloading $URL..."
curl -fL --progress-bar -o "$tmp/Tandem.dmg" "$URL"

mkdir -p "$tmp/mnt"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$tmp/mnt" "$tmp/Tandem.dmg"

osascript -e 'tell application id "com.8020lab.tandem" to quit' >/dev/null 2>&1 || true
mkdir -p "$(dirname "$APP")"
rm -rf "$APP"
ditto "$tmp/mnt/Tandem.app" "$APP"

"$APP/Contents/Helpers/tandem" install

echo "Installed Tandem at $APP"
if [ -t 1 ] && [ -z "${TANDEM_NO_START:-}" ]; then
  open "$APP"
fi
