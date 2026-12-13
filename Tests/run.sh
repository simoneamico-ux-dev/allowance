#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Type-check the app and run the suite in temporary folders. The test binary
# must create its own home, so even a link left by an earlier run is harmless.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq)
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -typecheck "$root"/Sources/Allowance/*.swift "$root/Sources/main.swift"
swiftc "$root"/Sources/Allowance/*.swift "$root/Tests/main.swift" -o "$tmp/allowance-tests"
unset CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC
ALLOWANCE_HOME="$tmp/home" "$tmp/allowance-tests"
# A folder used before could hide a link to real data: the tests must refuse it
mkdir "$tmp/empty" "$tmp/used" "$tmp/target"
ln -s "$tmp/target" "$tmp/used/.claude"
for folder in used empty; do
  status=0
  ALLOWANCE_HOME="$tmp/$folder" "$tmp/allowance-tests" >/dev/null 2>&1 || status=$?
  [ "$status" = 2 ] || { echo "FAILED: the tests did not refuse an existing home ($folder)"; exit 1; }
done
sh "$root/Tests/statusline.sh"

# Every language must translate the same keys as English, with the same number of %@ placeholders
shape() { plutil -convert json -o - "$1" | "$JQ" -S -c 'with_entries(.value |= ([match("%@"; "g")] | length))'; }
base=$(shape "$root/Sources/Localizations/en.lproj/Localizable.strings")
for f in "$root"/Sources/Localizations/*.lproj/Localizable.strings; do
  [ "$(shape "$f")" = "$base" ] || { echo "FAILED: $f differs from English in keys or placeholders"; exit 1; }
done
echo "$(ls -d "$root"/Sources/Localizations/*.lproj | wc -l | tr -d ' ') languages consistent"
