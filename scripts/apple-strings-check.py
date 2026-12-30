#!/usr/bin/env python3
"""Fails when a text the Apple clients show has no Russian or Ukrainian translation.

    scripts/apple-strings-check.py <DerivedData> [<DerivedData> ...]

Run it after a Debug build made with SWIFT_EMIT_LOC_STRINGS=YES. The
compiler then writes, for each source file, which literals it takes as localizable (*.stringsdata).
Three things are checked:

1. Every permission question of the two Info.plist files is in a catalog, and every entry of every
   catalog has ru and uk, with the format arguments of its key and all the plural forms those
   languages need.
2. Every localizable literal of a built target is in that target's catalog.
3. Every other literal that reads like a sentence or a label is in scripts/apple-strings-allowlist.txt,
   which holds the texts that stay English on purpose. This catches `report("Saved.")` and
   `status = "..."`, which the compiler sees as plain strings.

Code inside `#if DEBUG` and the demo directors are left out.
"""
import bisect
import json
import plistlib
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CLIENT = ROOT / "Client" / "TaoS"
ALLOWLIST = ROOT / "scripts" / "apple-strings-allowlist.txt"
LANGUAGES = ("ru", "uk")
PLURAL_FORMS = {"one", "few", "many", "other"}
DEMO_FILES = {"TaoDemoDirector.swift", "TaoIOSDemoDirector.swift"}
APP_CATALOG = CLIENT / "TaoS" / "Localizable.xcstrings"
# An extension also compiles files it shares with the app, whose texts it never shows: only the
# sources in its own folder are held against its catalog.
TARGETS = {
    "TaoS": (APP_CATALOG, None),
    "TaoSiOS": (APP_CATALOG, None),
    "TaoSiOSNotificationService": (CLIENT / "TaoSiOSNotificationService" / "Localizable.xcstrings", "TaoSiOSNotificationService"),
    "TaoSiOSShare": (CLIENT / "TaoSiOSShare" / "Localizable.xcstrings", "TaoSiOSShare"),
}
# Calls and arguments whose text nobody reads in the app.
SILENT_CALLS = {"print", "assert", "assertionFailure", "fatalError", "precondition", "preconditionFailure", "fputs",
                "contains", "hasPrefix", "hasSuffix", "accessibilityIdentifier", "taoIOSDemoStage"}
SILENT_LABELS = {"comment", "systemImage", "systemName", "forKey", "forInfoDictionaryKey", "forHTTPHeaderField",
                 "identifier", "path", "method", "named", "debugDescription", "defaultValue", "withName"}
PLATFORMS = {"macOS", "iOS"}
SPECIFIER = re.compile(r"%(?:(\d)\$)?(lld|@)")


class Literal:
    def __init__(self, line, column, text, calls, label, conditions):
        self.line, self.column, self.text = line, column, text
        self.calls, self.label = calls, label
        self.debug = any(debug for debug, _ in conditions)
        self.platforms = PLATFORMS.intersection(*(platforms for _, platforms in conditions))


def condition(text):
    """Of an #if or #elseif: whether it is for debug builds, and the platforms it compiles on."""
    named = {{"UIKit": "iOS", "AppKit": "macOS"}.get(name, name)
             for name in re.findall(r"(?<!!)(?:os|canImport)\((macOS|iOS|UIKit|AppKit)\)", text)}
    excluded = set(re.findall(r"!os\((macOS|iOS)\)", text))
    return "DEBUG" in text and "!DEBUG" not in text, (named or PLATFORMS) - excluded


