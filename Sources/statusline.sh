#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Claude Code status line: saves the usage limits this session sees to
# ~/.cache/allowance/claude/<session>.json for Allowance and prints nothing, so
# the status line stays empty.
#
# I chose one file per session: each session knows the limits from its own last
# reply, even hours old, and no two sessions ever compete for the same file.
# The age of a reading is the time of the last reply in the session transcript:
# a session learns new limits only from a reply, and Claude Code also touches
# transcripts nobody is using, so the time of the file says nothing. The start
# time of the transcript lets Allowance ignore sessions from before an account
# change. Its
# folder, and the configuration the session runs with, say which Claude Code
# configuration, and so which account, it is from.
# Within a session I rewrite only when the numbers change or a reply came 15
# seconds after the saved one: a session left idle writes nothing, so its numbers
# age as they really do, and an active one is never more than 15 seconds behind.
# ----------------------------------------------------------------------------

# jq ships in /usr/bin since macOS 15; without it I do nothing and Allowance still asks for the numbers every 2 minutes
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq) || exit 0
in=$(cat)
session=$(printf '%s' "$in" | "$JQ" -r '.session_id // empty' 2>/dev/null | tr -cd 'A-Za-z0-9-')
transcript=$(printf '%s' "$in" | "$JQ" -r '.transcript_path // empty' 2>/dev/null)
[ -n "$session" ] || exit 0
# The last reply, from the end of the transcript; a line that only quotes one is not one, and without a reply nothing is known
seen=$(tail -c 1000000 "$transcript" 2>/dev/null | grep -F '"type":"assistant"' | tail -n 20 \
  | "$JQ" -R -r 'fromjson? | select(type == "object" and .type == "assistant")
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
  printf '%s' "$in" | "$JQ" -c --slurpfile old "$1" --argjson seen "$seen" --argjson started "$started" --arg folder "$folder" --arg config "$config" '
    select($seen <= now + 300)
    | (if ($old | length) == 1 then $old[0] else {} end) as $o
    | ($o.observed // 0) as $last
    | ($last > now + 300) as $ahead
    | ((.rate_limits // {}) | {session: .five_hour, weekly: .seven_day} | with_entries(select(.value != null))) as $n
    | select($n | length > 0)
    | select($ahead or $seen >= $last)
    | select($ahead or $n != ($o | del(.updated, .observed, .started, .folder, .config)) or $seen - $last >= 15)
    | $n + {updated: $seen, observed: $seen, started: $started, folder: $folder}
      + (if $config == "" then {} else {config: $config} end)' 2>/dev/null
}
# A saved file I cannot read is replaced, so one damaged write never silences the session
new=$(snapshot "$old") || new=$(snapshot /dev/null) || exit 0
[ -n "$new" ] || exit 0
mkdir -p "$dir"
printf '%s\n' "$new" > "$out.$$" && mv "$out.$$" "$out"
