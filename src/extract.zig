//! Unpacking a whole `.zip` or `.tar.zst` into a new or empty folder, such as a full game client.

const std = @import("std");
const fs = @import("core/fs.zig");
const interrupt = @import("interrupt.zig");
const path_util = @import("path.zig");
const reasons = @import("reasons.zig");
const storage = @import("storage.zig");
const tar = @import("archive/tar.zig");
const ui = @import("ui.zig");
const zip = @import("archive/zip.zig");

pub const Kind = enum { zip, tar_zstd };

pub const Info = struct {
    kind: Kind,
    /// Size after unpacking. Only a ZIP records it, so it's null for `.tar.zst`.
    unpacked_bytes: ?u64,
    /// Number of files. Null for `.tar.zst`.
    files: ?usize,
};

const zstd_magic = [4]u8{ 0x28, 0xb5, 0x2f, 0xfd };

/// Tells a `.zip` from a `.tar.zst` by its first bytes, and reads a ZIP's total size.
pub fn inspect(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Info {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
    defer file.close(io);
    var magic: [4]u8 = undefined;
    if (try file.readPositionalAll(io, &magic, 0) != magic.len) return error.UnsupportedArchive;
    if (std.mem.eql(u8, &magic, &zstd_magic)) return .{ .kind = .tar_zstd, .unpacked_bytes = null, .files = null };
    if (!std.mem.eql(u8, &magic, &std.zip.local_file_header_sig) and !std.mem.eql(u8, &magic, &std.zip.end_record_sig))
        return error.UnsupportedArchive;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const central = try zip.readCentral(arena.allocator(), &reader);
    var total: u64 = 0;
    for (central.entries) |entry| total +|= entry.zip_entry.uncompressed_size;
    return .{ .kind = .zip, .unpacked_bytes = total, .files = central.entries.len };
}

pub const Request = struct {
    archive_path: []const u8,
    /// Must be missing or empty. It's created when missing.
    destination: []const u8,
    /// When everything in the archive sits in one folder, put that folder's
    /// contents straight into `destination`.
    strip_single_folder: bool = true,
    out: *std.Io.Writer,
    /// Free-space lookup. Tests replace it.
    free_space: *const fn (std.Io, []const u8) anyerror!?u64 = systemFreeSpace,
};

fn systemFreeSpace(io: std.Io, path: []const u8) anyerror!?u64 {
    return storage.available(io, path);
}

/// Unpacks `request.archive_path` into `request.destination`. Problems are explained on
/// `request.out` and returned as `error.Reported`; Ctrl+C returns `error.Interrupted`.
/// If unpacking stops part-way, everything it unpacked is removed again.
pub fn extract(allocator: std.mem.Allocator, io: std.Io, request: Request) !void {
    const out = request.out;
    const info = inspect(allocator, io, request.archive_path) catch |err| return report(out, "cannot read the archive", request, err);
    const created = prepareDestination(io, request.destination) catch |err| switch (err) {
        error.DestinationNotEmpty => {
            try ui.writeErrorPrefix(out);
            try out.writeAll(" the folder to unpack into must be new or empty\n");
            try ui.writeField(out, "Folder:", request.destination);
            return error.Reported;
        },
        else => return report(out, "cannot create the folder to unpack into", request, err),
    };
    if (info.unpacked_bytes) |needed| {
        if (request.free_space(io, request.destination) catch null) |free| if (free < needed) {
            removeUnpacked(io, request.destination, created);
            var needed_buffer: [64]u8 = undefined;
            var free_buffer: [64]u8 = undefined;
            const drive = std.fs.path.diskDesignator(request.destination);
            try ui.writeErrorPrefix(out);
            try out.print(" Not enough space on {s}. Unpacking needs {s}, {s} free.\n", .{
                if (drive.len != 0) drive else request.destination,
                try ui.bytes(&needed_buffer, needed),
                try ui.bytes(&free_buffer, free),
            });
            return error.Reported;
        };
    }

    var progress: ui.Progress = .{
        .io = io,
        .writer = out,
        .label = "Unpacking",
        .total_bytes = info.unpacked_bytes orelse 0,
        .total_files = info.files orelse 0,
        .indeterminate = info.kind == .tar_zstd,
        .show_speed = true,
    };
    unpack(allocator, io, request, info.kind, &progress) catch |err| {
        progress.abort();
        removeUnpacked(io, request.destination, created);
        if (err == error.OutOfMemory) return err;
        try ui.writeErrorPrefix(out);
        try out.writeAll(" unpacking stopped; the partly unpacked files were removed\n");
        try ui.writeField(out, "Archive:", request.archive_path);
        try ui.writeField(out, "Folder:", request.destination);
        try reasons.writeField(out, err);
        return if (err == error.Interrupted) error.Interrupted else error.Reported;
    };
    try progress.finish();
}

fn report(out: *std.Io.Writer, headline: []const u8, request: Request, err: anyerror) anyerror {
    if (err == error.OutOfMemory or err == error.Interrupted) return err;
    try ui.writeErrorPrefix(out);
    try out.print(" {s}\n", .{headline});
    try ui.writeField(out, "Archive:", request.archive_path);
    try reasons.writeField(out, err);
    return error.Reported;
}

/// Makes sure `path` is an empty folder. Returns true when it had to create it.
fn prepareDestination(io: std.Io, path: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try cwd.createDirPath(io, path);
            return true;
        },
        else => |e| return e,
    };
    defer dir.close(io);
    var it = dir.iterate();
    if (try it.next(io) != null) return error.DestinationNotEmpty;
    return false;
}

