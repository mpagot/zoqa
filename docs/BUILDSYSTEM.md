# Build System Architecture

This document records how the zoqa build system is split into layers, why, and
the few intentional design decisions behind it. For the list of commands, see
[CONTRIBUTING.md](../CONTRIBUTING.md) or run `make help`.

By *layers* this document means:

- **`build.zig`** — the declarative artifact graph: compile, link, test, docs; its only interface is `-D` options.
- **Bash scripts** (`tests/<area>/*.sh`) — imperative workflows: host checks, external tools, state outside `zig-out/`; they call `zig build` to compile.
- **Makefile** — a self-documented convenience facade: stable target names, `make help`, variable mapping, aggregation.

Three cooperating layers, plus a directory of checkers:

```
make <target>        facade: names, help, variable mapping, aggregation
  └─ tests/*/*.sh    workflows: external tools, host checks, state
       └─ zig build  artifact graph: compile, link, test, docs; cached

tools/               checkers and linters, called from make targets
```

Every layer can be used directly. The layers above `zig build` are conveniences, not gates.

## Rules

1. `build.zig` builds: it compiles, links and generates artifacts, nothing else. Its only interface is `-D` options.
2. Scripts (`tests/<area>/*.sh`) run workflows: host checks, external tools, state outside `zig-out/`. To compile, they call `zig build`.
3. Make is a self-documented convenience. Every target wraps one command that you can run without make; nothing requires make.
4. Checkers and linters live in `tools/`.
5. Dependencies flow strictly down: make → scripts → `zig build`. No layer calls a layer above it.
   Avoid scripts invoke Makefile targets.

