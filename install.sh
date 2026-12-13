#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Builds Allowance.app in ~/Applications and opens it; on first launch the app
# installs itself (login item and Claude Code status line).
#
# I chose a universal binary, Apple Silicon and Intel, carrying everything it
# needs (its icon and the status line): moving it to another Mac only takes
# copying the app, with no developer tools. The service logos are read by the
# app from the apps installed on each Mac. This script is only needed to build it.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")" && pwd)"
app="$HOME/Applications/Allowance.app"
# Read once, so a failure stops here rather than inside a comparison
expected=$(sh "$root/Tools/identifier.sh")
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Apple developer tools are needed: run  xcode-select --install  and try again."
  exit 1
fi

# MARK: bundle

# I assemble the app aside and replace the old one only at the end
new="$tmp/Allowance.app"
sh "$root/Tools/bundle.sh" "$new" 1.0 1
codesign --force --sign - "$new"

# MARK: replace

# Something else at this path is not mine to replace
if [ -d "$app" ]; then
  id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)
  if [ -z "$id" ] || [ "$id" != "$expected" ]; then
    echo "$app belongs to another app, so I left it alone."
    exit 1
  fi
fi
# Only the app itself: a process that merely mentions its path is left alone
pkill -f "^$app/Contents/MacOS/Allowance\$" 2>/dev/null || true
sleep 1
mkdir -p "$HOME/Applications"
# The old app waits in a folder made for this run only, and comes back if the swap fails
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
