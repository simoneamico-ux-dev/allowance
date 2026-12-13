#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Status line tests: each session writes its own snapshot with the physical
# folders of its transcript and configuration, dated by the transcript; a reading
# older than the one saved never overwrites it, an idle session is not written
# again, a damaged or future snapshot is replaced, and without a session or a
# transcript nothing is written. Runs in a temporary folder.
# ----------------------------------------------------------------------------
set -e
# A configuration folder inherited from the shell running the tests must not leak into them
unset CLAUDE_CONFIG_DIR
root="$(cd "$(dirname "$0")/.." && pwd)"
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq)
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
statusline="$root/Sources/statusline.sh"
dir="$tmp/.cache/allowance/claude"
touch "$tmp/one.jsonl" "$tmp/two.jsonl"

input() {
  printf '{"session_id":"%s","transcript_path":"%s","rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":1797088800},"seven_day":{"used_percentage":%s,"resets_at":1797426000}}}' "$1" "$2" "$3" "$4"
}
session() { "$JQ" -r '.session.used_percentage' "$dir/$1.json" 2>/dev/null || echo none; }
passed=0
failed=0
expect() {
  if [ "$1" = "$2" ]; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAILED: $3 (expected $2, got $1)"; fi
}

input one "$tmp/one.jsonl" 19 76 | HOME="$tmp" "$statusline"
expect "$(session one)" 19 "a session writes its own snapshot"
input two "$tmp/two.jsonl" 13 75 | HOME="$tmp" "$statusline"
expect "$(session one)/$(session two)" 19/13 "two sessions never share a file"
expect "$("$JQ" -r 'has("observed") and has("started")' "$dir/one.json")" true "a snapshot records when it was observed and when its session started"
# stat has one second resolution: an older transcript is simulated by moving its time back
touch -t 202001010000 "$tmp/one.jsonl"
input one "$tmp/one.jsonl" 5 5 | HOME="$tmp" "$statusline"
expect "$(session one)" 19 "an older reading never overwrites a newer one"
mkdir -p "$tmp/gnubin"
printf '#!/bin/sh\nexit 1\n' > "$tmp/gnubin/stat"
chmod +x "$tmp/gnubin/stat"
touch "$tmp/four.jsonl"
input four "$tmp/four.jsonl" 33 66 | HOME="$tmp" PATH="$tmp/gnubin:$PATH" "$statusline"
expect "$(session four)" 33 "a different stat first in PATH does not stop the snapshot"
rm "$dir/four.json"
input "" "$tmp/one.jsonl" 50 50 | HOME="$tmp" "$statusline"
input three /missing 50 50 | HOME="$tmp" "$statusline"
expect "$(ls "$dir" | wc -l | tr -d ' ')" 2 "no session or no transcript, no write"
mkdir -p "$tmp/real/projects/p"
ln -s "$tmp/real" "$tmp/link"
touch "$tmp/real/projects/p/five.jsonl"
input five "$tmp/link/projects/p/five.jsonl" 40 60 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '.folder' "$dir/five.json")" "$(cd "$tmp/real/projects/p" && pwd -P)" "a snapshot records the physical folder of its transcript"
inode=$(ls -i "$dir/five.json" | awk '{print $1}')
input five "$tmp/link/projects/p/five.jsonl" 40 60 | HOME="$tmp" "$statusline"
expect "$(ls -i "$dir/five.json" | awk '{print $1}')" "$inode" "the same numbers from the same transcript are not written again"
expect "$("$JQ" -r '.config // "none"' "$dir/five.json")" none "without a configuration folder on disk none is recorded"
touch "$tmp/real/projects/p/six.jsonl"
input six "$tmp/real/projects/p/six.jsonl" 41 61 | HOME="$tmp" CLAUDE_CONFIG_DIR="$tmp/link" "$statusline"
expect "$("$JQ" -r '.config' "$dir/six.json")" "$(cd "$tmp/real" && pwd -P)" "a snapshot records the physical configuration folder the session runs with"
inode=$(ls -i "$dir/six.json" | awk '{print $1}')
input six "$tmp/real/projects/p/six.jsonl" 41 61 | HOME="$tmp" CLAUDE_CONFIG_DIR="$tmp/link" "$statusline"
expect "$(ls -i "$dir/six.json" | awk '{print $1}')" "$inode" "with a configuration recorded, the same numbers are not written again either"

# A snapshot is dated by its transcript; an idle session is never written again, however long ago it last wrote
touch -t 202012121200.00 "$tmp/seven.jsonl"
at=$(/usr/bin/stat -f %m "$tmp/seven.jsonl")
input seven "$tmp/seven.jsonl" 20 70 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '"\(.updated) \(.observed)"' "$dir/seven.json")" "$at $at" "a snapshot is dated by its transcript, not by the moment the status line ran"
"$JQ" -c '.updated = 0' "$dir/seven.json" > "$tmp/aged.json" && mv "$tmp/aged.json" "$dir/seven.json"
inode=$(ls -i "$dir/seven.json" | awk '{print $1}')
input seven "$tmp/seven.jsonl" 20 70 | HOME="$tmp" "$statusline"
expect "$(ls -i "$dir/seven.json" | awk '{print $1}')" "$inode" "an idle session is never written again, however long ago it last wrote"
touch -t 202012121200.14 "$tmp/seven.jsonl"
input seven "$tmp/seven.jsonl" 20 70 | HOME="$tmp" "$statusline"
expect "$(ls -i "$dir/seven.json" | awk '{print $1}')" "$inode" "a transcript 14 seconds newer with the same numbers is not written again"
touch -t 202012121200.15 "$tmp/seven.jsonl"
input seven "$tmp/seven.jsonl" 20 70 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '.observed' "$dir/seven.json")" "$((at + 15))" "15 seconds on, the same numbers are written again with the new time"
input seven "$tmp/seven.jsonl" 25 70 | HOME="$tmp" "$statusline"
expect "$(session seven)" 25 "changed numbers are written even in the same second"

# A damaged snapshot is replaced at the next run, and one dated in the future gives way to the present
printf 'not json' > "$dir/seven.json"
input seven "$tmp/seven.jsonl" 21 70 | HOME="$tmp" "$statusline"
expect "$(session seven)" 21 "a damaged snapshot is replaced at the next run"
"$JQ" -c '.observed = 4102444800 | .updated = 4102444800' "$dir/seven.json" > "$tmp/ahead.json" && mv "$tmp/ahead.json" "$dir/seven.json"
input seven "$tmp/seven.jsonl" 21 70 | HOME="$tmp" "$statusline"
expect "$("$JQ" -r '.observed' "$dir/seven.json")" "$((at + 15))" "a snapshot dated in the future gives way to the present, even with the same numbers"
printf '\n{}\n' >> "$dir/seven.json"
input seven "$tmp/seven.jsonl" 21 70 | HOME="$tmp" "$statusline"
expect "$(session seven)" 21 "two JSON objects in one file are not a readable snapshot"
touch -t 209901010000 "$tmp/seven.jsonl"
input seven "$tmp/seven.jsonl" 99 70 | HOME="$tmp" "$statusline"
expect "$(session seven)" 21 "a transcript far ahead of the clock cannot displace a usable snapshot"

echo "$passed tests passed, $failed failed"
[ "$failed" -eq 0 ]
