#!/usr/bin/env bash
# Prepare a release: raise the version everywhere it is written. It commits and publishes nothing.
#   scripts/prepare-release.sh 1.2.0     # that version
#   scripts/prepare-release.sh           # the next patch
#   scripts/prepare-release.sh --check   # every file says what version.env says
# Write docs/releases/v<version>.md first: what changed, for the people who use the apps and run servers.
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "error: $*" >&2; exit 1; }
OLD="$(sed -n 's/^MARKETING_VERSION=//p' version.env)"
[[ "$OLD" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || fail "version.env has no version"
NEXT="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"
[[ $# -le 1 ]] || fail "one version at most"
NEW="${1:-$NEXT}"
CHECK=0
[[ "$NEW" != --check ]] || CHECK=1 NEW="$OLD"
[[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "not a version: $NEW"
if ((!CHECK)); then
  [[ "$NEW" != "$OLD" && "$(printf '%s\n%s\n' "$OLD" "$NEW" | sort -V | tail -1)" == "$NEW" ]] || fail "$NEW is not after $OLD"
  [[ -s "docs/releases/v$NEW.md" ]] || fail "write docs/releases/v$NEW.md first"
fi
python3 -I - "$OLD" "$NEW" "$CHECK" <<'P'
import pathlib, sys

old, new, check = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
# The line as it is written, and how often: the Mac app has a Debug and a Release build, and so have its two test targets.
PLACES = [
    ("version.env", "MARKETING_VERSION={}\n", 1),
    ("Client/TaoS/TaoS.xcodeproj/project.pbxproj", "MARKETING_VERSION = {};", 6),
    ("Client/TaoAndroid/app/build.gradle.kts", 'versionName = "{}"', 1),
    ("Client/TaoWindows/publish-portable.ps1", "InformationalVersion={}+", 1),
    ("Server/Cargo.toml", 'name = "tao-silence-server"\nversion = "{}"', 1),
    ("Server/Cargo.lock", 'name = "tao-silence-server"\nversion = "{}"', 1),
]
texts = {}
for name, line, times in PLACES:
    text = pathlib.Path(name).read_text(encoding="utf-8")
    if text.count(line.format(old)) != times:
        sys.exit(f"error: {name} does not say {old} where it should")
    texts[name] = text.replace(line.format(old), line.format(new))
if not check:
    for name, text in texts.items():
        pathlib.Path(name).write_text(text, encoding="utf-8")
P
if ((CHECK)); then echo "Every file says $OLD."; else echo "$OLD -> $NEW"; fi
