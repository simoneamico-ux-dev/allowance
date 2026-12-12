#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Rimuove Allowance come la voce «Disinstalla Allowance…» del menu (con ⌥ premuto):
# app, avvio al login, dati in cache e la status line di Claude Code, ma solo se è
# quella di Allowance. Il codice resta dov'è.
# ----------------------------------------------------------------------------
launchctl bootout "gui/$(id -u)/local.allowance" 2>/dev/null
pkill -x Allowance 2>/dev/null
rm -rf "$HOME/Applications/Allowance.app" "$HOME/Library/LaunchAgents/local.allowance.plist" "$HOME/.cache/ai-usage"
python3 -I - <<'PY'
import json, os
path = os.path.expanduser("~/.claude/settings.json")
try:
    settings = json.load(open(path))
except (FileNotFoundError, ValueError):
    raise SystemExit
command = os.path.expanduser((settings.get("statusLine") or {}).get("command") or "")
if os.path.basename(command) == "statusline.sh" and "allowance" in command.lower():
    del settings["statusLine"]
    with open(path, "w") as f:
        json.dump(settings, f, indent=2, ensure_ascii=False)
        f.write("\n")
    print("Status line di Claude Code: scollegata.")
PY
echo "Allowance rimossa."
