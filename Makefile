# Convenience targets wrapping the standard Zig and Bash commands.
# All targets are documented below; run `make help` for a quick reference.
#
# The fuzz family wraps the batch stages of the pipeline (build, coverage,
# checks). The campaign stage (tests/fuzz/run.sh) is intentionally not
# wrapped: it is interactive and long-running, and its preconditions
# (minimised corpus via cmin.sh) are managed by the pipeline scripts.

.PHONY: help zig-build-debug zig-build-release zig-build-safe zig-test zig-test-discovery zig-lint zig-docs zig-docs-check zig-doc-lint zig-docs-serve e2e e2e-keep e2e-dryrun e2e-lint e2e-catalog-lint e2e-list manual-lint fuzz-lint fuzz-list fuzz-sanitize lint utility-makefile-lint utility-tools-lint fuzz-afl-build fuzz-build fuzz-build-pcguard fuzz-cov fuzz-cov-build

# Default target
help:
	@echo "Usage: make <target>"
	@echo ""
	@echo "Targets:"
	@echo "  zig-build-debug     Build the zoqa executable and static library (debug)."
	@echo "  zig-build-release   Build with release optimizations and strip symbols."
	@echo "  zig-build-safe      Build with release optimizations and runtime safety"
	@echo "                      checks (ReleaseSafe); symbols kept for stack traces."
	@echo "  zig-test            Run all Zig unit tests."
	@echo "  zig-test-discovery  Verify every \`test\` block in src/ is actually run."
	@echo "                      Catches Zig issue #10018 (lazy-analysis silently"
	@echo "                      drops tests in unreferenced files). Runs the suite."
	@echo "  zig-lint            Check Zig source formatting (zig fmt --check src/ build.zig tests/fuzz/)."
	@echo "  zig-doc-lint        Check /// docstring completeness for fn declarations in src/."
	@echo "                      Optional: WITH_PRIVATE=1   also check private functions."
	@echo "  zig-docs            Generate API documentation (output: zig-out/docs/)."
	@echo "  zig-docs-check      Generate docs and verify the output is non-empty."
	@echo "  zig-docs-serve      Generate docs and serve at http://localhost:8080."
	@echo " "
	@echo "  e2e         Run the full E2E suite (starts + tears down container)."
	@echo "              Requires zig-out/bin/zoqa to exist."
	@echo "              Optional: SUITES=core,auth   run only the listed suite(s)."
	@echo "              Optional: SUITES=            run no tests (deployment check)."
	@echo "  e2e-keep    Run E2E keeping the container alive (--keep-container)."
	@echo "              Optional: SUITES=            deploy only, skip all tests."
	@echo "  e2e-dryrun  Simulate E2E run without starting container (--dryrun)."
	@echo "  e2e-lint        Run bash -n, shellcheck, py_compile, and suite registry check."
	@echo "  e2e-catalog-lint Run test prefix and catalog validation."
	@echo "  e2e-list        List valid SUITES= values (one per line)."
	@echo " "
	@echo "  manual-lint     Run bash -n and shellcheck on manual test scripts."
	@echo " "
	@echo "  fuzz-lint       Run bash -n and shellcheck on tests/fuzz/ scripts,"
	@echo "                      plus the targets.txt registry check."
	@echo "  fuzz-list       List valid TARGETS= values (one per line)."
	@echo "  fuzz-afl-build  Build vendor/aflplusplus against the LLVM version matching Zig (UPDATE=1 pulls AFL++ stable)."
	@echo "  fuzz-build      Build the fuzzy app (bitcode path; requires matching LLVM)."
	@echo "                      Optional: ALLOW_LLVM_MISMATCH=1  bypass the version check."
	@echo "                      Optional: TARGETS=\"config request\"   build only the listed target(s)."
	@echo "  fuzz-build-pcguard  Build with Zig trace-pc-guard (no LLVM match needed)."
	@echo "                      Optional: CMPLOG=1  also build -cmplog variants."
	@echo "                      Optional: TARGETS=\"config request\"   build only the listed target(s)."
	@echo "  fuzz-sanitize   Check that corpus filenames are Windows-safe (no colons)."
	@echo "  fuzz-cov        Run kcov coverage + analyse (never builds; requires kcov)."
	@echo "                      Binaries must exist: run 'make fuzz-cov-build' first."
	@echo "              Optional: TARGETS=\"config request\"   run only the listed target(s)."
	@echo "              Optional: REPORT_ONLY=1   skip kcov, re-analyse existing data."
	@echo "              Optional: PARALLEL=1   run the kcov phase concurrently."
	@echo "  fuzz-cov-build  Compile the coverage executables only (no kcov run)."
	@echo "                      Optional: TARGETS=\"config request\""
	@echo " "
	@echo "  utility-makefile-lint Check the Makefile itself (.PHONY, help,"
	@echo "                      family prefixes, option variables)."
	@echo "  utility-tools-lint    Run bash -n and shellcheck on tools/ scripts."
	@echo " "
	@echo "  lint        Run zig-lint, e2e-lint, manual-lint, fuzz-lint,"
	@echo "              utility-makefile-lint and utility-tools-lint, plus the"
	@echo "              no-make-in-scripts check (not e2e-catalog-lint)."

