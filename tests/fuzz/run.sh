#!/usr/bin/env bash
# run.sh - run fuzz campaigns (afl-fuzz) or coverage runs (kcov).
#
# Usage:
#   ./tests/fuzz/run.sh <target> [--continue]                     # afl-fuzz campaign
#   ./tests/fuzz/run.sh --cov [targets...] [--parallel] [--report-only]
#                                                                 # kcov + report
#
# This script NEVER builds. It strictly executes existing binaries:
#   - fuzz mode: zig-out/zoqa-fuzz-<target> must exist
#     (build it with ./tests/fuzz/build.sh <target>)
#   - --cov mode: zig-out/zoqa-cov-<target> must exist
#     (build it with ./tests/fuzz/build.sh --cov [targets...])
# If a requested binary is missing, the script fails immediately.
#
# Modes:
#   (default)  Run exactly one afl-fuzz campaign. --continue resumes from
#              an existing out_<target>/ (-i -); a fresh run requires a
#              non-empty corpus_<target>_min/. Ends in `exec afl-fuzz`.
#   --cov      Run kcov over corpus_<name>/ for each selected target (all
#              targets when none given), then analyse the JSON reports.
#              Zero or more targets; --continue is not valid here.
#                --parallel     run the kcov phase concurrently (serial by
#                               default; safe, each target has its own dir)
#                --report-only  skip kcov, re-analyse existing
#                               zig-out/coverage/ data (needs zig + jq;
#                               coverage executables are not required)
#
# Run from the project root or from tests/fuzz/; the script locates the root
# by walking up from its own directory.
#
# Requirements per mode:
#   fuzz mode:
#     - vendor/aflplusplus built (see README.md §Setup step 2)
#     - For a fresh run: corpus_<target>_min/ must exist and be non-empty
#       (run ./tests/fuzz/cmin.sh <target> first if needed)
#     - For --continue: out_<target>/ must already contain a prior campaign
#   --cov mode:
#     - zig on PATH (target list from build.zig)
#     - kcov on PATH (unless --report-only)
#     - jq on PATH
#     - Built zig-out/zoqa-cov-<name> per selected target (unless
#       --report-only)
#     - Non-empty corpus_<name>/ directory per selected target (unless
#       --report-only)
#
# Environment variables honoured in fuzz mode (set before calling this
# script):
#   OUT_SUFFIX                        - append to output dir name (e.g. _pcguard,
#                                       _bitcode) to keep campaigns from different
#                                       build variants separate
#   AFL_SKIP_CPUFREQ                  - skip CPU frequency check (useful on laptops)
#   AFL_I_DONT_CARE_ABOUT_MISSING_CRASHES - skip /proc/sys/kernel/core_pattern check
#   Any other AFL_* variable is passed through to afl-fuzz unchanged.
#
# Target names come from build.zig (list them with `zig build list-fuzzy-harnesses`);
# what each covers is documented in README.md. Each target <name> uses
# zig-out/zoqa-fuzz-<name> (plus -cmplog when built), corpus_<name>_min/
# and out_<name>/. Dictionaries are listed in the DICT map below.

set -euo pipefail

# ---------------------------------------------------------------------------
# Locate project root
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
require_root "$SCRIPT_DIR"

COV_DIR="$ROOT/zig-out/coverage"
# Consumed by lib/cov_report.sh (sourced below); seen by shellcheck via
# external-sources=true in .shellcheckrc.
REPORT_FILE="$FUZZ_DIR/coverage_report.txt"

# ---------------------------------------------------------------------------
# Target definitions
# ---------------------------------------------------------------------------
# Target names come from build.zig (single source of truth); the binaries are
# zoqa-fuzz-<name> / zoqa-cov-<name> by convention. Runs zig in a $ROOT
# subshell so the caller's cwd does not matter.
TARGET_LIST="$(fuzz_target_names)" || exit 1
mapfile -t ALL_TARGETS <<<"$TARGET_LIST"

# Optional dictionary per target. Dictionaries are run-time data, so they
# stay here rather than in build.zig; a target missing from this map (or
# mapped to "") runs without -x.
declare -A DICT=(
	[config]="config.dict"
	[request]="cli.dict"
	[execute]=""
	[schedule]=""
	[clone_job]="clone_job.dict"
)

# ---------------------------------------------------------------------------
# Parse arguments
# ---------------------------------------------------------------------------
CONTINUE=0
COV_MODE=0
PARALLEL=0
REPORT_ONLY=0
POSITIONAL=()

