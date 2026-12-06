//! The single filesystem seam of the zoqa library.
//!
//! Every path-based filesystem operation in the library goes through one of
//! the two implementations defined here:
//!
//!   - `RealFs`: production. Owns the process's `std.Io` instance and a
//!     `std.Io.Dir` (default: cwd). This is the only module in the tree that
//!     names `std.Io.File` / `std.Io.Dir`; the CI grep guard enforces it.
//!   - `MemoryFs`: unit tests and fuzz harnesses. Exact-string keys, no disk
//!     I/O. Deliberately not a filesystem emulator: no path normalization,
//!     no parent-directory checks, no permissions.
//!
//! Consumers depend on the duck-typed contract below (same pattern as
//! `client: anytype` in http_client.zig):
//!
//!   stat(path) !?u64                       size in bytes, or null if missing
//!   create(path) !Sink                     create/truncate
//!   delete(path) void                      best-effort
//!   touch(path) !void                      mtime := now (skip-if-complete)
//!   makePath(path) !void                   idempotent
//!   readFileAlloc(gpa, path, limit) ![]u8  caller owns; limit in bytes
//!
//! Sink (the data path, returned by `create`):
//!
//!   writer(buf) *std.Io.Writer
//!   writeError() ?anyerror                 surfaces File.Writer.err
//!   touchNow() !void
//!   close() void
//!
//! Sinks are handles: do not copy one after calling `writer()`, because the
//! returned `*std.Io.Writer` points into the sink's own state.

const std = @import("std");

/// Production filesystem backend.
///
/// Small enough to pass by value (an Io handle plus a Dir handle); every
/// method inlines into the call site.
pub const RealFs = struct {
    _io: std.Io,
    // No `= .cwd()` default: on Windows `cwd()` reads the process block at
    // runtime, and field defaults must be comptime-known.
    dir: std.Io.Dir,

    /// Create a backend rooted at the current working directory.
    ///
    /// Parameters:
    ///   - io_instance: the process's Io instance (from `std.process.Init`).
    ///
    /// Returns: a ready-to-use `RealFs`.
    pub fn init(io_instance: std.Io) RealFs {
        return .{ ._io = io_instance, .dir = .cwd() };
    }

    /// Create a backend rooted at `dir` (integration tests use tmp dirs).
    ///
    /// Parameters:
    ///   - io_instance: the process's Io instance (from `std.process.Init`).
    ///   - dir: root directory all paths resolve against.
    ///
    /// Returns: a ready-to-use `RealFs`.
    pub fn initAt(io_instance: std.Io, dir: std.Io.Dir) RealFs {
        return .{ ._io = io_instance, .dir = dir };
    }

    /// Return the file size, or null if the path does not exist or cannot
    /// be stat'ed.
    ///
    /// Parameters:
    ///   - path: filesystem path relative to the backend's root dir.
    ///
    /// Returns: the file size in bytes, or null if the path is missing.
    ///
    /// Errors: none (stat failures are swallowed and reported as null).
    pub fn stat(self: RealFs, path: []const u8) !?u64 {
        const st = self.dir.statFile(self._io, path, .{}) catch return null;
        return st.size;
    }

    /// Create or truncate the file at `path` and return a `RealSink`.
    ///
    /// Parameters:
    ///   - path: filesystem path relative to the backend's root dir.
    ///
    /// Returns: a `RealSink` wrapping the newly created file.
    ///
    /// Errors: propagates `std.Io.Dir.createFile` errors.
    pub fn create(self: RealFs, path: []const u8) !RealSink {
        const file = try self.dir.createFile(self._io, path, .{});
        return .{ .io = self._io, .file = file };
    }

    /// Delete the file at `path`. Errors are ignored (best-effort cleanup).
    ///
    /// Parameters:
    ///   - path: filesystem path relative to the backend's root dir.
    pub fn delete(self: RealFs, path: []const u8) void {
        self.dir.deleteFile(self._io, path) catch {};
    }

    /// Update the file's mtime to now (skip-if-complete path).
    ///
    /// Faithful to the historical behavior: opens the file read_write and
    /// sets both timestamps to now, so a read-only file still fails with a
    /// real OS error instead of silently succeeding.
    ///
    /// Parameters:
    ///   - path: filesystem path relative to the backend's root dir.
    ///
    /// Errors: propagates open/setTimestamps errors.
    pub fn touch(self: RealFs, path: []const u8) !void {
        const file = try self.dir.openFile(self._io, path, .{ .mode = .read_write });
        defer file.close(self._io);
        try file.setTimestampsNow(self._io);
    }

    /// Create parent directories as necessary so that `path` exists as a
    /// directory. Idempotent: succeeds when the path already exists.
    ///
    /// Parameters:
    ///   - path: filesystem path relative to the backend's root dir.
    ///
    /// Errors: propagates `std.Io.Dir.createDirPath` errors.
    pub fn makePath(self: RealFs, path: []const u8) !void {
        try self.dir.createDirPath(self._io, path);
    }

    /// Read a whole file into a freshly allocated buffer.
    ///
    /// Parameters:
    ///   - gpa: allocator owning the result.
    ///   - path: filesystem path relative to the backend's root dir.
    ///   - limit: maximum number of bytes to read; exceeding it returns
    ///     `error.StreamTooLong`.
    ///
    /// Returns: the file contents (caller must free with `gpa`).
    ///
    /// Errors: `error.FileNotFound` for a missing path, `error.StreamTooLong`
    ///   when the file exceeds `limit`, plus I/O errors.
    pub fn readFileAlloc(self: RealFs, gpa: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
        // `.limited(n)` reports StreamTooLong when the stream fills exactly n
        // bytes (it cannot tell "exactly full" from "more data follows"), so
        // allow one extra byte to keep the old "error only when size > limit"
        // semantics.
        return self.dir.readFileAlloc(self._io, path, gpa, .limited(limit + 1));
    }
};