If a feature seems to fit two layers, it spans layers: split it, and put shared data in a committed file.
See [Fuzz target registry](#fuzz-target-registry).

## Layer responsibilities

### `build.zig`: the declarative artifact graph

Owns:
- the executables (`zoqa`, `zoqa-clone-job`),
- the library and CLI modules,
- the unit test build and run (the only place it runs something; the idiomatic Zig way),
- docs generation (Zig-compiler-generated API reference for the zoqa library in zig-out/docs/),
- the instrumented fuzz and coverage binaries.

Its only configuration interface is `-D` options, of two kinds:

- **Artifact parameters** (`-Dtarget`, `-Doptimize`, `-Dstrip`) shape how every node is built.
- **Subgraph selectors** (`-Dfuzz`, `-Dcoverage`, and their own parameters) decide which optional nodes and
  steps exist at configure time: without them, the fuzz and coverage graphs are absent, not disabled.

It does not read environment variables, does not check the host, and does not start long-running processes.

**Membership test.** An activity belongs in `build.zig` only if it meets all three criteria:

1. expressible as nodes in the build graph (compile, link, file generation);
2. deterministic and reproducible;
3. cacheable by `zig build`.

| Activity               | Build-graph node | Deterministic | Cacheable | Home        |
|------------------------|------------------|---------------|-----------|-------------|
| Unit tests             | yes              | yes           | yes       | `build.zig` |
| Fuzz/coverage binaries | yes              | yes           | yes       | `build.zig` |
| Docs generation        | yes              | yes           | yes       | `build.zig` |
| Fuzz campaign          | no               | no            | no        | `.sh`       |
| Coverage run (kcov)    | no               | yes           | no        | `.sh`       |
| E2E suite              | no               | no            | no        | `.sh`       |

3 examples:
**Unit tests** pass everything: compile plus in-process run, same result every
time.
A **fuzz campaign** fails all three: it produces no artifact of its own
(it consumes and mutates corpora), is nondeterministic on purpose, and its
output, changed git-tracked corpora, lives outside `zig-out/`.
The **E2E suite** fails all three as well: no artifact, results depend on a live container's
state, nothing to cache. Its only link to the build system is the binaries it tests.

**Compilers are part of building.** Handing Zig's bitcode to `afl-cc` to instrument and link the fuzz binary
is still "compile and link", so it stays in `build.zig`; checking that the right `afl-cc` is installed
(presence, LLVM version parity) is a host check, done by `tests/fuzz/build.sh`.

**Default graph needs only Zig.** `zig build` and `zig build test` configure and
run with nothing but Zig installed. This is what lets CI build and cross-compile on
Linux, macOS and Windows. The fuzz and coverage graphs, and their per-target steps
(`fuzz-<name>`, `coverage-<name>`), exist only behind `-Dfuzz` and `-Dcoverage`.
Host tools (AFL++, kcov) are never needed to configure the default graph.

**No make-time logic.** `build.zig` describes the graph; it does not run Zig code
while building. Zig 0.17 enforces this (custom `makeFn` steps were removed by the
configurer/maker split), but the rule stands on its own: anything that must *do*
work is either an artifact built by the graph or a script.

#### Module wiring

Which modules exist and what they contain: [architecture.md](architecture.md#build-modules).
Conventions for wiring them in `build.zig`:

- **Define each module set once.** The fuzz and coverage graphs need the same
  modules as the executables, with different settings (fuzz objects use `Debug`,
  coverage needs `link_libc`). Those differences are parameters of one helper
  that builds the set, not reasons to copy the wiring.
- **Give every harness the same imports.** Zig only analyzes code that is
  referenced, so offering a module a harness never imports costs nothing and
  the target registry stays a plain list of names, with no per-target build
  metadata.

### `tests/<area>/*.sh`: the imperative workflows

Tests define some bash script to help build and run some part of the tests.
These scripts own:
- multi-tool orchestration (afl-cc, afl-fuzz, afl-cmin, afl-tmin, kcov, podman, jq),
- host checks with fail-fast guards (LLVM major-version parity, `AFL_DIR`
  existence, non-empty corpus, storage keep-free ratio),
- stateful operations (corpus backup and promotion),
  interactive options (`--keep-container`, `--dryrun`, per-run log capture).

Disciplines:

- **Compilation goes through `zig build`.** Scripts never compile project sources
  outside the build graph (no `zig build-obj`, no direct `cc` or `afl-cc`); they
  request artifacts with `zig build <step>`.
- **Each layer translates its own options.** Scripts map their own flags and
  environment variables onto `-D` options or step names. `build.zig` sees only `-D`.
- **Flags for modes, environment for host facts.** A choice of behaviour is a flag
  (`--cov`, `--continue`, `--parallel`). An environment variable describes the
  host: where a tool lives (`AFL_DIR`), where to put temp files (`AFL_TMPDIR`), or an
  explicit override of a host check (`ZOQA_FUZZ_ALLOW_LLVM_MISMATCH`).
- **Build and run are separate.** Build scripts (`tests/fuzz/build.sh`) never run
  what they build. Run scripts (`tests/fuzz/run.sh`, `tests/e2e/run.sh`) never
  build: the user chooses the build flavor (debug, release, pcguard, cmplog), and an
  implicit rebuild would silently replace it.
- **Run scripts show what they run.** Because they never build, run scripts check
  that the binaries they need exist, fail with a hint if not, and print where the
  binary came from (path, hash, timestamp, build mode). The user can then confirm
  which build is under test. `tests/e2e/run.sh` does this for `zoqa` and
  `zoqa-clone-job`.

Bash is where shell semantics belong: loops over targets, `set -euo pipefail`, temp
files, trap-based cleanup, and multi-line messages that tell the user what to run
next. Helpers shared inside one area live in `tests/<area>/lib/`.

### `Makefile`: the convenience facade

Make exists to give humans, GitHub CI and LLM agents the simplest and most familiar
interface: stable names, few arguments, and `make help`.

Principles:

- **Simple to use.** Few options per target, passed as make variables.
- **Self-documented.** `make help` is the short index. The comment block above each
  target is the detailed reference: which command it runs, how to run that command
  manually, and how to change or configure it when run manually.
- **Optional.** Make may be absent (for example on Windows CI runners). Every
  recipe wraps one command that runs directly, and nothing in the build or test
  pipeline works *only* when called through make.

Conventions:

1. Every public target is listed in `make help` with its options, and in `.PHONY`.
2. Options are UPPER_CASE make variables, at most about three per target. A variable
   has the same name as the script option or environment variable it maps to, or
   is an obvious short alias of it.
3. A *mode* that changes what is built gets its own target (`fuzz-build` vs
   `fuzz-build-pcguard`). A *modifier* is a variable (`CMPLOG=1`, `TARGETS=`).
4. Target names use a family prefix:

   | Family       | Covers                                                            |
   |--------------|-------------------------------------------------------------------|
   | `zig-*`      | build, unit tests, test discovery guard, formatting, docs         |
   | `e2e*`       | E2E suite, its linter, the test catalog check                     |
   | `manual-*`   | linting of `tests/manual/` scripts                                |
   | `fuzz-*`     | AFL++ build, fuzz binaries, corpus checks, coverage, script lint  |
   | `utility-*`  | checks on the repository's own tooling (Makefile, tools/ scripts) |
   | `lint`       | aggregate of several linters                                      |

5. No logic in recipes: variable mapping and aggregation only. Anything longer than
   one command moves to a script or to `tools/`.

Comment block template:

```make
# <one-line summary>
# Manually:  zig build -Doptimize=ReleaseSafe [-Dtarget=x86_64-linux-musl] [--summary all]
# Options:   (make vars)  TARGETS="config request"  -> forwarded as positional args
#            (direct)     any -D option, see `zig build --help`
zig-build-safe:
	zig build -Doptimize=ReleaseSafe
```

`Manually:` is required. `Options:` is required when the target reads a make
variable. Conventions 1, 2 and 4 are checked by `make utility-makefile-lint`;
the comment block and the naming part of convention 2 are review rules.

### `tools/`: checkers and linters

Every checker and linter lives here, whatever area it covers
(`check_docstrings.py`, `check_test_count.sh`, `check_test_catalog.sh`,
`check_suite_registry.sh`, and so on). A checker reads the repository and reports;
it does not change state or run a workflow. A script that *can* change state is a
workflow even when its default mode only reports: `tests/fuzz/sanitize_corpus.sh`
checks corpus filenames but renames them with `--fix`, so it stays next to the
fuzz workflow it serves. Checkers are called from make targets and are not part
of any build or test pipeline. `tests/<area>/` holds only the workflow scripts of
that area and their `lib/`.

## CI and the layers

CI calls `make` wherever the runner has it, so CI runs the same commands as the
pre-PR checklist. It calls `zig build` directly only in jobs that must run where
make is not installed (Windows) or that need per-target flags.

CI never calls a `tests/**/*.sh` script directly; it goes through make. The Zig
version comes from `minimum_zig_version` in `build.zig.zon` (read by
`mlugg/setup-zig`), so `.tool-versions` and `build.zig.zon` are the only places that
pin it.

## Case studies

### Fuzz target registry

Five fuzz/coverage target names must agree between `build.zig` (which derives the
step names `fuzz-<name>` and `coverage-<name>`, the binary names `zoqa-fuzz-<name>`
and `zoqa-cov-<name>`, and the harness paths) and the scripts (which check
user-supplied names and enumerate the full set). Three generations:

1. **Hard-coded in both places.** The lists drifted.
2. **Table in `build.zig` plus a custom step.** A custom `makeFn` step,
   `list-fuzzy-harnesses`, printed the names, and every fuzz script called
   `zig build list-fuzzy-harnesses`. One source of truth, but each script call ran
   the build configurer just to read five strings. Zig 0.17 removed custom steps
   (the configurer/maker split). Porting it as a reporter executable would compile
   and run a program on every script call to print the same five strings.
3. **Committed data file** (current): `tests/fuzz/targets.txt`, one name per
   line, blank lines and `#` comment lines ignored, file order = display order.
   `build.zig` reads the file and splits it at configure time (reading a tracked
   file is pure; only make-time execution is forbidden). The scripts read it
   directly: no `zig` call, and checking a target name works on a machine
   without Zig. `make fuzz-list` prints it for humans and agents. The
   `list-fuzzy-harnesses` custom step was deleted.

Keeping the file honest:

- **The compiler is the main check.** CI's `make fuzz-cov-build` compiles
  `cov_harness_<name>.zig` for every listed name, and every coverage harness
  imports its `fuzz_<name>.zig`. A listed name without harnesses fails CI.
- **`tools/check_fuzz_registry.sh`**, run by `make fuzz-lint`, covers what the
  compiler cannot see. A listed name without `corpus_<name>/` is an error. A
  `fuzz_*.zig` or `cov_harness_*.zig` on disk that is not listed is a warning only
  (exit 0).

Lesson: when static data must reach several layers, prefer a committed file that
each consumer parses natively over a build step that prints it. A build step is a
runtime bridge between layers; a data file needs no bridge, because every consumer
reads the same bytes.

### Entry-point granularity

Rule: commands split at file boundaries; live shared state forces a single transaction.

A pipeline stage gets its own entry point when what passes between stages is
durable files on disk. The fuzz pipeline (build → cmin → run → distill) exchanges
exactly that: binaries in `zig-out/`, corpora in `corpus_<t>/`, queues in
`out_<t>/`. No stage needs another stage to be alive: `distill.sh` can consume a
queue produced by a campaign that ended days ago, and a rebuild never touches the
corpora. So the four stages are four peer commands: `build.sh`, `cmin.sh`,
`run.sh`, `distill.sh`. Coverage follows the same shape (`build.sh --cov`, then
`run.sh --cov`).

The E2E pipeline (setup → run tests → teardown) shares live state between stages: a
running container plus seeded credentials in `/tmp/openqa_e2e_env.sh`. Stopping
between stages is either meaningless (running tests with no live seeded container)
or leaks the container (setup without teardown). So one entry point, `run.sh`, runs
setup, tests and teardown as a single transaction with trap-guaranteed cleanup.
`setup.sh`, `teardown.sh` and `tests.sh` are internal implementation details, not
commands.

## Pointers

- Commands and the pre-PR checklist: [CONTRIBUTING.md](../CONTRIBUTING.md)
- Source architecture and modules: [architecture.md](architecture.md)
- E2E workflow detail: [tests/e2e/README.md](../tests/e2e/README.md)
- Fuzz workflow detail: [tests/fuzz/README.md](../tests/fuzz/README.md)
