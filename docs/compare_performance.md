# Performance Comparison: zoqa vs openqa-cli

This document provides a detailed, balanced analysis of the performance differences
between zoqa (Zig) and openqa-cli (Perl). All zoqa figures come from a build using
Zig 0.17.1 (pinned in `.tool-versions`).

**Production-server measurements are the primary reference in this document.**
They reflect what users experience in production:
 * real network latency,
 * real server-side processing,
 * and real disk I/O.
The containerized E2E suite is valuable for isolating client-side overhead and understanding
*why* zoqa is faster, but its near-zero network latency inflates wall-clock speedup ratios
beyond what any user would see in practice.

Production `api`, `archive`, and `clone-job` numbers come from the [manual test suites](../tests/manual/)
running against a production openQA server over the network.
E2E numbers come from the automated [performance test suite](../tests/e2e/tests_perf.sh)
running inside a containerized openQA instance.

A controlled same-config A/B across the 0.15.2 → 0.17.1 transition found no measurable
wall-time or CPU regression (peak RSS up by at most ~1 MB), so the zoqa-versus-Perl ratios
below hold for the 0.17.1 build.

**How to read the metrics.** Metrics that characterize the *tools* — peak resident memory,
page-fault counts, and the zoqa:Perl ratio for those — are reported as properties of zoqa
versus openqa-cli and hold regardless of which job is used or how many bytes are transferred.
Absolute wall-clock time scales with artifact size and network conditions, so it is shown for
context but is not the headline. Differences between the two measured servers (latency,
throughput, server-side work) are legitimate and are kept visible.


## Summary table

Production-server measurements (Zig 0.17.1, two servers) are listed first; these best
reflect what users will experience in practice. Container-based E2E measurements follow
for reference. The production rows lead with the size- and job-independent tool metrics.

| | `openqa-cli` (Perl) | `zoqa` (Zig 0.17.1) |
|---|---|---|
| **Runtime dependencies** | Perl 5, ~15 CPAN modules, `curl` (clone-job) | None (static binary) |
| **Peak RSS — `api`** | ~61–63 MB | ~4–5 MB (~92% less) |
| **Peak RSS — `archive` (GB-scale)** | ~62–63 MB | ~3.4–5.2 MB (~12–18× less) |
| **Peak RSS — `clone-job` (GB-scale)** | ~53 MB | ~4–4.7 MB (~12–13× less) |
| **Minor page faults — `api`** | ~12,400 | ~700–900 (~15× fewer) |
| **Minor page faults — `clone-job`** | ~15,000–27,000 | ~730–880 (~18–30× fewer) |
| **Major page faults — `clone-job`** | 27–37 | 0–1 |
| **User CPU — `archive` (GB-scale)** | ~42–59 s | ~6.7–8.7 s (~6–7× less) |
| **Wall-time — `api` (small responses)** | ~0.5–0.9 s | ~0.19–0.22 s (~2.7–4.5× faster) |
| | | |
| **Wall-time per `api` call (E2E, container)** | ~0.5–1.3 s | ~0.01–0.09 s (12–62× faster) |
| **Peak memory (`api`, E2E)** | ~57 MB | ~0.9 MB (98% less) |
| **Wall-time `archive` (~21 MB, E2E)** | ~1.2 s | ~0.25 s (~5× faster) |
| **Peak memory (`archive`, ~21 MB, E2E)** | ~61 MB | ~1.1 MB (98% less) |

