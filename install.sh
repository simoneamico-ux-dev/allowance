#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Builds Allowance.app in ~/Applications and opens it; on first launch the app
# installs itself (login item and Claude Code status line).
#
# I chose a universal binary, Apple Silicon and Intel, carrying everything it
# needs (icons and status line): moving it to another Mac only takes copying the
# app, with no developer tools. This script is only needed to build it.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")" && pwd)"
app="$HOME/Applications/Allowance.app"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Apple developer tools are needed: run  xcode-select --install  and try again."
  exit 1
fi

# MARK: binary

echo "Building for Apple Silicon and Intel…"
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos14" "$root"/Sources/Allowance/*.swift "$root/Sources/main.swift" -o "$tmp/$arch"
done

# MARK: bundle

# I assemble the app aside and replace the old one only at the end
new="$tmp/Allowance.app"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"
lipo -create -output "$new/Contents/MacOS/Allowance" "$tmp/arm64" "$tmp/x86_64"
cp "$root/Sources/statusline.sh" "$new/Contents/Resources/statusline.sh"
cp -R "$root/Sources/Localizations/"*.lproj "$new/Contents/Resources/"
chmod +x "$new/Contents/Resources/statusline.sh"

# The logos are not in the repository: I take them from the installed apps, and without them the app shows a symbol
claude_icon=/Applications/Claude.app/Contents/Resources/TrayIconTemplate@3x.png
codex_icon=/Applications/ChatGPT.app/Contents/Resources/icon-codex-light.png
[ -f "$claude_icon" ] && cp "$claude_icon" "$new/Contents/Resources/claude.png"
[ -f "$codex_icon" ] && { swift "$root/Tools/codexicon.swift" "$codex_icon" "$new/Contents/Resources/codex.png" || echo "Codex logo skipped, the app will show a symbol."; }

swift "$root/Tools/appicon.swift" "$tmp/icon-1024.png"
mkdir -p "$tmp/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$tmp/icon-1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2)); sips -z $d $d "$tmp/icon-1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$tmp/AppIcon.iconset" -o "$new/Contents/Resources/AppIcon.icns"

cat > "$new/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.allowance</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleName</key><string>Allowance</string>
  <key>CFBundleExecutable</key><string>Allowance</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
P
codesign --force --sign - "$new"

# MARK: replace

# Something else at this path is not mine to replace
if [ -d "$app" ]; then
  id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)
  if [ "$id" != "local.allowance" ]; then
    echo "$app belongs to another app, so I left it alone."
    exit 1
  fi
fi
# Earlier builds started through a LaunchAgent; the app now registers itself as a login item
launchctl bootout "gui/$(id -u)/local.allowance" 2>/dev/null || true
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