/// Writable file sink over a real file: the data-path half of `RealFs`.
pub const RealSink = struct {
    io: std.Io,
    file: std.Io.File,
    fw: std.Io.File.Writer = undefined,

    /// Return a buffered writer over the underlying file.
    ///
    /// Parameters:
    ///   - buf: stack-allocated buffer used for write buffering.
    ///
    /// Returns: a pointer to the sink's internal `std.Io.Writer`.
    pub fn writer(self: *RealSink, buf: []u8) *std.Io.Writer {
        self.fw = self.file.writer(self.io, buf);
        return &self.fw.interface;
    }

    /// Return the last disk write error, if any.
    ///
    /// Returns: the error stashed by the file writer (e.g. `NoSpaceLeft`),
    /// or null if no write error has occurred.
    pub fn writeError(self: *RealSink) ?anyerror {
        return self.fw.err;
    }

    /// Set the file's access and modification times to now.
    ///
    /// Errors: propagates `std.Io.File.setTimestampsNow` errors.
    pub fn touchNow(self: *RealSink) !void {
        try self.file.setTimestampsNow(self.io);
    }

    /// Close the underlying file.
    pub fn close(self: *RealSink) void {
        self.file.close(self.io);
    }
};

/// In-memory filesystem for unit tests and fuzz harnesses.
///
/// Files are exact-string keys in a hashmap; there is no path
/// normalization, no directory tracking (`makePath` is a no-op), and no
/// permission model. Bytes written through a `MemSink` become visible to
/// `stat`/`readFileAlloc` once the sink is closed.
pub const MemoryFs = struct {
    allocator: std.mem.Allocator,
    /// Keys and values are owned by the map (see `store`).
    files: std.StringHashMapUnmanaged([]u8) = .empty,

    /// Create an empty in-memory filesystem.
    ///
    /// Parameters:
    ///   - allocator: owns all stored file content and map entries.
    ///
    /// Returns: an empty in-memory filesystem.
    pub fn init(allocator: std.mem.Allocator) MemoryFs {
        return .{ .allocator = allocator };
    }

    /// Free all stored content and map entries.
    pub fn deinit(self: *MemoryFs) void {
        var it = self.files.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.*);
        }
        self.files.deinit(self.allocator);
    }

    /// Store `content` under `path`, taking ownership of `content`.
    ///
    /// The key is copied the first time a path is seen, because callers
    /// routinely free their path right after the call (e.g. `archive` builds
    /// paths with `allocPrint` + `defer free`). Overwriting an existing path
    /// reuses the stored key, so a key is copied once per distinct path.
    fn store(self: *MemoryFs, path: []const u8, content: []u8) !void {
        errdefer self.allocator.free(content);
        const gop = try self.files.getOrPut(self.allocator, path);
        if (gop.found_existing) {
            self.allocator.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = self.allocator.dupe(u8, path) catch |err| {
                self.files.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = content;
    }

    /// Test/fuzz helper: pre-populate a file with `content` (dupe'd).
    ///
    /// Parameters:
    ///   - path: exact key under which the file will be found; copied.
    ///   - content: bytes to store; copied, the caller keeps its slice.
    ///
    /// Errors: `error.OutOfMemory`.
    pub fn putFile(self: *MemoryFs, path: []const u8, content: []const u8) !void {
        try self.store(path, try self.allocator.dupe(u8, content));
    }

    /// Return the file size, or null if the path does not exist.
    ///
    /// Parameters:
    ///   - path: exact file key.
    ///
    /// Returns: the stored byte count, or null if the key is missing.
    ///
    /// Errors: none (kept for contract symmetry with `RealFs.stat`).
    pub fn stat(self: *MemoryFs, path: []const u8) !?u64 {
        return if (self.files.get(path)) |bytes| bytes.len else null;
    }

    /// Create or truncate the file at `path` and return a `MemSink`.
    ///
    /// Parameters:
    ///   - path: exact file key; borrowed until the sink is closed (as with
    ///     a real file handle), stored as a copy.
    ///
    /// Returns: a `MemSink`; written bytes land in the file table on close.
    ///
    /// Errors: `error.OutOfMemory`.
    pub fn create(self: *MemoryFs, path: []const u8) !MemSink {
        try self.store(path, &.{});
        return .{ .fs = self, .path = path, .aw = .init(self.allocator) };
    }

    /// Delete the file at `path`. Missing paths are a no-op.
    ///
    /// Parameters:
    ///   - path: exact file key.
    pub fn delete(self: *MemoryFs, path: []const u8) void {
        if (self.files.fetchRemove(path)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value);
        }
    }

    /// Mark the file touched. Fails when the file does not exist, mirroring
    /// the real backend's open-for-write failure.
    ///
    /// Parameters:
    ///   - path: exact file key.
    ///
    /// Errors: `error.FileNotFound`.
    pub fn touch(self: *MemoryFs, path: []const u8) !void {
        if (self.files.get(path) == null) return error.FileNotFound;
    }

    /// No-op: directories are not tracked (files need no parent dir).
    ///
    /// Errors: none (kept for contract symmetry with `RealFs.makePath`).
    pub fn makePath(_: *MemoryFs, _: []const u8) !void {}

    /// Read a whole file into a freshly allocated buffer.
    ///
    /// Parameters:
    ///   - gpa: allocator owning the result.
    ///   - path: exact file key.
    ///   - limit: maximum number of bytes to read; exceeding it returns
    ///     `error.StreamTooLong`.
    ///
    /// Returns: a copy of the stored content (caller must free with `gpa`).
    ///
    /// Errors: `error.FileNotFound` for a missing key, `error.StreamTooLong`
    ///   when the file exceeds `limit`, `error.OutOfMemory`.
    pub fn readFileAlloc(self: *MemoryFs, gpa: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
        const bytes = self.files.get(path) orelse return error.FileNotFound;
        if (bytes.len > limit) return error.StreamTooLong;
        return try gpa.dupe(u8, bytes);
    }
};

