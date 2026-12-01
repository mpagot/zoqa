#!/usr/bin/env bash
# shellcheck shell=bash
# check_fuzz_registry.sh - validate tests/fuzz/targets.txt against the tree.
#
# Called by `make fuzz-lint`. The compiler is the main check (CI builds every
# harness); this covers what the compiler cannot see:
#   error (exit 1)  a listed name has no tests/fuzz/corpus_<name>/ directory
#   warning only    a fuzz_<name>.zig or cov_harness_<name>.zig on disk is
#                   not listed (exits 0)
set -euo pipefail

# The script lives in tools/, one level under the project root.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FUZZ_DIR="$ROOT/tests/fuzz"
REGISTRY="$FUZZ_DIR/targets.txt"

if [[ ! -f "$REGISTRY" ]]; then
	echo "FAIL: $REGISTRY not found" >&2
	exit 1
fi

mapfile -t LISTED < <(grep -vE '^[[:space:]]*(#|$)' "$REGISTRY")
if [[ ${#LISTED[@]} -eq 0 ]]; then
	echo "FAIL: $REGISTRY contains no target names" >&2
	exit 1
fi

status=0
for name in "${LISTED[@]}"; do
	if [[ ! -d "$FUZZ_DIR/corpus_$name" ]]; then
		echo "FAIL: '$name' is listed in targets.txt but tests/fuzz/corpus_$name/ does not exist" >&2
		status=1
	fi
done

for f in "$FUZZ_DIR"/fuzz_*.zig "$FUZZ_DIR"/cov_harness_*.zig; do
	[[ -e "$f" ]] || continue
	base="$(basename "$f")"
	case "$base" in
	fuzz_*) name="${base#fuzz_}"; name="${name%.zig}" ;;
	*) name="${base#cov_harness_}"; name="${name%.zig}" ;;
	esac
	if ! printf '%s\n' "${LISTED[@]}" | grep -qx "$name"; then
		echo "warning: $base exists but '$name' is not listed in targets.txt" >&2
	fi
done

if [[ $status -eq 0 ]]; then
	echo "OK  fuzz registry (targets.txt matches the tree)"
fi
exit "$status"
