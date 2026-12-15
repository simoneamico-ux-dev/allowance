#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# This script builds Allowance.app in `~/Applications` and opens it, and at
# first launch the app installs itself (login item and Claude Code status line).
#
# I chose a universal binary, for Apple Silicon and Intel, that carries
# everything it needs (its icon and the status line), so moving it to another
# Mac only takes copying the app, with no developer tools. This script is only
# there to build it.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")" && pwd)"
app="$HOME/Applications/Allowance.app"
# Read once, so an error stops the script here instead of inside a comparison
expected=$(sh "$root/Tools/identifier.sh")
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Apple developer tools are needed: run  xcode-select --install  and try again."
  exit 1
fi

# The app is assembled separately and replaces the old one only at the end
new="$tmp/Allowance.app"
sh "$root/Tools/bundle.sh" "$new" 1.0 1
codesign --force --sign - "$new"

# Something else at this path isn't the script's to replace
if [ -d "$app" ]; then
  id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)
  if [ -z "$id" ] || [ "$id" != "$expected" ]; then
    echo "$app belongs to another app, so I left it alone."
    exit 1
  fi
fi
# The new app would hand over to a copy already open and quit, so every copy closes first, from this folder or another
sh "$root/Tools/stop.sh" "$expected" "$app"
sleep 1
mkdir -p "$HOME/Applications"
# The old app waits in a folder made only for this run, and goes back to its place if the swap fails
backup=""
if [ -d "$app" ]; then
  backup=$(mktemp -d "$HOME/Applications/.Allowance-previous.XXXXXX")
  mv "$app" "$backup/"
fi
if mv "$new" "$app"; then
  [ -z "$backup" ] || rm -rf "$backup"
else
  [ -z "$backup" ] || mv "$backup/Allowance.app" "$app"
  echo "Install failed, the previous version is back in place."
  exit 1
fi
open "$app"
echo "Allowance is ready: $app"
