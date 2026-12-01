# Deviations from the Perl reference (`openqa-cli` / `openqa-clone-job`)

This document catalogs every known behavioral difference between the Zig
implementation (`zoqa` / `zoqa-clone-job`) and the upstream Perl reference
clients (`openqa-cli` / `openqa-clone-job`).

It was compiled by grepping the functional spec (`SPEC.md`), the code comments in
`src/`, and the end-to-end suite in `tests/e2e/`. Each entry cites its
authoritative source so it can be re-verified.

**Guiding principle** ([[feedback_perl_parity_scope]]): the upstream Perl client
is the behavioral oracle for *user-visible behavior only*; internal
architecture is free to improve. The deviations below fall into two buckets:

- **Deliberate deviation**: an intentional, documented, and tested departure,
  usually because the Perl behavior is a bug or a footgun.
- **Accepted / cosmetic**: output-format differences that are structurally
  equivalent and not necessary to match byte-for-byte.

---

## Host / URL resolution

| Area | Perl | Zig | Type | Source |
|------|------|-----|------|--------|
| `zoqa api` host resolution | bare hostname → `https://` | same, but **`localhost` is special-cased to `http://`** for `zoqa-clone-job` (`Client.pm:url_from_host`) | Parity (matches Perl) | SPEC §2.1, §18.2 |
| `--osd` alias | - | uses plain `http://` (not `https://`); credentials travel in cleartext (internal SUSE infra) | Deliberate | SPEC §2.1 (line 53) |
| clone-job `--host` rules | `Client.pm:url_from_host`: `://` or `/` → as-is; `localhost` → `http://`; else `https://` | matches Perl, but **differs from `zoqa api`'s own §2.1 rules** | Parity (differs across binaries) | SPEC §18.2 |

`clone_job_main.zig:157`: URL JOBREF gets `http://` prepended when it has no
scheme, matching Perl.

---

## `zoqa api` (vs `openqa-cli api`)

### Body on a bodiless method: **deliberate deviation**
- **Perl:** silently sends a body on a `GET` (e.g. `--data-file` without `-X POST`); the server ignores it and Perl exits `0`.
- **Zig:** rejects the request up front with `error.BodyOnBodilessMethod`, non-zero exit, stderr message: `Error: a request body was provided for GET, which does not allow a body (use -X POST/PUT/PATCH)`.
- **Why:** Perl's behavior is a footgun (silently discarded body ≈ a forgotten `-X POST`), and Zig's `std.http.Client` would otherwise *assert*/panic (SIGABRT / exit 134) when sending a body on GET. The guard runs once before the retry loop.
- **Source:** `src/http_client.zig:259`; e2e ROB-8 (`tests_robustness.sh:200`).

### `--data-file` / stdin size cap: **deliberate deviation**
- **Perl:** no size limit; reads the whole file regardless of size.
- **Zig:** hard **10 MiB cap**; an oversized file is rejected with a non-zero exit before the request is built (memory-safety bound: body read into a single allocation).
- **Source:** e2e ROB-7 (`tests_robustness.sh:168`); TEST_CATALOG ROB-7.

### `-X form`: flat-object-only, **stricter than Perl**
- **Perl:** silently passes nested values to Mojolicious, producing undefined/garbled output.
- **Zig:** only flat JSON objects (string/number/bool/null values) are accepted; nested objects/arrays are rejected with `error.FormUnsupportedValueType`.

### `--retries` flag spelling & default
- **`zoqa api`:** `--retries` (plural, `-r`, default `0`), inherited from `openqa-cli api`.
- **`zoqa-clone-job`:** `--retry` (singular, no short form, default `5`), inherited from `openqa-clone-job`. See `zoqa-clone-job` section below.
- Both spellings match upstream verbatim; the cross-binary difference is deliberate, not a typo.

### `--param-file` trailing-newline handling (cosmetic)
- **Perl:** `path->slurp` retains the trailing newline in the file value.
- **Zig:** `trimRight` strips it.
- e2e COR-40 sidesteps this by writing files without a trailing newline.
- **Source:** `tests_core.sh:147`.

---

## Output formatting (mostly accepted / cosmetic)

| Area | Perl | Zig | Type | Source |
|------|------|-----|------|--------|
| `testresults/details-*.json` | `Cpanel::JSON::XS` with `->canonical` (sorted keys) + `->escape_slash` (`/`→`\/`) | `std.json.Stringify` defaults: minified, insertion-order keys, no slash escaping | Accepted (structurally equal per `jq`) | SPEC §13 (lines 561–568) |
| Pagination `Link:` lines | wrapped in ANSI color codes (`\e[32m…\e[0m`) | plain text | Accepted (tests strip ANSI) | `tests_data.sh:39` |
| `--pretty` on empty result | prints `"[\n]\n"` | prints `"[]\n"` | Accepted (no pattern asserted) | `tests_output.sh:83` |
| Archive progress output | progress via `print` to stdout | stdout (TODO: consider stderr for pipe-cleanliness) | Open / under review | SPEC §13.8 (lines 610–618) |