/// Removes everything unpacked so far. The folder was empty before, so all of it is ours.
fn removeUnpacked(io: std.Io, path: []const u8, created: bool) void {
    const cwd = std.Io.Dir.cwd();
    if (created) {
        cwd.deleteTree(io, path) catch {};
        return;
    }
    var dir = cwd.openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| dir.deleteTree(io, entry.name) catch {};
}

fn unpack(allocator: std.mem.Allocator, io: std.Io, request: Request, kind: Kind, progress: *ui.Progress) !void {
    var destination = try std.Io.Dir.cwd().openDir(io, request.destination, .{ .access_sub_paths = true, .iterate = true });
    defer destination.close(io);
    try progress.start();
    switch (kind) {
        .zip => try unpackZip(allocator, io, request.archive_path, destination, progress),
        .tar_zstd => try unpackTarZstd(allocator, io, request.archive_path, destination, progress),
    }
    if (request.strip_single_folder) try liftSingleFolder(io, destination);
}

fn unpackZip(allocator: std.mem.Allocator, io: std.Io, path: []const u8, destination: std.Io.Dir, progress: *ui.Progress) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const central = try zip.readCentral(arena.allocator(), &reader);
    for (central.directories) |directory| {
        try interrupt.check();
        try checkName(directory);
        try fs.createDirPathBeneath(io, destination, directory);
    }
    for (central.entries) |entry| {
        try checkName(entry.path);
        try fs.createParentPathBeneath(io, destination, entry.path);
        var output = try fs.createGuardedOutputBeneath(io, destination, entry.path);
        defer output.close(io);
        try zip.extractEntryToGuardedFileProgress(io, &reader, entry, output, progress);
        try progress.finishFile();
    }
}

fn unpackTarZstd(allocator: std.mem.Allocator, io: std.Io, path: []const u8, destination: std.Io.Dir, progress: *ui.Progress) !void {
    const size = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
    var stream = try tar.Stream.init(allocator, io, path, 0, size);
    defer stream.deinit();
    while (try stream.next()) |member| {
        try interrupt.check();
        try checkName(member.name);
        switch (member.kind) {
            .directory => try fs.createDirPathBeneath(io, destination, member.name),
            .file => {
                try fs.createParentPathBeneath(io, destination, member.name);
                var output = try fs.createGuardedOutputBeneath(io, destination, member.name);
                defer output.close(io);
                try stream.extractCurrentToGuardedFile(io, member, output, progress);
                try progress.finishFile();
            },
            else => return error.UnsupportedArchiveEntry,
        }
    }
}

