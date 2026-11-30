const std = @import("std");

/// One fuzz/coverage target. This table is the single source of truth for
/// the target names; shell scripts discover them via `zig build list-fuzzy-harnesses`.
///
/// All paths are derived by convention from `name`:
///   fuzz harness      tests/fuzz/fuzz_<name>.zig
///   coverage harness  tests/fuzz/cov_harness_<name>.zig
///   fuzz binary       zoqa-fuzz-<name>
///   coverage binary   zoqa-cov-<name>
///   corpus directory  tests/fuzz/corpus_<name>/  (used by scripts only)
const FuzzTarget = struct {
    name: []const u8,
    /// The request harnesses import src/main.zig as the "main" module.
    needs_main: bool = false,
};

const fuzz_targets = [_]FuzzTarget{
    .{ .name = "config" },
    .{ .name = "request", .needs_main = true },
    .{ .name = "execute" },
    .{ .name = "schedule" },
    .{ .name = "clone_job" },
};

/// Registers the `list-fuzzy-harnesses` step, which prints every target name, one
/// per line, to stdout. Registered unconditionally (no -Dfuzz/-Dcoverage,
/// no external tools required) so scripts can read the target list cheaply
/// at any time.
fn registerListTargetsStep(b: *std.Build) void {
    const Tls = @TypeOf(b.install_tls);
    const tls = b.allocator.create(Tls) catch @panic("OOM");
    tls.* = .{
        .step = .init(.{
            .id = .custom,
            .name = "list-fuzzy-harnesses",
            .owner = b,
            .makeFn = listTargetsMake,
        }),
        .description = b.dupe("Print the fuzz/coverage target names, one per line"),
    };
    b.top_level_steps.put(b.allocator, "list-fuzzy-harnesses", tls) catch @panic("OOM");
}

