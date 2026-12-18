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
tmp="$(mktemp -d)"
bin="$tmp/allowance-tests-${tmp##*.}"
# An image left attached by a group that crashed stays attached after the run. It's found by where it lives: here, or
# in the folder macOS gives the update for its staging, named after this run's binary.
ours() {
  info=$(hdiutil info) || return 1
  printf '%s\n' "$info" | awk -v dir="$physical/" -v name="/NSIRD_${bin##*/}_" '
    /^image-path/ { path = $0; sub(/^image-path[[:space:]]*:[[:space:]]*/, "", path); ours = index(path, dir) == 1 || index(path, name) > 0 }
    ours && /^\/dev\/disk[0-9]+[[:space:]]/ { print $1 }'
}
# A run that leaves an image attached fails, even when every test passed
cleanup() {
  outcome=$?
  set +e
  # An empty folder would make every image on the Mac look like one of the tests, so without this run's folder nothing is detached
  physical=$(cd "$tmp" 2>/dev/null && pwd -P) || { echo "FAILED: the folder of this run is gone, so no image was detached"; exit 1; }
  for device in $(ours); do /usr/sbin/diskutil eject force "$device" >/dev/null 2>&1; done
  if ! left=$(ours); then
    echo "FAILED: the images still attached could not be listed"
    outcome=1
  elif [ -n "$left" ]; then
    echo "FAILED: images of the tests are still attached:" $left
    outcome=1
  else
    rm -rf "$(getconf DARWIN_USER_TEMP_DIR)TemporaryItems/NSIRD_${bin##*/}_"*
  fi
  rm -rf "$tmp"
  exit "$outcome"
}
trap cleanup EXIT
swiftc -swift-version 5 -typecheck "$root"/Sources/Allowance/*.swift "$root/Sources/main.swift"
swiftc -swift-version 5 "$root"/Sources/Allowance/*.swift "$root/Tests/main.swift" -o "$bin"
# A list that cannot be read must not pass for a run with nothing to run
listed=$("$bin" --list) && [ -n "$listed" ] || { echo "FAILED: the tests did not list their groups"; exit 1; }
# A group named on the command line becomes part of folder names, so it must be one of the list, and named only once
for group in "$@"; do
  case "$group" in *[!a-z]* | "") ;; *) printf '%s\n' "$listed" | grep -qx "$group" && continue ;; esac
  echo "FAILED: there is no group named $group; the groups are" $listed
  exit 64
done
twice=$(printf '%s\n' "$@" | sort | uniq -d)
[ -z "$twice" ] || { echo "FAILED: the group $twice is named more than once"; exit 64; }
named=$#
[ "$named" -gt 0 ] || { set -f; set -- $listed; set +f; }

# A folder already used might hide a symbolic link to real data, and the tests must refuse it, as they refuse a group
# they don't have.
mkdir "$tmp/empty" "$tmp/used" "$tmp/target"
ln -s "$tmp/target" "$tmp/used/.claude"
for folder in used empty; do
  status=0
  ALLOWANCE_HOME="$tmp/$folder" "$bin" "$1" >/dev/null 2>&1 || status=$?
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
  # The results count only on the last line, and only when the way the process ended agrees with them
  counts=$(tail -n 1 "$log" | awk '/^[0-9]+ tests passed, [0-9]+ failed$/ { print $1, $4 }')
  case "$status ${counts#* }" in
    "0 0" | "1 "[1-9]*)
      passed=$((passed + ${counts% *}))
      failed=$((failed + ${counts#* }))
      printf '%-10s %s, %s s\n' "$group" "$(tail -n 1 "$log")" "$(($(date +%s) - started))" ;;
    *)
      # A crash or a time limit leaves no results: what the group printed last says where it stopped
      broken=$((broken + 1))
      echo "FAILED: the group $group did not end with its results (status $status)"
      grep -v '^FAILED' "$log" | tail -n 20 ;;
  esac
done
echo "$passed tests passed, $failed failed"
[ "$broken" = 0 ] || echo "FAILED: $broken of the groups did not finish"
if [ "$named" -gt 0 ]; then [ "$failed" = 0 ] && [ "$broken" = 0 ]; exit; fi
[ "$failed" = 0 ] && [ "$broken" = 0 ] || broken=1

sh "$root/Tests/statusline.sh" || broken=1

# Every language the README lists, no more and no fewer, must translate the same keys as English, with the same number
# of `%@` placeholders (the points where the text inserts a value).
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq) || { echo "FAILED: the translation checks need jq"; exit 1; }
languages="de en es-419 es fr hi id it ja ko pt-BR"
shape() {
  plutil -convert json -o - "$root/Sources/Localizations/$1.lproj/Localizable.strings" 2>/dev/null \
    | "$JQ" -S -c 'with_entries(.value |= ([match("%@"; "g")] | length))'
}
translations=ok
base=$(shape en)
[ -n "$base" ] && [ "$base" != "{}" ] || { echo "FAILED: the English strings cannot be read"; translations=failed; }
for language in $languages; do
  [ "$(shape "$language")" = "$base" ] || { echo "FAILED: $language is missing, or differs from English in keys or placeholders"; translations=failed; }
done
found=$(cd "$root/Sources/Localizations" && LC_ALL=C ls -d *.lproj | sed 's/\.lproj$//' | tr '\n' ' ')
[ "$found" = "$languages " ] || { echo "FAILED: the languages are $found"; translations=failed; }
if [ "$translations" = ok ]; then echo "$(set -- $languages; echo $#) languages consistent"; else broken=1; fi
[ "$broken" = 0 ]