def swift_literals(source):
    """Every string literal of a Swift source, those inside interpolations included. An interpolation
    is "{}" in the text; the column counts UTF-8 bytes from 1, as the compiler's does."""
    found, conditions = [], []
    starts = [0] + [i + 1 for i, c in enumerate(source) if c == "\n"]
    directive = re.compile(r"#(if|elseif|else|endif)\b[^\n]*")
    raw_quote = re.compile(r'(#+)"')
    escapes = {"n": "\n", "t": "\t", "r": "\r", "0": "\0"}

    def code(i, frames, interpolation):
        frames = frames + [("", i)]
        depth = 0
        while i < len(source):
            c = source[i]
            if source.startswith("//", i):
                i = source.find("\n", i)
                if i < 0:
                    return len(source)
            elif source.startswith("/*", i):
                level, i = 1, i + 2
                while level and i < len(source):
                    step = {"/*": 1, "*/": -1}.get(source[i:i + 2], 0)
                    level += step
                    i += 2 if step else 1
            elif c == "#" and (m := directive.match(source, i)):
                if m[1] == "if":
                    conditions.append(condition(m[0]))
                elif m[1] == "endif":
                    conditions and conditions.pop()
                elif conditions:
                    # The other branch: the platforms the one before it was not for, if it named any.
                    rest = PLATFORMS - conditions[-1][1] or PLATFORMS
                    debug, platforms = condition(m[0])
                    conditions[-1] = (debug, platforms & rest or platforms)
                i = m.end()
            elif c == "#" and (m := raw_quote.match(source, i)):
                i = string(i, frames, len(m[1]))
            elif c == '"':
                i = string(i, frames, 0)
            else:
                if c in "([{":
                    m = re.search(r"([A-Za-z_]\w*)\s*$", source[max(0, i - 80):i]) if c == "(" else None
                    frames.append((m[1] if m else "", i + 1))
                    depth += 1
                elif c in ")]}":
                    if interpolation and depth == 0:
                        return i
                    if depth:
                        frames.pop()
                        depth -= 1
                i += 1
        return i

    def string(start, frames, hashes):
        i = start + hashes
        multiline = source.startswith('"""', i)
        quote = '"""' if multiline else '"'
        i += len(quote)
        end, escape = quote + "#" * hashes, "\\" + "#" * hashes
        text = ""
        while i < len(source) and not source.startswith(end, i):
            if not source.startswith(escape, i):
                text += source[i]
                i += 1
                continue
            i += len(escape)
            if source[i] == "(":
                i = code(i + 1, frames, True)
                text += "{}"
            elif source[i] == "u":
                close = source.index("}", i)
                text += chr(int(source[i + 2:close], 16))
                i = close
            elif source[i] != "\n":
                text += escapes.get(source[i], source[i])
            i += 1
        opened = frames[-1][1]
        label = re.search(r"(\w+):\s*(?:[^,()]*\?[^,()]*)?$", source[max(opened, start - 200):start])
        row = bisect.bisect_right(starts, start) - 1
        found.append(Literal(row + 1, len(source[starts[row]:start].encode()) + 1, text,
                             [name for name, _ in frames if name], label[1] if label else None, conditions))
        return i + len(end)

    code(0, [], False)
    return found


def reads_like_text(text):
    plain = text.replace("{}", "").strip()
    if re.match(r"(/v1|https?:|[a-z_.-]+/)", plain):
        return False
    words = re.findall(r"[A-Za-z']{2,}", text.replace("{}", " "))
    if len(words) >= 2:
        return " " in plain
    if re.fullmatch(r"[A-Z][a-z]+[.…!?]*", plain):
        return True
    return len(words) == 1 and len(words[0]) >= 3 and "{}" in text \
        and (" " in text.strip() or text.endswith((".", "?"))) and not re.search(r"[/=<>_&\]\[{]|--", plain)


def has_words(key):
    return re.search(r"[^\W\d_]", SPECIFIER.sub("", key)) is not None


def arguments(text):
    """The argument types a text formats, by position."""
    result, position = {}, 0
    for number, kind in SPECIFIER.findall(text.replace("%%", "")):
        position += 1
        result[int(number) if number else position] = kind
    return result


def values(node):
    if "value" in node.get("stringUnit", {}):
        yield node["stringUnit"]
    for variation in node.get("variations", {}).values():
        for form in variation.values():
            yield from values(form)


def check_catalog(path, problems):
    strings = json.loads(path.read_text(encoding="utf-8"))["strings"]
    name = path.relative_to(ROOT)
    for key, entry in strings.items():
        if not has_words(key) or entry.get("shouldTranslate") is False:
            continue
        for language in LANGUAGES:
            node = entry.get("localizations", {}).get(language)
            units = list(values(node)) if node else []
            if not units or any(not u["value"].strip() or u.get("state") != "translated" for u in units):
                problems.append(f"{name}: no {language} translation of {key!r}")
                continue
            plural = node.get("variations", {}).get("plural")
            if plural is not None and not PLURAL_FORMS <= plural.keys():
                problems.append(f"{name}: {language} plural of {key!r} lacks {', '.join(sorted(PLURAL_FORMS - plural.keys()))}")
            # A key that is a name ("push.title") says nothing about its arguments.
            if " " in key and any(not arguments(u["value"]).items() <= arguments(key).items()
                                  or not plural and bool(arguments(u["value"])) != bool(arguments(key)) for u in units):
                problems.append(f"{name}: {language} translation of {key!r} does not format the same arguments")
    return strings