fn listTargetsMake(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
    _ = step;
    _ = options;
    var buf: [1024]u8 = undefined;
    var stdout = std.fs.File.stdout().writer(&buf);
    for (fuzz_targets) |t| {
        try stdout.interface.print("{s}\n", .{t.name});
    }
    try stdout.interface.flush();
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols from the binary");

    // Library module exposed to consumers of this package.
    // Note: Zig uses a root source file approach. Only files that are explicitly
    // @import'ed from src/root.zig (or its imported files) will be part of the library.
    const lib_mod = b.addModule("zoqa", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });

    // Shared argument-parsing module: CLI-only utilities shared between
    // executables (matchBool, matchValue, tryCommonFlag). Intentionally kept
    // out of root.zig to maintain library UX-agnosticism.
    const arg_match_mod = b.createModule(.{
        .root_source_file = b.path("src/arg_match.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Shared CLI runtime-input resolution module: orchestrates the
    // credential priority chain (CLI > env > config) and env-var parsing for
    // retry/timeout knobs. Uses std.process; NOT part of the library.
    const cli_env_mod = b.createModule(.{
        .root_source_file = b.path("src/cli_env.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zoqa", .module = lib_mod },
        },
    });

    // Executable
    // Similarly, only files @import'ed from src/main.zig will be part of the executable.
    // The executable also imports the library module below so it can use its public API.
    const exe = b.addExecutable(.{
        .name = "zoqa",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "zoqa", .module = lib_mod },
                .{ .name = "arg_match", .module = arg_match_mod },
                .{ .name = "cli_env", .module = cli_env_mod },
            },
        }),
    });

    b.installArtifact(exe);

    // Second executable: zoqa-clone-job
    const clone_exe = b.addExecutable(.{
        .name = "zoqa-clone-job",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/clone_job_main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{
                .{ .name = "zoqa", .module = lib_mod },
                .{ .name = "arg_match", .module = arg_match_mod },
                .{ .name = "cli_env", .module = cli_env_mod },
            },
        }),
    });
    b.installArtifact(clone_exe);

    // Run step
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // Tests
    const lib_tests = b.addTest(.{
        .root_module = lib_mod,
    });
    const run_lib_tests = b.addRunArtifact(lib_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const clone_exe_tests = b.addTest(.{
        .root_module = clone_exe.root_module,
    });
    const run_clone_exe_tests = b.addRunArtifact(clone_exe_tests);

    const arg_match_tests = b.addTest(.{
        .root_module = arg_match_mod,
    });
    const run_arg_match_tests = b.addRunArtifact(arg_match_tests);

    const cli_env_tests = b.addTest(.{
        .root_module = cli_env_mod,
    });
    const run_cli_env_tests = b.addRunArtifact(cli_env_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_lib_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_clone_exe_tests.step);
    test_step.dependOn(&run_arg_match_tests.step);
    test_step.dependOn(&run_cli_env_tests.step);

    // Documentation generation step (on-demand: `zig build docs`)
    const docs_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const docs_lib = b.addLibrary(.{
        .name = "zoqa",
        .root_module = docs_mod,
        .linkage = .static,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate API documentation (output: zig-out/docs/)");
    docs_step.dependOn(&install_docs.step);

    // Target registry: always available, no dependencies required.
    registerListTargetsStep(b);

    if (b.option(bool, "fuzz", "enable building tooling for fuzz testing") orelse false) {
        const pcguard = b.option(bool, "fuzz_pcguard", "use Zig trace-pc-guard instrumentation instead of afl-cc bitcode passes (no LLVM version match required)") orelse false;
        const cmplog = b.option(bool, "fuzz_cmplog", "also build -cmplog variants (requires -Dfuzz_pcguard)") orelse false;
        setupFuzzing(b, target, optimize, pcguard, cmplog and pcguard);
    }

    if (b.option(bool, "coverage", "enable kcov coverage targets") orelse false) {
        setupCoverage(b, target, optimize);
    }
}

fn addFuzzBinary(
    b: *std.Build,
    afl: anytype,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    pcguard: bool,
    cmplog: bool,
    afl_dir: []const u8,
    name: []const u8,
    src: []const u8,
    imports: []const std.Build.Module.Import,
) []*std.Build.Step {
    if (pcguard) {
        return addFuzzBinaryPcGuard(b, target, afl_dir, name, src, imports, cmplog);
    } else {
        return addFuzzBinaryBitcode(b, afl, target, optimize, name, src, imports);
    }
}

/// Original path: Zig emits LLVM bitcode, afl-cc (system AFL++) reads it,
/// applies its instrumentation passes, and produces the final binary.
/// Requires afl-cc's LLVM major version to match Zig's bundled LLVM.
fn addFuzzBinaryBitcode(
    b: *std.Build,
    afl: anytype,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    src: []const u8,
    imports: []const std.Build.Module.Import,
) []*std.Build.Step {
    const obj = b.addObject(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = target,
            .optimize = .Debug,
            .fuzz = true,
            .imports = imports,
        }),
    });
    obj.root_module.stack_check = false;
    obj.root_module.link_libc = true;

    // use_system_afl = true: afl_kit will call whichever afl-cc is on PATH.
    // Add vendor/aflplusplus to PATH before invoking `zig build -Dfuzz`, e.g.:
    //   PATH=$PWD/vendor/aflplusplus:$PATH zig build -Dfuzz
    // Pass -lm explicitly: afl-cc links with clang against system libs, and
    // std.math.pow(f64, ...) pulls in log/exp from libm at link time.
    //
    // WARNING: This path hands Zig's LLVM bitcode to afl-cc. If afl-cc was
    // built against a different LLVM major version than Zig bundles, the
    // bitcode can be silently miscompiled (see conductor/plan-fuzz-llvm-bitcode-mismatch.md).
    // Use -Dfuzz_pcguard to avoid this entirely.
    //
    // addInstrumentedExe only returns null in the build-AFL++-from-source
    // branch (use_system_afl = false); with the system AFL++ on PATH it
    // always produces a binary.
    const installs = b.allocator.alloc(*std.Build.Step, 1) catch @panic("OOM");
    if (afl.addInstrumentedExe(b, target, optimize, null, true, obj, &.{"-lm"})) |afl_exe| {
        installs[0] = &b.addInstallFile(afl_exe, name).step;
        return installs[0..1];
    }
    return installs[0..0];
}

