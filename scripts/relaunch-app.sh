#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

pkill -f 'Splatter.app/Contents/MacOS/splatter' 2>/dev/null || true

i=0
while [ "$i" -lt 20 ] && pgrep -f 'Splatter.app/Contents/MacOS/splatter' >/dev/null 2>&1; do
  sleep 0.05
  i=$((i + 1))
done

if pgrep -f 'Splatter.app/Contents/MacOS/splatter' >/dev/null 2>&1; then
  pkill -9 -f 'Splatter.app/Contents/MacOS/splatter' 2>/dev/null || true
fi

open "$ROOT/build/Splatter.app"

swift "$ROOT/scripts/verify-window.swift" --wait-ms 3000
