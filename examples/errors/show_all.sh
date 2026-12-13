#!/usr/bin/env bash
# Runs every purposeful error showcase in examples/errors/ and prints its current diagnostic output.

set -u
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
STOCK_BIN="${STOCK:-$ROOT_DIR/stock}"

if [[ ! -x "$STOCK_BIN" ]]; then
	echo "error: '$STOCK_BIN' not found or not executable (build with: odin build . -o:speed -out:stock)" >&2
	exit 1
fi

cd "$ROOT_DIR"

for f in examples/errors/*.st; do
	printf '\n========================================================================\n'
	printf 'FILE: %s\n' "$f"
	printf '========================================================================\n'
	"$STOCK_BIN" "$f"
	printf '[exit code: %d]\n' "$?"
done
