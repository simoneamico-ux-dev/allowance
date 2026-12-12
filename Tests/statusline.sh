#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Status line tests: each session writes its own snapshot with the physical
# folders of its transcript and configuration, a reading older than the one saved never overwrites
# it, unchanged numbers are not written again, and without a session or a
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
expect "$(ls -i "$dir/five.json" | awk '{print $1}')" "$inode" "the same numbers within five minutes are not written again"
expect "$("$JQ" -r '.config // "none"' "$dir/five.json")" none "without a configuration folder on disk none is recorded"
touch "$tmp/real/projects/p/six.jsonl"
input six "$tmp/real/projects/p/six.jsonl" 41 61 | HOME="$tmp" CLAUDE_CONFIG_DIR="$tmp/link" "$statusline"
expect "$("$JQ" -r '.config' "$dir/six.json")" "$(cd "$tmp/real" && pwd -P)" "a snapshot records the physical configuration folder the session runs with"
inode=$(ls -i "$dir/six.json" | awk '{print $1}')
input six "$tmp/real/projects/p/six.jsonl" 41 61 | HOME="$tmp" CLAUDE_CONFIG_DIR="$tmp/link" "$statusline"
expect "$(ls -i "$dir/six.json" | awk '{print $1}')" "$inode" "with a configuration recorded, the same numbers are not written again either"

echo "$passed tests passed, $failed failed"
[ "$failed" -eq 0 ]
