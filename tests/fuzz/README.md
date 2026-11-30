# Fuzz Testing `openQAclient`

Coverage-guided fuzz testing uses [AFL++](https://github.com/AFLplusplus/AFLplusplus)
in Persistent Mode with LLVM instrumentation.

## Fuzz Targets

| Binary | Harness | Corpus | Dict | What it tests |
|---|---|---|---|---|
| `zoqa-fuzz-config` | `fuzz_config.zig` | `corpus_config/` | `config.dict` | INI parser + `resolveHost` all 7 branches (`src/config.zig`) |
| `zoqa-fuzz-request` | `fuzz_request.zig` | `corpus_request/` | `cli.dict` | CLI args + `buildRequest` + `parseLinkHeader` + JSON (`src/main.zig`, `src/http_client.zig`) |
| `zoqa-fuzz-execute` | `fuzz_execute.zig` | `corpus_execute/` | - | Full pipeline: auth + retry + gzip + `openQAReq` (`src/http_client.zig`, `src/auth.zig`). Input uses 5 sections: credentials/path, method/params, ctrl-byte/status/body, optional gzip bytes, optional Link header value. ctrl-byte bits 0–6 control fail_attempts, gzip, Link header, structured content_type fallback, ReadFailed injection, and Accept-header pre-presence. |
| `zoqa-fuzz-schedule` | `fuzz_schedule.zig` | `corpus_schedule/` | - | Sync and async paths of `runSchedule` (`extractJobIds`, `checkFailedEntries`, `asyncPollAndMonitor`) plus `runMonitor`/`checkJobStatus` (`src/schedule.zig`, `src/monitor.zig`). The option byte enables monitor, HTTP 500, retries and credentials. Input is `\x00`-separated sections: scripted POST/poll bodies, then a fallback body. Schedule output goes to a null `output_writer` (AFL++ stability fix, commit `c7a6bc1`). **Known issues:** a fallback body without a terminal `state` makes `runMonitor` poll forever (hangs), and `runMonitor` still writes to the real stdout (lower stability). See `TODO_FUZZ_HANG_SCHEDULE.md`. |
| `zoqa-fuzz-clone_job` | `fuzz_clone_job.zig` | `corpus_clone_job/` | `clone_job.dict` | Clone-job dependency graph algorithm: `DependencyWalker` (BFS with feed cap), `assignExistingDeps`, `applySettings`, `buildPostBody`, `formatOutput`/`formatBadgeOutput`/`formatJsonOutput`/`formatExportCommand`, `appendRepeatSuffix`, `injectReproduceSettings`, `extractAssets`, `isAssetGeneratedByClonedJobs`, `shouldSkipUefiVarsAsset`, `collectRepoUrls` (`src/clone_job.zig`). Input is `\n---\n`-separated sections: jobs JSON array, override lines, 3 control bytes, optional server JSON (`ids`/`vars`). Control byte 0 bits 0–6 select skip_deps, skip_chained_deps, clone_children, parental_inheritance, reproduce, repeat, check_repos; byte 1 is max_depth (0xFF = null); byte 2 is repeat count (&0x03)+2. |

## Setup

AFL++ lives under `vendor/aflplusplus/`. The directory is **git-ignored** - it
is not checked into the repository, so you must clone it yourself after cloning
`openQAclient`.

### 1. Install system dependencies

AFL++'s LLVM mode requires `llvm-config`, `clang`, and `lld` matching the **same LLVM major version** that Zig uses.

> [!IMPORTANT]
> **LLVM Version Parity Requirement:** Zig emits LLVM bitcode using its bundled LLVM library
> (`zig cc --version | head -n 1`, e.g., LLVM 20 for Zig 0.15.2).
> `afl-cc` then parses and instruments that bitcode using the host's LLVM installation.
> If host LLVM and Zig LLVM major versions mismatch (for instance, an LLVM 23 `afl-cc` reading LLVM 20 bitcode),
> bitcode instructions can be silently corrupted (e.g. unsigned integer range comparisons
> being miscompiled into impossible checks, triggering false `@intCast` panics).

Check the bundled LLVM major version:
```sh
zig cc --version | head -n 1
# e.g., clang version 20.1.2 ... -> LLVM major version 20
```

Install matching development packages and compiler tools:

```sh
# openSUSE / Tumbleweed (for Zig 0.15.2 / LLVM 20)
sudo zypper install gcc gcc-c++ make llvm20-devel clang20 lld20 kcov

# Debian / Ubuntu (for LLVM 20)
sudo apt install gcc g++ make llvm-20-dev clang-20 lld-20 kcov

# Recommended (optional - improves AFL++ performance)
sudo zypper install zlib-devel diffutils  # or apt install zlib1g-dev diffutils
```

*(Note for openSUSE users: `llvm<N>-devel` packages conflict on `/usr/bin/llvm-config` and cmake files, so only one version can be installed at a time.)*

`zlib-devel` enables the `HAVE_ZLIB` performance optimisation inside AFL++.
`diffutils` provides `cmp`, used by AFL++'s self-tests during the build.
Both are optional - the build succeeds without them.

### 2. Clone AFL++ into the vendor directory

```sh
git clone https://github.com/AFLplusplus/AFLplusplus vendor/aflplusplus
```

This checks out the default (`stable`) branch. The clone is a one-time step;
subsequent updates can be done with `git pull` or `make fuzz-afl-build UPDATE=1`.

### 3. Build AFL++

Use the automated build script, which queries your active Zig binary for its LLVM major version, locates the matching `llvm-config` on your system, and compiles AFL++ via `source-only`:

```sh
# Using the make target:
make fuzz-afl-build

# Or directly:
./tests/fuzz/build_afl.sh

# To update the git repo and submodules before building:
make fuzz-afl-build UPDATE=1
# or: ./tests/fuzz/build_afl.sh --update
```

Alternatively, you can build manually by specifying `LLVM_CONFIG`:

```sh
LLVM_CONFIG=llvm-config-20 make source-only -j$(nproc) -C vendor/aflplusplus
# Produces: vendor/aflplusplus/afl-fuzz, vendor/aflplusplus/afl-cc, ...
```

The build prints warnings for `gcc_plugin` and `nyx_mode` - these are expected
and can be safely ignored. This project only uses LLVM mode. The critical lines
to look for are:

```
[+] LLVM mode successfully built
[+] All done! You can now use './afl-cc' to compile programs.
```

### 4. Build the instrumented binaries

There are two build modes. **PcGuard is the recommended default**:
faster (~32% more exec/s in our benchmarks), requires no LLVM version match,
and is immune to the bitcode miscompilation bug. Use the bitcode path only
if you need AFL++-specific LLVM passes (laf-intel, split-compares) that
are unavailable in PcGuard mode.

#### Bitcode path (requires matching LLVM)

Zig emits LLVM bitcode; `afl-cc` reads and instruments it. This gives access
to AFL++'s LLVM passes (CmpLog, laf-intel, split-compares) but **requires**
`afl-cc`'s LLVM major version to match Zig's bundled LLVM.

`./tests/fuzz/build.sh` automatically checks that the LLVM major version of
`afl-cc` matches Zig's bundled LLVM version before building. If a version
mismatch is detected, it aborts immediately with guidance to run
`make fuzz-afl-build`.

```sh
# From the project root
make fuzz-build
# Or directly:
./tests/fuzz/build.sh
# Produces all the test binaries in zig-out/

# Build only specific targets (valid names: `zig build list-fuzzy-harnesses`)
make fuzz-build TARGETS=config
make fuzz-build-pcguard TARGETS="config request"
```

To bypass the version check in an emergency, set `ZOQA_FUZZ_ALLOW_LLVM_MISMATCH=1`:
```sh
ZOQA_FUZZ_ALLOW_LLVM_MISMATCH=1 make fuzz-build
```

#### Alternative: Trace-pc-guard path (no LLVM match required)

Zig's own LLVM compiles **and** instruments (via `sanitize_coverage_trace_pc_guard`).
The result is linked directly with AFL++'s C runtime object (`afl-compiler-rt.o`)
and `afl.c`. No second LLVM ever reads the bitcode, so **no LLVM version match
is required**. Any working AFL++ build (any LLVM) provides the runtime object.

This mode loses AFL++'s LLVM passes (CmpLog, laf-intel, split-compares) but
gains: no version-matching constraint, no `llvm<N>-devel` package needed, and
immunity to the bitcode miscompilation bug (see
[conductor/plan-fuzz-llvm-bitcode-mismatch.md](../../conductor/plan-fuzz-llvm-bitcode-mismatch.md)).

```sh
# From the project root
make fuzz-build-pcguard
# Or directly:
PCGUARD=1 ./tests/fuzz/build.sh
```

##### CmpLog variant (pcguard only)

With `CMPLOG=1`, an additional `<name>-cmplog` binary is built per target
(using `.fuzz = true`, which enables Zig's comparison-tracking hooks). Use it
as the `-c` argument to `afl-fuzz` for a CmpLog secondary node:

```sh
make fuzz-build-pcguard CMPLOG=1
# Produces zoqa-fuzz-<target> and zoqa-fuzz-<target>-cmplog

# Example afl-fuzz invocation with CmpLog:
vendor/aflplusplus/afl-fuzz -M -i corpus_clone_job_min/ \
  -c ./zig-out/zoqa-fuzz-clone_job-cmplog \
  -o out_clone_job -- ./zig-out/zoqa-fuzz-clone_job
```

| | Bitcode (default) | Pcguard |
|---|---|---|
| LLVM version must match | yes | **no** |
| Needs `llvm<N>-devel` | yes | no |
| Edge coverage | AFL++ PCGUARD pass | LLVM SanitizerCoverage (same map) |
| CmpLog / laf-intel / split-compares | available | CmpLog via `-cmplog` variant; laf-intel/split-compares not available |
| Who optimizes | `afl-cc -O3` | Zig (`ReleaseSafe`) |

#### Custom AFL++ Directory Override

By default, the build script looks for AFL++ under `vendor/aflplusplus`. If you have AFL++ built in another directory, you can specify its path via the `AFL_DIR` environment or `make` variable (works for both bitcode and pcguard modes):

```sh
# Using the make target:
make fuzz-build AFL_DIR=/path/to/aflplusplus
make fuzz-build-pcguard AFL_DIR=/path/to/aflplusplus

# Or running the build script directly:
AFL_DIR=/path/to/aflplusplus ./tests/fuzz/build.sh
AFL_DIR=/path/to/aflplusplus PCGUARD=1 ./tests/fuzz/build.sh
```

## Workflow

### Minimise the seed corpora

Use `cmin.sh` to run `afl-cmin` for all targets or a named subset:

```sh
# Minimise all corpora
./tests/fuzz/cmin.sh

# Minimise a single target
./tests/fuzz/cmin.sh config
```

### Run a fuzzer

Use `run.sh` to launch exactly one target. It never builds - the binary
must already exist (`./tests/fuzz/build.sh <target>` or
`make fuzz-build TARGETS=<target>`):

```sh
# Fresh run (requires corpus_<target>_min/ to be non-empty)
./tests/fuzz/run.sh config

# Resume a prior campaign
./tests/fuzz/run.sh config --continue

# Or via the Makefile:
make fuzz-run TARGET=config
make fuzz-run TARGET=config CONTINUE=1
```

The script sets `AFL_SKIP_CPUFREQ=1` and `AFL_I_DONT_CARE_ABOUT_MISSING_CRASHES=1`
by default; override by exporting those variables before calling `run.sh`.

For maximum performance, point AFL++ to a RAM disk (tmpfs) to avoid disk I/O
bottlenecks:

```sh
export AFL_TMPDIR=/tmp/afl_fuzz
./tests/fuzz/run.sh request
```

### Distill and promote the queue

After a fuzzing campaign, use `distill.sh` to distill the machine-generated
queue into an optimised seed corpus and promote it into the tracked
`corpus_<target>/` directory. This replaces the old seeds with the smallest
set of files that covers every execution path discovered by the fuzzer, with
each file individually minimised by `afl-tmin`.

```sh
# Distill all targets that have queue output
./tests/fuzz/distill.sh

# Distill a single target
./tests/fuzz/distill.sh config

# Skip creating a backup of the old corpus
./tests/fuzz/distill.sh --no-backup config
```

The script performs five steps per target: corpus distillation (`afl-cmin`),
individual file minimisation (`afl-tmin`), backup of the old corpus, promotion
of the distilled corpus, and regeneration of `corpus_<target>_min/` via
`cmin.sh`. Full options are documented in the
[Corpus Distillation & Seed Promotion](#5-corpus-distillation--seed-promotion)
section below.

### Crash Triage

After a fuzzing session, any inputs that triggered a crash or hang are saved
under `tests/fuzz/out_<target>/main-node/crashes/` and
`tests/fuzz/out_<target>/main-node/hangs/`.

The crash filename encodes the signal number (`sig:`), source queue entry
(`src:`), elapsed time, and mutation operator, for example:

```
id:000000,sig:06,src:000091,time:5018,execs:76791,op:havoc,rep:53
```

`sig:06` is `SIGABRT` - in Zig this means a safety-checked panic
(integer overflow, out-of-bounds slice, unreachable, etc.).

#### Step 1 - Reproduce outside AFL++

Run the crash input directly against the fuzz binary. Because the binary
links the AFL forkserver, set `AFL_IGNORE_PROBLEMS=1` to prevent the
forkserver from aborting before the panic is reached:

```sh
AFL_IGNORE_PROBLEMS=1 ./zig-out/zoqa-fuzz-config \
  < tests/fuzz/out_config/main-node/crashes/id:000000,...
```

The Zig panic handler prints a stack trace with the exact source location
and panic message to stderr. Note the file and line number.

Tip: For a deeper analysis of memory corruption or difficult bugs,
you can also manually feed the renamed crash file into a debugger like gdb or lldb
to inspect the backtrace and registers.

#### Step 2 - Minimise the crash input with `afl-tmin`

Raw AFL crash files are often large and contain irrelevant bytes.
`afl-tmin` reduces the input to the smallest byte sequence that still
triggers the same crash, making root-cause analysis easier:

```sh
mkdir -p /tmp/tmin_work
AFL_IGNORE_PROBLEMS=1 vendor/aflplusplus/afl-tmin \
  -i "tests/fuzz/out_config/main-node/crashes/id:000000,..." \
  -o /tmp/tmin_work/crash_min.bin \
  -- ./zig-out/zoqa-fuzz-config
```

Inspect the minimised input to understand the triggering condition:

```sh
xxd /tmp/tmin_work/crash_min.bin
# or, for text-like inputs:
cat /tmp/tmin_work/crash_min.bin
```

Advanced Triage (Optional): If the exploitability of the crash is ambiguous,
you can use AFL++'s crash exploration mode by running `afl-fuzz -C`.
In this mode, the fuzzer uses the crashing test case to quickly enumerate
all code paths that can be reached while keeping the program in the crashing state,
helping you see what degree of control an attacker might have.

#### Step 3 - Read the panic and locate the root cause

The Zig panic output names the source file, line, and column. Common
panics to watch for:

| Panic message | Likely cause |
|---|---|
| `integer overflow` | Arithmetic on a too-small inferred integer type; use `@as(usize, ...)` or explicit casts |
| `integer cast truncated bits` | Target type cannot represent value (or LLVM bitcode mismatch if occurring in time/math operations) |
| `index out of bounds` | Slice or array access past end; add a bounds check |
| `attempt to unwrap null` | Unconditional `.?` on an optional; handle `null` explicitly |
| `unreachable` | Control flow reached a branch marked `unreachable`; add a missing case |

> [!WARNING]
> **False Crashes from LLVM Bitcode Version Mismatch:**
> If a crash triggers immediately on every execution with `integer cast truncated bits` (e.g., inside `@as(u64, @intCast(timestamp))` in `std.time.nanoTimestamp()` or 128-bit integer casting), check your compiler versions.
> When Zig emits LLVM 20 bitcode and AFL++ was built against LLVM 21+, LLVM's bitcode reader can misinterpret integer comparison attributes (such as `samesign` flags on `icmp`), turning valid safety range checks into constant-false traps that panic unconditionally.
> Run `make fuzz-afl-build` to recompile AFL++ with matching LLVM development headers.

For `integer overflow` in particular, watch out for Zig's peer-type
resolution: `@min(runtime_val, comptime_int_N)` infers the result type
as the smallest integer that fits `N`, not as `usize`. Arithmetic on that
result (e.g. `result + 1`) overflows when `result == N`. Fix by casting
the comptime operand: `@min(runtime_val, @as(usize, N))`.

#### Step 4 - Write a regression test

Before patching, add a unit test (inline in the relevant source file) that
reproduces the crash deterministically. This prevents silent regressions
if the same code path is touched again:

```zig
test "regression: <short description>" {
    // paste the minimised crash input content here
    // call the function that panicked
    // assert the expected safe behavior
}
```

#### Step 5 - Fix the code and verify

Apply the fix, then:

1. Confirm the crash no longer triggers:
   ```sh
   AFL_IGNORE_PROBLEMS=1 ./zig-out/zoqa-fuzz-<target> \
     < tests/fuzz/out_<target>/main-node/crashes/id:000000,...
   ```
2. Run unit tests: `zig build test`
3. Optionally, resume the fuzzing campaign. To restart an afl-fuzz run,
   reuse the same command line but replace your -i directory flag with -i -,
   or set the AFL_AUTORESUME=1 environment variable.
   This confirms the fuzzer no longer re-discovers the same crash.

#### Step 6 - Promote minimised inputs to the seed corpus

If the minimised crash input (after the fix makes it a valid non-crashing
input) exercises a previously uncovered code path, add it to the tracked
seed corpus for the target (`tests/fuzz/corpus_<target>/`). This
permanently encodes the new coverage into future fuzzing campaigns.

---

### 5. Corpus Distillation & Seed Promotion

As the fuzzer runs, it discovers new interesting inputs in `out_<target>/main-node/queue/`.
The `distill.sh` script automates the full post-fuzzing promotion cycle:

```sh
# Distill and promote a single target
./tests/fuzz/distill.sh config

# Distill all targets that have queue output, skip backup
./tests/fuzz/distill.sh --no-backup
```

#### Controlling Step 2 Timeout Options

Individual file size minimisation with `afl-tmin` (Step 2) can take a long time on dense/complex files. You can constrain execution times using two options:

- **Global timeout (`--timeout=<seconds>`):** Derives a per-file timeout by dividing the total budget by the number of files to process (minimum 10s per file limit).
- **Direct per-file timeout (`--tmin-timeout=<seconds>`):** Enforces a strict, direct timeout of exactly $N$ seconds on every individual file. Files taking less than $N$ seconds finish early without delay, while files taking longer than $N$ seconds are gracefully interrupted (the current unminimized file is kept in the distilled corpus to preserve its coverage path).

```sh
# Direct 30s limit per file (recommended for schedule)
./tests/fuzz/distill.sh --tmin-timeout=30 schedule
```

For each target, `distill.sh` performs five steps:

1. **Distillation (`afl-cmin`):** Extract the smallest subset of queue
   entries that triggers 100% of the accumulated edge coverage.
2. **File minimisation (`afl-tmin`):** Shrink every distilled file to the
   smallest byte sequence that still triggers the same execution path.
   This dramatically improves fuzzing speed in future campaigns.
3. **Backup:** Move `corpus_<target>/` → `corpus_<target>_backup/`
   (pass `--no-backup` to skip this and delete the old corpus instead).
4. **Promotion:** Move the distilled corpus into `corpus_<target>/`.
   The distilled queue is a strict superset of the original corpus in
   terms of code coverage, so there is no need to merge - it replaces
   the old seeds entirely.
5. **Regeneration:** Re-run `cmin.sh <target>` to produce a fresh
   `corpus_<target>_min/` for the next fuzzing campaign.

After promotion, the updated `corpus_<target>/` should be committed to
Git so that other developers and CI benefit from the machine-discovered
seeds.

#### Skipping Minimisation (`SKIP_TMIN`)

For complex targets (such as `schedule`), individual file size minimisation with `afl-tmin` can be slow or prone to timeouts if mutated inputs easily cause infinite loops or very long executions. You can bypass this step completely using the `SKIP_TMIN=1` environment variable while still running the initial distillation (`afl-cmin`) and minimized corpus regeneration (`cmin.sh`):

```sh
SKIP_TMIN=1 ./tests/fuzz/distill.sh schedule
```

#### Custom AFL++ Directory Override

By default, `distill.sh` and `cmin.sh` look for AFL++ under `vendor/aflplusplus`. If you have AFL++ built in another directory, you can specify its path via the `AFL_DIR` environment variable:

```sh
AFL_DIR=/path/to/aflplusplus ./tests/fuzz/distill.sh config
```

---

## Coverage

Source-level coverage uses [kcov](https://github.com/SimonKagstrom/kcov) with
the LLVM backend (`use_llvm = true`). The LLVM backend emits DWARF 4 debug
info, which kcov v42/43 can parse correctly. The Zig self-hosted backend emits
DWARF 5, which kcov cannot parse on x86_64-linux - it builds an empty address
table and reports 0% coverage (see
[kcov#423](https://github.com/SimonKagstrom/kcov/issues/423),
[ziglang/zig#25368](https://github.com/ziglang/zig/issues/25368)).
`build.zig` (`-Dcoverage`) sets `use_llvm = true` to force the LLVM backend
and ensure DWARF 4 compatibility. Once kcov ships Linux DWARF 5 support, this
workaround can be removed.

Both pipelines share the same shape - `build.sh` builds, `run.sh` runs, and
the pipeline is a flag:

```
fuzz:      build.sh <t>          -> cmin.sh <t> -> run.sh <t>          -> distill.sh <t>
coverage:  build.sh --cov [t...] ->                  run.sh --cov [t...]
```

The coverage targets live in `build.zig` behind the `-Dcoverage` flag. Each
target compiles a `zoqa-cov-<name>` executable from
`cov_harness_<name>.zig` and installs it to `zig-out/`. Running kcov over
`corpus_<name>/` is done by `run.sh --cov`: one kcov invocation per target,
with the harness reading the whole corpus directory in a single process.
Reports land in `zig-out/coverage/<name>/`.

### Install kcov

```sh
# openSUSE
sudo zypper install kcov
```

### Run coverage

`build.sh --cov` builds the coverage executables; `run.sh --cov` runs kcov
and analyses the results. Neither script does both: `run.sh` never builds,
and fails immediately if a requested `zig-out/zoqa-cov-<target>` is missing.

```sh
# Build + run kcov + print analysis for all targets
./tests/fuzz/build.sh --cov
./tests/fuzz/run.sh --cov

# Or via the Makefile:
make fuzz-cov-build
make fuzz-cov

# Re-analyse existing coverage data without running kcov
./tests/fuzz/run.sh --cov --report-only
make fuzz-cov REPORT_ONLY=1

# Run only specific targets
./tests/fuzz/build.sh --cov config request
./tests/fuzz/run.sh --cov config request
make fuzz-cov TARGETS="config request"

# Run the kcov phase with targets in parallel (serial by default)
./tests/fuzz/run.sh --cov --parallel
make fuzz-cov PARALLEL=1
```

The underlying `zig build` commands can also be invoked directly.
These steps are **build-only**; they compile and install the
`zoqa-cov-<name>` binaries but do not run kcov:

```sh
# Build + install a single coverage binary
zig build -Dcoverage coverage-config

# Build + install all five coverage binaries
zig build -Dcoverage

# Open the report (after running run.sh --cov)
xdg-open zig-out/coverage/config/index.html
```

Reports are written to `zig-out/coverage/{config,request,execute,schedule,clone_job}/`.

If you used the old `coverage.sh` (removed 2026-11-30), the mapping is:

| Old | New |
|---|---|
| `coverage.sh` | `./tests/fuzz/build.sh --cov && ./tests/fuzz/run.sh --cov` |
| `coverage.sh config request` | `./tests/fuzz/build.sh --cov config request && ./tests/fuzz/run.sh --cov config request` |
| `coverage.sh --skip-build` | `./tests/fuzz/run.sh --cov --report-only` |
| `coverage.sh --build-only` | `./tests/fuzz/build.sh --cov` |
| `coverage.sh --parallel` | `./tests/fuzz/build.sh --cov && ./tests/fuzz/run.sh --cov --parallel` |

### How it works

Two phases, in two scripts:

1. **Build** (`build.sh --cov`): a single `zig build -Dcoverage
   [coverage-<name> ...]` compiles and installs the `zoqa-cov-<name>`
   binaries (bare `-Dcoverage` builds all five). No AFL++ requirement.
2. **Run** (`run.sh --cov`): one `kcov` invocation per target. The harness
   takes the whole `corpus_<name>/` directory as its argument and processes
   every seed in a single process (sorted order, dot-files skipped), so no
   report merging is needed. The output directory is wiped before each run,
   so reports always reflect the current seeds. Targets run serially by
   default; pass `--parallel` (`make fuzz-cov PARALLEL=1`) to run them
   concurrently: safe because each target writes to its own output
   directory. The jq-based report (per-target summary, per-file breakdown,
   cross-target aggregation, uncovered and partially covered lines) is
   printed to stdout and saved to `tests/fuzz/coverage_report.txt`.

A missing or empty `corpus_<name>/` fails that target with a clear error
while the other selected targets still produce reports; the overall exit code
is non-zero if any target failed.

**Report semantics - read before comparing numbers:**

- **Persistent-mode semantics.** Like AFL persistent mode, the harness keeps
  state between seeds within one process (`zig_fuzz_init()` runs once).
  Results are deterministic for a given corpus (sorted seed order) but not
  directly comparable to the old per-seed numbers: a line can be hit only
  because an earlier seed left state behind.
- **Zero-hit files stay in the totals.** kcov lists every linked module
  matching `--include-path`, even modules the target never exercises
  (e.g. `clone_job` links `auth.zig`, `config.zig` and `http_client.zig` at
  0%). They are deliberately *not* filtered out of the per-target COVERED /
  TOTAL sums: filtering would hide real regressions (if `request` ever
  stopped exercising `arg_match.zig`, the target total would stay green while
  the file went to 0%).

**kcov 43 argument order:** kcov v43 stopped parsing options at the first
positional argument (upstream PR #415), so every kcov flag - including
`--include-path=<abs>/src/` - must come *before* the output directory. A flag
placed after the output directory is treated as the binary to run and fails
with `Can't find or open --include-...`. `run.sh` emits the flags in the
correct order; do not reorder them when editing the kcov invocation.
