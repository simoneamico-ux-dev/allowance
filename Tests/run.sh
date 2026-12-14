#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# This script type-checks the app (`swiftc -typecheck`), builds the tests once
# and runs their groups one after the other, each in a process of its own. I
# chose that the test binary must create its own home, so even a symbolic link
# left by an earlier run does no harm, and that every group gets a new home and
# a clean environment, so no group leans on another and no startup file of the
# person running them reaches the shells inside the tests. Groups named on the
# command line run alone: `Tests/run.sh view snapshots`.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq)
tmp="$(mktemp -d)"
# An image left attached by a group that crashed stays attached after the run. It's found by where it lives: here, or
# in the folder macOS gives the update for its staging, named after this run's binary.
cleanup() {
  physical=$(cd "$tmp" && pwd -P)
  hdiutil info 2>/dev/null \
    | awk -v dir="$physical/" -v name="/NSIRD_${bin##*/}_" \
      '/^image-path/ { ours = index($3, dir) == 1 || index($3, name) > 0 } ours && /^\/dev\/disk[0-9]+[[:space:]]/ { print $1 }' \
    | while read -r device; do hdiutil detach -force -quiet "$device" 2>/dev/null || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT
swiftc -typecheck "$root"/Sources/Allowance/*.swift "$root/Sources/main.swift"
bin="$tmp/allowance-tests-${tmp##*.}"
swiftc "$root"/Sources/Allowance/*.swift "$root/Tests/main.swift" -o "$bin"
named=$#
[ "$named" -gt 0 ] || set -- $("$bin" --list)

# A folder already used might hide a symbolic link to real data, and the tests must refuse it, as they refuse a group
# they don't have.
mkdir "$tmp/empty" "$tmp/used" "$tmp/target"
ln -s "$tmp/target" "$tmp/used/.claude"
for folder in used empty; do
  status=0
  ALLOWANCE_HOME="$tmp/$folder" "$bin" "$("$bin" --list | head -n 1)" >/dev/null 2>&1 || status=$?
  [ "$status" = 2 ] || { echo "FAILED: the tests did not refuse an existing home ($folder)"; exit 1; }
done
status=0
ALLOWANCE_HOME="$tmp/unknown" "$bin" no-such-group >/dev/null 2>&1 || status=$?
[ "$status" = 64 ] && [ ! -e "$tmp/unknown" ] || { echo "FAILED: the tests did not refuse a group they don't have"; exit 1; }

passed=0
failed=0
broken=0
for group in "$@"; do
  log="$tmp/$group.log"
  mkdir "$tmp/env-$group" "$tmp/work-$group" "$tmp/temporary-$group"
  started=$(date +%s)
  status=0
  (cd "$tmp/work-$group" && exec env -i HOME="$tmp/env-$group" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="$tmp/temporary-$group/" \
    USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}" ALLOWANCE_HOME="$tmp/home-$group" "$bin" "$group") > "$log" 2>&1 \
    || status=$?
  grep '^FAILED' "$log" || true
  summary=$(tail -n 1 "$log")
  case "$summary" in
    *" tests passed, "*" failed")
      passed=$((passed + $(echo "$summary" | awk '{ print $1 }')))
      failed=$((failed + $(echo "$summary" | awk '{ print $4 }')))
      printf '%-10s %s, %s s\n' "$group" "$summary" "$(($(date +%s) - started))" ;;
    *)
      # A crash or a time limit leaves no results: what the group printed last says where it stopped
      broken=$((broken + 1))
      echo "FAILED: the group $group ended without its results (status $status)"
      grep -v '^FAILED' "$log" | tail -n 20 ;;
  esac
done
echo "$passed tests passed, $failed failed"
[ "$broken" = 0 ] || echo "FAILED: $broken of the groups did not finish"
if [ "$named" -gt 0 ]; then [ "$failed" = 0 ] && [ "$broken" = 0 ]; exit; fi
[ "$failed" = 0 ] && [ "$broken" = 0 ] || broken=1

sh "$root/Tests/statusline.sh" || broken=1

# Every language must translate the same keys as English, with the same number of `%@` placeholders (the points where
# the text inserts a value).
shape() { plutil -convert json -o - "$1" | "$JQ" -S -c 'with_entries(.value |= ([match("%@"; "g")] | length))'; }
base=$(shape "$root/Sources/Localizations/en.lproj/Localizable.strings")
for f in "$root"/Sources/Localizations/*.lproj/Localizable.strings; do
  [ "$(shape "$f")" = "$base" ] || { echo "FAILED: $f differs from English in keys or placeholders"; broken=1; }
done
# The languages the README lists, no more and no fewer
languages=$(cd "$root/Sources/Localizations" && LC_ALL=C ls -d *.lproj | tr '\n' ' ')
[ "$languages" = "de.lproj en.lproj es-419.lproj es.lproj fr.lproj hi.lproj id.lproj it.lproj ja.lproj ko.lproj pt-BR.lproj " ] \
  || { echo "FAILED: the languages are $languages"; broken=1; }
echo "$(ls -d "$root"/Sources/Localizations/*.lproj | wc -l | tr -d ' ') languages consistent"
[ "$broken" = 0 ]
