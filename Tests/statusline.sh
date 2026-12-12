#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Status line tests: a session idle for hours must not write old limits over the
# ones from an active session. Runs in a temporary folder.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
statusline="$root/Sources/statusline.sh"
touch -t 202001010000 "$tmp/idle.jsonl"
touch "$tmp/active.jsonl"

input() {
  printf '{"transcript_path":"%s","rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":1797088800},"seven_day":{"used_percentage":%s,"resets_at":1797426000}}}' "$1" "$2" "$3"
}
session() { /usr/bin/jq -r '.session.used_percentage' "$tmp/.cache/ai-usage/claude.json"; }
passed=0
failed=0
expect() {
  if [ "$1" = "$2" ]; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAILED: $3 (expected $2, got $1)"; fi
}

input "$tmp/active.jsonl" 19 76 | HOME="$tmp" "$statusline"
expect "$(session)" 19 "an active session writes its limits"
input "$tmp/idle.jsonl" 13 75 | HOME="$tmp" "$statusline"
expect "$(session)" 19 "an idle session does not write old limits"
# stat has one second resolution: I wait so the transcript really is newer
sleep 1
touch "$tmp/active.jsonl"
input "$tmp/active.jsonl" 21 76 | HOME="$tmp" "$statusline"
expect "$(session)" 21 "the active session updates when limits rise"
input /inesistente 50 50 | HOME="$tmp" "$statusline"
expect "$(session)" 21 "no transcript, no write"

echo "$passed tests passed, $failed failed"
[ "$failed" -eq 0 ]
