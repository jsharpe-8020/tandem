#!/bin/zsh
set -euo pipefail
REPO_ROOT="${1:-/Users/johnsharpe/.gemini/antigravity-cli/brain/027122f0-00aa-4955-816d-09ae1ecf6f13/scratch/tandem-debrief/tandem-review-clone}"
SCRIPT_DIR="${0:A:h}"
WORK_DIR="$SCRIPT_DIR/work-$$"
mkdir -p "$WORK_DIR"

cleanup() {
  find "$WORK_DIR" -type l -delete 2>/dev/null || true
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

swift build --package-path "$REPO_ROOT" --target TandemCore >/dev/null
clang -O2 "$SCRIPT_DIR/argv_helper.c" -o "$WORK_DIR/argv_helper"

if [[ -f "$REPO_ROOT/.build/out/Products/Debug/TandemCore.o" ]]; then
  PRODUCTS="$REPO_ROOT/.build/out/Products/Debug"
  MMAP="$REPO_ROOT/.build/out/Intermediates.noindex/GeneratedModuleMaps/CTandemFast.modulemap"
  swiftc -Onone \
    -target arm64-apple-macosx14.0 \
    -I "$PRODUCTS" \
    -I "$REPO_ROOT/Sources/CTandemFast/include" \
    -Xcc "-fmodule-map-file=$MMAP" \
    "$SCRIPT_DIR/probe_3f91b86.swift" \
    "$PRODUCTS/TandemCore.o" \
    "$PRODUCTS/CTandemFast.o" \
    -lc++ -lsqlite3 -lz \
    -framework AppKit \
    -framework ApplicationServices \
    -framework CoreFoundation \
    -framework CoreGraphics \
    -framework CoreMedia \
    -framework CoreVideo \
    -framework ScreenCaptureKit \
    -framework Security \
    -framework Foundation \
    -o "$WORK_DIR/probe_3f91b86"
else
  BUILD_DIR="$REPO_ROOT/.build/debug"
  [[ -d "$BUILD_DIR" ]] || BUILD_DIR="$REPO_ROOT/.build/arm64-apple-macosx/debug"
  MOD_PATH="$BUILD_DIR/Modules"
  [[ -d "$MOD_PATH" ]] || MOD_PATH="$BUILD_DIR"
  OBJS=()
  for dir in "$BUILD_DIR/TandemCore.build" "$BUILD_DIR/CTandemFast.build"; do
    if [[ -d "$dir" ]]; then
      while IFS= read -r -d '' f; do
        OBJS+=("$f")
      done < <(find "$dir" -name '*.o' -print0)
    fi
  done
  swiftc -Onone \
    -target arm64-apple-macosx14.0 \
    -I "$MOD_PATH" \
    -I "$BUILD_DIR/CTandemFast.build" \
    -I "$REPO_ROOT/Sources/CTandemFast/include" \
    "$SCRIPT_DIR/probe_3f91b86.swift" \
    "${OBJS[@]}" \
    -lc++ -lsqlite3 -lz \
    -framework AppKit \
    -framework ApplicationServices \
    -framework CoreFoundation \
    -framework CoreGraphics \
    -framework CoreMedia \
    -framework CoreVideo \
    -framework ScreenCaptureKit \
    -framework Security \
    -framework Foundation \
    -o "$WORK_DIR/probe_3f91b86"
fi

"$WORK_DIR/probe_3f91b86" "$WORK_DIR"
