#!/bin/sh
# Prints the app identifier written in AppUpdate.swift, the only place I keep it
root="$(cd "$(dirname "$0")/.." && pwd)"
id=$(sed -n 's/^let appIdentifier = "\([A-Za-z0-9.-]*\)"$/\1/p' "$root/Sources/Allowance/AppUpdate.swift")
[ -n "$id" ] || { echo "No app identifier in AppUpdate.swift" >&2; exit 1; }
echo "$id"
