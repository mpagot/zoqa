#!/usr/bin/env bash
# build.sh - build fuzz (AFL++-instrumented) or coverage binaries.
#
# Usage:
#   ./tests/fuzz/build.sh [targets...] [ZIG_BUILD_ARGS...]
#   ./tests/fuzz/build.sh --pcguard [targets...] [ZIG_BUILD_ARGS...]
#   ./tests/fuzz/build.sh --pcguard --cmplog [targets...] [ZIG_BUILD_ARGS...]
#   ./tests/fuzz/build.sh --cov [targets...] [ZIG_BUILD_ARGS...]
#
# Run from the project root or from tests/fuzz/; the script locates the root
# by walking up from its own directory.
#
# Arguments:
#   targets...       Target names (see below). Each selects the fuzz-<name>
#                    (or coverage-<name> with --cov) build step. No targets =
#                    build all five.
#   ZIG_BUILD_ARGS   Words starting with '-' are forwarded to zig build
#                    unchanged. Only boolean flags work: in Zig 0.15.x,
#                    value-taking flags take their value as a separate word
#                    (e.g. --summary all), and that bare value would be
#                    misparsed as a target name here.
#
# Build modes:
#   (default)      Bitcode path: Zig emits .bc, afl-cc reads it. Requires
#                  afl-cc's LLVM major version to match Zig's bundled LLVM.
#   --pcguard      Trace-pc-guard path: Zig instruments itself (no bitcode
#                  handoff). Only needs afl-compiler-rt.o from AFL++. No
#                  LLVM version match required.
#   --cmplog       (with --pcguard) Also build -cmplog variants per target
#                  for use as afl-fuzz -c secondary node.
#   --cov          Coverage path: plain compile of zoqa-cov-<name>
#                  executables (zig-out/zoqa-cov-*). No AFL++ requirement,
#                  no LLVM version check; --pcguard/--cmplog are not valid here.
#
# Requirements:
#   - Fuzz modes: vendor/aflplusplus built (make fuzz-afl-build; any LLVM
#     works for --pcguard mode, matching LLVM required for default mode).
#     Default mode: afl-cc on PATH with matching LLVM major version.
#     Set ZOQA_FUZZ_ALLOW_LLVM_MISMATCH=1 to bypass the check.
#     --pcguard mode: only afl-compiler-rt.o must exist in AFL_DIR.
#   - --cov mode: nothing beyond zig on PATH.
#
# Targets (names come from tests/fuzz/targets.txt; list them with `make fuzz-list`):
#
#     zoqa-fuzz-config    - INI parser + resolveHost (all 7 branches)
#     zoqa-fuzz-request   - CLI arg parser + buildRequest + parseLinkHeader + JSON
#     zoqa-fuzz-execute   - full pipeline: auth + retry + gzip + openQAReq
#     zoqa-fuzz-schedule  - runSchedule (sync + async paths) + runMonitor
#     zoqa-fuzz-clone_job - clone-job dependency graph (I/O-free library)

set -euo pipefail

# Locate project root (directory that contains build.zig).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
require_root "$SCRIPT_DIR"

# The modes used to be selected with PCGUARD=1 / CMPLOG=1 in the environment.
# Capture them before the mode variables below are assigned; after the argument
# loop they are only used to warn about a stale caller.
ENV_PCGUARD="${PCGUARD:-0}"
ENV_CMPLOG="${CMPLOG:-0}"

PCGUARD=0
CMPLOG=0

# Split arguments: --cov selects coverage mode, --pcguard/--cmplog select the
# fuzz instrumented mode, words starting with '-' are forwarded to zig build
# unchanged, any other word is a target name.
COV_MODE=0
ZIG_ARGS=()
SELECTED=()
for arg in "$@"; do
	case "$arg" in
	--cov)
		COV_MODE=1
		;;
	--pcguard)
		PCGUARD=1
		;;
	--cmplog)
		CMPLOG=1
		;;
	-*)
		ZIG_ARGS+=("$arg")
		;;
	*)
		SELECTED+=("$arg")
		;;
	esac