---

## `zoqa-clone-job` (vs `openqa-clone-job`)

### Error stream routing: bare integer JOBREF without `--from`
- **Perl:** calls `pod2usage(1)`; per `Pod::Usage` convention `exitval < 2` → **stdout** (a quirk).
- **Zig:** always writes error messages to **stderr** (idiomatic POSIX).
- Exit code is non-zero for both.
- **Source:** e2e CLO-11 (`tests_clone_smoke.sh:72`); TEST_CATALOG CLO-11.

### Retry semantics: `--retry` applied uniformly
- **`zoqa api`:** retries default to `0`, apply to `api` calls only.
- **`zoqa-clone-job`:** `--retry` (default `5`) applies uniformly to **all** HTTP operations: BFS GETs, POST to destination, and asset downloads. `OPENQA_CLI_RETRIES` fallback is bypassed. Exponential backoff (base 3 s, factor 2 → 3 s, 6 s, 12 s, 24 s, 48 s) is the effective default, matching Perl's `OPENQA_CLI_RETRY_FACTOR //= 2`.
- **Source:** e2e CLO-84…CLO-89.

### Exit code on download failure: **deliberate deviation**
- **Perl:** invokes `curl` without `--fail`, so curl exits `0` on 404/503; the `mirror()` error check is a no-op. **The process exits `0` even when every asset download failed** (upstream bug).
- **Zig:** exits `1` immediately on HTTP 404 (no retry), exits `1` after exhausting `--retry` on transient errors, and only exits `0` if all assets downloaded (or were skipped via `--ignore-missing-assets`).
- **Source:** e2e CLO-86 (404), CLO-88 (`--retry 0`), GAT-26; the suite explicitly accepts Perl's buggy exit-0 without failing (`tests_clone_single.sh:1129`); TEST_CATALOG CLO-86/CLO-88/GAT-26.

### HTML/bot-challenge page on asset download: **deliberate deviation**
- **Perl:** saves the HTML challenge page as the asset file and exits `0` (footgun: leaves corrupt/invalid asset files on disk).
- **Zig:** detects `text/html` on a `.ok` asset response, rejects it as a permanent terminal error (`error.UnexpectedHtmlResponse`), makes no retries, deletes any partial file, and exits `1` with a clear diagnostic message: `Error: asset download failed for '<name>': server returned an HTML page instead of the asset (bot challenge?)`.
- **Exception:** assets explicitly named `*.htm` or `*.html` (case-insensitive) are exempted from HTML rejection so legitimate HTML assets are not blocked (GAT-42). Note that for an `.htm`/`.html` asset, a bot challenge page is saved silently (known gap tracked by GAT-43).
- **Source:** e2e GAT-22, GAT-41, GAT-42, GAT-43; SPEC §18.18.5; TEST_CATALOG GAT-22/GAT-41.

### `Retry-After` cap: **deliberate deviation**
- **Perl:** honors any `Retry-After` header value verbatim, uncapped.
- **Zig:** clamps a parsed, server-supplied integer `Retry-After` value to `RETRY_AFTER_CAP_S = 60` seconds (rationale: UX: an unbounded header value would hang the CLI indefinitely; capping at 60s ensures zoqa retries safely). Unparsable or non-integer values (such as HTTP dates) are ignored and fall back to computed exponential backoff.
- **Source:** unit tests (`retryDelayNs` override cap).