for arg in "$@"; do
	case "$arg" in
	--continue)
		CONTINUE=1
		;;
	--cov)
		COV_MODE=1
		;;
	--parallel)
		PARALLEL=1
		;;
	--report-only)
		REPORT_ONLY=1
		;;
	--*)
		echo "error: unknown option '$arg'." >&2
		echo "       Usage: $0 <target> [--continue]" >&2
		echo "              $0 --cov [targets...] [--parallel] [--report-only]" >&2
		exit 1
		;;
	*)
		POSITIONAL+=("$arg")
		;;
	esac
done

if [[ $COV_MODE -eq 1 ]]; then
	if [[ $CONTINUE -eq 1 ]]; then
		echo "error: --continue is not valid with --cov." >&2
		exit 1
	fi
	# Validate target names; no targets = all targets.
	TARGETS=()
	for arg in "${POSITIONAL[@]}"; do
		if ! is_target "$arg"; then
			echo "error: unknown target '$arg'." >&2
			echo "       Valid targets: ${ALL_TARGETS[*]}" >&2
			exit 1
		fi
		TARGETS+=("$arg")
	done
	if [[ ${#TARGETS[@]} -eq 0 ]]; then
		TARGETS=("${ALL_TARGETS[@]}")
	fi
else
	if [[ $PARALLEL -eq 1 || $REPORT_ONLY -eq 1 ]]; then
		echo "error: --parallel/--report-only are only valid with --cov." >&2
		exit 1
	fi
	if [[ ${#POSITIONAL[@]} -ne 1 ]]; then
		echo "error: exactly one target is required in fuzz mode." >&2
		echo "       Usage: $0 <target> [--continue]" >&2
		echo "       Valid targets: ${ALL_TARGETS[*]}" >&2
		exit 1
	fi
	TARGET="${POSITIONAL[0]}"
	if ! is_target "$TARGET"; then
		echo "error: unknown target '$TARGET'." >&2
		echo "       Valid targets: ${ALL_TARGETS[*]}" >&2
		exit 1
	fi
fi

# ---------------------------------------------------------------------------
# Fuzz mode: run afl-fuzz for exactly one target
# ---------------------------------------------------------------------------
if [[ $COV_MODE -eq 0 ]]; then
	AFL_DIR="${AFL_DIR:-$ROOT/vendor/aflplusplus}"

	if [[ ! -f "$AFL_DIR/afl-fuzz" ]]; then
		echo "error: $AFL_DIR/afl-fuzz not found." >&2
		echo "       Build AFL++ first: make source-only -j\$(nproc) -C vendor/aflplusplus" >&2
		exit 1
	fi

	export PATH="$AFL_DIR:$PATH"

	BINARY="zoqa-fuzz-${TARGET}"
	BINARY_PATH="$ROOT/zig-out/$BINARY"
	CORPUS_MIN="$FUZZ_DIR/corpus_${TARGET}_min"
	# OUT_SUFFIX allows running multiple build variants (pcguard, bitcode, etc.)
	# side by side without overwriting each other's campaign data.
	# Example: OUT_SUFFIX=_pcguard ./tests/fuzz/run.sh clone_job
	#          → output goes to out_clone_job_pcguard/
	OUT_SUFFIX="${OUT_SUFFIX:-}"
	OUT_DIR="$FUZZ_DIR/out_${TARGET}${OUT_SUFFIX}"
	DICT_NAME="${DICT[$TARGET]:-}"
	DICT_FILE="$FUZZ_DIR/$DICT_NAME"

	# -----------------------------------------------------------------------
	# Validate
	# -----------------------------------------------------------------------
	if [[ ! -x "$BINARY_PATH" ]]; then
		echo "error: binary 'zig-out/$BINARY' not found." >&2
		echo "       Run './tests/fuzz/build.sh $TARGET' first." >&2
		exit 1
	fi

	if [[ "$CONTINUE" -eq 1 ]]; then
		# Resuming: out_<target>/ must exist with a prior campaign inside.
		if [[ ! -d "$OUT_DIR/main-node" ]]; then
			echo "error: no prior campaign found at '$OUT_DIR/main-node'." >&2
			echo "       Run without --continue to start a fresh campaign first." >&2
			exit 1
		fi
		INPUT_FLAG="-"
	else
		# Fresh start: corpus_<target>_min/ must exist and be non-empty.
		if [[ ! -d "$CORPUS_MIN" ]]; then
			echo "error: minimised corpus '$CORPUS_MIN' not found." >&2
			echo "       Run: ./tests/fuzz/cmin.sh $TARGET" >&2
			exit 1
		fi
		if [[ -z "$(ls -A "$CORPUS_MIN" 2>/dev/null)" ]]; then
			echo "error: minimised corpus '$CORPUS_MIN' is empty." >&2
			echo "       Run: ./tests/fuzz/cmin.sh $TARGET" >&2
			exit 1
		fi
		INPUT_FLAG="$CORPUS_MIN"
	fi

	# -----------------------------------------------------------------------
	# Print summary and run
	# -----------------------------------------------------------------------
	echo "==> Target:  $TARGET  ($BINARY)"
	if [[ "$CONTINUE" -eq 1 ]]; then
		echo "    Mode:    resume  (-i -)"
	else
		echo "    Mode:    fresh   (-i $INPUT_FLAG)"
	fi
	echo "    Output:  $OUT_DIR"
	if [[ -n "$OUT_SUFFIX" ]]; then
		echo "    Suffix:  $OUT_SUFFIX"
	fi
	if [[ -n "$DICT_NAME" ]]; then
		echo "    Dict:    $DICT_FILE"
	else
		echo "    Dict:    (none)"
	fi
	CMPLOG_BIN="$BINARY-cmplog"
	if [[ "${ZOQA_FUZZ_NO_CMPLOG:-0}" != "1" && -x "$ROOT/zig-out/$CMPLOG_BIN" ]]; then
		echo "    CmpLog:  $CMPLOG_BIN (-c)"
	fi
	echo ""

	# Build the afl-fuzz argument list.
	AFL_ARGS=(
		-M main-node
		-i "$INPUT_FLAG"
		-o "$OUT_DIR"
	)
	if [[ -n "$DICT_NAME" ]]; then
		AFL_ARGS+=(-x "$DICT_FILE")
	fi
	# CmpLog secondary binary (built with PCGUARD=1 CMPLOG=1). Auto-detected:
	# if zoqa-fuzz-<target>-cmplog exists next to the main binary, use it as -c.
	# Set ZOQA_FUZZ_NO_CMPLOG=1 to disable.
	if [[ "${ZOQA_FUZZ_NO_CMPLOG:-0}" != "1" && -x "$ROOT/zig-out/$CMPLOG_BIN" ]]; then
		AFL_ARGS+=(-c "$ROOT/zig-out/$CMPLOG_BIN")
	fi
	# clone_job: collectRepoUrls on large inputs (69KB+) can take ~30ms,
	# exceeding the default 20ms exec timeout. Raise it to 50ms so slow
	# inputs finish instead of timing out (keeps stability high).
	# TODO: after a longer campaign, verify that inputs > 8KB do not reach
	# new branches in collectRepoUrls. If they don't, replace this -E 50
	# with a MAX_INPUT cap in fuzz_clone_job.zig (truncate input to 8KB)
	# and remove this override.
	if [[ "$TARGET" == "clone_job" ]]; then
		AFL_ARGS+=(-t "${ZOQA_FUZZ_TIMEOUT:-50}")
	fi
	AFL_ARGS+=(-- "$BINARY_PATH")

	# Provide sensible defaults for the two env vars that are always set in the
	# shell history, but allow the caller to override them beforehand.
	export AFL_SKIP_CPUFREQ="${AFL_SKIP_CPUFREQ:-1}"
	export AFL_I_DONT_CARE_ABOUT_MISSING_CRASHES="${AFL_I_DONT_CARE_ABOUT_MISSING_CRASHES:-1}"

	cd "$ROOT"
	exec afl-fuzz "${AFL_ARGS[@]}"
fi

# ---------------------------------------------------------------------------
# Coverage mode: kcov over each corpus + analyse
# ---------------------------------------------------------------------------
# shellcheck source=SCRIPTDIR/lib/cov_report.sh
source "$SCRIPT_DIR/lib/cov_report.sh"

if [[ $REPORT_ONLY -eq 0 ]]; then
	if ! command -v kcov &>/dev/null; then
		echo "error: kcov not found on PATH." >&2
		echo "       Install it: sudo zypper install kcov  (openSUSE)" >&2
		echo "                   sudo apt-get install kcov (Debian/Ubuntu)" >&2
		echo "                   sudo dnf install kcov     (Fedora)" >&2
		exit 1
	fi
fi

if ! command -v jq &>/dev/null; then
	echo "error: jq not found on PATH (required for JSON analysis)." >&2
	echo "       Install it: sudo zypper install jq  (openSUSE)" >&2
	echo "                   sudo apt-get install jq (Debian/Ubuntu)" >&2
	echo "                   sudo dnf install jq     (Fedora)" >&2
	exit 1
fi

# Fail fast: every requested coverage executable must already be built.
# Skipped with --report-only: nothing executes, so the binaries are not
# needed to re-analyse existing data.
if [[ $REPORT_ONLY -eq 0 ]]; then
	MISSING=()
	for target in "${TARGETS[@]}"; do
		if [[ ! -x "$ROOT/zig-out/zoqa-cov-$target" ]]; then
			MISSING+=("zig-out/zoqa-cov-$target")
		fi
	done
	if [[ ${#MISSING[@]} -gt 0 ]]; then
		echo "error: coverage executable '${MISSING[0]}' not found." >&2
		for m in "${MISSING[@]:1}"; do
			echo "error: coverage executable '$m' not found." >&2
		done
		echo "       Run './tests/fuzz/build.sh --cov [targets...]' first." >&2
		exit 1
	fi
fi

FAILED=()

if [[ $REPORT_ONLY -eq 0 ]]; then
	echo "================================================================"
	echo "Phase 1: Run kcov over ${TARGETS[*]}"
	echo "================================================================"
	echo ""

	# The kcov'd harnesses echo seed content (e.g. `Invalid command "--host".`
	# from parseArgs error paths, monitor poll lines) to their stdout/stderr,
	# which kcov passes through. Capture the output and print it only on
	# failure, so a successful run stays clean while any real error
	# (including Zig panic stack traces) is still shown.
	run_quiet() {
		local desc="$1"
		shift
		local log
		log=$(mktemp)
		if "$@" >"$log" 2>&1; then
			rm -f "$log"
		else
			echo "==> $desc failed:" >&2
			cat "$log" >&2
			rm -f "$log"
			return 1
		fi
	}

	check_corpus() {
		local target="$1"
		local dir="$FUZZ_DIR/corpus_$target"
		if [[ ! -d "$dir" ]]; then
			echo "error: corpus directory '$dir' not found for target '$target'." >&2
			return 1
		fi
		local n
		n=$(find "$dir" -maxdepth 1 -type f ! -name '.*' | wc -l)
		if [[ $n -eq 0 ]]; then
			echo "error: corpus directory '$dir' has no seed files for target '$target'." >&2
			return 1
		fi
		return 0
	}

	run_kcov_target() {
		local target="$1"
		local out="$COV_DIR/$target"
		rm -rf "$out"
		# kcov only creates the final directory component itself; the parent
		# (zig-out/coverage/) must already exist on a clean tree.
		mkdir -p "$out"
		# kcov 43 stops option parsing at the first positional argument
		# (getopt_long in POSIX mode, upstream PR #415), so every kcov option
		# must come before the output directory. --include-path filters the
		# report to src/ only; it is resolved from the project root, not cwd.
		kcov --include-path="$ROOT/src/" "$out" \
			"$ROOT/zig-out/zoqa-cov-$target" "$FUZZ_DIR/corpus_$target"
	}

	if [[ $PARALLEL -eq 1 ]]; then
		declare -A KCOV_PID=() KCOV_LOG=()
		for target in "${TARGETS[@]}"; do
			check_corpus "$target" || { FAILED+=("$target"); continue; }
			log=$(mktemp)
			KCOV_LOG[$target]="$log"
			run_kcov_target "$target" >"$log" 2>&1 &
			KCOV_PID[$target]=$!
		done
		for target in "${TARGETS[@]}"; do
			[[ -n "${KCOV_PID[$target]+set}" ]] || continue
			if ! wait "${KCOV_PID[$target]}"; then
				echo "==> kcov '$target' failed:" >&2
				cat "${KCOV_LOG[$target]}" >&2
				FAILED+=("$target")
			fi
			rm -f "${KCOV_LOG[$target]}"
		done
	else
		for target in "${TARGETS[@]}"; do
			check_corpus "$target" || { FAILED+=("$target"); continue; }
			echo "==> kcov $target"
			if ! run_quiet "kcov $target" run_kcov_target "$target"; then
				FAILED+=("$target")
			fi
		done
	fi

	if [[ ${#FAILED[@]} -gt 0 ]]; then
		echo "" >&2
		echo "error: kcov failed for: ${FAILED[*]}" >&2
	fi

	echo ""
	echo "==> kcov run complete."
	echo ""
fi

# ---------------------------------------------------------------------------
# Collect + analyse
# ---------------------------------------------------------------------------
echo "================================================================"
echo "Collect coverage JSON"
echo "================================================================"
echo ""

if ! cov_collect; then
	echo "error: no coverage data found for any target." >&2
	if [[ $REPORT_ONLY -eq 1 ]]; then
		echo "       Run without --report-only to generate coverage data first." >&2
	else
		echo "       Check the kcov errors above." >&2
	fi
	exit 1
fi

echo ""
echo "================================================================"
echo "Analyse coverage data"
echo "================================================================"
echo ""

cov_analyse

# Non-zero exit if any selected target failed its kcov run (missing/empty
# corpus or kcov error), so CI catches partial failures.
if [[ ${#FAILED[@]} -gt 0 ]]; then
	exit 1
fi
