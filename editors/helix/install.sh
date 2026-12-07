#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TS_DIR="$REPO_ROOT/editors/tree-sitter-stock"
QUERIES_SRC="$REPO_ROOT/editors/helix/queries/stock"

HELIX_CFG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/helix"
USER_RUNTIME_DIR="$HELIX_CFG_DIR/runtime"

echo "==> Symlinking '$REPO_ROOT/stock' -> '$HOME/.local/bin/stock'"
mkdir -p "$HOME/.local/bin"
if [[ -x "$REPO_ROOT/stock" ]]; then
	ln -sfn "$REPO_ROOT/stock" "$HOME/.local/bin/stock"
else
	echo "Warning: '$REPO_ROOT/stock' not built yet (run: odin build . -o:speed -out:stock)" >&2
fi

install_into_runtime() {
	local rt_dir="$1"
	mkdir -p "$rt_dir/grammars" "$rt_dir/queries"
	echo "==> Compiling Tree-sitter grammar -> '$rt_dir/grammars/stock.so'"
	cc -shared -fPIC -O2 \
		-I "$TS_DIR/src" \
		"$TS_DIR/src/parser.c" \
		"$TS_DIR/src/scanner.c" \
		-o "$rt_dir/grammars/stock.so"
	echo "==> Symlinking Helix queries -> '$rt_dir/queries/stock'"
	ln -sfn "$QUERIES_SRC" "$rt_dir/queries/stock"
}

install_into_runtime "$USER_RUNTIME_DIR"

if [[ -n "${HELIX_RUNTIME:-}" && "$HELIX_RUNTIME" != "$USER_RUNTIME_DIR" && -d "$HELIX_RUNTIME" ]]; then
	install_into_runtime "$HELIX_RUNTIME"
fi

LANG_TOML="$HELIX_CFG_DIR/languages.toml"
mkdir -p "$HELIX_CFG_DIR"
if [[ ! -f "$LANG_TOML" ]] || ! grep -q 'name = "stock"' "$LANG_TOML"; then
	echo "==> Appending StOck language & LSP entry to '$LANG_TOML'"
	{
		[[ -f "$LANG_TOML" && -s "$LANG_TOML" ]] && echo ""
		cat <<EOF
[language-server.stock-lsp]
command = "stock"
args = ["lsp"]

[[language]]
name = "stock"
scope = "source.stock"
file-types = ["st"]
roots = [".git"]
comment-token = "//"
block-comment-tokens = { start = "/*", end = "*/" }
indent = { tab-width = 4, unit = "\t" }
language-servers = ["stock-lsp"]
grammar = "stock"

[[grammar]]
name = "stock"
source = { path = "$TS_DIR" }
EOF
	} >> "$LANG_TOML"
else
	echo "==> '$LANG_TOML' already defines name = \"stock\" (ensure grammar = \"stock\" and language-servers = [\"stock-lsp\"] are set)"
fi

if command -v hx >/dev/null 2>&1; then
	echo ""
	echo "==> Running 'hx --health stock':"
	hx --health stock
fi