/// Refuses names Windows would read as outside the folder, such as `..\x`, `C:\x` or
/// `\\server\x`, the same way applying an archive update does.
fn checkName(name: []const u8) !void {
    if (!path_util.windowsPathCompatible(name)) return error.UnsafePath;
}

const lift_name = ".zift-unpack";

/// When `destination` holds a single folder and nothing else, moves that folder's contents up.
fn liftSingleFolder(io: std.Io, destination: std.Io.Dir) !void {
    var only: ?[]const u8 = null;
    var name_buffer: [std.Io.Dir.max_name_bytes]u8 = undefined;
    {
        var it = destination.iterate();
        while (try it.next(io)) |entry| {
            if (only != null or entry.kind != .directory) return;
            @memcpy(name_buffer[0..entry.name.len], entry.name);
            only = name_buffer[0..entry.name.len];
        }
    }
    const folder = only orelse return;
    try destination.rename(folder, destination, lift_name, io);
    var lifted = try destination.openDir(io, lift_name, .{ .iterate = true });
    defer lifted.close(io);
    var it = lifted.iterate();
    while (try it.next(io)) |entry| try lifted.rename(entry.name, destination, entry.name, io);
    try destination.deleteDir(io, lift_name);
}

const TestPaths = struct {
    root: []const u8,
    archive: []const u8,
    out: []const u8,

    fn init(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir, archive_name: []const u8) !TestPaths {
        const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
        return .{
            .root = root,
            .archive = try std.fs.path.join(allocator, &.{ root, archive_name }),
            .out = try std.fs.path.join(allocator, &.{ root, "out" }),
        };
    }
};

const TestFile = struct { path: []const u8, data: []const u8 };

fn writeZip(allocator: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8, files: []const TestFile) !void {
    var builder = try zip.Builder.init(allocator, io, root, path, .deflate);
    defer builder.deinit();
    for (files) |file| try builder.add(.{ .path = file.path, .size = file.data.len, .data = .{ .bytes = file.data } }, null);
    try builder.finish();
}

fn expectFile(io: std.Io, dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    const actual = try dir.readFileAlloc(io, path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

fn plentyOfSpace(_: std.Io, _: []const u8) anyerror!?u64 {
    return std.math.maxInt(u64);
}

fn noSpace(_: std.Io, _: []const u8) anyerror!?u64 {
    return 1;
}

test "a zip unpacks into a new folder without its single top folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "client.zip");
    try writeZip(allocator, io, paths.root, paths.archive, &.{
        .{ .path = "Client 3.3.4/ZenlessZoneZeroBeta.exe", .data = "exe" },
        .{ .path = "Client 3.3.4/Data/sub/b.bin", .data = "bravo" },
        .{ .path = "Client 3.3.4/Client 3.3.4/same-name.txt", .data = "nested" },
    });

    const info = try inspect(allocator, io, paths.archive);
    try std.testing.expectEqual(Kind.zip, info.kind);
    try std.testing.expectEqual(@as(?u64, 14), info.unpacked_bytes);
    try std.testing.expectEqual(@as(?usize, 3), info.files);

    var output: std.Io.Writer.Allocating = .init(allocator);
    try extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = plentyOfSpace });
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try expectFile(io, out, "ZenlessZoneZeroBeta.exe", "exe");
    try expectFile(io, out, "Data/sub/b.bin", "bravo");
    try expectFile(io, out, "Client 3.3.4/same-name.txt", "nested");
    try std.testing.expectError(error.FileNotFound, out.statFile(io, lift_name, .{}));
}

