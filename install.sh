#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Costruisce Allowance.app in ~/Applications e la apre; al primo avvio l'app si
# installa da sola (partenza al login e status line di Claude Code).
#
# Ho scelto un binario universale, Apple Silicon e Intel, con dentro tutto quello
# che serve (icone e status line): per portarla su un altro Mac basta copiare l'app,
# senza strumenti per sviluppatori. Questo script serve solo a costruirla.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")" && pwd)"
app="$HOME/Applications/Allowance.app"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Servono gli strumenti per sviluppatori di Apple: lancia  xcode-select --install  e poi riprova."
  exit 1
fi

# MARK: binario

echo "Compilo (Apple Silicon e Intel)…"
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos14" "$root/Sources/Allowance.swift" "$root/Sources/main.swift" -o "$tmp/$arch"
done

# MARK: pacchetto

# Preparo l'app a parte e sostituisco la vecchia solo alla fine
new="$tmp/Allowance.app"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"
lipo -create -output "$new/Contents/MacOS/Allowance" "$tmp/arm64" "$tmp/x86_64"
cp "$root/Sources/statusline.sh" "$new/Contents/Resources/statusline.sh"
chmod +x "$new/Contents/Resources/statusline.sh"

# I loghi non sono nel repository: li prendo dalle app installate, e se mancano l'app usa un simbolo
claude_icon=/Applications/Claude.app/Contents/Resources/TrayIconTemplate@3x.png
codex_icon=/Applications/ChatGPT.app/Contents/Resources/icon-codex-light.png
[ -f "$claude_icon" ] && cp "$claude_icon" "$new/Contents/Resources/claude.png"
[ -f "$codex_icon" ] && swift "$root/Tools/codexicon.swift" "$codex_icon" "$new/Contents/Resources/codex.png"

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
  <key>CFBundleName</key><string>Allowance</string>
  <key>CFBundleExecutable</key><string>Allowance</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
P
codesign --force --sign - "$new"

# MARK: sostituzione

launchctl bootout "gui/$(id -u)/local.allowance" 2>/dev/null || true
pkill -x Allowance 2>/dev/null || true
sleep 1
mkdir -p "$HOME/Applications"
rm -rf "$app"
mv "$new" "$app"
open "$app"
echo "Allowance pronta: $app"
