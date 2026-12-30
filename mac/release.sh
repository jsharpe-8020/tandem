#!/usr/bin/env bash
# Builds Tandem.dmg (and optionally tags + publishes a GitHub release).
# Usage:
#   mac/release.sh --dry-run            # build mac/build/Tandem.app and Tandem.dmg locally only
#   mac/release.sh "Release notes..."   # tag and publish via gh (requires clean main == origin/main)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
REPO="jsharpe-8020/tandem"
DRY_RUN=0
NOTES=""

for arg in "$@"; do
  if [[ "$arg" == "--dry-run" ]]; then
    DRY_RUN=1
  else
    NOTES="$arg"
  fi
done

INFO_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' mac/Resources/Info.plist)"
CODE_VER="$(sed -n 's/.*serverVersion = "\([^"]*\)".*/\1/p' Sources/TandemCore/MCPProtocol.swift | head -1)"
if [[ "$INFO_VER" != "$CODE_VER" ]]; then
  echo "Version mismatch: Info.plist=$INFO_VER, MCPServer.serverVersion=$CODE_VER" >&2
  exit 1
fi

if [[ "$DRY_RUN" -eq 0 ]]; then
  [[ "$(git branch --show-current)" == "main" ]] || { echo "release from main branch" >&2; exit 1; }
  [[ -z "$(git status --porcelain)" ]] || { echo "commit changes first" >&2; exit 1; }
  git fetch -q origin main
  [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || { echo "main differs from origin/main" >&2; exit 1; }
  git rev-parse "v$INFO_VER" >/dev/null 2>&1 && { echo "tag v$INFO_VER already exists" >&2; exit 1; }
fi

bash mac/build.sh

STAGE="$ROOT/mac/build/dmg"
DMG="$ROOT/mac/build/Tandem.dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R "$ROOT/mac/build/Tandem.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname Tandem -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
rm -rf "$STAGE"

echo "Built $DMG (version $INFO_VER)"

if [[ "$DRY_RUN" -eq 1 ]]; then
  exit 0
fi

NOTES="${NOTES:-Tandem $INFO_VER for macOS}"
git tag "v$INFO_VER"
git push -q origin "v$INFO_VER"
gh release create "v$INFO_VER" "$DMG" --repo "$REPO" --title "Tandem $INFO_VER for Mac" \
  --notes "$NOTES

**Install:** \`curl -fsSL https://raw.githubusercontent.com/$REPO/main/scripts/download_install.sh | sh\`"
echo "Released v$INFO_VER."