test "a zip whose local header needs a lower version than its file list says unpacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "client.zip");
    try writeZip(allocator, io, paths.root, paths.archive, &.{.{ .path = "ZenlessZoneZeroBeta.exe", .data = "exe" }});
    // Big archives look like this: a file stored past 4 GiB needs Zip64 in the file list
    // (version 4.5) but not in its own local header (2.0 or 1.0). Found in a real 73 GiB
    // client ZIP made on Windows.
    var file = try tmp.dir.openFile(io, "client.zip", .{ .mode = .read_write });
    defer file.close(io);
    var version: [2]u8 = undefined;
    _ = try file.readPositionalAll(io, &version, 4);
    const lower: u16 = if (std.mem.readInt(u16, &version, .little) == 20) 10 else 20;
    std.mem.writeInt(u16, &version, lower, .little);
    try file.writePositionalAll(io, &version, 4);

    var output: std.Io.Writer.Allocating = .init(allocator);
    try extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = plentyOfSpace });
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try expectFile(io, out, "ZenlessZoneZeroBeta.exe", "exe");
}

test "an archive with several top-level items keeps its layout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "flat.zip");
    try writeZip(allocator, io, paths.root, paths.archive, &.{
        .{ .path = "a.txt", .data = "alpha" },
        .{ .path = "dir/b.txt", .data = "bravo" },
    });
    try tmp.dir.createDir(io, "out", .default_dir);

    var output: std.Io.Writer.Allocating = .init(allocator);
    try extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = plentyOfSpace });
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try expectFile(io, out, "a.txt", "alpha");
    try expectFile(io, out, "dir/b.txt", "bravo");
}

test "a tar.zst unpacks the same way" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "client.tar.zst");
    {
        var builder = try tar.Builder.init(allocator, io, paths.root, paths.archive, 3);
        defer builder.deinit();
        try builder.add(.{ .path = "game/ZenlessZoneZeroBeta.exe", .size = 3, .data = .{ .bytes = "exe" } }, null);
        try builder.add(.{ .path = "game/Data/b.bin", .size = 5, .data = .{ .bytes = "bravo" } }, null);
        try builder.finish();
    }

    const info = try inspect(allocator, io, paths.archive);
    try std.testing.expectEqual(Kind.tar_zstd, info.kind);
    try std.testing.expectEqual(@as(?u64, null), info.unpacked_bytes);

    var output: std.Io.Writer.Allocating = .init(allocator);
    try extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = noSpace });
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try expectFile(io, out, "ZenlessZoneZeroBeta.exe", "exe");
    try expectFile(io, out, "Data/b.bin", "bravo");
}

test "a tar.zst made with tar -C <folder> . unpacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "dot.tar.zst");
    // GNU tar and Windows' tar name everything `./<name>`, and the folder itself `./`.
    var tar_bytes: std.Io.Writer.Allocating = .init(allocator);
    var tar_writer: std.tar.Writer = .{ .underlying_writer = &tar_bytes.writer };
    try tar_writer.writeDir("./", .{});
    try tar_writer.writeFileBytes("./ZenlessZoneZeroBeta.exe", "exe", .{});
    try tar_writer.writeDir("./Data/", .{});
    try tar_writer.writeFileBytes("./Data/b.bin", "bravo", .{});
    try tar_writer.finishPedantically();
    const compressed = try @import("compression/frame.zig").compressAlloc(allocator, tar_bytes.written(), 3);
    try tmp.dir.writeFile(io, .{ .sub_path = "dot.tar.zst", .data = compressed });

    var output: std.Io.Writer.Allocating = .init(allocator);
    try extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = plentyOfSpace });
    var out = try tmp.dir.openDir(io, "out", .{});
    defer out.close(io);
    try expectFile(io, out, "ZenlessZoneZeroBeta.exe", "exe");
    try expectFile(io, out, "Data/b.bin", "bravo");
}

