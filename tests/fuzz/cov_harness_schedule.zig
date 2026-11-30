const std = @import("std");
const cov_runner = @import("cov_runner.zig");
const fuzz_schedule = @import("fuzz_schedule.zig");

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);
    try cov_runner.run(allocator, args, init, runSeed);
}

fn init() void {
    fuzz_schedule.zig_fuzz_init();
}

fn runSeed(seed: []u8) void {
    fuzz_schedule.zig_fuzz_test(seed.ptr, @intCast(seed.len));
}
