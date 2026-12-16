#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# This script removes Allowance, from the login item to the Claude Code status
# line (only if it's the one Allowance linked), the cached data and its
# preferences, up to the app itself. It doesn't touch the source code folder
# it's run from.
#
# I chose to use the same code as the menu item "Uninstall Allowance…", the one
# that appears while Option is held.
# ----------------------------------------------------------------------------
app="$HOME/Applications/Allowance.app"
# Both identifiers must be read, because two empty answers aren't a match
expected=$(sh "$(dirname "$0")/Tools/identifier.sh") || exit 1
id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)
if [ -z "$expected" ] || [ -z "$id" ] || [ "$id" != "$expected" ]; then
  echo "Allowance.app is not in ~/Applications, nothing to remove."
  exit 1
fi
# The removal takes settings and cache that every copy shares, so a copy left open would make them again
sh "$(dirname "$0")/Tools/stop.sh" "$expected" "$app" || exit 1
if ! "$app/Contents/MacOS/Allowance" --uninstall; then
  echo "Uninstall failed, the app was left in place."
  exit 1
fi
if ! rm -rf "$app"; then
  echo "Settings, login item and cache are cleaned, but the app could not be removed: drag $app to the Trash."
  exit 1
fi
echo "Allowance removed."