<sup>Production rows: measured against two production openQA servers over the network
(`openqa.opensuse.org` and `openqa.suse.de`), 3 runs each via the manual test suites.
Servers, job IDs, and byte totals are listed under [Measurement provenance](#measurement-provenance).</sup>


## Where the time goes: decomposing the `api` speedup

The 12–62× speedup measured in the E2E suite is real, but it reflects a
near-zero-latency environment where client-side overhead dominates. Against a
production server, the ratio compresses to ~2.7–4.5×. Both numbers trace to the same
root cause: **Perl + Mojolicious startup overhead**, not HTTP performance.

The E2E suite includes interpreter baseline measurements (PERF-B1, PERF-B2)
that quantify this directly:

| What runs | Wall time | Peak RSS | Minor faults |
|---|---|---|---|
| `perl -e '1'` (bare interpreter) | ~3–7 ms (avg 5 ms) | ~4.7 MB | 215 |
| `perl -MMojo::UserAgent -e '1'` (framework load) | ~400–1,100 ms (avg 730 ms) | ~41 MB | ~7,900 |
| `openqa-cli api …` (full request) | ~500–1,100 ms | ~57 MB | ~12,000 |
| `zoqa api …` (full request) | ~15–90 ms | ~0.9 MB | ~80 |

These are measured values from PERF-B1 and PERF-B2 in the E2E suite (5 runs each).

### Reading the numbers

1. **Bare Perl startup** (`perl -e '1'`) costs ~5 ms and ~4.7 MB, with only 215
   minor page faults. Perl's core interpreter is lean and fast. This is
   *not* where the overhead originates.

2. **Mojolicious framework load** (`perl -MMojo::UserAgent -e '1'`) costs
   ~400–1,100 ms (avg ~730 ms) and ~41 MB, generating ~7,900 minor page faults.
   Perl must locate, read, and compile the full Mojolicious dependency tree
   (UserAgent, JSON, IOLoop, Transaction, etc.) before a single line of
   application code runs. The wide range (400–1,100 ms across 5 runs on the
   same machine) reflects OS page-cache state: cold loads hit disk; warm loads
   find the `.pm` files already cached.

3. **openqa-cli full request** runs at roughly the same wall time as the bare
   Mojo load (0.5–1.1 s). The additional ~11 MB RSS and ~4,000 extra minor
   faults over PERF-B2 are the openqa-cli application modules (`OpenQA::CLI`,
   `OpenQA::Client`, etc.) loading on top of the framework. The HTTP round-trip
   itself to a local server adds negligible time and is lost in the noise.

4. **zoqa full request** does all of the above in ~15–90 ms total, with ~0.9 MB
   RSS and ~80 minor faults. There is no framework to load; the binary maps
   into memory in one shot at startup.


The "speedup" is honest but should be understood correctly: zoqa is not doing
the HTTP work 12–62× faster. The network round-trip is roughly the same for
both.
The difference is that openqa-cli pays a ~730 ms average tax on every
invocation to load Mojolicious. This cost is highly variable and unavoidable, because
it is the nature of a CPAN-based runtime.
zoqa, as a compiled static binary, simply does not have this cost.

The high variability in the Mojo load time also explains why openqa-cli timings
fluctuate significantly between runs: on a cold cache it may take 1.1 s, on a
warm one 0.4 s, a 2.7× swing with no change in workload.

For a single interactive invocation, both tools respond in under a second; the
difference is noticeable but not critical. For a CI pipeline making hundreds of
`api` calls in a loop, the ~730 ms average overhead accumulates to minutes.


## Manual API tests: production server over the network

The [manual API test suite](../tests/manual/test_api.sh) exercises zoqa and openqa-cli
against a real production openQA server over the network. Measured on two servers
(`openqa.opensuse.org` and `openqa.suse.de`), the results agree on the metrics that
characterize the tools.

### Peak RSS and page faults (size- and job-independent)

Across every normal `api` scenario on both servers, the working-set difference is stable:

| Metric | openqa-cli | zoqa | Ratio |
|---|---|---|---|
| Peak RSS (normal endpoints) | ~61–63 MB | ~4–5 MB | ~92% less |
| Minor page faults | ~12,400 | ~700–900 | ~15× fewer |
| Major page faults | 0 | 0 | — |

Perl loads the full Mojolicious stack regardless of response size, so its ~61–63 MB
footprint is constant. zoqa's ~4–5 MB is the static binary mapped once at startup. This
gap holds on both servers and for every normal endpoint, independent of which job is queried.

### Wall-clock speedup (server-dependent)

Against `openqa.opensuse.org` (3 runs each):

| Test | Endpoint | Zig avg | Perl avg | Speedup |
|---|---|---|---|---|
| T1 | `jobs/overview` | 188 ms | 535 ms | 2.8× |
| T2 | `jobs/:id` | 198 ms | 532 ms | 2.7× |
| T3 | `jobs/:id/details` (large body) | 218 ms | 838 ms | 3.8× |
| T5 | `jobs limit=5` | 210 ms | 594 ms | 2.8× |
| T6 | `--pretty jobs/:id` | 203 ms | 887 ms | 4.4× |
| T7 | `--verbose jobs/:id` | 199 ms | 893 ms | 4.5× |

T4 (`jobs?id=:id`) is excluded: the server performs a full table scan (~5 s) that dominates
both tools equally, making client-side differences unmeasurable.

The speedup band (2.7–4.5×) is reproduced on `openqa.suse.de` (2.7–3.1× across the same
scenarios). Wall-clock for a given endpoint is server-dependent: on `openqa.suse.de` the
`jobs/overview` call took ~11.7 s for *both* tools (server-side load at measurement time),
whereas on `openqa.opensuse.org` it was ~188 ms. That swings the wall-clock number for the
identical request by an order of magnitude without changing the client-side picture — the
~92% smaller working set and ~15× fewer page faults are unaffected.

### Why ~3× here vs 12–62× in E2E

The E2E suite runs against a local containerized server with sub-millisecond network
latency. There, the ~730 ms Mojolicious startup tax accounts for nearly the full wall time
of a Perl request, yielding 12–62× ratios. Over a real network, the round-trip time is a
fixed floor for both tools, compressing the ratio. The typical production speedup is
**~2.7–4.5× on wall-clock**, with the startup tax still visible but diluted by I/O wait.

### Perl timing variance

Perl's run-to-run variance is higher than Zig's. On `openqa.opensuse.org`, T3 shows
562/942/1,009 ms across 3 runs (avg 838 ms); Zig shows 214/216/223 ms (avg 218 ms). The
outlier inflates T3's 3.8× figure; the steady-state ratio is closer to 2.7–3×. The variance
reflects Mojolicious module loading interacting with OS page-cache state.


## The `archive` story: startup overhead vs architectural difference

The `archive` subcommand tells a more nuanced story than `api`, because there
are *two* distinct effects at play.

### Small jobs (~21 MB, E2E suite)

| Metric | openqa-cli | zoqa | Ratio |
|---|---|---|---|
| Wall time | ~1.2 s | ~0.25 s | ~5× faster |
| Peak RSS | ~61 MB | ~1.1 MB | 98% less |

On small downloads, most of the gap is still startup overhead. The I/O transfer
itself completes in a fraction of a second for both tools.

### Large jobs (GB-scale, production server)

The [manual archive test](../tests/manual/test_archive.sh) downloads the full
archive of a production job, including a multi-GB asset, test results, logs, and
uploaded logs. Measured on two servers; the `openqa.opensuse.org` run is the
anchor because it carries a valid raw-curl baseline and checksums that match
across all three tools.

**Anchor: `openqa.opensuse.org` (~2.4 GB archive).** A raw-curl baseline (same two
largest files, no API logic) establishes the network floor.

| Metric | openqa-cli | zoqa | curl baseline | Ratio (Perl/Zig) |
|---|---|---|---|---|
| Wall time | 2m 56s | 2m 30s | 1m 24s | ~1.2× faster |
| User CPU | 41.9 s | 6.7 s | 3.3 s | ~6.2× less |
| System CPU | 17.6 s | 8.7 s | 8.1 s | ~2× less |
| Peak RSS | 61.6 MB | 3.4 MB | 15.3 MB | ~18× less |
| Exit status | 0 | 0 | 0 | — |

Checksums (MD5) match across all three tools for both the large asset and a smaller log,
confirming identical downloads.

**Cross-server check: `openqa.suse.de` (~2.2 GB archive).** The tool-characterizing metrics
hold on the second server:

| Metric | openqa-cli | zoqa | Ratio |
|---|---|---|---|
| Wall time | 7m 15s | 4m 42s | ~1.5× faster |
| User CPU | 59.2 s | 8.7 s | ~6.8× less |
| Peak RSS | 63.3 MB | 5.2 MB | ~12× less |

(The `openqa.suse.de` curl baseline was invalid — it targeted an asset path that does not
exist for that job — so only the two-tool comparison is shown. The small-file MD5 matches
across zoqa and openqa-cli.)

On large downloads, a genuine **architectural difference** dominates:

- **zoqa** streams each HTTP response directly to disk using ~192 KB of
  stack-allocated buffers. Memory usage is constant regardless of file size.

- **openqa-cli** routes each response through Mojolicious's transaction layer,
  which buffers the body into a `/tmp` temporary file before moving it to the
  final destination. This means:
  - Every byte is written to disk twice (temp file → final path)
  - Peak disk usage is approximately double the download size
  - The Perl process retains ~62–63 MB RSS throughout (Mojolicious runtime + buffers)
  - CPU user time is ~6–7× higher due to Perl-level data copying

The curl baseline puts the wall-time result in context: the network floor is 1m 24s for the
two largest files. zoqa adds client overhead (API calls, directory creation, dozens of small
file downloads); openqa-cli adds more. The wall-time advantage varies by server (~1.2× on
`openqa.opensuse.org`, ~1.5× on `openqa.suse.de`) because network throughput is the
bottleneck. **CPU and memory** are where the architectural difference shows its full effect
and is independent of server and size: zoqa uses ~6–7× less user CPU and ~12–18× less
memory than openqa-cli, while doing strictly more work than curl.


## The `clone-job` benchmark: memory and paging, independent of payload size

The `clone-job` subcommand (`zoqa-clone-job`) provides a direct comparison against the
standalone `openqa-clone-job` Perl script. While `openqa-cli archive` downloads assets
and results for a completed job, `clone-job` queries job settings and dependency trees,
clones or links parent jobs, and downloads required asset files (such as ISOs and HDD images)
before posting new job definitions.

The [manual clone-job benchmark](../tests/manual/test_perf_clone.sh) was run on two servers
with deliberately different payloads, to show that the tool-characterizing metrics do not
depend on which job is used or how many bytes are moved:

- `openqa.opensuse.org`: 5 assets totalling ~2.38 GB (largest a 1.46 GB HDD image)
- `openqa.suse.de`: a single 743 MB ISO

### Resource metrics (`/usr/bin/time -v`, single run)

| Server | Tool | Peak RSS | User CPU | Minor faults | Major faults |
|---|---|:---:|:---:|:---:|:---:|
| opensuse.org (2.38 GB) | `zoqa-clone-job` | **4.0 MB** | 6.3 s | **817–881** | **0–1** |
| opensuse.org (2.38 GB) | `openqa-clone-job` | 53.0 MB | 5.5 s | 26,549 | 27 |
| opensuse.org (2.38 GB) | `curl` (1.46 GB asset) | 15.3 MB | 2.9 s | 1,242 | 3 |
| suse.de (743 MB) | `zoqa-clone-job` | **4.0–4.7 MB** | 2.8–3.0 s | **734–864** | **0–1** |
| suse.de (743 MB) | `openqa-clone-job` | 53.1 MB | 5.9 s | 15,385 | 37 |
| suse.de (743 MB) | `curl` (743 MB asset) | 15.3 MB | 5.0 s | 1,254 | 0 |

The payload size differs by ~3× between the two servers, yet zoqa's peak RSS stays at
~4–4.7 MB and its minor-fault count stays in the low hundreds. These are properties of the
implementation (in-process streaming, a single static binary), not of the job.

### Wall-clock (bandwidth-bound, no reliable client advantage)

Both tools are bounded by WAN bandwidth to the target server, so wall-clock does not isolate
a client-side advantage here. Across the two servers the averages sit within normal network
variation of each other:

| Server | `zoqa-clone-job` avg | `openqa-clone-job` avg | `curl` (largest asset) avg |
|---|:---:|:---:|:---:|
| opensuse.org (2.38 GB) | 137–142 s | 124 s | 72 s |
| suse.de (743 MB) | 112–122 s | 114 s | 111 s |

The distinguishing metrics are memory and paging, below.

### Analyzing the clone-job results

1. **Zero dependency on `curl` and in-process execution:**
   The reference `openqa-clone-job` does not download assets with its own HTTP client;
   it delegates asset transfers to the external `curl` command-line utility (`mirror()` in
   `lib/OpenQA/Script/CloneJob.pm`). For every asset, Perl spawns two distinct `curl` processes:
   - A `HEAD` request (`curl --head --location -w %{url_effective}`) to resolve HTTP redirects and discover the final target URL.
   - A `GET` request (`curl --continue-at - --output ...`) to resume or complete the transfer.
   This design imposes an external runtime dependency on `curl` (and system TLS/OpenSSL libraries),
   adds process fork and exec overhead twice per asset, and requires `curl` to be installed on any
   host or container running the tool.
   In contrast, `zoqa-clone-job` has zero runtime dependency on `curl`. It performs HTTP/1.1
   requests, TLS handshakes, redirect following, and ranged streaming downloads entirely
   in-process using Zig's standard library (`std.http.Client`). Each asset is downloaded
   through a single ranged `GET` that follows redirects in-memory, avoiding external processes
   and redundant handshakes.

2. **Memory footprint and paging stability (size-independent):**
   `zoqa-clone-job` operated within ~4–4.7 MB of resident memory (~12–13× lower than Perl's
   ~53 MB) and generated only ~730–880 minor page faults with 0–1 major faults — whether the
   payload was 743 MB or 2.38 GB. `openqa-clone-job` incurred ~15,000–27,000 minor faults and
   27–37 major faults from interpreter startup, symbol resolution, and subprocess management.

3. **Self-healing retries and error handling:**
   Shelling out to `curl` introduces error-handling limitations. In upstream openQA,
   `openqa-clone-job` executes `curl` without `--fail`, meaning HTTP 404 or 503
   responses exit 0 from `curl`, which can allow failed downloads to pass undetected.
   Additionally, `curl`'s `--retry` option does not retry `CURLE_PARTIAL_FILE` (error 18)
   when a TCP connection drops mid-transfer, causing Perl to fail the clone immediately.
   `zoqa-clone-job` detects truncated transfers in-process (`error.HttpTransferTruncated`)
   and performs self-healing retries with exponential backoff.

4. **Progress meter overhead:**
   Comparing `zoqa-clone-job` with and without `--show-progress` shows the terminal progress
   meter adds no meaningful cost: the delta sits within run-to-run network variation
   (−3.6% on opensuse.org, +9.4% on suse.de).


## RSS deep-dive: what the ~57–63 MB represents

Both the E2E suite and the manual API tests collect detailed process metrics via
`/usr/bin/time -v`. A typical `api` call shows:

```
                      E2E (local)           Manual (remote)
PERL peak RSS:        58,064 kB             61,596 kB
ZIG  peak RSS:           868 kB              4,044 kB
Minor faults:  PERL:  11,907       PERL:    12,429
               ZIG:       77       ZIG:        740
User time (s): PERL:    0.50       PERL:      0.30
               ZIG:     0.00       ZIG:       0.01
```

The ~12,000 minor page faults on the Perl side are the Mojolicious module pages
being demand-paged into RSS. zoqa's ~80 (E2E) to ~700–900 (production) minor faults
are the ELF loader mapping the static binary; its entire working set fits in ~0.9–5 MB.

Perl's RSS is dominated by the framework regardless of what the application
does. Whether it's a plain GET, a config-file read, a pretty-print, or an
authenticated request, the peak RSS stays at ~57–63 MB. zoqa stays at
~0.9–5 MB across all scenarios (the lower end in E2E with local loopback;
the higher end against production servers where TLS adds overhead).

For the `archive` subcommand, the pattern remains consistent at larger scale. On a ~2.4 GB
download against `openqa.opensuse.org`, openqa-cli peaks at 61.6 MB RSS while zoqa
peaks at 3.4 MB, ~18× less. Notably, zoqa uses *less* memory than raw curl
(15.3 MB) for the same data, because zoqa's streaming buffers are stack-allocated
and smaller than curl's heap allocations.


## When is this difference relevant?

| Use case | Impact |
|---|---|
| **Interactive one-off query** | Negligible difference: both respond in under a second |
| **CI pipeline with hundreds of `api` calls** | Startup overhead accumulates: ~500 ms × 200 calls = ~100 s of pure framework loading |
| **Containers / minimal images** | zoqa is a single static binary (zero deps, no curl or Perl needed); openqa-cli needs Perl + ~15 CPAN packages, and openqa-clone-job additionally requires curl |
| **Large `archive` downloads (GB-scale)** | Streaming vs. buffering: ~6–7× less user CPU, ~12–18× less memory, no temp-file doubling |
| **Large `clone-job` asset downloads (GB-scale)** | In-process streaming: ~12–13× less memory, ~18–30× fewer page faults, no per-asset curl fork overhead |
| **Memory-constrained environments** | ~1–5 MB vs ~53–61 MB baseline, relevant on small VMs or when running many parallel clients |


## About openqa-cli

`openqa-cli` is part of the [openQA project](https://github.com/os-autoinst/openQA),
actively maintained by the SUSE and openSUSE teams. The client library
(`OpenQA::Client`) dates to **2015** (over 10 years of production use), with
the CLI layer (`OpenQA::CLI`) added in **2020**.

### Code size in context

The Perl implementation is ~750 lines of application code across 9 files.
It is compact *because* Mojolicious handles HTTP, TLS, JSON, async I/O,
temporary-file management, and content negotiation on its behalf. The framework
is battle-tested and provides capabilities (WebSocket, non-blocking I/O, upload
handling) that openqa-cli uses with minimal code.

zoqa reimplements all of the HTTP, JSON, auth, config parsing, graph traversal, and I/O logic
against the Zig standard library in ~15,500 lines across 14 modules:

| Module | Lines | Purpose |
|---|---|---|
| `http_client.zig` | ~3,784 | HTTP client with retry logic, redirect handling, and streaming downloads |
| `main.zig` | ~2,954 | `zoqa` CLI entry point, argument parsing, dispatch |
| `clone_job.zig` | ~2,604 | `clone-job` dependency graph walker, BFS resolution, post body assembly |
| `clone_job_main.zig` | ~2,452 | `zoqa-clone-job` CLI entry point, asset downloader, progress meter |
| `schedule.zig` | ~762 | Schedule subcommand |
| `config.zig` | ~551 | INI config parser, credential and host resolution |
| `archive.zig` | ~516 | Archive download (streaming) |
| `cli_env.zig` | ~442 | CLI environment and argument resolution |
| `fs_utils.zig` | ~369 | Filesystem abstraction layer (live and memory-backed filesystems) |
| `arg_match.zig` | ~307 | Positional argument matcher |
| `monitor.zig` | ~270 | Monitor subcommand |
| `root.zig` | ~257 | Library root, re-exports core modules and C-ABI exports |
| `auth.zig` | ~141 | HMAC-SHA1 authentication |
| `url.zig` | ~115 | URL parser and query parameter formatting |

The difference in line count reflects zero external runtime dependencies:
every protocol feature, graph traversal algorithm, terminal progress meter,
and configuration parser is implemented directly in standard Zig, without depending
on Mojolicious, CPAN modules, or external tools such as `curl`.


## Methodology

### E2E performance tests

The [E2E performance suite](../tests/e2e/tests_perf.sh) runs inside a Podman
container with a real openQA instance. It measures:

- **Wall-clock time**: via bash `TIMEFORMAT="%R"` (3–5 runs per scenario)
- **Peak RSS**: via `/usr/bin/time -v` (`getrusage(2)` high-water mark)
- **Interpreter baselines**: `perl -e '1'` and `perl -MMojo::UserAgent -e '1'`
  to isolate framework startup cost from application work

All results are informational: no pass/fail thresholds are enforced. Timing
in a containerized environment is inherently noisy; the numbers show relative
magnitudes, not absolute benchmarks.

### Scenarios tested

| Scenario | What it exercises |
|---|---|
| Plain `api` request | Minimal path: arg parsing → HTTP GET → JSON decode → stdout |
| Config-file credentials | Adds disk read + INI parse |
| CLI-flag credentials | Exercises the argument-parser credential path |
| Pretty-print (`--pretty`) | Adds JSON re-formatting |
| Archive baseline (dummy job) | Fixed overhead: parsing, initial API call, dir creation |
| Archive with asset-size-limit | Isolates overhead by skipping large assets |
| Archive rich job (~21 MB) | Real I/O throughput and memory pressure |
| Monitor (5 completed jobs) | Per-job API polling overhead |

### Large archive benchmark

The [manual archive test](../tests/manual/test_archive.sh) downloads the full
archive of a production job (GB-scale, including a large asset) from a production
openQA server. It runs zoqa, openqa-cli, and a raw-curl baseline sequentially,
collecting `/usr/bin/time -v` metrics and MD5 checksums for each. These numbers
are not part of the automated E2E suite because the download takes minutes per
tool and requires significant disk space.

### Large clone-job asset benchmark

The [manual clone-job test](../tests/manual/test_perf_clone.sh) downloads the
assets required for a production job with `--skip-deps`. It runs `zoqa-clone-job`
(with and without `--show-progress`), `openqa-clone-job`, and a `curl` baseline
sequentially, recording wall-clock time, process resource metrics via
`/usr/bin/time -v`, and file integrity checksums.

### Manual API tests

The [manual API test suite](../tests/manual/test_api.sh) runs 7 `api`
scenarios against a production openQA server over the network, with 3 timing
runs each and per-scenario RSS measurement. It verifies:

- Exit codes (both tools exit 0)
- JSON validity of both outputs
- Semantic field checks on zoqa output (e.g. `.job.id` matches expected value)
- Wall-clock timing via bash `TIMEFORMAT="%R"` (3 runs)
- Peak RSS and process metrics via `/usr/bin/time -v`

All requests are read-only GETs. The test requires `openqa-cli`, `python3`,
and network access to the target server. See [`tests/manual/lib.sh`](../tests/manual/lib.sh)
for shared helpers and configuration.

### Manual schedule/monitor tests

The [manual schedule/monitor test](../tests/manual/test_schedule_monitor.sh)
exercises both subcommands against a production server, verifying correctness
(exit codes, stdout format, job URLs) and collecting timing and RSS metrics.

The schedule and monitor wall-clock timings are **not reported in this
document** because server-side job execution time (~90 s per job) dominates
the measurement, making client-side differences unmeasurable. The only
server-independent metric is Phase 2b (monitoring already-terminal jobs),
which isolates pure client overhead: a single GET to
`experimental/jobs/{id}/status`, JSON parse, and exit. The results (188 ms
vs 1,270 ms, 6.8× speedup; 5.3 MB vs 61.7 MB RSS, 91% less) confirm the
same Mojolicious startup-tax pattern documented in the `api` section above
and add no new insight.

### Measurement provenance

All production figures in this document were captured on 5–6 December 2026 from
ReleaseSafe builds of zoqa 0.17.1 (`make zig-build-safe`), against two production
servers:

| Server | Job | Payload | Suites |
|---|---|---|---|
| `openqa.opensuse.org` | 6387712 (opensuse-Tumbleweed-DVD) | ~2.4 GB archive; ~2.38 GB clone (5 assets, largest 1.46 GB) | api, archive, clone-job |
| `openqa.suse.de` | (internal job) | ~2.2 GB archive; 743 MB ISO clone | api, archive, clone-job |

Each timing scenario ran 3 times; archive and clone resource metrics are single
`/usr/bin/time -v` runs. The same Perl `openqa-cli` binary was used on both servers,
so any session-to-session drift affects both tools equally and does not move the
zoqa:Perl ratios. The container-based E2E figures characterize client-side startup
overhead, which is version-stable, and are shown for reference rather than as a
0.17.1-specific measurement.
