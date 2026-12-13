#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Claude Code status line: saves the usage limits this session sees to
# ~/.cache/allowance/claude/<session>.json for Allowance and prints nothing, so
# the status line stays empty.
#
# I chose one file per session: each session knows the limits from its own last
# reply, even hours old, and no two sessions ever compete for the same file.
# Claude Code touches idle transcripts too, so I date a snapshot by the last
# usable reply I can find, in whole seconds. To keep the work bounded I try the
# last 20 lines matching the compact assistant marker in the final million bytes.
# Without a match or a usable window I leave the saved snapshot alone.
# The transcript's start and location and the configuration help Allowance
# filter sessions after a switch. Once dated this way, unchanged numbers need
# another reply at least 15 seconds later before I write again.
# ----------------------------------------------------------------------------

# jq ships in /usr/bin since macOS 15; without it I do nothing and Allowance still asks for the numbers every 2 minutes
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq) || exit 0
input=$("$JQ" -r '
  def usable:
    type == "object" and (.used_percentage | type == "number" and . >= 0 and . <= 1000)
    and (.resets_at | type == "number");
  (.rate_limits | {session: .five_hour, weekly: .seven_day} | with_entries(select(.value | usable))) as $limits
  | select(($limits | length) > 0)
  | (.session_id | gsub("[^A-Za-z0-9-]"; "")), ($limits | tojson), .transcript_path' 2>/dev/null) || exit 0
[ -n "$input" ] || exit 0
{
  IFS= read -r session
  IFS= read -r limits
  IFS= read -r transcript
} <<EOF
$input
EOF
[ -n "$session" ] && [ -n "$transcript" ] || exit 0
# The last reply, from the end of the transcript; a line that only quotes one is not one, and without a reply nothing is known
seen=$(tail -c 1000000 "$transcript" 2>/dev/null | grep -F '"type":"assistant"' | tail -n 20 \
  | "$JQ" -R -r 'fromjson? | select(type == "object" and .type == "assistant")
      | select(.isApiErrorMessage != true and .message.model != "<synthetic>")
      | (.timestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)? // empty' 2>/dev/null | tail -n 1)
case "$seen" in '' | *[!0-9]*) exit 0 ;; esac
# The BSD stat by full path: a GNU stat first in PATH (Homebrew coreutils, Nix) reads -f differently
started=$(/usr/bin/stat -f %B "$transcript" 2>/dev/null) || exit 0
folder=$(CDPATH= cd -P -- "$(dirname -- "$transcript")" 2>/dev/null && pwd -P) || exit 0
config=$(CDPATH= cd -P -- "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" 2>/dev/null && pwd -P) || config=
dir="$HOME/.cache/allowance/claude"
out="$dir/$session.json"
old="$out"
[ -f "$out" ] || old=/dev/null
# A saved reading from the future is a clock that ran ahead: it gives way to the present
snapshot() {
  printf '%s' "$limits" | "$JQ" -c --slurpfile old "$1" --argjson seen "$seen" --argjson started "$started" --arg folder "$folder" --arg config "$config" '
    select($seen <= now + 300)
    | (if ($old | length) == 1 then $old[0] else {} end) as $o
    | ($o.observed // 0) as $last
    | ($last > now + 300 or $o.version == null) as $replace
    | select($replace or $seen >= $last)
    | select($replace or . != ($o | del(.version, .updated, .observed, .started, .folder, .config)) or $seen - $last >= 15)
    | . + {version: 1, updated: $seen, observed: $seen, started: $started, folder: $folder}
      + (if $config == "" then {} else {config: $config} end)' 2>/dev/null
}
# A saved file I cannot read is replaced, so one damaged write never silences the session
new=$(snapshot "$old") || new=$(snapshot /dev/null) || exit 0
[ -n "$new" ] || exit 0
mkdir -p "$dir"
printf '%s\n' "$new" > "$out.$$" && mv "$out.$$" "$out"
