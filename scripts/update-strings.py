#!/usr/bin/env python3
"""Syncs the app's String Catalog with the strings in the code (macOS only).

SwiftPM does not extract strings like Xcode does, so this asks the compiler
for them (-emit-localized-strings) and merges the keys into
Sources/GalaxyConnect/Resources/Localizable.xcstrings: new keys are added,
keys no longer in the code are removed. Translations are kept.

    python3 -I scripts/update-strings.py          # sync, then list missing English
    python3 -I scripts/update-strings.py --check  # no changes; fails if out of sync
"""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Sources/GalaxyConnect"
CATALOG = SOURCES / "Resources/Localizable.xcstrings"
LANGUAGES = ["en"]


def extract() -> dict:
    files = sorted(SOURCES.rglob("*.swift"))
    # Only modules that recompile write .stringsdata: touch the app's sources.
    for f in files:
        f.touch()
    with tempfile.TemporaryDirectory() as out:
        build = subprocess.run(
            ["swift", "build", "--product", "GalaxyConnect",
             "-Xswiftc", "-emit-localized-strings", "-Xswiftc", "-emit-localized-strings-path", "-Xswiftc", out],
            cwd=ROOT, capture_output=True, text=True)
        if build.returncode != 0:
            sys.exit(build.stdout + build.stderr)
        # With a String Catalog the build system writes them itself (debug ones only: release
        # builds leave some out); the flag covers older toolchains.
        found = {}
        for p in sorted(ROOT.glob(".build/**/GalaxyConnect*.build/Debug/**/*.stringsdata"), key=lambda p: p.stat().st_mtime):
            found[p.stem] = p
        found.update({p.stem: p for p in Path(out).glob("*.stringsdata")})
        keys = {}
        for f in files:
            if f.stem not in found:
                continue
            for entry in json.loads(found[f.stem].read_text())["tables"].get("Localizable", []):
                keys.setdefault(entry["key"], entry.get("comment") or "")
        if not keys:
            sys.exit("No strings found: the build did not write .stringsdata files.")
        return keys


def main() -> int:
    check = "--check" in sys.argv
    found = extract()
    catalog = json.loads(CATALOG.read_text()) if CATALOG.exists() else {"sourceLanguage": "it", "strings": {}, "version": "1.0"}
    strings = catalog["strings"]
    added = [k for k in found if k not in strings]
    removed = [k for k in strings if k not in found]
    for k in added:
        strings[k] = {}
    for k in removed:
        del strings[k]
    missing = [k for k, v in strings.items()
               if v.get("shouldTranslate", True) and any(l not in v.get("localizations", {}) for l in LANGUAGES)]
    for label, items in (("Added", added), ("Removed", removed), ("Missing a translation", missing)):
        for k in items:
            print(f"{label}: {k!r}")
    if check:
        return 1 if added or removed or missing else 0
    catalog["strings"] = dict(sorted(strings.items()))
    CATALOG.parent.mkdir(parents=True, exist_ok=True)
    CATALOG.write_text(json.dumps(catalog, ensure_ascii=False, indent=2, separators=(",", " : ")) + "\n")
    print(f"{len(strings)} strings, {len(missing)} missing a translation")
    return 0


if __name__ == "__main__":
    sys.exit(main())
