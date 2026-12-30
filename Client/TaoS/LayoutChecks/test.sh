#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PRODUCTS="${PRODUCTS:-/private/tmp/taos-mac-derived/Build/Products/Debug}"
OUTPUT="${OUTPUT:-/private/tmp/taos-layout}"
DEVELOPER="$(xcode-select -p)"
FRAMEWORKS="$DEVELOPER/Platforms/MacOSX.platform/Developer/Library/Frameworks"
mkdir -p "$OUTPUT"
xcrun swiftc -parse-as-library -DDEBUG -target "$(uname -m)-apple-macos26.1" \
  -plugin-path "$DEVELOPER/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing" \
  -I "$PRODUCTS" -F "$PRODUCTS/PackageFrameworks" -F "$FRAMEWORKS" \
  -Xlinker -rpath -Xlinker "$FRAMEWORKS" \
  -Xlinker -rpath -Xlinker "$PRODUCTS/TaoS.app/Contents/MacOS" \
  "$PRODUCTS/TaoS.app/Contents/MacOS/TaoS.debug.dylib" \
  "$HERE/../TaoSTests/"*.swift "$HERE/TestMain.swift" -o "$OUTPUT/swift-tests"
TAOS_HERMETIC=1 "$OUTPUT/swift-tests" "$@"
