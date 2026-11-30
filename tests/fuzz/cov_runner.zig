const std = @import("std");

/// Shared driver for the coverage harnesses (cov_harness_<name>.zig).
///
/// `args[1]` may be a directory or a regular file:
///   - directory: every regular, non-hidden file is read in sorted order
///     and passed to `run_seed`. One process covers the whole corpus, so a
///     single kcov run merges all seeds' coverage. Each seed's name is
///     printed to stderr before it runs, so a crash or hang names its seed.
///     Unreadable files are reported on stderr and skipped.
///   - regular file: the legacy single-seed behaviour (debugging one seed).
///
/// `init`, when non-null, runs once before the first seed (harness state
/// setup). A panic inside `run_seed` ends the run so harnesses
///  must stay stateless between seeds.
pub fn run(
    allocator: std.mem.Allocator,
    args: [][:0]u8,
    init: ?*const fn () void,
    run_seed: *const fn (seed: []u8) void,
) !void {
    if (args.len < 2) {
        std.debug.print("Usage: {s} <fuzz_input_file_or_corpus_dir>\n", .{args[0]});
        return;
    }

    // argsAlloc returns [:0]u8, so the slice length already excludes the
    // NUL terminator.
    const path: []const u8 = args[1];

    const stat = std.fs.cwd().statFile(path) catch |err| {
        std.debug.print("error: cannot stat '{s}': {s}\n", .{ path, @errorName(err) });
        return error.InvalidInput;
    };

    if (stat.kind == .directory) {
        try runDirectory(allocator, path, init, run_seed);
    } else {
        if (init) |i| i();
        const seed = try readFile(allocator, path);
        defer allocator.free(seed);
        run_seed(seed);
    }
}

fn runDirectory(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    init: ?*const fn () void,
    run_seed: *const fn (seed: []u8) void,
) !void {
    var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch unreachable; // statFile said it is a directory
    defer dir.close();

    var names: std.ArrayList([]const u8) = .{};
    defer names.deinit(allocator);

    // entry.name points into the iterator's internal buffer, which the next
    // next() call overwrites: dupe every name we keep.
    var it = dir.iterate();
    while (try it.next()) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        const owned = try allocator.dupe(u8, entry.name);
        names.append(allocator, owned) catch unreachable;
    }
    std.sort.pdq(
        []const u8,
        names.items,
        {},
        struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt,
    );

    var first = true;
    for (names.items) |name| {
        const full = std.fs.path.join(allocator, &.{ dir_path, name }) catch unreachable;
        const seed = readFile(allocator, full) catch {
            std.debug.print("warning: skipping unreadable seed '{s}'\n", .{full});
            allocator.free(full);
            continue;
        };
        allocator.free(full);
        if (first) {
            if (init) |i| i();
            first = false;
        }
        // Printed to stderr so a crash or hang names its seed. Callers that
        // capture output (run.sh) only show it on failure.
        std.debug.print("== seed {s}\n", .{name});
        run_seed(seed);
        allocator.free(seed);
    }
    for (names.items) |n| allocator.free(n);
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = std.fs.cwd().openFile(path, .{}) catch return error.UnreadableSeed;
    defer file.close();
    const size = try file.getEndPos();
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);
    _ = try file.readAll(buf);
    return buf;
}
