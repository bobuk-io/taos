#!/bin/sh
# The licences of what the broker's binary holds, on standard output: its crates and the fonts of its pages. The Dockerfile puts them into
# the image. Every crate cargo has for this target is listed, those that only help to build included.
set -eu
cd "$(dirname "$0")"
printf 'Third-party software in the TaoS broker\n\nTaoS itself is under the MIT licence: https://github.com/bobuk-io/taos\n'
rule='===================================================================================================='
printf '\n%s\nThe Rust standard library, copyright (c) The Rust Project Contributors\nLicence: MIT OR Apache-2.0\nhttps://github.com/rust-lang/rust\n' "$rule"
target="$(rustc -vV | sed -n 's/^host: //p')"
cargo tree --locked --prefix none --edges normal,build --target "$target" --format '{p}|{l}|{r}' | sed 's/ (\*)$//' | sort -u |
  while IFS='|' read -r package licence address; do
    name="${package%% *}" version="$(printf '%s' "$package" | sed 's/^[^ ]* v\([^ ]*\).*/\1/')"
    [ "$name" != tao-silence-server ] || continue
    printf '\n%s\n%s %s\nLicence: %s\n%s\n' "$rule" "$name" "$version" "$licence" "$address"
    folder="$(ls -d "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/"$name-$version" | head -n 1)"
    [ -n "$folder" ] || { echo "no source of $name $version" >&2; exit 1; }
    find "$folder" -maxdepth 1 -type f \( -iname 'licen[cs]e*' -o -iname 'copying*' -o -iname 'notice*' -o -iname 'unlicense*' \) | sort |
      while read -r file; do printf '\n'; cat "$file"; done
  done
for font in web/fonts/OFL-*.txt; do
  printf '\n%s\nFont of the pages: %s\nLicence: OFL-1.1\n\n' "$rule" "$(basename "$font" .txt | sed 's/^OFL-//')"
  cat "$font"
done