zig-build-debug:
	zig build

zig-build-release:
	zig build -Doptimize=ReleaseFast -Dstrip=true

# Optimized, but overflow / bounds / null-unwrap checks still panic instead of
# becoming undefined behaviour. Useful for long real-server runs (e.g. o3
# downloads) where Debug is too slow and ReleaseFast would hide a bug.
zig-build-safe:
	zig build -Doptimize=ReleaseSafe

zig-test: zig-test-discovery
	zig build test --summary all

# Verify every `test` block declared in src/*.zig is actually executed by the
# runner. Catches Zig's lazy-analysis silently dropping test blocks in files
# that are imported but never fully analyzed (issue #10018). Runs `zig build
# test` internally as part of the check.
zig-test-discovery:
	./tools/check_test_count.sh .

zig-lint:
	@echo "==> zig fmt --check src/ build.zig tests/fuzz/"
	@zig fmt --check src/ build.zig tests/fuzz/
	@echo "==> zig-lint passed"

# -----------------------------------------------------------------------------
# Docstring completeness check
# -----------------------------------------------------------------------------
# Check that every pub/export fn declaration in src/*.zig has a complete /// doc
# comment (summary, Arguments:, Returns:, Errors: as appropriate).
# Optional: pass WITH_PRIVATE=1 to also check private functions.
#   make zig-doc-lint
#   make zig-doc-lint WITH_PRIVATE=1
DOCSTRING_FLAGS := $(if $(WITH_PRIVATE),--with-private,)

zig-doc-lint:
	@echo "==> docstring completeness check"
	@python3 tools/check_docstrings.py $(DOCSTRING_FLAGS) .
	@echo "==> zig-doc-lint passed"

# -----------------------------------------------------------------------------
# Documentation generation
# -----------------------------------------------------------------------------
zig-docs:
	@echo "==> generating API documentation"
	@zig build docs
	@echo "==> docs available at zig-out/docs/"

# Build docs and verify the emitted output is non-empty. Guards against a
# "successful" build that produced an effectively empty symbol tree: the WASM
# front end derives each module's root from `<module>/root.zig` or
# `<module>/<module>.zig` inside sources.tar, so a rename breaking that naming
# rule (or a source file missing its trailing newline) yields a docs site with
# no declarations. Neither failure is caught by the docstring format linter.
zig-docs-check: zig-docs
	@echo "==> verifying emitted docs"
	@test -f zig-out/docs/index.html
	@test -f zig-out/docs/sources.tar
	@tar tf zig-out/docs/sources.tar | grep -qx 'zoqa/root.zig'
	@echo "==> zig-docs-check passed"

zig-docs-serve: zig-docs
	@echo "==> serving docs at http://localhost:8080 (Ctrl+C to stop)"
	@cd zig-out/docs && python3 -m http.server 8080

# -----------------------------------------------------------------------------
# Near End-to-End Tests
# -----------------------------------------------------------------------------

# Internal helper: if SUITES is defined (even if empty), pass it to --suites.
# This allows 'make e2e SUITES=' to run zero tests.
E2E_SUITES_ARG := $(if $(filter-out undefined,$(origin SUITES)),--suites "$(SUITES)",)

# isotovideo storage-check keep-free ratio.
# Unset (default) = isotovideo built-in 20% keep-free check applies.
# Set to 0 to disable the check on CI hosts with low free space:
#   make e2e E2E_STORAGE_KEEP_FREE_RATIO=0
ifdef E2E_STORAGE_KEEP_FREE_RATIO
export E2E_STORAGE_KEEP_FREE_RATIO
endif

