#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Removes Allowance with the same code as the "Uninstall Allowance…" menu item
# (Option held in the menu): the login item, the Claude Code status line only if
# it is the one Allowance linked, the cached data and its preferences. Then the
# app itself. The source stays where it is.
# ----------------------------------------------------------------------------
app="$HOME/Applications/Allowance.app"
id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)
if [ "$id" != "$(sh "$(dirname "$0")/Tools/identifier.sh")" ]; then
  echo "Allowance.app is not in ~/Applications, nothing to remove."
  exit 1
fi
pkill -f "^$app/Contents/MacOS/Allowance\$" 2>/dev/null
if ! "$app/Contents/MacOS/Allowance" --uninstall; then
  echo "Uninstall failed, the app was left in place."
  exit 1
fi
if ! rm -rf "$app"; then
  echo "Settings, login item and cache are cleaned, but the app could not be removed: drag $app to the Trash."
  exit 1
fi
echo "Allowance removed."
