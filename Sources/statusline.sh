#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Status line di Claude Code: salva i limiti d'uso in ~/.cache/ai-usage/claude.json
# per Allowance e non stampa nulla, così la status line resta vuota.
#
# Con più sessioni aperte ognuna conosce i limiti della sua ultima risposta, anche di
# ore fa. Ho scelto di far vincere l'osservazione più recente: l'età del dato è l'ora
# dell'ultima scrittura del transcript della sessione, e Allowance segna i dati che
# chiede dal vivo come osservati adesso. Riscrivo il file solo se i numeri cambiano,
# o al massimo ogni 5 minuti, così Allowance si sveglia di rado.
# ----------------------------------------------------------------------------

# jq è in /usr/bin da macOS 15; senza jq non faccio nulla e Allowance chiede comunque i dati ogni 2 minuti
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
