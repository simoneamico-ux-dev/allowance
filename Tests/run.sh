#!/bin/sh
# Type-checks the whole app, then runs the logic and status line tests in temporary folders
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -typecheck "$root/Sources/Allowance.swift" "$root/Sources/main.swift"
swiftc "$root/Sources/Allowance.swift" "$root/Tests/main.swift" -o "$tmp/tests"
ALLOWANCE_HOME="$tmp/home" "$tmp/tests"
sh "$root/Tests/statusline.sh"
