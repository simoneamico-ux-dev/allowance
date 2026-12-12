#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Claude Code status line: saves the usage limits this session sees to
# ~/.cache/allowance/claude/<session>.json for Allowance and prints nothing, so
# the status line stays empty.
#
# I chose one file per session: each session knows the limits from its own last
# reply, even hours old, and no two sessions ever compete for the same file.
# The age of a reading is the last write time of the session transcript, and its
# start time lets Allowance ignore sessions from before an account change. Its
# folder, and the configuration the session runs with, say which Claude Code
# configuration, and so which account, it is from.
# Within a session I rewrite only when the numbers change or the transcript moved
# on by a minute: a session left idle writes nothing, so its numbers age as they
# really do.
# ----------------------------------------------------------------------------

# jq ships in /usr/bin since macOS 15; without it I do nothing and Allowance still asks for the numbers every 2 minutes
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq) || exit 0
in=$(cat)
session=$(printf '%s' "$in" | "$JQ" -r '.session_id // empty' 2>/dev/null | tr -cd 'A-Za-z0-9-')
transcript=$(printf '%s' "$in" | "$JQ" -r '.transcript_path // empty' 2>/dev/null)
[ -n "$session" ] || exit 0
# The BSD stat by full path: a GNU stat first in PATH (Homebrew coreutils, Nix) reads -f differently
seen=$(/usr/bin/stat -f %m "$transcript" 2>/dev/null) || exit 0
started=$(/usr/bin/stat -f %B "$transcript" 2>/dev/null) || exit 0
folder=$(CDPATH= cd -P -- "$(dirname -- "$transcript")" 2>/dev/null && pwd -P) || exit 0
config=$(CDPATH= cd -P -- "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" 2>/dev/null && pwd -P) || config=
dir="$HOME/.cache/allowance/claude"
out="$dir/$session.json"
old="$out"
[ -f "$out" ] || old=/dev/null
new=$(printf '%s' "$in" | "$JQ" -c --slurpfile old "$old" --argjson seen "$seen" --argjson started "$started" --arg folder "$folder" --arg config "$config" '
  ($old[0] // {}) as $o
  | ((.rate_limits // {}) | {session: .five_hour, weekly: .seven_day} | with_entries(select(.value != null))) as $n
  | select($n | length > 0)
  | select($seen >= ($o.observed // 0))
  | select($n != ($o | del(.updated, .observed, .started, .folder, .config)) or $seen - ($o.observed // 0) >= 60)
  | $n + {updated: $seen, observed: $seen, started: $started, folder: $folder}
    + (if $config == "" then {} else {config: $config} end)' 2>/dev/null) || exit 0
[ -n "$new" ] || exit 0
mkdir -p "$dir"
printf '%s\n' "$new" > "$out.$$" && mv "$out.$$" "$out"