e2e:
	./tests/e2e/run.sh $(E2E_SUITES_ARG)

e2e-keep:
	./tests/e2e/run.sh --keep-container $(E2E_SUITES_ARG)

e2e-dryrun:
	./tests/e2e/run.sh --dryrun $(E2E_SUITES_ARG)

# -----------------------------------------------------------------------------
# Linting  bash syntax check + shellcheck on all E2E scripts
# -----------------------------------------------------------------------------
E2E_SCRIPTS := \
	tests/e2e/run.sh \
	tests/e2e/tests.sh \
	tests/e2e/setup.sh \
	tests/e2e/teardown.sh \
	tests/e2e/seed_fixtures.sh \
	tests/e2e/lib.sh \
	tests/e2e/tests_archive.sh \
	tests/e2e/tests_auth.sh \
	tests/e2e/tests_core.sh \
	tests/e2e/tests_data.sh \
	tests/e2e/tests_output.sh \
	tests/e2e/tests_retry_knobs.sh \
	tests/e2e/tests_robustness.sh \
	tests/e2e/tests_monitor.sh \
	tests/e2e/tests_schedule.sh \
	tests/e2e/tests_clone_smoke.sh \
	tests/e2e/tests_clone_single.sh \
	tests/e2e/tests_clone_topology.sh \
	tests/e2e/tests_clone_maxdepth.sh \
	tests/e2e/tests_clone_uefi.sh \
	tests/e2e/tests_gatekeeper.sh \
	tests/e2e/tests_help.sh \
	tests/e2e/tests_perf.sh \
	tests/e2e/tests_stress.sh

e2e-catalog-lint:
	@echo "==> test prefix and catalog validation"
	@bash tools/check_test_catalog.sh
	@echo "==> e2e-catalog-lint passed"

e2e-list:
	@ls tests/e2e/tests_*.sh | sed 's|tests/e2e/tests_||;s|\.sh||'

e2e-lint:
	@echo "==> bash -n syntax check"
	@for f in $(E2E_SCRIPTS); do \
		bash -n "$$f" && echo "  OK  $$f" || echo "  FAIL $$f"; \
	done
	@echo "==> shellcheck"
	@shellcheck $(E2E_SCRIPTS)
	@echo "==> py_compile (Python fixtures)"
	@python3 -m py_compile tests/e2e/fixtures/faultproxy.py
	@echo "==> suite registry check"
	@bash tools/check_suite_registry.sh
	@echo "==> e2e-lint passed"

# -----------------------------------------------------------------------------
# Linting  bash syntax check + shellcheck on manual test scripts
# -----------------------------------------------------------------------------
MANUAL_SCRIPTS := \
	tests/manual/lib.sh \
	tests/manual/test_api.sh \
	tests/manual/test_archive.sh \
	tests/manual/test_perf_clone.sh \
	tests/manual/test_perf_details.sh \
	tests/manual/test_schedule_monitor.sh

manual-lint:
	@echo "==> bash -n syntax check"
	@for f in $(MANUAL_SCRIPTS); do \
		bash -n "$$f" && echo "  OK  $$f" || echo "  FAIL $$f"; \
	done
	@echo "==> shellcheck"
	@shellcheck -x $(MANUAL_SCRIPTS)
	@echo "==> manual-lint passed"

# -----------------------------------------------------------------------------
# Fuzz
# -----------------------------------------------------------------------------
# Rebuild vendor/aflplusplus against Zig's LLVM major version.
#   make fuzz-afl-build             # rebuild the current checkout
#   make fuzz-afl-build UPDATE=1    # pull AFL++ 'stable' first
fuzz-afl-build:
	AFL_DIR="$(AFL_DIR)" ./tests/fuzz/build_afl.sh $(if $(filter 1,$(UPDATE)),--update,)

#   make fuzz-build                      # all targets
#   make fuzz-build TARGETS=config       # single target
#   make fuzz-build TARGETS="config request"
fuzz-build:
	AFL_DIR="$(AFL_DIR)" ZOQA_FUZZ_ALLOW_LLVM_MISMATCH="$(ALLOW_LLVM_MISMATCH)" ./tests/fuzz/build.sh $(TARGETS)