### Mid-transfer TCP drop / short-read validation: **deliberate deviation**
- **Perl:** on a length-bearing TCP drop, curl detects `CURLE_PARTIAL_FILE` (18) but **does not retry** it (curl's `--retry` excludes error 18), so the clone fails immediately even when retries are configured. On a *length-less* response it interprets the reset as clean EOF, exits `0`, and leaves a corrupt truncated file.
- **Zig:** strictly compares bytes-streamed against `Content-Length`; a short read raises `error.HttpTransferTruncated`, treated as a **transient** error → exponential-backoff retry up to the limit. Partial files are deleted between attempts (no concatenation). Net effect: **Zig self-heals and completes where Perl fails.** (Length-less responses currently still mirror curl's silent truncation: Gap 8b.)
- **Source:** e2e CLO-98 (Perl fails), CLO-99 (Zig); `tests_clone_single.sh:1426`.

### UEFI vars asset on skipped parents: **deliberate deviation**
- **Perl:** with `--skip-deps`, parent details aren't fetched, so its filter concludes no parent publishes the `UEFI_PFLASH_VARS` asset and **skips downloading it** → the cloned child lands in a broken, unrunnable state (asset missing, parent not regenerated).
- **Zig:** if a `UEFI_PFLASH_VARS` asset is requested and parent enqueuing was skipped (via `--skip-deps`/`--skip-chained-deps`) while parent deps exist, Zig **downloads** the asset from the source, keeping the cloned child runnable.
- **Source:** e2e CLO-110 (`tests_clone_uefi.sh`), CLO-112.

### Error exit codes collapsed to `1`: **deliberate deviation (Gap 7)**
- **Perl:** unhandled errors, invalid arguments, or `die` (e.g. from `Getopt::Long` / `pod2usage`) yield exit `255`.
- **Zig (clone-job Tier A):** all error conditions (including argument parsing and job-ref resolution errors) collapse to `1`. Perl's `255` is not modelled per spec.
- **Verification:** verified side-by-side via E2E tests `CLO-105` to `CLO-108`.
- **Source:** `tests/e2e/tests_clone_single.sh` (line 1747).

### Reserved flags accepted but inert
- `--check-repos` is parsed by `parseCloneArgs` but currently has **no behavioral effect** (reserved for upstream parity).

### `--show-progress`: native meter instead of curl's
- **Perl:** delegates to curl's built-in progress meter by toggling `--no-progress-meter` on/off.
- **Zig:** renders a native single-line meter on stderr: `Downloading {basename}: {pct}% ({done} / {total})`, redrawn with `\r` and space-padded to erase ghost characters. Zero ANSI escapes. On completion or failure, a terminating `\n` separates transfers. On a 416 skip, prints `{basename}: already complete, skipped\n`.
- The on/off semantics are identical: no flag = silent, flag = meter on stderr.
- **Source:** E2E tests CLO-121..125.

### Existing-asset probe order: **deliberate deviation**
- **Perl:** uses `curl -C -` (resume mode), which opens the destination file for
  writing *before* querying the server. If the file is already complete, the
  server returns HTTP 416 and curl closes the file untouched. However, the
  upfront open-for-write fails on certain container overlay filesystems
  (observed with curl 8.21.0 on overlayfs: `CURLE_WRITE_ERROR` exit 23,
  even as root on a `-rw-rw-rw-` file).
- **Zig:** reverses the order: `stat()` reads the local file size (read-only),
  then a ranged HTTP GET asks the server whether the file is complete (416 →
  already complete). Only if a write is actually needed does Zig open the file.
  For already-complete assets, no write occurs at all.
- **Net effect:** Zig is immune to the overlayfs open-for-write failure that
  affects Perl/curl in same-host clone scenarios (`--from` and default `--dir`
  targeting the same factory path).
- **Source:** `src/http_client.zig` (`isRemoteComplete`, `openQADownloadToFile`);
  e2e CLO-75 (`tests_clone_single.sh`).

### Asset download request count: same total, different composition (accepted)
- **Perl:** issues **two** HTTP requests per asset: a `HEAD`
  (`curl --head --location -w %{url_effective}`, `_resolve_redirection`,
  CloneJob.pm:196-198) to resolve the final URL after following redirects,
  and a `GET` (`curl --continue-at -`, `mirror()`, CloneJob.pm:201-204)
  to download the body. The HEAD is a plumbing necessity of Perl's
  shell-out-to-curl architecture: it needs the final URL as a string to
  compose the second curl command line. Both requests carry auth headers
  and are subject to `--retry`.
- **Zig:** also issues **two** requests per asset, composed differently:
  `GET /api/v1/assets/{type}/{name}` to learn the expected size, then the
  asset `GET` (redirects followed in-process, so no separate HEAD). The
  metadata call feeds the strict truncation checks on responses that carry
  no `Content-Length`; without it a length-less transfer could only be
  trusted blindly. If the metadata call fails, the clone aborts unless
  `--ignore-missing-assets` or `ZOQA_ALLOW_LENGTHLESS` is set.
- **Net effect:** the same number of requests per asset as Perl, and a
  byte-identical file (same MD5). `GAT-26` shows 1 vs 2 because it counts
  hits on the `/tests/.../asset` route only, not total requests.
- **Under review:** whether the metadata call stays unconditional, becomes
  conditional, or is dropped is an open design question. The request count
  above is what ships today.
- **Source:** `src/clone_job_main.zig` (`fetchAssetSize`, `downloadAssets`);
  `CloneJob.pm:196-204`; e2e GAT-26 (`tests_gatekeeper.sh`).

### Redirect signing: HMAC per hop, credentials kept on the same origin only
- **Perl:** resolves the final URL with `curl --head --location`, then calls
  `_auth_args` again on the **resolved** URL, so the GET is signed for
  `/assets/...`. It follows at most 3 redirects (`max_redirects(3)`,
  CloneJob.pm:286,301). The resolved URL is signed with the `--from` host's
  credentials, even when it is on another host.
- **Zig:** `execute()` and `executeStream()` disable `std.http.Client`'s own
  redirect handling (it re-sends the first hop's `X-API-Hash`). They follow at
  most 3 redirects (301/302/303/307/308) themselves and sign each hop for its
  own path and query. When a hop goes to another scheme, host or port, the
  auth headers are dropped for the rest of the chain. A 303, or a 301/302 that
  answers a POST, becomes a bodiless GET. Redirect errors
  (`TooManyHttpRedirects`, missing or invalid `Location`) are not retried.
- **Net effect:** same result as Perl for openQA's same-host
  `/tests/<id>/asset/...` → `/assets/...` redirect, also when the server sets
  `[auth] require_for_assets = 1` (OSD). Before this fix Zig got 403 there.
  Zig never sends the API key to another host (deliberate deviation).
- **Source:** `src/http_client.zig` (`RedirectState`); e2e AUT-8
  (`tests_auth.sh`), GAT-20 (`tests_gatekeeper.sh`), and all faultproxy asset
  tests (the proxy now passes 3xx responses to the client).

### Omission of deprecated `--skip-checks` option
- **Perl:** `openqa-clone-job` accepts `--skip-checks`, but marks it as a deprecated no-op in `--help` ("Deprecated option. The logic was inverted, so currently the check is skipped by default. If you were using it, just remove it and the behavior will remain the same.").
- **Zig:** `zoqa-clone-job` omits `--skip-checks` entirely; passing `--skip-checks` produces an `Unknown flag: --skip-checks` error (exit 1). Users are expected to follow upstream's advice and remove `--skip-checks`.
- **Source:** `openqa-clone-job --help`.

## `schedule` (vs `openqa-cli schedule`)

### `failed_job_info` field name: **deliberate deviation (improvement)**
- **Perl:** `_error_from_json` inspects only `results.failed`, so it **silently misses async-side scheduler errors** and reports success when the server reported partial/total failure.
- **Zig:** `schedule --monitor` inspects, in order: `results.failed_job_info`, then `results.failed`, then `results.error` / top-level `error`. Non-empty → joined messages to stderr, exit `1`. Catches an error class Perl misses.

### Empty-result rule (resolves `ISSUE_SCHEDULA_DIVERGED`)
- When the sync response has `count:0`, empty `ids`, empty/absent `failed`, and no `error`, the command exits `0`, matching Perl's `_create_jobs`/`_error_from_json` returning undef. The Zig code distinguishes sync-empty-ids (key present, exit 0) from async (key absent → `scheduled_product_id`).
- **Source:** `src/schedule.zig:163–170`; `tests_schedule.sh` DIVERGED-gated cases.

### `--retries` accepted by `schedule`
- **Perl:** `schedule` does not accept `--retries` → unknown option → exit `255`.
- **Zig:** accepts `--retries` as a global flag (→ server rejects the bogus payload → exit `1`).
- **Source:** `tests_schedule.sh:1007` (SCH-RK-3).

## `monitor` (vs `openqa-cli monitor`)

### Missing / invalid JOB_ID validation
- **Perl:** performs no upfront validation; `monitor` with no JOB_ID (or a non-numeric one) exits `0`.
- **Zig:** validates the argument and exits `255`.
- **Source:** `tests_monitor.sh:29` (MON-1/MON-2), `:42` (MON-3/MON-4); TEST_CATALOG MON-1.


## `archive` (vs `openqa-cli archive`)

### Exit-0-on-partial-failure (under review)
- **Perl:** `archive.pm:command()` unconditionally returns `0` after `run(...)`; per-file errors are printed but never propagated. Only the initial job-details fetch and fatal I/O errors produce non-zero.
- **Zig:** currently mirrors this (file-level errors like 404/timeout/size-skip don't change the exit code). Flagged as a TODO to research whether Perl's behavior is intentional.

### JSON slash-escaping in archived details
- Same as the `testresults/details-*.json` entry in the Output formatting section: Perl's `Mojo::JSON` escapes `/` as `\/`; Zig does not.
- **Source:** `tests_archive.sh:547`.

## Notes on scope

- E2E tests under `tests_clone_maxdepth.sh`, `tests_clone_smoke.sh`,
  `tests_clone_topology.sh`, and `tests_clone_single.sh` run every scenario as a
  **PERL-vs-ZIG comparison against the same input**, using upstream
  `openqa-clone-job` as the behavioral oracle. Only the entries above are known
  *intended* deviations; everything else is expected to match.
- The default `--max-depth` is `1` for both Perl and Zig
  (`tests_clone_maxdepth.sh:22`).
