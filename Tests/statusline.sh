#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Test della status line: una sessione ferma da ore non deve riscrivere limiti
# vecchi su quelli di una sessione attiva. Gira in una cartella temporanea.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
statusline="$root/Sources/statusline.sh"
touch -t 202001010000 "$tmp/ferma.jsonl"
touch "$tmp/attiva.jsonl"

input() {
  printf '{"transcript_path":"%s","rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":1797088800},"seven_day":{"used_percentage":%s,"resets_at":1797426000}}}' "$1" "$2" "$3"
}
session() { /usr/bin/jq -r '.session.used_percentage' "$tmp/.cache/ai-usage/claude.json"; }
passed=0
failed=0
expect() {
  if [ "$1" = "$2" ]; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FALLITO: $3 (atteso $2, ottenuto $1)"; fi
}

input "$tmp/attiva.jsonl" 19 76 | HOME="$tmp" "$statusline"
expect "$(session)" 19 "una sessione attiva scrive i suoi limiti"
input "$tmp/ferma.jsonl" 13 75 | HOME="$tmp" "$statusline"
expect "$(session)" 19 "una sessione ferma non riscrive limiti vecchi"
# stat ha la risoluzione del secondo: aspetto perché il transcript risulti davvero più recente
sleep 1
touch "$tmp/attiva.jsonl"
input "$tmp/attiva.jsonl" 21 76 | HOME="$tmp" "$statusline"
expect "$(session)" 21 "la sessione attiva aggiorna quando i limiti salgono"
input /inesistente 50 50 | HOME="$tmp" "$statusline"
expect "$(session)" 21 "senza transcript non scrive"

echo "$passed test passati, $failed falliti"
[ "$failed" -eq 0 ]
