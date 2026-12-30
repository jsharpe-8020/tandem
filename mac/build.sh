#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/mac/build/Tandem.app"
CONTENTS="$APP/Contents"

cd "$ROOT"
swift build -c release --product tandem
swift build -c release --product tandem-menubar

rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources/plugin"

cp "$ROOT/.build/release/tandem-menubar" "$CONTENTS/MacOS/Tandem"
cp "$ROOT/.build/release/tandem" "$CONTENTS/Helpers/tandem"
cp "$ROOT/scripts/tandem_hog.py" "$CONTENTS/Helpers/tandem_hog.py"
chmod 755 "$CONTENTS/MacOS/Tandem" "$CONTENTS/Helpers/tandem" "$CONTENTS/Helpers/tandem_hog.py"
ln -sf "tandem" "$CONTENTS/Helpers/agy-cu"

cp "$ROOT/mac/Resources/Info.plist" "$CONTENTS/Info.plist"
cp -R "$ROOT/plugin/"* "$CONTENTS/Resources/plugin/"

codesign --force --sign - -i com.8020lab.tandem "$CONTENTS/Helpers/tandem"
codesign --force --sign - --deep -i com.8020lab.tandem "$APP"

echo "Built $APP"
