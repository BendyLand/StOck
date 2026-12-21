#!/usr/bin/env bash
set -euo pipefail

# Cross-compiles StOck release binaries for Linux, macOS, and Windows (x86_64 & ARM64)
# using Odin (`-build-mode:obj`) paired with `zig cc` as a portable cross-linker.
#
# Usage:
#   ./build_releases.sh                  # build all supported targets into ./dist
#   ./build_releases.sh linux macos      # filter by OS or target name (e.g. linux-arm64)
#   OUT_DIR=build OPT=-o:minimal ./build_releases.sh

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

ODIN_BIN="${ODIN:-odin}"
ZIG_BIN="${ZIG:-zig}"
OUT_DIR="${OUT_DIR:-dist}"
OPT_FLAG="${OPT:--o:speed}"

if ! command -v "$ODIN_BIN" >/dev/null 2>&1; then
	echo "error: '$ODIN_BIN' not found on PATH (set ODIN=/path/to/odin)" >&2
	exit 1
fi

HAS_ZIG=0
if command -v "$ZIG_BIN" >/dev/null 2>&1; then
	HAS_ZIG=1
fi

HOST_OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
HOST_ARCH="$(uname -m)"
case "$HOST_OS" in
	linux*)  HOST_ODIN_OS="linux" ;;
	darwin*) HOST_ODIN_OS="darwin" ;;
	msys*|mingw*|cygwin*) HOST_ODIN_OS="windows" ;;
	*)       HOST_ODIN_OS="$HOST_OS" ;;
esac
case "$HOST_ARCH" in
	x86_64|amd64)  HOST_ODIN_ARCH="amd64" ;;
	aarch64|arm64) HOST_ODIN_ARCH="arm64" ;;
	*)             HOST_ODIN_ARCH="$HOST_ARCH" ;;
esac
HOST_ODIN_TARGET="${HOST_ODIN_OS}_${HOST_ODIN_ARCH}"

SUPPORTED_ODIN_TARGETS="$("$ODIN_BIN" build . -target:"?" 2>&1 || true)"
odin_supports_target() {
	local tgt="$1"
	grep -qw "$tgt" <<<"$SUPPORTED_ODIN_TARGETS"
}

FILTERS=("$@")
matches_filter() {
	local label="$1"
	local os_group="$2"
	local odin_tgt="$3"
	if [[ ${#FILTERS[@]} -eq 0 ]]; then
		return 0
	fi
	for f in "${FILTERS[@]}"; do
		if [[ "$f" == "$label" || "$f" == "$os_group" || "$f" == "$odin_tgt" || "$f" == "all" ]]; then
			return 0
		fi
	done
	return 1
}

mkdir -p "$OUT_DIR"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/stock-release-XXXXXX")"
cleanup() {
	rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# Minimal shim satisfying MSVC/Odin symbols (_fltused, x64 __chkstk -> MinGW ___chkstk_ms,
# and UCRT _setjmp -> __intrinsic_setjmpex) when linking Odin COFF objects via zig cc's MinGW CRT.
cat << 'EOF' > "$TMP_DIR/win_fltused.c"
int _fltused = 0;
#if defined(__x86_64__)
extern void ___chkstk_ms(void);
__attribute__((naked)) void __chkstk(void) {
	__asm__ volatile("jmp ___chkstk_ms");
}
__asm__(".globl _setjmp\n_setjmp:\n\tjmp __intrinsic_setjmpex\n");
#elif defined(__aarch64__)
__asm__(".globl _setjmp\n_setjmp:\n\tb __intrinsic_setjmpex\n");
#endif
EOF

BUILT=()
SKIPPED=()

build_one() {
	local label="$1"       # e.g. linux-x86_64
	local os_group="$2"    # linux | macos | windows
	local odin_target="$3" # e.g. linux_amd64
	local zig_target="$4"  # e.g. x86_64-linux-gnu
	local out_name="$5"    # e.g. stock-linux-x86_64

	if ! matches_filter "$label" "$os_group" "$odin_target"; then
		return 0
	fi

	if ! odin_supports_target "$odin_target"; then
		echo "[skip] $label ($odin_target is not yet supported by installed Odin compiler)"
		SKIPPED+=("$label (unsupported by current Odin compiler)")
		return 0
	fi

	local out_path="$OUT_DIR/$out_name"
	echo "==> Building $label ($odin_target) -> $out_path"

	# Native fallback when building the current host target without zig installed.
	if [[ $HAS_ZIG -eq 0 ]]; then
		if [[ "$odin_target" == "$HOST_ODIN_TARGET" ]]; then
			"$ODIN_BIN" build . -target:"$odin_target" "$OPT_FLAG" -out:"$out_path"
			BUILT+=("$out_path")
			return 0
		fi
		echo "error: cross-linking '$label' requires 'zig' on PATH (set ZIG=/path/to/zig)" >&2
		exit 1
	fi

	local obj_ext="o"
	if [[ "$os_group" == "windows" ]]; then
		obj_ext="obj"
	fi
	local obj_path="$TMP_DIR/${odin_target}.${obj_ext}"

	"$ODIN_BIN" build . \
		-target:"$odin_target" \
		"$OPT_FLAG" \
		-use-single-module \
		-build-mode:obj \
		-out:"$obj_path"

	case "$os_group" in
		linux)
			"$ZIG_BIN" cc -target "$zig_target" -s \
				"$obj_path" \
				-lm -lpthread -ldl -lc \
				-o "$out_path"
			;;
		macos)
			"$ZIG_BIN" cc -target "$zig_target" -s \
				"$obj_path" \
				-lSystem \
				-o "$out_path"
			;;
		windows)
			"$ZIG_BIN" cc -target "$zig_target" -s -municode \
				"$obj_path" "$TMP_DIR/win_fltused.c" \
				-lkernel32 -lntdll -luser32 -lshell32 -lole32 -lws2_32 -ladvapi32 -lbcrypt -lapi-ms-win-core-synch-l1-2-0 -ldnsapi \
				-o "$out_path"
			;;
	esac

	BUILT+=("$out_path")
}

# 1. Linux (x86_64 & ARM64)
build_one "linux-x86_64"   "linux"   "linux_amd64"   "x86_64-linux-gnu"    "stock-linux-x86_64"
build_one "linux-arm64"    "linux"   "linux_arm64"   "aarch64-linux-gnu"   "stock-linux-arm64"

# 2. macOS (x86_64 & ARM64)
build_one "macos-x86_64"   "macos"   "darwin_amd64"  "x86_64-macos"        "stock-macos-x86_64"
build_one "macos-arm64"    "macos"   "darwin_arm64"  "aarch64-macos"       "stock-macos-arm64"

# 3. Windows (x86_64 & ARM64)
build_one "windows-x86_64" "windows" "windows_amd64" "x86_64-windows-gnu"  "stock-windows-x86_64.exe"
build_one "windows-arm64"  "windows" "windows_arm64" "aarch64-windows-gnu" "stock-windows-arm64.exe"

echo ""
echo "=== Release Build Summary ==="
for b in "${BUILT[@]}"; do
	ls -lh "$b"
	tar -cf "$b.tar" "$b"
	gzip -f "$b.tar"
done
if [[ ${#SKIPPED[@]} -gt 0 ]]; then
	for s in "${SKIPPED[@]}"; do
		echo "  skipped: $s"
	done
fi
if [[ ${#BUILT[@]} -gt 0 ]]; then
	echo "Release bundles:"
	ls -lh "$OUT_DIR"/*.gz
fi
