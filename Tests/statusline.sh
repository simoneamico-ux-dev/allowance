#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# These are the tests of the status line, and they check that:
# - each session writes its own snapshot with the physical folders of its
#   transcript and of its configuration, dated with its last answer
# - a reading older than an answer already dated never overwrites it
# - a damaged snapshot, or one dated in the future or without a version, gives
#   way once
# - without usable limits the transcript isn't even read
#
# I chose to run them in a temporary folder, with `HOME` pointed there.
# ----------------------------------------------------------------------------
set -e
# A configuration folder inherited from the shell that launches the tests must not end up inside them
unset CLAUDE_CONFIG_DIR
root="$(cd "$(dirname "$0")/.." && pwd)"
# Without `/usr/bin/jq`, which comes with macOS 15, the status line writes nothing, so its tests stop at once
JQ=/usr/bin/jq
[ -x "$JQ" ] || { echo "FAILED: the status line needs /usr/bin/jq, which comes with macOS 15"; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
statusline="$root/Sources/statusline.sh"
dir="$tmp/.cache/allowance/claude"
# An answer as Claude Code writes it, at a UTC time
reply() { printf '{"type":"assistant","timestamp":"%s.000Z","message":{"content":[]}}\n' "$2" >> "$1"; }
epoch() { "$JQ" -n --arg t "$1" '$t + "Z" | fromdateiso8601'; }
reply "$tmp/one.jsonl" 2026-12-12T10:00:00
reply "$tmp/two.jsonl" 2026-12-12T10:00:00

input() {
  printf '{"session_id":"%s","transcript_path":"%s","rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":1797088800},"seven_day":{"used_percentage":%s,"resets_at":1797426000}}}' "$1" "$2" "$3" "$4"
}
session() { "$JQ" -r '.session.used_percentage' "$dir/$1.json" 2>/dev/null || echo none; }
passed=0
failed=0
expect() {
  if [ "$1" = "$2" ]; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAILED: $3 (expected $2, got $1)"; fi
}
# A snapshot left alone keeps its content and an old modification time set on purpose, so a write of any kind shows
seal() { touch -t 200001010000 "$1" && cp -p "$1" "$tmp/sealed"; }
unchanged() {
  if cmp -s "$1" "$tmp/sealed" && [ "$(/usr/bin/stat -f %m "$1")" = "$(/usr/bin/stat -f %m "$tmp/sealed")" ]; then echo yes; else echo no; fi
}

# Created long ago and last changed later, so a start read from the clock or from the last change would show. Moving
# the modification time back moves the creation with it, and moving it forward leaves the creation where it is.
touch -t 202001010000 "$tmp/one.jsonl"
touch -t 202101010000 "$tmp/one.jsonl"
# The moment a `touch -t` value stands for, read in the same local time
touched() { /bin/date -j -f %Y%m%d%H%M%S "${1}00" +%s; }
expect "$(/usr/bin/stat -f '%B %m' "$tmp/one.jsonl")" "$(touched 202001010000) $(touched 202101010000)" "the transcript was created before its last change"
input one "$tmp/one.jsonl" 19 76 | HOME="$tmp" "$statusline"
input two "$tmp/two.jsonl" 13 75 | HOME="$tmp" "$statusline"
expect "$(session one)/$(session two)" 19/13 "each session writes its own snapshot, and two never share a file"
expect "$("$JQ" -r '"\(.observed) \(.started)"' "$dir/one.json")" "$(epoch 2026-12-12T10:00:00) $(/usr/bin/stat -f %B "$tmp/one.jsonl")" \
  "a snapshot records its last reply, and as its start the creation of its transcript"
reply "$tmp/older.jsonl" 2020-01-01T00:00:00
input one "$tmp/older.jsonl" 5 5 | HOME="$tmp" "$statusline"
expect "$(session one)" 19 "an older reading never overwrites a newer one"
# Stand-ins for every tool the script runs, which leave a mark and fail. They are tried first in PATH, and in the
# current folder through a relative entry, each in a session of its own.
mkdir -p "$tmp/gnubin"
for tool in grep tail dirname mkdir mv stat jq; do
  printf '#!/bin/sh\n: > "%s/used"\nexit 1\n' "$tmp" > "$tmp/gnubin/$tool"
  chmod +x "$tmp/gnubin/$tool"
done
used() { if [ -e "$tmp/used" ]; then rm -f "$tmp/used"; echo used; else echo unused; fi; }
reply "$tmp/four.jsonl" 2026-12-12T10:00:00
input four "$tmp/four.jsonl" 33 66 | HOME="$tmp" PATH="$tmp/gnubin:$PATH" "$statusline"
expect "$(session four) $(used)" "33 unused" "tools first in PATH don't take the place of the system ones"
reply "$tmp/relative.jsonl" 2026-12-12T10:00:00
input relative "$tmp/relative.jsonl" 44 55 | (cd "$tmp/gnubin" && HOME="$tmp" PATH=".:$PATH" "$statusline")
expect "$(session relative) $(used)" "44 unused" "nor do tools in the project's folder, reached through a relative entry of PATH"
# Up to macOS 14 there is no `/usr/bin/jq`. A copy of the script that looks for it where nothing is stands in for those
# systems, where the script must do nothing rather than borrow a `jq` from PATH or from the project's folder.
sed 's|^JQ=/usr/bin/jq$|JQ=/missing/jq|' "$statusline" > "$tmp/nojq.sh"
reply "$tmp/nojq.jsonl" 2026-12-12T10:00:00
input nojq "$tmp/nojq.jsonl" 22 33 | (cd "$tmp/gnubin" && HOME="$tmp" PATH=".:$tmp/gnubin:$PATH" /bin/sh "$tmp/nojq.sh")
expect "$(grep -c '^JQ=/missing/jq$' "$tmp/nojq.sh") $(session nojq) $(used)" "1 none unused" \
  "without a jq in macOS the script does nothing, and borrows none from PATH or from the project's folder"
rm -f "$dir/four.json" "$dir/relative.json" "$dir/nojq.json"
# A snapshot names the folders of the conversation and of the configuration, so under the usual umask the status line
# creates the cache, and each snapshot, for the user alone.
mkdir "$tmp/fresh"
reply "$tmp/private.jsonl" 2026-12-12T10:00:00
(umask 022; input private "$tmp/private.jsonl" 10 20 | HOME="$tmp/fresh" "$statusline")
cache="$tmp/fresh/.cache/allowance"
expect "$(/usr/bin/stat -f %Lp "$cache" 2>/dev/null) $(/usr/bin/stat -f %Lp "$cache/claude/private.json" 2>/dev/null)" "700 600" \
  "the status line creates the cache, and each snapshot, for the user alone"
before=$(ls -A "$dir")
input "" "$tmp/one.jsonl" 50 50 | HOME="$tmp" "$statusline"
input three /missing 50 50 | HOME="$tmp" "$statusline"
expect "$(ls -A "$dir")" "$before" "no session or no transcript, no write"
mkdir -p "$tmp/real/projects/p"
ln -s "$tmp/real" "$tmp/link"
reply "$tmp/real/projects/p/five.jsonl" 2026-12-12T10:00:00
input five "$tmp/link/projects/p/five.jsonl" 40 60 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '.folder' "$dir/five.json")" "$(cd "$tmp/real/projects/p" && pwd -P)" "a snapshot records the physical folder of its transcript"
seal "$dir/five.json"
input five "$tmp/link/projects/p/five.jsonl" 40 60 | HOME="$tmp" "$statusline"
expect "$(unchanged "$dir/five.json")" yes "the same numbers from the same transcript are not written again"
expect "$("$JQ" -r '.config // "none"' "$dir/five.json")" none "without a configuration folder on disk none is recorded"
reply "$tmp/real/projects/p/six.jsonl" 2026-12-12T10:00:00
input six "$tmp/real/projects/p/six.jsonl" 41 61 | HOME="$tmp" CLAUDE_CONFIG_DIR="$tmp/link" "$statusline"
expect "$("$JQ" -r '.config' "$dir/six.json")" "$(cd "$tmp/real" && pwd -P)" "a snapshot records the physical configuration folder the session runs with"
seal "$dir/six.json"
input six "$tmp/real/projects/p/six.jsonl" 41 61 | HOME="$tmp" CLAUDE_CONFIG_DIR="$tmp/link" "$statusline"
expect "$(unchanged "$dir/six.json")" yes "with a configuration recorded, the same numbers are not written again either"

