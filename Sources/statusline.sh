#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# This is the Claude Code status line, namely the command Claude Code runs and
# passes the session data to: it saves the usage limits this session sees in
# `~/.cache/allowance/claude/<session>.json` for Allowance and prints nothing,
# so the status line stays empty.
#
# I chose one file per session, because each session knows the limits from its
# own last answer, even one that's hours old, and this way two sessions never
# compete for the same file. Claude Code also touches the transcripts of idle
# sessions (the `.jsonl` files where it records every conversation), so a
# snapshot takes the date of the last usable answer the script can find, in
# whole seconds. To keep the work bounded the script tries the last 20 lines
# with the compact marker of the assistant's answers (`"type":"assistant"`) in
# the last million bytes. Without a match or a usable window the saved snapshot
# stays as it is.
#
# The start and location of the transcript and the configuration help Allowance
# filter the sessions after an account switch. Once a snapshot is dated this
# way, with unchanged numbers the script rewrites it only when another answer
# arrives, at least 15 seconds later.
# ----------------------------------------------------------------------------

# Claude Code runs this script in the project's folder, with the user's PATH: a relative or project folder there could
# stand in for a tool, and a GNU `stat` reads `-f` another way. So the tools come only from macOS.
PATH=/usr/bin:/bin
# A snapshot names the folders of the conversation and of the configuration, so what the script creates is for the user alone
umask 077
# `jq` (the command line tool that reads JSON) is in `/usr/bin` since macOS 15; without it, the script does nothing and
# Allowance keeps asking for the numbers every minute.
JQ=/usr/bin/jq
[ -x "$JQ" ] || exit 0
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
# The last answer, searched from the end of the transcript: a line that only quotes one isn't an answer, API errors and
# synthetic messages aren't considered, and without an answer nothing is known.
seen=$(tail -c 1000000 "$transcript" 2>/dev/null | grep -F '"type":"assistant"' | tail -n 20 \
  | "$JQ" -R -r 'fromjson? | select(type == "object" and .type == "assistant")
      | select(.isApiErrorMessage != true and .message.model != "<synthetic>")
      | (.timestamp | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)? // empty' 2>/dev/null | tail -n 1)
case "$seen" in '' | *[!0-9]*) exit 0 ;; esac
# `%B` is the creation date of the file
started=$(stat -f %B "$transcript" 2>/dev/null) || exit 0
folder=$(CDPATH= cd -P -- "$(dirname -- "$transcript")" 2>/dev/null && pwd -P) || exit 0
config=$(CDPATH= cd -P -- "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" 2>/dev/null && pwd -P) || config=
dir="$HOME/.cache/allowance/claude"
out="$dir/$session.json"
old="$out"
[ -f "$out" ] || old=/dev/null
# A reading saved with a date in the future is a clock that ran fast, and it gives way to the present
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
# An unreadable saved file is replaced, so a single damaged write never silences the session
new=$(snapshot "$old") || new=$(snapshot /dev/null) || exit 0
[ -n "$new" ] || exit 0
mkdir -p "$dir"
printf '%s\n' "$new" > "$out.$$" && mv "$out.$$" "$out"
