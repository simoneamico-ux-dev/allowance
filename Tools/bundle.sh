#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# This script assembles an unsigned Allowance.app for install.sh and release.sh:
# a universal binary, the status line, the translations, the icon and the
# Info.plist. I chose to read the identifier from AppUpdate.swift, so the app
# and its checks always agree.
#
# It's used with `sh Tools/bundle.sh <out.app> <version> <build> [swiftc
# flags...]`.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
out="$1"; version="$2"; build="$3"
shift 3
id=$(sh "$root/Tools/identifier.sh")
# The oldest macOS the app opens on, written once, because the compiler checks every system call against it and
# release.sh announces it to the installed copies from the Info.plist.
minimum=14.0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "Building for Apple Silicon and Intel…"
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos$minimum" "$@" "$root"/Sources/Allowance/*.swift "$root/Sources/main.swift" -o "$tmp/$arch"
done

mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
lipo -create -output "$out/Contents/MacOS/Allowance" "$tmp/arm64" "$tmp/x86_64"
cp "$root/Sources/statusline.sh" "$out/Contents/Resources/statusline.sh"
chmod +x "$out/Contents/Resources/statusline.sh"
cp -R "$root/Sources/Localizations/"*.lproj "$out/Contents/Resources/"

swift "$root/Tools/appicon.swift" "$tmp/icon-1024.png"
mkdir -p "$tmp/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$tmp/icon-1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2)); sips -z $d $d "$tmp/icon-1024.png" --out "$tmp/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$tmp/AppIcon.iconset" -o "$out/Contents/Resources/AppIcon.icns"

cat > "$out/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$id</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleName</key><string>Allowance</string>
  <key>CFBundleExecutable</key><string>Allowance</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>$minimum</string>
  <key>LSUIElement</key><true/>
</dict></plist>
P
