#!/bin/sh
# Closes every copy of the app running for this user with the identifier given,
# from any folder and with any arguments (an update opens it with `--updated`),
# and names those outside the bundle given, which stay installed. It goes by the
# executable and not by the command line, so a process that only quotes the
# path is left alone, and by the identifier, so another app with the same name
# is left alone too. A copy still running after the wait makes it fail, so the
# script that called it changes nothing.
id=$1 own=$2
# An empty identifier would match an app that has none
[ -n "$id" ] || exit 1
ps -xo pid=,comm= | {
  status=0
  while read -r pid path; do
    case "$path" in */Contents/MacOS/Allowance) ;; *) continue ;; esac
    bundle=${path%/Contents/MacOS/Allowance}
    [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$bundle/Contents/Info.plist" 2>/dev/null)" = "$id" ] || continue
    kill "$pid" 2>/dev/null || continue
    # It has up to 5 seconds to quit, so its files are free before the script replaces or removes them
    tries=0
    while kill -0 "$pid" 2>/dev/null && [ "$tries" -lt 50 ]; do sleep 0.1; tries=$((tries + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
      echo "Allowance is still open from $bundle and didn't quit, so nothing was changed. Close it from its menu or from Activity Monitor, then try again."
      status=1
    elif [ "$bundle" != "$own" ]; then
      echo "Allowance was also open from $bundle and was closed, but that copy is still installed."
    fi
  done
  exit $status
}
