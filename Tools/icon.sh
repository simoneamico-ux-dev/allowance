#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# This script makes the app icon. It compiles the Icon Composer document drawn
# by Tools/appicon.swift with actool into Sources/Icon. Assets.car holds the
# layers, which macOS 26 and later draw with their own Liquid Glass, and the
# same icon already drawn, for macOS 14 and 15. AppIcon.icns repeats the drawn
# icon in every size, for whatever reads the icon file directly.
#
# I chose to keep the two files in the repository, so the app builds with the
# command line tools alone, while this script needs Xcode and runs only when
# the icon changes. It was tried with Xcode 27.3. actool never writes
# Assets.car the same way twice, so git sees it changed after every run, even
# when the icon is the same.
#
# It's used with `sh Tools/icon.sh`. The image of the README, docs/icon.png, is
# the 1024 px image of AppIcon.icns reduced to 384 px and cropped to the icon
# and its shadow. GitHub ignores spacing attributes, so 35 transparent rows on
# top make it reach 6 points above the title and 6 below the text beside it.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
# The oldest macOS the app opens on, read from bundle.sh, where it's written once
minimum=$(sed -n 's/^minimum=//p' "$root/Tools/bundle.sh")
[ -n "$minimum" ] || { echo "Tools/bundle.sh doesn't say the oldest macOS."; exit 1; }
xcrun --find actool >/dev/null 2>&1 || { echo "The icon needs actool, which comes with Xcode."; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swift -swift-version 5 "$root/Tools/appicon.swift" "$tmp/AppIcon.icon"
mkdir "$tmp/out"
if ! xcrun actool "$tmp/AppIcon.icon" --compile "$tmp/out" --platform macosx --minimum-deployment-target "$minimum" --app-icon AppIcon \
  --standalone-icon-behavior all --output-partial-info-plist "$tmp/partial.plist" --errors --warnings --output-format human-readable-text \
  > "$tmp/actool.log" 2>&1; then
  cat "$tmp/actool.log"; exit 1
fi
# A warning doesn't stop actool, and it would mean an Xcode that reads part of the document differently
if grep -q -E ': (warning|notice): ' "$tmp/actool.log"; then cat "$tmp/actool.log"; fi
# The files in the repository change only when both came out whole, under the name bundle.sh gives the icon in the Info.plist
for key in CFBundleIconFile CFBundleIconName; do
  if [ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$tmp/partial.plist" 2>/dev/null)" != AppIcon ]; then
    echo "actool didn't name the icon AppIcon."; exit 1
  fi
done
for file in Assets.car AppIcon.icns; do
  [ -s "$tmp/out/$file" ] || { echo "actool didn't write $file."; exit 1; }
done
# Every size of the drawn icon, from 16 px to 1024 px
iconutil -c iconset "$tmp/out/AppIcon.icns" -o "$tmp/check.iconset"
for s in 16 32 128 256 512; do
  for image in "icon_${s}x${s}.png" "icon_${s}x${s}@2x.png"; do
    [ -f "$tmp/check.iconset/$image" ] || { echo "AppIcon.icns has no $image."; exit 1; }
  done
done
mkdir -p "$root/Sources/Icon"
cp "$tmp/out/Assets.car" "$tmp/out/AppIcon.icns" "$root/Sources/Icon/"
echo "The icon is in Sources/Icon."