reply "$tmp/seven.jsonl" 2026-12-12T12:00:00
at=$(epoch 2026-12-12T12:00:00)
touch "$tmp/seven.jsonl"
input seven "$tmp/seven.jsonl" 20 70 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '"\(.updated) \(.observed)"' "$dir/seven.json")" "$at $at" "a snapshot is dated by its last reply, not by the transcript file or the moment the status line ran"
"$JQ" -c '.updated = 0' "$dir/seven.json" > "$tmp/aged.json" && mv "$tmp/aged.json" "$dir/seven.json"
seal "$dir/seven.json"
input seven "$tmp/seven.jsonl" 20 70 | HOME="$tmp" "$statusline"
expect "$(unchanged "$dir/seven.json")" yes "an idle session is never written again, however long ago it last wrote"
touch "$tmp/seven.jsonl"
printf '{"type":"user","timestamp":"2026-12-12T13:00:00.000Z","message":{"content":[{"type":"assistant"}]}}\n' >> "$tmp/seven.jsonl"
seal "$dir/seven.json"
input seven "$tmp/seven.jsonl" 20 70 | HOME="$tmp" "$statusline"
expect "$(unchanged "$dir/seven.json")" yes "a transcript touched or written without a reply, even one quoting a reply, is not newer"
reply "$tmp/seven.jsonl" 2026-12-12T12:00:14
seal "$dir/seven.json"
input seven "$tmp/seven.jsonl" 20 70 | HOME="$tmp" "$statusline"
expect "$(unchanged "$dir/seven.json")" yes "a reply 14 seconds newer with the same numbers is not written again"
reply "$tmp/seven.jsonl" 2026-12-12T12:00:15
input seven "$tmp/seven.jsonl" 20 70 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '.observed' "$dir/seven.json")" "$((at + 15))" "15 seconds on, the same numbers are written again with the new time"
input seven "$tmp/seven.jsonl" 25 70 | HOME="$tmp" "$statusline"
expect "$(session seven)" 25 "changed numbers are written even in the same second"

