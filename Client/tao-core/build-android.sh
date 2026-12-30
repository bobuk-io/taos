#!/usr/bin/env bash
set -euo pipefail

core_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
android_dir="$(cd "$core_dir/../TaoAndroid" && pwd)"

if ! command -v cargo-ndk >/dev/null 2>&1; then
  printf '%s\n' 'Install cargo-ndk with: cargo install cargo-ndk' >&2
  exit 1
fi
if [[ -z "${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}" ]]; then
  printf '%s\n' 'Set ANDROID_NDK_HOME or ANDROID_NDK_ROOT to the Android NDK directory.' >&2
  exit 1
fi

cd "$core_dir"
cargo build --release

case "$(uname -s)" in
  Darwin) host_library="$core_dir/target/release/libtao_core.dylib" ;;
  Linux) host_library="$core_dir/target/release/libtao_core.so" ;;
  *)
    printf '%s\n' 'Generate Kotlin bindings on macOS or Linux.' >&2
    exit 1
    ;;
esac

cargo run --manifest-path uniffi-bindgen/Cargo.toml --locked -- \
  generate --library "$host_library" --language kotlin \
  --out-dir "$android_dir/app/src/main/java" --no-format

cargo ndk \
  --target arm64-v8a \
  --target x86_64 \
  --output-dir "$android_dir/app/src/main/jniLibs" \
  build --manifest-path "$core_dir/Cargo.toml" --release
