#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Removes Allowance like the "Uninstall Allowance…" menu item (with Option held):
# the app, the login item, the cached data and the Claude Code status line, but
# only if it is the one linked by Allowance. The source stays where it is.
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
    print("Claude Code status line: unlinked.")
PY
echo "Allowance removed."
