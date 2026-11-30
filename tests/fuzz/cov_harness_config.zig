const std = @import("std");
const cov_runner = @import("cov_runner.zig");
const fuzz_config = @import("fuzz_config.zig");

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    try cov_runner.run(allocator, args, init, runSeed);
}

// Called once before the first seed, mirroring AFL++ persistent mode.
// Currently a no-op for this target; keeping the call unconditional means
// coverage tracks the fuzzer if state initialization is added later.
fn init() void {
    fuzz_config.zig_fuzz_init();
}

fn runSeed(seed: []u8) void {
    fuzz_config.zig_fuzz_test(seed.ptr, @intCast(seed.len));
}
