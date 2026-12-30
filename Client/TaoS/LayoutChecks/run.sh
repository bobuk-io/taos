#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PRODUCTS="${PRODUCTS:-/private/tmp/taos-mac-derived/Build/Products/Debug}"
OUTPUT="${OUTPUT:-/private/tmp/taos-layout}"
PREFIX="${PREFIX:-after}"
mkdir -p "$OUTPUT"
xcrun swiftc -parse-as-library -DDEBUG -target "$(uname -m)-apple-macos26.1" \
  -I "$PRODUCTS" -F "$PRODUCTS/PackageFrameworks" \
  -Xlinker -rpath -Xlinker "$PRODUCTS/TaoS.app/Contents/MacOS" \
  "$PRODUCTS/TaoS.app/Contents/MacOS/TaoS.debug.dylib" \
  "$HERE/LayoutFixture.swift" -o "$OUTPUT/$PREFIX-fixture"
checks=()
if [[ "${ASSERT_LAYOUT:-1}" == 1 ]]; then checks=(assert); fi
shot() {
  local name="$1" width="$2"; shift 2
  TAOS_HERMETIC=1 "$OUTPUT/$PREFIX-fixture" "$OUTPUT/$PREFIX-$name.png" "$width" \
    "${checks[@]}" "$@" > "$OUTPUT/$PREFIX-$name.log" 2>&1
  echo "$OUTPUT/$PREFIX-$name.png"
}
shot 1490-dark 1490
shot 900-dark 900
shot 1800-dark 1800
shot 1490-light 1490 light
shot 1490-dark-top 1490 top
shot 900-wide-sidebar 900 wide-sidebar
shot 900-resized 900 resize wide-sidebar