# Build fuzz binaries using Zig's own trace-pc-guard instrumentation.
# No LLVM version match required (no bitcode handoff to afl-cc).
#   make fuzz-build-pcguard                       # pcguard only
#   make fuzz-build-pcguard CMPLOG=1              # also build -cmplog variants
#   make fuzz-build-pcguard TARGETS=request       # single target
fuzz-build-pcguard:
	AFL_DIR="$(AFL_DIR)" ./tests/fuzz/build.sh --pcguard $(if $(filter 1,$(CMPLOG)),--cmplog,) $(TARGETS)

fuzz-sanitize:
	./tests/fuzz/sanitize_corpus.sh

# kcov coverage over the fuzz corpora. Never builds: the zoqa-cov-* binaries
# must already exist (make fuzz-cov-build). Requires kcov on PATH unless
# REPORT_ONLY=1.
#   make fuzz-cov                    # all targets
#   make fuzz-cov TARGETS=config     # single target
#   make fuzz-cov REPORT_ONLY=1      # re-analyse existing data only
#   make fuzz-cov PARALLEL=1         # run the kcov phase concurrently
fuzz-cov:
	./tests/fuzz/run.sh --cov $(if $(REPORT_ONLY),--report-only,) $(if $(PARALLEL),--parallel,) $(TARGETS)

# Compile the coverage executables only (no kcov run, no kcov required).
#   make fuzz-cov-build
#   make fuzz-cov-build TARGETS=config
fuzz-cov-build:
	./tests/fuzz/build.sh --cov $(TARGETS)

# List valid TARGETS= values (one per line), from tests/fuzz/targets.txt.
# $$ is deliberate: make expands one $ before grep sees the regex.
# Manually:  grep -vE '^[[:space:]]*(#|$)' tests/fuzz/targets.txt
fuzz-list:
	@grep -vE '^[[:space:]]*(#|$$)' tests/fuzz/targets.txt

# -----------------------------------------------------------------------------
# Linting  bash syntax check + shellcheck on fuzz harness scripts
# -----------------------------------------------------------------------------
FUZZ_SCRIPTS := \
	tests/fuzz/build.sh \
	tests/fuzz/build_afl.sh \
	tests/fuzz/cmin.sh \
	tests/fuzz/distill.sh \
	tests/fuzz/lib/common.sh \
	tests/fuzz/lib/cov_report.sh \
	tests/fuzz/run.sh \
	tests/fuzz/sanitize_corpus.sh \
	tools/check_fuzz_registry.sh

fuzz-lint:
	@echo "==> bash -n syntax check"
	@for f in $(FUZZ_SCRIPTS); do \
		bash -n "$$f" && echo "  OK  $$f" || echo "  FAIL $$f"; \
	done
	@echo "==> shellcheck"
	@shellcheck $(FUZZ_SCRIPTS)
	@echo "==> fuzz registry check"
	@bash tools/check_fuzz_registry.sh
	@echo "==> fuzz-lint passed"

# -----------------------------------------------------------------------------
# Linting  the repository's own tooling (Makefile, tools/ scripts)
# -----------------------------------------------------------------------------
TOOLS_SCRIPTS := \
	tools/check_fuzz_registry.sh \
	tools/check_no_make_in_scripts.sh \
	tools/check_suite_registry.sh \
	tools/check_test_catalog.sh \
	tools/check_test_count.sh \
	tools/gen_changelog_entry.sh

# Validate the Makefile itself: every target in .PHONY and in `make help`,
# known family prefix, UPPER_CASE option variables (~3 or fewer per target).
utility-makefile-lint:
	@echo "==> Makefile structure check"
	@python3 tools/check_makefile.py
	@echo "==> utility-makefile-lint passed"

utility-tools-lint:
	@echo "==> bash -n syntax check"
	@for f in $(TOOLS_SCRIPTS); do \
		bash -n "$$f" && echo "  OK  $$f" || echo "  FAIL $$f"; \
	done
	@echo "==> shellcheck"
	@shellcheck $(TOOLS_SCRIPTS)
	@echo "==> utility-tools-lint passed"

# -----------------------------------------------------------------------------
# Aggregate lint target
# -----------------------------------------------------------------------------
lint: zig-lint e2e-lint manual-lint fuzz-lint utility-makefile-lint utility-tools-lint
	@echo "==> scripts must not invoke the repository Makefile"
	@bash tools/check_no_make_in_scripts.sh
	@echo "==> all linters passed"
