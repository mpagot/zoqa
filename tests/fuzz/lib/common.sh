#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC2034 # ROOT/FUZZ_DIR are set for the sourcing script
# lib/common.sh - helpers shared by the tests/fuzz/ scripts. Sourced, never
# executed directly.

# Resolve the project root from the caller script's location.
# Assumes scripts live two levels under the root (tests/fuzz/*.sh → root is
# ../../), mirroring cd_to_project_root in tests/e2e/lib.sh.
# Sets ROOT (project root) and FUZZ_DIR ($ROOT/tests/fuzz). Exits 1 if the
# expected build.zig is not there.
require_root() {
	local dir
	dir="$(cd "$1/../.." && pwd)" || exit 1
	if [[ ! -f "$dir/build.zig" ]]; then
		echo "error: '$dir' has no build.zig; is this a checkout of the repo?" >&2
		exit 1
	fi
	ROOT="$dir"
	FUZZ_DIR="$ROOT/tests/fuzz"
}

# Return 0 if $1 is one of the target names in ALL_TARGETS (set by the
# sourcing script via fuzz_target_names), 1 otherwise.
# shellcheck disable=SC2154 # ALL_TARGETS is set by the sourcing script
is_target() {
	local t
	for t in "${ALL_TARGETS[@]}"; do
		[[ "$1" == "$t" ]] && return 0
	done
	return 1
}

# Print the fuzz/coverage target names from build.zig (single source of
# truth), one per line. Runs zig from $ROOT so the caller's cwd does not
# matter. Callers capture the output into their own array, e.g.:
#   TARGET_LIST="$(fuzz_target_names)" || exit 1
#   mapfile -t ALL_TARGETS <<<"$TARGET_LIST"
# Prints an error and returns 1 if zig is missing or the list is empty.
fuzz_target_names() {
	local list
	list="$(cd "$ROOT" && zig build list-fuzzy-harnesses 2>/dev/null)"
	if [[ -z "$list" ]]; then
		echo "error: 'zig build list-fuzzy-harnesses' produced no output (is zig on PATH?)" >&2
		return 1
	fi
	printf '%s\n' "$list"
}
