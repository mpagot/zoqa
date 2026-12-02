const std = @import("std");
const cov_runner = @import("cov_runner.zig");
const fuzz_request = @import("fuzz_request.zig");

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    try cov_runner.run(allocator, args, init, runSeed);
}

// Required so the harness creates the in-memory param file store and
// --param-file arguments resolve correctly. Runs once before the first seed.
fn init() void {
    fuzz_request.zig_fuzz_init();
}

fn runSeed(seed: []u8) void {
    fuzz_request.zig_fuzz_test(seed.ptr, @intCast(seed.len));
}
