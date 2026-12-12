#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Claude Code status line: saves the usage limits to ~/.cache/ai-usage/claude.json
# for Allowance and prints nothing, so the status line stays empty.
#
# With several sessions open, each one knows the limits from its own last reply,
# even hours old. I chose to let the most recent observation win: the age of a
# reading is the last write time of the session transcript, and Allowance marks
# the readings it fetches live as observed now. I rewrite the file only when the
# numbers change, or at most every 5 minutes, so Allowance rarely wakes up.
# ----------------------------------------------------------------------------

# jq ships in /usr/bin since macOS 15; without it I do nothing and Allowance still asks for the numbers every 2 minutes
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq) || exit 0
in=$(cat)
out="$HOME/.cache/ai-usage/claude.json"
[ -s "$out" ] || { mkdir -p "${out%/*}"; echo '{}' > "$out"; }
transcript=$(printf '%s' "$in" | "$JQ" -r '.transcript_path // empty' 2>/dev/null)
seen=$(stat -f %m "$transcript" 2>/dev/null) || exit 0
new=$(printf '%s' "$in" | "$JQ" -c --slurpfile old "$out" --argjson seen "$seen" '
  ($old[0] // {}) as $o
  | ((.rate_limits // {}) | {session: .five_hour, weekly: .seven_day} | with_entries(select(.value != null))) as $n
  | select($n | length > 0)
  | select($seen > ($o.observed // 0))
  | ($o * $n) as $m
  | (now | floor) as $now
  | select(($m | del(.updated, .observed)) != ($o | del(.updated, .observed)) or $now - ($o.updated // 0) >= 300)
  | $m + {updated: $now, observed: $seen}' 2>/dev/null) || exit 0
[ -n "$new" ] || exit 0
printf '%s\n' "$new" > "$out.$$" && mv "$out.$$" "$out"