/// Writable file sink backed by an allocating buffer. Written bytes are
/// stored into the owning `MemoryFs` when `close` runs.
pub const MemSink = struct {
    fs: *MemoryFs,
    path: []const u8,
    aw: std.Io.Writer.Allocating,

    /// Return the sink's allocating writer. The buffer argument is ignored
    /// (matching the real sink's contract shape).
    ///
    /// Returns: a pointer to the sink's internal `std.Io.Writer`.
    pub fn writer(self: *MemSink, _: []u8) *std.Io.Writer {
        return &self.aw.writer;
    }

    /// Always null: memory writes cannot fail like disk writes.
    ///
    /// Returns: always null.
    pub fn writeError(_: *MemSink) ?anyerror {
        return null;
    }

    /// No-op: the in-memory filesystem has no timestamps.
    ///
    /// Errors: none.
    pub fn touchNow(_: *MemSink) !void {}

    /// Store the buffered bytes into the owning filesystem and release the
    /// buffer. Must be called exactly once.
    pub fn close(self: *MemSink) void {
        const bytes = self.aw.writer.buffered();
        const duped = self.fs.allocator.dupe(u8, bytes) catch unreachable;
        self.fs.store(self.path, duped) catch unreachable;
        self.aw.deinit();
    }
};

// ---------------------------------------------------------------------------
// Contract conformance + integration tests
//
// `useFsContract` type-checks the full duck-typed contract against whatever
// fs/sink pair it is instantiated with; the two conformance tests pin
// RealFs and MemoryFs to it. The remaining tests exercise the real
// filesystem through a tmp dir (rooted via `initAt`, never the repo root).
// ---------------------------------------------------------------------------

