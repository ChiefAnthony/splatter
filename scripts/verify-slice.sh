#!/bin/sh
set -eu

export PATH="/Users/anthony/.blood/bin:$PATH"

if [ $# -lt 1 ]; then
  echo "usage: ./scripts/verify-slice.sh <path-or-symbol> [extra-paths...]" >&2
  exit 2
fi

(
  log=$(mktemp) || exit 1
  trap 'rm -f "$log"' EXIT
  status=0
  {
    echo "=== blood check $* ==="
    blood check "$@"
    echo "=== blood test $* ==="
    blood test "$@"
  } >"$log" 2>&1 || status=$?
  tail -c 65536 "$log"
  exit "$status"
)