test "names Windows reads as outside the folder are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "escape.zip");
    try writeZip(allocator, io, paths.root, paths.archive, &.{
        .{ .path = "game/a.txt", .data = "alpha" },
        .{ .path = "..\\escaped.txt", .data = "outside" },
    });
    const tar_archive = try std.fs.path.join(allocator, &.{ paths.root, "escape.tar.zst" });
    {
        var builder = try tar.Builder.init(allocator, io, paths.root, tar_archive, 3);
        defer builder.deinit();
        try builder.add(.{ .path = "game/a.txt", .size = 5, .data = .{ .bytes = "alpha" } }, null);
        try builder.add(.{ .path = "..\\escaped.txt", .size = 7, .data = .{ .bytes = "outside" } }, null);
        try builder.finish();
    }

    for ([_][]const u8{ paths.archive, tar_archive }) |archive| {
        var output: std.Io.Writer.Allocating = .init(allocator);
        try std.testing.expectError(error.Reported, extract(allocator, io, .{ .archive_path = archive, .destination = paths.out, .out = &output.writer, .free_space = plentyOfSpace }));
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "unsafe or repeated file names") != null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "escaped.txt", .{}));
    }
}

test "a folder that isn't empty is refused and left alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "client.zip");
    try writeZip(allocator, io, paths.root, paths.archive, &.{.{ .path = "a.txt", .data = "alpha" }});
    try tmp.dir.createDir(io, "out", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "out/mine.txt", .data = "keep" });

    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.testing.expectError(error.Reported, extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = plentyOfSpace }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "must be new or empty") != null);
    try expectFile(io, tmp.dir, "out/mine.txt", "keep");
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/a.txt", .{}));
}

test "not enough space stops before unpacking and removes the new folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "client.zip");
    try writeZip(allocator, io, paths.root, paths.archive, &.{.{ .path = "a.txt", .data = "alpha" }});

    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.testing.expectError(error.Reported, extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = noSpace }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Not enough space on ") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Unpacking needs 5 B, 1 B free.") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out", .{}));
}

test "a damaged archive stops unpacking and the partly unpacked files are removed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "client.zip");
    {
        var builder = try zip.Builder.init(allocator, io, paths.root, paths.archive, .store);
        defer builder.deinit();
        try builder.add(.{ .path = "first.txt", .data = .{ .bytes = "first file" }, .size = 10 }, null);
        try builder.add(.{ .path = "second.txt", .data = .{ .bytes = "second file" }, .size = 11 }, null);
        try builder.finish();
    }
    // Flip one byte of the second file's stored contents, so its checksum fails.
    const bytes = try tmp.dir.readFileAlloc(io, "client.zip", allocator, .limited(4096));
    const at = std.mem.indexOf(u8, bytes, "second file").?;
    bytes[at] ^= 0x20;
    try tmp.dir.writeFile(io, .{ .sub_path = "client.zip", .data = bytes });

    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.testing.expectError(error.Reported, extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = plentyOfSpace }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "partly unpacked files were removed") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Reason: The file is damaged.") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out", .{}));
}

test "Ctrl+C stops unpacking and removes what was unpacked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "client.zip");
    try writeZip(allocator, io, paths.root, paths.archive, &.{.{ .path = "a.txt", .data = "alpha" }});
    try tmp.dir.createDir(io, "out", .default_dir);

    interrupt.request();
    defer interrupt.reset();
    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.testing.expectError(error.Interrupted, extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = plentyOfSpace }));
    _ = try tmp.dir.statFile(io, "out", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out/a.txt", .{}));
}

test "a file that isn't an archive is refused in plain words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try TestPaths.init(allocator, &tmp, "notes.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "just some text" });

    try std.testing.expectError(error.UnsupportedArchive, inspect(allocator, io, paths.archive));
    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.testing.expectError(error.Reported, extract(allocator, io, .{ .archive_path = paths.archive, .destination = paths.out, .out = &output.writer, .free_space = plentyOfSpace }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Reason: This file isn't a .zip or .tar.zst archive.") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "out", .{}));
}