const testing = std.testing;

fn useFsContract(fs: anytype) !void {
    _ = try fs.stat("contract.txt");

    var sink = try fs.create("contract.txt");
    defer sink.close();
    var buf: [8]u8 = undefined;
    const w = sink.writer(&buf);
    try w.writeAll("hello");
    try w.flush();
    _ = sink.writeError();
    try sink.touchNow();

    fs.delete("contract.txt");
    try fs.makePath("contract-dir");
    try fs.makePath("contract-dir"); // idempotent
}

test "contract: RealFs satisfies the fs contract" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fs = RealFs.initAt(testing.io, tmp.dir);
    try useFsContract(fs);
}

test "contract: MemoryFs satisfies the fs contract" {
    var fs = MemoryFs.init(testing.allocator);
    defer fs.deinit();
    try useFsContract(&fs);
}

test "RealFs.stat: returns size for existing file, null for missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fs = RealFs.initAt(testing.io, tmp.dir);

    try testing.expect(try fs.stat("missing.bin") == null);

    var file = try tmp.dir.createFile(testing.io, "data.bin", .{});
    var wbuf: [16]u8 = undefined;
    var fw = file.writer(testing.io, &wbuf);
    try fw.interface.writeAll("12345678");
    try fw.interface.flush();
    file.close(testing.io);

    try testing.expectEqual(@as(?u64, 8), try fs.stat("data.bin"));
}

test "RealFs.create: sink writer writes + flushes, close closes fd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fs = RealFs.initAt(testing.io, tmp.dir);

    var sink = try fs.create("out.txt");
    defer sink.close();

    var buf: [64]u8 = undefined;
    const w = sink.writer(&buf);
    try w.writeAll("hello world");
    try w.flush();

    try testing.expectEqual(@as(?u64, 11), try fs.stat("out.txt"));
    const content = try fs.readFileAlloc(testing.allocator, "out.txt", 64);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("hello world", content);
}

test "RealFs.create: writes larger than the buffer drain mid-stream" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fs = RealFs.initAt(testing.io, tmp.dir);

    var sink = try fs.create("big.bin");
    defer sink.close();

    // 200 bytes of a repeating pattern through a 64-byte buffer: the writer
    // must drain to the file several times before the final flush, and the
    // pattern catches lost or reordered chunks.
    var expected: [200]u8 = undefined;
    for (&expected, 0..) |*b, i| b.* = @as(u8, @intCast('a' + i % 26));

    var buf: [64]u8 = undefined;
    const w = sink.writer(&buf);
    var pos: usize = 0;
    while (pos < expected.len) : (pos += 10) {
        try w.writeAll(expected[pos .. pos + 10]);
    }

    // Bytes already on disk before any flush prove drain ran mid-stream.
    try testing.expect((try fs.stat("big.bin")).? > 0);
    try testing.expect(sink.writeError() == null);

    try w.flush();
    const content = try fs.readFileAlloc(testing.allocator, "big.bin", 256);
    defer testing.allocator.free(content);
    try testing.expectEqualSlices(u8, &expected, content);
}

test "RealFs.delete: removes the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fs = RealFs.initAt(testing.io, tmp.dir);

    var file = try tmp.dir.createFile(testing.io, "gone.txt", .{});
    var wbuf: [8]u8 = undefined;
    var fw = file.writer(testing.io, &wbuf);
    try fw.interface.writeAll("data");
    try fw.interface.flush();
    file.close(testing.io);

    try testing.expect(try fs.stat("gone.txt") != null);
    fs.delete("gone.txt");
    try testing.expect(try fs.stat("gone.txt") == null);
}

// Fixed past timestamp (2001-09-09) used to backdate files, so a touch that
// does nothing leaves the mtime here and the test fails.
const old_ns: i96 = 1_000_000_000 * std.time.ns_per_s;

