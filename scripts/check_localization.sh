#!/usr/bin/env bash
# Checks every Sources/MSRMeetingRecorder/Resources/*.lproj/Localizable.strings
# against the English table. Fails when a file does not parse, has duplicate
# keys, is missing keys from en.lproj or has keys en.lproj lacks, or when a
# value's format specifiers (%@, %lld, %1$@ …: count and types, by argument
# position) differ from the English value. Warns (does not fail) when more than
# 60 % of the Malay values are byte-identical to the Indonesian ones, which
# would suggest a copied file.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RES="$ROOT_DIR/Sources/MSRMeetingRecorder/Resources"

status=0
for file in "$RES"/*.lproj/Localizable.strings; do
  if ! plutil -lint "$file" >/dev/null; then
    echo "error: $file does not parse" >&2
    plutil -lint "$file" >&2 || true
    status=1
  fi
done

python3 - "$RES" <<'PY' || status=1
import os, re, sys

res = sys.argv[1]
line_re = re.compile(r'^\s*"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)"\s*;')
spec_re = re.compile(r'%(?:(\d+)\$)?[-+ #0]*\d*(?:\.\d+)?(hh|h|ll|l|q|z|t|j|L)?([@dDiuUxXoOfeEgGcCsSpaA%])')

def load(path):
    entries, dupes = {}, []
    with open(path, encoding="utf-8") as f:
        for line in f:
            m = line_re.match(line)
            if not m:
                continue
            key, value = m.group(1), m.group(2)
            if key in entries:
                dupes.append(key)
            entries[key] = value
    return entries, dupes

def specifiers(value):
    """Argument types by position, e.g. ['@', 'lld']; '%%' is ignored."""
    args, next_index = {}, 1
    for m in spec_re.finditer(value):
        if m.group(3) == "%":
            continue
        index = int(m.group(1)) if m.group(1) else next_index
        next_index = index + 1
        args[index] = (m.group(2) or "") + m.group(3)
    return [args[i] for i in sorted(args)]

langs = sorted(d[:-6] for d in os.listdir(res) if d.endswith(".lproj"))
tables = {}
failed = False
for lang in langs:
    entries, dupes = load(os.path.join(res, lang + ".lproj", "Localizable.strings"))
    tables[lang] = entries
    if dupes:
        failed = True
        print(f"error: duplicate keys in {lang}.lproj:", file=sys.stderr)
        for key in dupes:
            print(f"  {key}", file=sys.stderr)

en = tables.get("en")
if en is None:
    print("error: en.lproj/Localizable.strings is missing", file=sys.stderr)
    sys.exit(1)

for lang in langs:
    if lang == "en":
        continue
    table = tables[lang]
    missing = [k for k in en if k not in table]
    extra = [k for k in table if k not in en]
    if missing:
        failed = True
        print(f"error: {len(missing)} keys missing from {lang}.lproj:", file=sys.stderr)
        for key in missing:
            print(f"  {key}", file=sys.stderr)
    if extra:
        failed = True
        print(f"error: {len(extra)} keys in {lang}.lproj that en.lproj lacks:", file=sys.stderr)
        for key in extra:
            print(f"  {key}", file=sys.stderr)
    for key, value in table.items():
        if key in en and specifiers(value) != specifiers(en[key]):
            failed = True
            print(f"error: {lang}.lproj format specifiers differ for \"{key}\": "
                  f"{specifiers(value)} vs en {specifiers(en[key])}", file=sys.stderr)

if "ms" in tables and "id" in tables:
    shared = [k for k in tables["ms"] if k in tables["id"]]
    same = sum(1 for k in shared if tables["ms"][k] == tables["id"][k])
    if shared and same / len(shared) > 0.6:
        print(f"warning: {same} of {len(shared)} ms.lproj values are identical to id.lproj "
              "(copied file?)", file=sys.stderr)

if failed:
    sys.exit(1)
counts = ", ".join(f"{lang} {len(tables[lang])}" for lang in langs)
print(f"Localization OK: {len(en)} keys; {counts}")
PY

exit $status