done

if [[ "$ENV_PCGUARD" != 0 && $PCGUARD -eq 0 ]]; then
	echo "warning: the PCGUARD environment variable is ignored; use --pcguard." >&2
fi
if [[ "$ENV_CMPLOG" != 0 && $CMPLOG -eq 0 ]]; then
	echo "warning: the CMPLOG environment variable is ignored; use --cmplog." >&2
fi

if [[ $CMPLOG -eq 1 && $PCGUARD -eq 0 ]]; then
	echo "error: --cmplog requires --pcguard (Cmplog variants are pcguard-only)." >&2
	exit 1
fi

cd "$ROOT"

# Target names come from tests/fuzz/targets.txt (single source of truth).
TARGET_LIST="$(fuzz_target_names)" || exit 1
mapfile -t ALL_TARGETS <<<"$TARGET_LIST"

for t in "${SELECTED[@]}"; do
	if ! is_target "$t"; then
		echo "error: unknown target '$t'." >&2
		echo "       Valid targets: ${ALL_TARGETS[*]}" >&2
		exit 1
	fi
done

if [[ $COV_MODE -eq 1 ]]; then
	if [[ $PCGUARD -eq 1 || $CMPLOG -eq 1 ]]; then
		echo "error: --pcguard/--cmplog are fuzz-only options; they cannot be combined with --cov." >&2
		exit 1
	fi
	BUILD_ARGS=(-Dcoverage)
	MODE="coverage"
