#!/bin/sh
# Checks plugin worker start, reuse, crash recovery, timeout and idle exit. Takes about 40 s.
set -eu
cd "$(dirname "$0")/.."
DIR=$(mktemp -d)
trap 'rm -rf "$DIR"' EXIT
"$HOME/.blood/bin/blood" build worker.main -o "$DIR/splatter-worker"
clang -Wall -Wextra -Werror -fblocks scripts/verify-worker.c packages/splatter/c/plugin_bridge.m -o "$DIR/verify-worker"
"$DIR/verify-worker" "$PWD/plugins/quick-search" "$PWD/plugins/scratch-notes" "$DIR/storage"