/// Option T path: Zig's own LLVM compiles AND instruments (trace-pc-guard).
/// Links AFL++'s C runtime object directly. No second LLVM reads the bitcode,
/// so no version match is required.
fn addFuzzBinaryPcGuard(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    afl_dir: []const u8,
    name: []const u8,
    src: []const u8,
    imports: []const std.Build.Module.Import,
    cmplog: bool,
) []*std.Build.Step {
    const installs = b.allocator.alloc(*std.Build.Step, 2) catch @panic("OOM");
    var count: usize = 0;

    // afl.c comes from the afl_kit Zig package (fixed in cache);
    // afl-compiler-rt.o comes from the AFL++ build (configurable via AFL_DIR).
    const afl_kit_dep = b.lazyDependency("afl_kit", .{}) orelse @panic("afl_kit not available");
    const afl_c_lazy = afl_kit_dep.path("afl.c");

    const rt_obj_sub = b.fmt("{s}/afl-compiler-rt.o", .{afl_dir});
    const rt_obj_lazy = std.Build.LazyPath{ .src_path = .{ .owner = b, .sub_path = rt_obj_sub } };

    const main_obj = b.addObject(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(src),
            .target = target,
            .optimize = .ReleaseSafe,
            .fuzz = false,
            .imports = imports,
        }),
    });
    main_obj.use_llvm = true;
    main_obj.root_module.stack_check = false;
    main_obj.root_module.link_libc = true;
    main_obj.sanitize_coverage_trace_pc_guard = true;

    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
        }),
    });
    exe.addObject(main_obj);
    exe.addCSourceFile(.{
        .file = afl_c_lazy,
        .flags = &.{},
    });
    exe.addObjectFile(rt_obj_lazy);
    exe.linkLibC();
    exe.linkSystemLibrary("m");
    exe.linkSystemLibrary("dl");
    const install = b.addInstallFile(exe.getEmittedBin(), name);
    installs[count] = &install.step;
    count += 1;

    if (cmplog) {
        const cmp_name = b.fmt("{s}-cmplog", .{name});
        const cmp_obj = b.addObject(.{
            .name = cmp_name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .optimize = .Debug,
                .fuzz = true,
                .imports = imports,
            }),
        });
        cmp_obj.use_llvm = true;
        cmp_obj.root_module.stack_check = false;
        cmp_obj.root_module.link_libc = true;
        cmp_obj.sanitize_coverage_trace_pc_guard = true;

        const cmp_exe = b.addExecutable(.{
            .name = cmp_name,
            .root_module = b.createModule(.{
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
            }),
        });
        cmp_exe.addObject(cmp_obj);
        cmp_exe.addCSourceFile(.{
            .file = afl_c_lazy,
            .flags = &.{},
        });
        cmp_exe.addObjectFile(rt_obj_lazy);
        cmp_exe.linkLibC();
        cmp_exe.linkSystemLibrary("m");
        cmp_exe.linkSystemLibrary("dl");
        const cmp_install = b.addInstallFile(cmp_exe.getEmittedBin(), cmp_name);
        installs[count] = &cmp_install.step;
        count += 1;
    }
    return installs[0..count];
}

fn setupFuzzing(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    pcguard: bool,
    cmplog: bool,
) void {
    const afl = b.lazyImport(@This(), "afl_kit") orelse return;
    // Path to AFL++ source tree (for afl.c + afl-compiler-rt.o). Overridable
    // via -Dfuzz_afl_dir=<path>, mirroring the AFL_DIR env var in build.sh.
    const afl_dir = b.option([]const u8, "fuzz_afl_dir", "path to AFL++ source tree (default: vendor/aflplusplus)") orelse "vendor/aflplusplus";

    const lib_mod = b.modules.get("zoqa").?;

    // Build a module for src/main.zig so fuzz_request can import it as "main".
    // It depends on the library module for config/http_client access.
    // Uses the requested build target (not the native one) so cross builds
    // stay consistent with the harness objects.
    const arg_match_mod = b.createModule(.{
        .root_source_file = b.path("src/arg_match.zig"),
        .target = target,
        .optimize = .Debug,
    });
    const cli_env_mod = b.createModule(.{
        .root_source_file = b.path("src/cli_env.zig"),
        .target = target,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "zoqa", .module = lib_mod },
        },
    });
    const main_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = .Debug,
        .imports = &.{
            .{ .name = "zoqa", .module = lib_mod },
            .{ .name = "arg_match", .module = arg_match_mod },
            .{ .name = "cli_env", .module = cli_env_mod },
        },
    });

    // What each target exercises (see tests/fuzz/README.md):
    //   config    - INI parser + resolveHost (all 7 branches)
    //   request   - CLI arg parser + buildRequest + parseLinkHeader + JSON
    //   execute   - full execute pipeline: auth + retry + gzip + openQAReq
    //   schedule  - runSchedule sync + async paths and runMonitor
    //   clone_job - clone-job dependency graph algorithm
    for (fuzz_targets) |t| {
        const name = b.fmt("zoqa-fuzz-{s}", .{t.name});
        const src = b.fmt("tests/fuzz/fuzz_{s}.zig", .{t.name});
        const imports = if (t.needs_main)
            &[_]std.Build.Module.Import{
                .{ .name = "main", .module = main_mod },
                .{ .name = "zoqa", .module = lib_mod },
            }
        else
            &[_]std.Build.Module.Import{
                .{ .name = "zoqa", .module = lib_mod },
            };
        const installs = addFuzzBinary(b, afl, target, optimize, pcguard, cmplog, afl_dir, name, src, imports);
        // Per-target step: `zig build -Dfuzz fuzz-<name>` builds and
        // installs a single binary (base + -cmplog for pcguard). The
        // default install step keeps building all of them, so a bare
        // `zig build -Dfuzz` is unchanged.
        const step = b.step(b.fmt("fuzz-{s}", .{t.name}), b.fmt("Build and install zoqa-fuzz-{s}", .{t.name}));
        for (installs) |install_step| {
            step.dependOn(install_step);
            b.getInstallStep().dependOn(install_step);
        }
    }
}