/// Assert that `mtime` was set to "now" by a touch that started at `start_ns`.
/// One second of slack covers filesystems with coarse timestamp granularity.
fn expectTouched(mtime: i96, start_ns: i96) !void {
    try testing.expect(mtime > old_ns);
    try testing.expect(mtime >= start_ns - std.time.ns_per_s);
}

test "RealFs.touch: updates mtime" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fs = RealFs.initAt(testing.io, tmp.dir);

    // Create the file and backdate it.
    var file = try tmp.dir.createFile(testing.io, "touched.txt", .{});
    var wbuf: [8]u8 = undefined;
    var fw = file.writer(testing.io, &wbuf);
    try fw.interface.writeAll("x");
    try fw.interface.flush();
    try file.setTimestamps(testing.io, .{
        .access_timestamp = .{ .new = .{ .nanoseconds = old_ns } },
        .modify_timestamp = .{ .new = .{ .nanoseconds = old_ns } },
    });
    file.close(testing.io);

    const start_ns = std.Io.Timestamp.now(testing.io, .real).nanoseconds;
    try fs.touch("touched.txt");

    const st_after = try tmp.dir.statFile(testing.io, "touched.txt", .{});
    try expectTouched(st_after.mtime.nanoseconds, start_ns);
}

test "RealFs.readFileAlloc: enforces the byte limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fs = RealFs.initAt(testing.io, tmp.dir);

    var file = try tmp.dir.createFile(testing.io, "limited.bin", .{});
    var wbuf: [16]u8 = undefined;
    var fw = file.writer(testing.io, &wbuf);
    try fw.interface.writeAll("12345678");
    try fw.interface.flush();
    file.close(testing.io);

    try testing.expectError(error.StreamTooLong, fs.readFileAlloc(testing.allocator, "limited.bin", 4));
    const content = try fs.readFileAlloc(testing.allocator, "limited.bin", 8);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("12345678", content);
}

test "RealFs.makePath: creates nested dirs and is idempotent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fs = RealFs.initAt(testing.io, tmp.dir);

    try fs.makePath("a/b/c");
    try fs.makePath("a/b/c");
    const st = try tmp.dir.statFile(testing.io, "a/b/c", .{});
    try testing.expect(st.kind == .directory);
}

test "MemoryFs: putFile/readFileAlloc round-trip with limit" {
    const allocator = testing.allocator;
    var fs = MemoryFs.init(allocator);
    defer fs.deinit();

    try fs.putFile("/cfg/client.conf", "[h]\nkey = k\nsecret = s\n");
    try testing.expectEqual(@as(?u64, 23), try fs.stat("/cfg/client.conf"));

    const content = try fs.readFileAlloc(allocator, "/cfg/client.conf", 1024);
    defer allocator.free(content);
    try testing.expectEqualStrings("[h]\nkey = k\nsecret = s\n", content);

    try testing.expectError(error.FileNotFound, fs.readFileAlloc(allocator, "/cfg/other", 1024));
    try testing.expectError(error.StreamTooLong, fs.readFileAlloc(allocator, "/cfg/client.conf", 10));
}

test "MemoryFs: create/write/close makes bytes visible, delete removes" {
    const allocator = testing.allocator;
    var fs = MemoryFs.init(allocator);
    defer fs.deinit();

    var sink = try fs.create("assets/iso/x.iso");
    var buf: [16]u8 = undefined;
    const w = sink.writer(&buf);
    try w.writeAll("payload");
    try w.flush();
    sink.close();

    try testing.expectEqual(@as(?u64, 7), try fs.stat("assets/iso/x.iso"));
    const content = try fs.readFileAlloc(allocator, "assets/iso/x.iso", 64);
    defer allocator.free(content);
    try testing.expectEqualStrings("payload", content);

    fs.delete("assets/iso/x.iso");
    try testing.expect(try fs.stat("assets/iso/x.iso") == null);
}

test "MemoryFs: touch requires an existing file, create truncates" {
    const allocator = testing.allocator;
    var fs = MemoryFs.init(allocator);
    defer fs.deinit();

    try testing.expectError(error.FileNotFound, fs.touch("nope"));

    try fs.putFile("f", "old-content");
    var sink = try fs.create("f");
    var buf: [16]u8 = undefined;
    const w = sink.writer(&buf);
    try w.writeAll("new");
    try w.flush();
    sink.close();
    try testing.expectEqual(@as(?u64, 3), try fs.stat("f"));
}
