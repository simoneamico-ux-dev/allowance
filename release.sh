#!/bin/sh
# DESIGN ---------------------------------------------------------------------
# This script prepares a release for GitHub: the app signed with the Developer
# ID and notarized, inside a disk image that's also signed and notarized,
# + `build.txt` with the number the installed copies compare and the oldest
# macOS the app opens on, read from the app itself. The finished image and
# `build.txt` are then checked by the app, with the same code it uses to update.
#
# I chose not to publish anything from here so I can try the image by hand first
# (on this Mac, on the Intel Mac and with an update from the previous version),
# then the two files go up together as a draft release.
#
# It's used in three ways:
# - `./release.sh <version> <build>`, for example `./release.sh 1.1 2`
# - `./release.sh --first <version> <build>` for the first release, when GitHub
#   doesn't have a `build.txt` to compare against yet
# - `./release.sh --dry-run <version> <build>` to package with an ad hoc
#   signature (a local signature, with no identity), with no certificate and no
#   notarization, and check only the packaging; the result goes to
#   `build/dry-run-<build>.noindex` and isn't for publishing
#
# It needs a "Developer ID Application" certificate of the team written in
# AppUpdate.swift and, in the Keychain, the "allowance-notary" profile of
# notarytool, Apple's tool that sends a package to notarization. It also needs
# `gh` signed in, because I chose to sign only a commit whose tests passed on
# GitHub, on every system of `.github/workflows/tests.yml`.
# ----------------------------------------------------------------------------
set -e
root="$(cd "$(dirname "$0")" && pwd)"
dry=false
first=false
while :; do
  case "$1" in
    --dry-run) dry=true; shift ;;
    --first) first=true; shift ;;
    *) break ;;
  esac
done
version="$1"; build="$2"
case "$build" in ''|0*|*[!0-9]*) echo "Usage: ./release.sh [--dry-run] [--first] <version> <build>, with a positive whole build number"; exit 1 ;; esac
[ -n "$version" ] || { echo "Usage: ./release.sh [--dry-run] [--first] <version> <build>"; exit 1; }
id=$(sh "$root/Tools/identifier.sh")
team=$(sed -n 's/^    static let team = "\([A-Z0-9]*\)"$/\1/p' "$root/Sources/Allowance/AppUpdate.swift")
# The largest image the installed copies accept, read from the app so the two values match
max=$(sed -n 's/^    static let maxImage = \([0-9_]*\)$/\1/p' "$root/Sources/Allowance/AppUpdate.swift" | tr -d _)
[ -n "$max" ] || { echo "No image size limit in AppUpdate.swift."; exit 1; }
JQ=/usr/bin/jq
[ -x "$JQ" ] || JQ=$(command -v jq) || { echo "jq is needed."; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# A dry run checks the packaging of the working folder as it is, changes included
src=$root

if ! $dry; then
  [ -n "$team" ] && [ "$team" != "TEAMID" ] || { echo "Write the Team ID in AppUpdate.swift first."; exit 1; }
  identity=$(security find-identity -v -p codesigning | awk -v t="($team)" '/Developer ID Application:/ && index($0, t) { print $2; exit }')
  [ -n "$identity" ] || { echo "No Developer ID Application certificate of team $team in the Keychain."; exit 1; }
  # The installed copies accept only a build higher than the published one, so an unreadable answer stops the release
  code=$(curl -sS -L --max-time 30 -o "$work/published" -w '%{http_code}' \
    "https://github.com/simoneamico-ux-dev/allowance/releases/latest/download/build.txt") || { echo "GitHub could not be reached to read the published build."; exit 1; }
  if [ "$code" = "404" ]; then
    $first || { echo "GitHub has no published build.txt: for the first release add --first."; exit 1; }
  elif [ "$code" = "200" ]; then
    ! $first || { echo "A release is already published: --first is only for the first one."; exit 1; }
    # The build comes first, before a space and the oldest macOS it opens on
    published=$(cat "$work/published")
    published=${published%% *}
    case "$published" in ''|0*|*[!0-9]*) echo "The published build.txt does not start with a build number."; exit 1 ;; esac
    [ "$build" -gt "$published" ] || { echo "Build $build is not higher than the published $published."; exit 1; }
  else
    echo "GitHub answered $code for the published build."; exit 1
  fi
  # What gets signed is exactly the commit that passed the tests on GitHub, so nothing may wait outside it
  [ -z "$(git -C "$root" status --porcelain)" ] || { echo "Commit or set aside the changes first: a release is built from a commit."; exit 1; }
  commit=$(git -C "$root" rev-parse HEAD)
  passed=$(gh run list --repo simoneamico-ux-dev/allowance --workflow tests.yml --commit "$commit" --status success --json databaseId --jq length) \
    || { echo "GitHub could not be asked whether the tests passed on $commit."; exit 1; }
  [ "$passed" -gt 0 ] || { echo "The tests have not passed on GitHub for $commit: push it, then gh workflow run tests.yml."; exit 1; }
  # A tag of this version that already exists gives the release its source, whatever the target, so it must be this commit
  tags=$(git -C "$root" ls-remote origin "refs/tags/v$version" "refs/tags/v$version^{}") \
    || { echo "GitHub could not be asked whether the tag v$version exists."; exit 1; }
  tagged=$(printf '%s\n' "$tags" | awk -v ref="refs/tags/v$version" '$2 == (ref "^{}") { peeled = $1 } $2 == ref { plain = $1 } END { print (peeled != "" ? peeled : plain) }')
  [ -z "$tagged" ] || [ "$tagged" = "$commit" ] || { echo "The tag v$version already points at $tagged, not at $commit."; exit 1; }
  # The tests and the build run on an export of that commit, so a file saved in the working folder meanwhile can't end up signed
  src="$work/source"
  mkdir "$src"
  git -C "$root" archive -o "$work/source.tar" "$commit"
  tar -x -C "$src" -f "$work/source.tar"
