#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# Builds a release for GitHub: the app signed with the Developer ID and
# notarized, inside a disk image signed and notarized too, plus build.txt with
# the number installed copies compare. The finished image is then checked by the
# app itself, with the very code it uses to update. Nothing is published: the
# image is first tried by hand (this Mac, the Intel Mac, an update from the
# previous version), then both files go up together as a draft release.
# Usage: ./release.sh <version> <build>, for example ./release.sh 1.1 2
#        ./release.sh --dry-run <version> <build> packs with an ad-hoc signature,
#        without certificate or notarization, to check the packaging alone.
# Needs a "Developer ID Application" certificate of the team in AppUpdate.swift
# and the notarytool profile "allowance-notary" in the Keychain.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")" && pwd)"
dry=false
if [ "$1" = "--dry-run" ]; then dry=true; shift; fi
version="$1"; build="$2"
case "$build" in ''|0*|*[!0-9]*) echo "Usage: ./release.sh [--dry-run] <version> <build>, with a positive whole build number"; exit 1 ;; esac
[ -n "$version" ] || { echo "Usage: ./release.sh [--dry-run] <version> <build>"; exit 1; }
id=$(sh "$root/Tools/identifier.sh")
team=$(sed -n 's/^    static let team = "\([A-Z0-9]*\)"$/\1/p' "$root/Sources/Allowance/AppUpdate.swift")

if ! $dry; then
  [ -n "$team" ] && [ "$team" != "TEAMID" ] || { echo "Write the Team ID in AppUpdate.swift first."; exit 1; }
  identity=$(security find-identity -v -p codesigning | awk -v t="($team)" '/Developer ID Application:/ && index($0, t) { print $2; exit }')
  [ -n "$identity" ] || { echo "No Developer ID Application certificate of team $team in the Keychain."; exit 1; }
  # Installed copies only take a higher build than the one already published
  published=$(curl -fsSL "https://github.com/simoneamico-ux-dev/allowance/releases/latest/download/build.txt" 2>/dev/null || true)
  case "$published" in ''|*[!0-9]*) ;; *) [ "$build" -gt "$published" ] || { echo "Build $build is not higher than the published $published."; exit 1; } ;; esac
fi

# A release that fails the tests is not built
sh "$root/Tests/run.sh"

out="$root/build/release-$build"
[ ! -e "$out" ] || { echo "$out exists already."; exit 1; }
mkdir -p "$out"
app="$out/Allowance.app"
image="$out/Allowance.dmg"
sh "$root/Tools/bundle.sh" "$app" "$version" "$build" -D PUBLIC_RELEASE

# Accepted only with the status "Accepted": a rejected submission stops the release
notarize() {
  status=$(xcrun notarytool submit "$1" --keychain-profile allowance-notary --wait --output-format json | /usr/bin/jq -r .status)
  [ "$status" = "Accepted" ] || { echo "Notarization of $1 ended as: $status"; exit 1; }
}

if $dry; then
  codesign --force --sign - "$app"
else
  codesign --force --options runtime --timestamp --sign "$identity" "$app"
  ditto -c -k --keepParent "$app" "$out/notarize.zip"
  notarize "$out/notarize.zip"
  rm "$out/notarize.zip"
  xcrun stapler staple "$app"
fi

# The image holds the app and the usual link to drag it into Applications, nothing else
mkdir "$out/image"
ditto "$app" "$out/image/Allowance.app"
ln -s /Applications "$out/image/Applications"
hdiutil create -quiet -volname Allowance -srcfolder "$out/image" -format UDZO "$image"
rm -rf "$out/image"
echo "$build" > "$out/build.txt"

if ! $dry; then
  codesign --force --timestamp --sign "$identity" --identifier "$id.dmg" "$image"
  notarize "$image"
  xcrun stapler staple "$image"
  codesign --verify --strict --deep --all-architectures "$app"
  xcrun stapler validate "$app"
  xcrun stapler validate "$image"
  syspolicy_check distribution "$app"
  # The app checks the image exactly as it will when updating: signature, image, copy, build
  "$app/Contents/MacOS/Allowance" --check-release "$image" "$build" || { echo "The app rejected its own release."; exit 1; }
fi

echo "Ready in $out: Allowance.dmg and build.txt."
echo "Before publishing, open the image on this Mac and on the Intel Mac, and update a copy of the previous version."
echo "Then: gh release create v$version --draft --title \"Allowance $version\" \"$image\" \"$out/build.txt\""