def built_strings(derived):
    """(platform, target, source path, table → rows) of every stringsdata file of a build."""
    for path in sorted(Path(derived).glob("Build/Intermediates.noindex/TaoS.build/*/*.build/Objects-normal/*/*.stringsdata")):
        target = path.parents[2].name.removesuffix(".build")
        if target not in TARGETS:
            continue
        data = json.loads(path.read_text(encoding="utf-8"))
        source = Path(data["source"])
        if source.suffix == ".swift" and CLIENT in source.parents and source.exists():
            platform = "iOS" if "iphone" in path.parents[3].name else "macOS"
            yield platform, target, source, data.get("tables", {})


def main(builds):
    problems = []
    catalogs = {path: check_catalog(path, problems) for path in sorted(CLIENT.glob("*/*.xcstrings"))}
    for info, catalog in ((CLIENT / "Info.plist", APP_CATALOG.with_name("InfoPlist.xcstrings")),
                          (CLIENT / "TaoSiOS" / "Info.plist", CLIENT / "TaoSiOS" / "InfoPlist.xcstrings")):
        for key in plistlib.loads(info.read_bytes()):
            if key.endswith("UsageDescription") and key not in catalogs.get(catalog, {}):
                problems.append(f"{info.relative_to(ROOT)}: not in {catalog.relative_to(ROOT)}: {key}")
    allowed = {line.strip() for line in ALLOWLIST.read_text(encoding="utf-8").splitlines() if line and not line.startswith("# ")}
    prefixes = tuple(line[:-1] for line in allowed if line.endswith("*"))
    localized, platforms, checked = {}, {}, set()
    for derived in builds:
        before = len(checked)
        for platform, target, source, tables in built_strings(derived):
            platforms.setdefault(source, set()).add(platform)
            rows = [row for table in tables.values() for row in table]
            localized.setdefault(source, set()).update(
                (row["location"]["startingLine"], row["location"]["startingColumn"]) for row in rows)
            checked.update((target, source, row["key"], row["location"]["startingLine"]) for row in rows)
        if len(checked) == before:
            sys.exit(f"No localizable strings in {derived}: build it with SWIFT_EMIT_LOC_STRINGS=YES first.")

    literals = {source: swift_literals(source.read_text(encoding="utf-8")) for source in localized}
    for source, places in localized.items():
        # The compiler names the place of each literal: one that has moved means an older build.
        if places - {(literal.line, literal.column) for literal in literals[source]}:
            sys.exit(f"{source.relative_to(ROOT)} has changed since the build: build again first.")
    debug_lines = {source: {l.line for l in found if l.debug} for source, found in literals.items()}
    for target, source, key, line in sorted(checked, key=lambda row: (str(row[1]), row[3])):
        catalog, folder = TARGETS[target]
        if source.name in DEMO_FILES or line in debug_lines[source] or not has_words(key):
            continue
        if folder and source.parent.name != folder:
            continue
        if key not in catalogs[catalog]:
            problems.append(f"{source.relative_to(ROOT)}:{line}: not in {catalog.relative_to(ROOT)}: {key!r}")

    for source, found in sorted(literals.items()):
        if source.name in DEMO_FILES:
            continue
        for literal in found:
            text = literal.text.replace("\n", "\\n").strip()
            if literal.debug or not literal.platforms & platforms[source] or (literal.line, literal.column) in localized[source] or not reads_like_text(literal.text) \
                    or literal.label in SILENT_LABELS or SILENT_CALLS & set(literal.calls) \
                    or text in allowed or text.startswith(prefixes):
                continue
            problems.append(f"{source.relative_to(ROOT)}:{literal.line}: plain English text, use String(localized:): {text!r}")

    problems = list(dict.fromkeys(problems))
    print("\n".join(problems))
    if problems:
        print(f"\nAPPLE STRINGS FAIL {len(problems)}. Add the text to the catalog with ru and uk; "
              f"only a text no person is meant to read goes to {ALLOWLIST.relative_to(ROOT)}.")
        return 1
    print(f"APPLE STRINGS PASS {len({row[2] for row in checked})} texts in {len(localized)} files")
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    sys.exit(main(sys.argv[1:]))
