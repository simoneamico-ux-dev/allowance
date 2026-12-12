#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Status line tests: each session writes its own snapshot, a reading older than
# the one saved never overwrites it, and without a session or a transcript
# nothing is written. Runs in a temporary folder.
# ----------------------------------------------------------------------------
set -e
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

echo "$passed tests passed, $failed failed"
[ "$failed" -eq 0 ]