// ---------------------------------------------------------------------------
// kcov coverage targets
// ---------------------------------------------------------------------------
//
// Builds non-instrumented executables from the coverage harnesses and
// installs them as zig-out/zoqa-cov-<name>. Running kcov over the corpora
// is done by tests/fuzz/run.sh --cov (one kcov invocation per target, the
// harness reads the whole corpus directory in a single process), which
// keeps the build graph static and free of configure-time filesystem
// scans. Reports land in zig-out/coverage/<name>/.
//
// use_llvm = true is required: kcov v42/43 reads .debug_line to build an
// (address → source line) map. The self-hosted backend emits DWARF 5 which
// kcov cannot parse on x86_64-linux (empty address table → 0% coverage).
// The LLVM backend emits DWARF 4, which kcov handles correctly.
// See: https://github.com/SimonKagstrom/kcov/issues/423
//
// link_libc = true + .linkage = .dynamic: kcov instruments via LD_PRELOAD,
// which only works on dynamically linked executables.

fn setupCoverage(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    const lib_mod = b.modules.get("zoqa").?;

    // Modules for src/main.zig — needed by the request coverage harness.
    const arg_match_mod = b.createModule(.{
        .root_source_file = b.path("src/arg_match.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const cli_env_mod = b.createModule(.{
        .root_source_file = b.path("src/cli_env.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zoqa", .module = lib_mod },
        },
    });
    const main_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zoqa", .module = lib_mod },
            .{ .name = "arg_match", .module = arg_match_mod },
            .{ .name = "cli_env", .module = cli_env_mod },
        },
    });

    // Same five targets as the fuzz pipeline; what each covers is documented
    // in tests/fuzz/README.md. Harnesses and corpora follow the
    // cov_harness_<name>.zig / corpus_<name>/ conventions.
    for (fuzz_targets) |t| {
        const exe_name = b.fmt("zoqa-cov-{s}", .{t.name});
        const harness = b.fmt("tests/fuzz/cov_harness_{s}.zig", .{t.name});
        const imports = if (t.needs_main)
            &[_]std.Build.Module.Import{
                .{ .name = "main", .module = main_mod },
                .{ .name = "zoqa", .module = lib_mod },
            }
        else
            &[_]std.Build.Module.Import{
                .{ .name = "zoqa", .module = lib_mod },
            };

        const exe = b.addExecutable(.{
            .name = exe_name,
            .linkage = .dynamic,
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path(harness),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = imports,
            }),
        });

        const install = b.addInstallFile(exe.getEmittedBin(), exe_name);
        // Per-target step: `zig build -Dcoverage coverage-<name>` builds and
        // installs a single binary (no kcov run). The default install step
        // keeps building all of them, so a bare `zig build -Dcoverage` is
        // the build-all form.
        const step = b.step(b.fmt("coverage-{s}", .{t.name}), b.fmt("Build and install zoqa-cov-{s}", .{t.name}));
        step.dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);
    }
}
