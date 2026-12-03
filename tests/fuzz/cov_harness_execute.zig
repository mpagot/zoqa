const std = @import("std");
const cov_runner = @import("cov_runner.zig");
const fuzz_execute = @import("fuzz_execute.zig");

pub fn main(process_init: std.process.Init) !void {
    const allocator = process_init.arena.allocator();
    const args = try process_init.minimal.args.toSlice(allocator);
    try cov_runner.run(process_init.io, allocator, args, init, runSeed);
}

fn init() void {
    fuzz_execute.zig_fuzz_init();
}

fn runSeed(seed: []u8) void {
    fuzz_execute.zig_fuzz_test(seed.ptr, @intCast(seed.len));
}
