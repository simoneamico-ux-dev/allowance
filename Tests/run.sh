#!/bin/sh
# Type-checks the whole app, then runs the logic, status line and translation checks in temporary folders
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq)
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -typecheck "$root"/Sources/Allowance/*.swift "$root/Sources/main.swift"
swiftc "$root"/Sources/Allowance/*.swift "$root/Tests/main.swift" -o "$tmp/allowance-tests"
ALLOWANCE_HOME="$tmp/home" "$tmp/allowance-tests"
sh "$root/Tests/statusline.sh"

# Every language must translate the same keys as English, with the same number of %@ placeholders
shape() { plutil -convert json -o - "$1" | "$JQ" -S -c 'with_entries(.value |= ([match("%@"; "g")] | length))'; }
base=$(shape "$root/Sources/Localizations/en.lproj/Localizable.strings")
for f in "$root"/Sources/Localizations/*.lproj/Localizable.strings; do
  [ "$(shape "$f")" = "$base" ] || { echo "FAILED: $f differs from English in keys or placeholders"; exit 1; }
done
echo "$(ls -d "$root"/Sources/Localizations/*.lproj | wc -l | tr -d ' ') languages consistent"