else
	# Use the AFL_DIR environment variable if provided, otherwise default to vendor/
	AFL_DIR="${AFL_DIR:-$ROOT/vendor/aflplusplus}"

	if [[ $PCGUARD -eq 1 ]]; then
		# PCGUARD mode: only need afl-compiler-rt.o, no afl-cc, no LLVM check.
		if [[ ! -f "$AFL_DIR/afl-compiler-rt.o" ]]; then
			echo "error: $AFL_DIR/afl-compiler-rt.o not found." >&2
			echo "       Build AFL++ first: make fuzz-afl-build (or ./tests/fuzz/build_afl.sh)" >&2
			exit 1
		fi
	else
		# Default (bitcode) mode: need afl-cc with matching LLVM version.
		if [[ ! -f "$AFL_DIR/afl-cc" ]]; then
			echo "error: $AFL_DIR/afl-cc not found." >&2
			echo "       Build AFL++ first: make fuzz-afl-build (or ./tests/fuzz/build_afl.sh)" >&2
			exit 1
		fi

		# Verify LLVM version parity between Zig and AFL++
		if ! command -v zig >/dev/null 2>&1; then
			echo "error: 'zig' not found in PATH." >&2
			exit 1
		fi

		# Print the clang major version found in the `--version` output of "$@",
		# or nothing. Uses a bash regex instead of `| head -n 1`: with pipefail,
		# head closing the pipe early makes the producer die with SIGPIPE (141).
		clang_major() {
			local out
			out=$("$@" --version 2>&1) || true
			if [[ "$out" =~ clang\ version\ ([0-9]+)\. ]]; then
				echo "${BASH_REMATCH[1]}"
			fi
		}

		ZIG_LLVM_MAJOR=$(clang_major zig cc)
		AFL_LLVM_MAJOR=$(clang_major "$AFL_DIR/afl-cc")

		# Fail closed: an undetectable version is treated like a mismatch.
		if [[ -z "$ZIG_LLVM_MAJOR" || -z "$AFL_LLVM_MAJOR" || "$ZIG_LLVM_MAJOR" != "$AFL_LLVM_MAJOR" ]]; then
			ZIG_LLVM_MAJOR="${ZIG_LLVM_MAJOR:-unknown}"
			AFL_LLVM_MAJOR="${AFL_LLVM_MAJOR:-unknown}"
			if [[ "${ZOQA_FUZZ_ALLOW_LLVM_MISMATCH:-0}" == "1" ]]; then
				echo "warning: LLVM mismatch allowed by ZOQA_FUZZ_ALLOW_LLVM_MISMATCH=1 (Zig: $ZIG_LLVM_MAJOR, AFL++: $AFL_LLVM_MAJOR)" >&2
			else
				echo "error: LLVM major version mismatch between Zig ($ZIG_LLVM_MAJOR) and AFL++ ($AFL_LLVM_MAJOR)." >&2
				echo "       Zig emits LLVM $ZIG_LLVM_MAJOR bitcode, but afl-cc links using LLVM $AFL_LLVM_MAJOR." >&2
				echo "       This mismatch corrupts bitcode optimization and causes false crashes." >&2
				echo "       Run './tests/fuzz/build_afl.sh' (or 'make fuzz-afl-build') to recompile AFL++ with LLVM $ZIG_LLVM_MAJOR." >&2
				echo "       Or use --pcguard to avoid the bitcode handoff entirely." >&2
				exit 1
			fi
		fi

		export PATH="$AFL_DIR:$PATH"
	fi

	# Save the resolved path for the zig build arg, then unset AFL_DIR so
	# afl-cc (clang) does not flag it as a mistyped AFL environment variable.
	# -Dfuzz_afl_dir must stay relative to the build root: Zig >= 0.17's
	# b.path() panics on absolute paths.
	FUZZ_AFL_DIR="$AFL_DIR"
	case "$AFL_DIR" in
		"$ROOT"/*) FUZZ_AFL_DIR="${AFL_DIR#"$ROOT"/}" ;;
	esac
	unset AFL_DIR

	BUILD_ARGS=(-Dfuzz "-Dfuzz_afl_dir=$FUZZ_AFL_DIR")
	if [[ $PCGUARD -eq 1 ]]; then
		BUILD_ARGS+=(-Dfuzz_pcguard)
		if [[ $CMPLOG -eq 1 ]]; then
			BUILD_ARGS+=(-Dfuzz_cmplog)
		fi
	fi

	MODE="bitcode"
	[[ $PCGUARD -eq 1 ]] && MODE="pcguard"
	[[ $CMPLOG -eq 1 ]] && MODE="pcguard+cmplog"
fi

for t in "${SELECTED[@]}"; do
	if [[ $COV_MODE -eq 1 ]]; then
		BUILD_ARGS+=("coverage-$t")
	else
		BUILD_ARGS+=("fuzz-$t")
	fi
done

if [[ ${#SELECTED[@]} -eq 0 ]]; then
	if [[ $COV_MODE -eq 1 ]]; then
		echo "==> Building all coverage executables (project root: $ROOT)"
	else
		echo "==> Building all fuzz binaries [mode: $MODE] (project root: $ROOT)"
	fi
else
	if [[ $COV_MODE -eq 1 ]]; then
		echo "==> Building coverage executables: ${SELECTED[*]} (project root: $ROOT)"
	else
		echo "==> Building fuzz binaries: ${SELECTED[*]} [mode: $MODE] (project root: $ROOT)"
	fi
fi
zig build "${BUILD_ARGS[@]}" "${ZIG_ARGS[@]}"
echo "==> Done. Binaries written to zig-out/:"
if [[ ${#SELECTED[@]} -eq 0 ]]; then
	if [[ $COV_MODE -eq 1 ]]; then
		ls -1 zig-out/zoqa-cov-* 2>/dev/null || echo "    (no coverage executables found in zig-out/)"
	else
		ls -1 zig-out/zoqa-fuzz-* 2>/dev/null || echo "    (no fuzz binaries found in zig-out/)"
	fi
else
	for t in "${SELECTED[@]}"; do
		if [[ $COV_MODE -eq 1 ]]; then
			ls -1 "zig-out/zoqa-cov-$t" 2>/dev/null || echo "    MISSING: zig-out/zoqa-cov-$t"
		else
			ls -1 "zig-out/zoqa-fuzz-$t"* 2>/dev/null || echo "    MISSING: zig-out/zoqa-fuzz-$t"
		fi
	done
fi
