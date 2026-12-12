#!/bin/sh
# Compila l'app per intero, poi esegue i test della logica e della status line in cartelle temporanee
set -e
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swiftc -typecheck "$root/Sources/Allowance.swift" "$root/Sources/main.swift"
swiftc "$root/Sources/Allowance.swift" "$root/Tests/main.swift" -o "$tmp/tests"
ALLOWANCE_HOME="$tmp/home" "$tmp/tests"
sh "$root/Tests/statusline.sh"
