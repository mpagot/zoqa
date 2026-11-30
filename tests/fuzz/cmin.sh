#!/usr/bin/env bash
# cmin.sh - reduce corpus (afl-cmin) for one or all fuzz targets.
#
# Usage:
#   ./tests/fuzz/cmin.sh                       # minimise all targets
#   ./tests/fuzz/cmin.sh config                # minimise only the config target
#   ./tests/fuzz/cmin.sh config request        # minimise multiple specific targets
#
# For each target the minimised corpus is written to corpus_<name>_min/ inside
# the tests/fuzz/ directory (existing _min directories are removed first).
#
# Run from the project root or from tests/fuzz/; the script locates the root
# by walking up from its own directory.
#
# Requirements:
#   - vendor/aflplusplus built (see README.md §Setup step 2)
#   - ./tests/fuzz/build.sh already run (fuzz binaries must exist in zig-out/)
#   - zig on PATH (target list)
#
# Target names come from build.zig (list them with `zig build list-fuzzy-harnesses`);
# what each covers is documented in README.md. Each target <name> uses
# corpus_<name>/ and zig-out/zoqa-fuzz-<name>.

set -euo pipefail

# ---------------------------------------------------------------------------
# Locate project root
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
require_root "$SCRIPT_DIR"

AFL_DIR="${AFL_DIR:-$ROOT/vendor/aflplusplus}"

if [[ ! -f "$AFL_DIR/afl-cmin" ]]; then
	echo "error: $AFL_DIR/afl-cmin not found." >&2
	echo "       Build AFL++ first: make source-only -j\$(nproc) -C vendor/aflplusplus" >&2
	exit 1
fi

export PATH="$AFL_DIR:$PATH"

cd "$ROOT"

# ---------------------------------------------------------------------------
# Target names come from build.zig (single source of truth). Corpus and
# binary names follow the convention corpus_<name>/ and zoqa-fuzz-<name>.
# ---------------------------------------------------------------------------
TARGET_LIST="$(fuzz_target_names)" || exit 1
mapfile -t ALL_TARGETS <<<"$TARGET_LIST"

# ---------------------------------------------------------------------------
# Determine which targets to process
# ---------------------------------------------------------------------------
if [[ $# -eq 0 ]]; then
	TARGETS=("${ALL_TARGETS[@]}")
else
	TARGETS=()
	for arg in "$@"; do
		if ! is_target "$arg"; then
			echo "error: unknown target '$arg'." >&2
			echo "       Valid targets: ${ALL_TARGETS[*]}" >&2
			exit 1
		fi
		TARGETS+=("$arg")
	done
fi

# ---------------------------------------------------------------------------
# Run afl-cmin for each selected target
# ---------------------------------------------------------------------------
for target in "${TARGETS[@]}"; do
	corpus_src="$FUZZ_DIR/corpus_${target}"
	corpus_min="$FUZZ_DIR/corpus_${target}_min"
	binary="$ROOT/zig-out/zoqa-fuzz-${target}"

	echo ""
	echo "==> Target: $target"

	if [[ ! -d "$corpus_src" ]]; then
		echo "    WARNING: corpus directory '$corpus_src' not found - skipping." >&2
		continue
	fi

	if [[ -z "$(ls -A "$corpus_src" 2>/dev/null)" ]]; then
		echo "    WARNING: corpus directory '$corpus_src' is empty - skipping." >&2
		continue
	fi

	if [[ ! -x "$binary" ]]; then
		echo "    error: binary '$binary' not found or not executable." >&2
		echo "           Run: ./tests/fuzz/build.sh" >&2
		exit 1
	fi

	echo "    Input:  $corpus_src"
	echo "    Output: $corpus_min"
	echo "    Binary: $binary"

	rm -rf "$corpus_min"

	afl-cmin \
		-i "$corpus_src" \
		-o "$corpus_min" \
		-- "$binary"

	count=$(find "$corpus_min" -maxdepth 1 -type f | wc -l)
	echo "    Done: $count seeds in $corpus_min"
done

echo ""
echo "==> Corpus minimisation complete."