fi

# A release that doesn't pass the tests isn't built
sh "$src/Tests/run.sh"

# Spotlight skips a folder whose name ends in `.noindex`, so the app built here doesn't appear as a second Allowance in Launchpad
if $dry; then
  # A dry run never shares its folder with a real release, and it replaces the previous dry run
  out="$root/build/dry-run-$build.noindex"
  rm -rf "$root/build/dry-run-$build.noindex"
else
  out="$root/build/release-$build.noindex"
  [ ! -e "$out" ] || { echo "$out exists already."; exit 1; }
fi
mkdir -p "$out"
app="$out/Allowance.app"
image="$out/Allowance.dmg"
sh "$src/Tools/bundle.sh" "$app" "$version" "$build" -D PUBLIC_RELEASE

# Accepted only with the status "Accepted", and a rejected submission stops the release
notarize() {
  result=$(xcrun notarytool submit "$1" --keychain-profile allowance-notary --wait --output-format json) || { echo "Notarization of $1 could not be completed."; exit 1; }
  status=$(printf '%s' "$result" | "$JQ" -r .status)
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

# The image holds the app, the usual link to drag it into Applications and the hidden picture and layout of its window.
# The layout finds the picture through the volume's name, and an update takes only the app.
volume=Allowance
mkdir "$out/image"
ditto "$app" "$out/image/Allowance.app"
ln -s /Applications "$out/image/Applications"
swift -swift-version 5 "$src/Tools/dmgwindow.swift" "$out/image" "$volume"
hdiutil create -quiet -volname "$volume" -srcfolder "$out/image" -format UDZO "$image"
rm -rf "$out/image"
# The installed copies take a build only on the macOS it opens on, read from the app so the two always agree, and written
# as the app reads it: 1 to 3 whole numbers joined by dots.
minimum=$(plutil -extract LSMinimumSystemVersion raw -expect string "$app/Contents/Info.plist")
case "$minimum" in ''|*[!0-9.]*|.*|*.|*..*|*.*.*.*) echo "The app's minimum macOS is not a version: $minimum"; exit 1 ;; esac
echo "$build $minimum" > "$out/build.txt"

# An image larger than the installed copies accept would be downloaded and discarded every time
size_ok() {
  size=$(stat -f %z "$image")
  [ "$size" -le "$max" ] || { echo "The image is $size bytes, above the $max installed copies accept."; exit 1; }
}
size_ok

if $dry; then
  echo "Packaging checked in $out: ad-hoc signature, not notarized, not for publishing."
  exit 0
fi

codesign --force --timestamp --sign "$identity" --identifier "$id.dmg" "$image"
notarize "$image"
xcrun stapler staple "$image"
size_ok
codesign --verify --strict --deep --all-architectures "$app"
xcrun stapler validate "$app"
xcrun stapler validate "$image"
syspolicy_check distribution "$app"
# The app checks the image exactly as it will during an update: announcement, signature, image, copy, build and macOS
"$app/Contents/MacOS/Allowance" --check-release "$image" "$out/build.txt" || { echo "The app rejected its own release."; exit 1; }

echo "Ready in $out: Allowance.dmg and build.txt."
echo "Before publishing, open the image on this Mac and on the Intel Mac, and update a copy of the previous version."
echo "Then: gh release create v$version --draft --target $commit --title \"Allowance $version\" \"$image\" \"$out/build.txt\""