printf 'not json' > "$dir/seven.json"
input seven "$tmp/seven.jsonl" 21 70 | HOME="$tmp" "$statusline"
expect "$(session seven)" 21 "a damaged snapshot is replaced at the next run"
"$JQ" -c '.observed = 4102444800 | .updated = 4102444800' "$dir/seven.json" > "$tmp/ahead.json" && mv "$tmp/ahead.json" "$dir/seven.json"
input seven "$tmp/seven.jsonl" 21 70 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '.observed' "$dir/seven.json")" "$((at + 15))" "a snapshot dated in the future gives way to the present, even with the same numbers"
printf '\n{}\n' >> "$dir/seven.json"
input seven "$tmp/seven.jsonl" 21 70 | HOME="$tmp" "$statusline"
expect "$(session seven)" 21 "two JSON objects in one file are not a readable snapshot"
reply "$tmp/seven.jsonl" 2099-01-01T00:00:00
input seven "$tmp/seven.jsonl" 99 70 | HOME="$tmp" "$statusline"
expect "$(session seven)" 21 "a reply far ahead of the clock cannot displace a usable snapshot"

# Without an answer the session knows no limits of its own
printf '{"type":"user","timestamp":"2026-12-12T10:00:00.000Z"}\n' > "$tmp/eight.jsonl"
input eight "$tmp/eight.jsonl" 30 30 | HOME="$tmp" "$statusline"
printf '{"type":"assistant","timestamp":"yesterday"}\n' > "$tmp/nine.jsonl"
input nine "$tmp/nine.jsonl" 30 30 | HOME="$tmp" "$statusline"
expect "$(session eight)/$(session nine)" none/none "a transcript without a reply, or with a time I cannot read, writes nothing"

for bad in '{}' true '"weekly"' '{"used_percentage":true,"resets_at":1}' '{"used_percentage":"7","resets_at":1}' \
    '{"used_percentage":-1,"resets_at":1}' '{"used_percentage":1001,"resets_at":1}' '{"used_percentage":3}' \
    '{"used_percentage":3,"resets_at":true}' '{"used_percentage":3,"resets_at":"soon"}'; do
  printf '{"session_id":"one","transcript_path":"%s","rate_limits":{"five_hour":%s,"seven_day":{}}}' "$tmp/one.jsonl" "$bad" \
    | HOME="$tmp" "$statusline"
  expect "$(session one)" 19 "bad windows leave the good snapshot alone ($bad)"
done
input one "$tmp/one.jsonl" false 1000 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '[has("session"),.weekly.used_percentage] | join("/")' "$dir/one.json")" false/1000 "only the usable week is saved"
input one "$tmp/one.jsonl" 0 false | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '[.session.used_percentage,has("weekly")] | join("/")' "$dir/one.json")" 0/false "zero is a usable session"

reply "$tmp/real reply.jsonl" 2026-12-12T10:00:00
printf '%s\n' '{"type":"assistant","timestamp":"2026-12-12T10:03:00.123Z","isApiErrorMessage":true}' \
  '{"type":"assistant","timestamp":"2026-12-12T10:05:00.000Z","message":{"model":"<synthetic>"}}' >> "$tmp/real reply.jsonl"
printf '{"session":{"used_percentage":51},"updated":%s,"observed":%s}\n' "$at" "$at" > "$dir/legacy.json"
input legacy "$tmp/real reply.jsonl" 51 20 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '.observed' "$dir/legacy.json")" "$(epoch 2026-12-12T10:00:00)" "a genuine reply replaces a legacy file date, ignoring errors"
input legacy "$tmp/older.jsonl" 2 3 | HOME="$tmp" "$statusline"
expect "$(session legacy)" 51 "the corrected snapshot refuses older replies again"

# The transcript is a FIFO with a writer waiting on it. The writer leaves its mark only once something opens the
# transcript, whatever command does it.
mkfifo "$tmp/held.jsonl"
opens() {
  rm -f "$tmp/opened"
  (exec 3> "$tmp/held.jsonl"; : > "$tmp/opened") &
  writer=$!
  input held "$tmp/held.jsonl" "$1" "$2" | HOME="$tmp" "$statusline" > /dev/null
  kill "$writer" 2>/dev/null || true
  wait "$writer" 2>/dev/null || true
  if [ -e "$tmp/opened" ]; then echo opened; else echo untouched; fi
}
expect "$(opens 19 76)" opened "with usable limits the transcript is read, so the check below would see a read"
expect "$(opens true false)" untouched "without usable limits the transcript isn't even read"

echo "$passed tests passed, $failed failed"
[ "$failed" -eq 0 ]
