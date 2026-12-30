#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PRODUCTS="${PRODUCTS:-/private/tmp/taos-mac-derived/Build/Products/Debug}"
OUTPUT="${OUTPUT:-/private/tmp/taos-saved-ui}"
mkdir -p "$OUTPUT/home" "$OUTPUT/temp"
xcrun swiftc -parse-as-library -DDEBUG -target "$(uname -m)-apple-macos26.1" \
  -I "$PRODUCTS" -F "$PRODUCTS/PackageFrameworks" \
  -Xlinker -rpath -Xlinker "$PRODUCTS/TaoS.app/Contents/MacOS" \
  "$PRODUCTS/TaoS.app/Contents/MacOS/TaoS.debug.dylib" \
  "$HERE/SavedFixture.swift" -o "$OUTPUT/saved-fixture"
for mode in saved search cache; do
  TAOS_HERMETIC=1 HOME="$OUTPUT/home" CFFIXED_USER_HOME="$OUTPUT/home" TMPDIR="$OUTPUT/temp/" \
    "$OUTPUT/saved-fixture" "$OUTPUT/$mode.png" "$mode" > "$OUTPUT/$mode.log" 2>&1
  echo "$OUTPUT/$mode.png"
done
