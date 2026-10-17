//! The marker `zift.applyPackages` keeps in the game folder while it applies a package: which
//! packages, the work folder, and, once the swap starts, the swap's plan. A stop while building
//! leaves a `building` marker, whose work folder the next apply removes. A crash or power cut
//! during the swap leaves a `swapping` one: the game is part old and part new until
//! `finishSwap` completes the swap from the work folder, without the package.

const std = @import("std");

const path_util = @import("../path.zig");
const ui = @import("../ui.zig");
const verify = @import("../verify.zig");
const transaction = @import("transaction.zig");

pub const file_name = ".zift-package-update";
/// What to do about a game a swap left part old and part new when it can't be finished, to end
/// a sentence ("To repair it, ..."). A reinstall over the folder, or a backup unpacked into it,
/// leaves the marker and the work folders behind, and they keep refusing until they're deleted.
pub const repair_advice = "install the game again into a new folder, or, after reinstalling it over this folder, delete " ++
    file_name ++ " and the .zift-work folders in the game folder.";
/// The marker is written under this name first, then renamed over `file_name`.
const partial_name = file_name ++ ".partial";
/// Far more than any real update's plan needs.
const max_bytes = 256 * 1024 * 1024;

pub const Phase = enum { building, swapping };
/// A package's file name (no folder) and size.
pub const PackageId = struct { name: []const u8, size: u64 };
/// A built file: where it goes in the game (`path`), where it was built (`work`), both relative
/// to the game folder, and its size and MD5 (lower-case hex).
pub const Output = struct { path: []const u8, work: []const u8, size: u64, md5: [32]u8 };
pub const Marker = struct {
    format: u32 = 1,
    phase: Phase,
    /// The work folder's name in the game folder.
    workspace: []const u8,
    packages: []const PackageId,
    /// Index into `packages` of the one being applied.
    current: usize,
    /// The swap's plan (`swapping` only): every file it puts in place, then the files it deletes.
    outputs: []const Output = &.{},
    removals: []const []const u8 = &.{},
};

/// Writes `marker` into the game folder `dir`, replacing the one there: under another name
/// first, synced, then renamed, so a crash leaves the old marker or the new one, whole.
pub fn write(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, marker: Marker) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, marker, .{});
    defer allocator.free(bytes);
    dir.deleteFile(io, partial_name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    errdefer dir.deleteFile(io, partial_name) catch {};
    {
        var file = try dir.createFile(io, partial_name, .{ .exclusive = true });
        defer file.close(io);
        try file.writePositionalAll(io, bytes, 0);
        try file.sync(io);
    }
    try dir.rename(partial_name, dir, file_name, io);
}

/// The game folder's marker, or null when there's none. One that can't be read, or that a
/// newer Zift wrote, is `error.InvalidPackageMarker`. What's returned is allocated with
/// `allocator` and isn't freed piece by piece: use an arena.
pub fn read(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !?Marker {
    const bytes = dir.readFileAlloc(io, file_name, allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.StreamTooLong => return error.InvalidPackageMarker,
        else => |e| return e,
    };
    const marker = std.json.parseFromSliceLeaky(Marker, allocator, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPackageMarker,
    };
    if (marker.format != 1 or marker.current >= marker.packages.len) return error.InvalidPackageMarker;
    return marker;
}

/// Removes the game folder's marker, if there is one.
pub fn remove(io: std.Io, dir: std.Io.Dir) void {
    dir.deleteFile(io, file_name) catch {};
    dir.deleteFile(io, partial_name) catch {};
}

/// Whether `name` is one Zift gives its work folders: `.zift-work` or `.zift-work-<number>`.
/// Only such a folder is ever deleted because a marker names it.
pub fn isWorkspaceName(name: []const u8) bool {
    const root = transaction.default_work_root;
    if (!std.mem.startsWith(u8, name, root)) return false;
    if (name.len == root.len) return true;
    const number = name[root.len..];
    if (number.len < 2 or number[0] != '-') return false;
    for (number[1..]) |digit| if (!std.ascii.isDigit(digit)) return false;
    return true;
}

/// Completes a cut-short swap forwards: each output still in `work` must have its recorded
/// size and MD5; whatever is at `path` moves into `<workspace>/backups`, then `work` moves
/// to `path`; an output no longer in `work` must already be at `path` with its MD5; each
/// removal is deleted if present; then the workspace and the marker are removed.
/// Every file is checked before anything moves: when one isn't as the swap left it, nothing
/// changes, the marker stays, and `out` explains (`error.Reported`). The removals go before
/// the moves, so a deleted file can't be in the way of a new folder. A marker whose paths
/// aren't safe, or whose work folder isn't Zift's, is `error.InvalidPackageMarker`.
pub fn finishSwap(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, marker: Marker, out: *std.Io.Writer) !void {
    try requireSafe(marker);
    try out.writeAll("Finishing the update that was cut short while swapping files.\n");
    try out.flush();

    const waiting = try allocator.alloc(bool, marker.outputs.len);
    defer allocator.free(waiting);
    try checkOutputs(allocator, io, dir, marker, waiting, out);

    for (marker.removals) |path| {
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => |e| return e,
        };
        // Folders stay, as the swap leaves them.
        if (stat.kind != .directory) try dir.deleteFile(io, path);
    }
    const backups = try std.fmt.allocPrint(allocator, "{s}/backups", .{marker.workspace});
    defer allocator.free(backups);
    for (marker.outputs, waiting, 0..) |output, still_built, index| {
        if (!still_built) continue;
        if (!try absent(io, dir, output.path)) {
            try dir.createDirPath(io, backups);
            const kept = try std.fmt.allocPrint(allocator, "{s}/finish-{d}", .{ backups, index });
            defer allocator.free(kept);
            try dir.rename(output.path, dir, kept, io);
        }
        if (std.fs.path.dirnamePosix(output.path)) |parent| try dir.createDirPath(io, parent);
        try dir.rename(output.work, dir, output.path, io);
    }
    try dir.deleteTree(io, marker.workspace);
    remove(io, dir);
}

/// Every path in `marker` stays inside the game folder, and its work folder is Zift's.
fn requireSafe(marker: Marker) !void {
    if (!isWorkspaceName(marker.workspace)) return error.InvalidPackageMarker;
    for (marker.outputs) |output| {
        path_util.validate(output.path) catch return error.InvalidPackageMarker;
        path_util.validate(output.work) catch return error.InvalidPackageMarker;
        if (!transaction.pathIsAncestor(marker.workspace, output.work, false)) return error.InvalidPackageMarker;
        for (output.md5) |digit| if (!std.ascii.isHex(digit)) return error.InvalidPackageMarker;
    }
    for (marker.removals) |path| path_util.validate(path) catch return error.InvalidPackageMarker;
}

fn absent(io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
    _ = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return true,
        else => |e| return e,
    };
    return false;
}

/// Sets `waiting[i]` when output `i` is still in the work folder. Each built file must have
/// its size and MD5, wherever it is now; those that don't are listed on `out` (`error.Reported`).
fn checkOutputs(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, marker: Marker, waiting: []bool, out: *std.Io.Writer) !void {
    var total: u64 = 0;
    for (marker.outputs) |output| total +|= output.size;
    var progress: ui.Progress = .{
        .io = io,
        .writer = out,
        .label = "Checking built files",
        .total_bytes = total,
        .total_files = marker.outputs.len,
        .show_speed = true,
    };
    try progress.start();
    errdefer progress.abort();
    const Problem = struct { path: []const u8, built: bool };
    var problems: std.ArrayList(Problem) = .empty;
    defer problems.deinit(allocator);
    for (marker.outputs, waiting) |output, *still_built| {
        still_built.* = !try absent(io, dir, output.work);
        const at = if (still_built.*) output.work else output.path;
        if (!try holds(io, dir, at, output, &progress)) try problems.append(allocator, .{ .path = output.path, .built = still_built.* });
        try progress.finishFile();
    }
    try progress.finish();
    if (problems.items.len == 0) return;

    if (problems.items.len == 1)
        try out.writeAll("The update that was cut short can't be finished: 1 new file isn't as the update left it:\n")
    else
        try out.print("The update that was cut short can't be finished: {d} new files aren't as the update left them:\n", .{problems.items.len});
    for (problems.items) |problem| {
        if (problem.built)
            try out.print("  {s}: the copy built in {s} is damaged\n", .{ problem.path, marker.workspace })
        else
            try out.print("  {s}: it's neither in {s} nor in place\n", .{ problem.path, marker.workspace });
    }
    try out.writeAll("Nothing more was changed. Some game files are new and some aren't, so the game may not start. To repair it, " ++ repair_advice ++ "\n");
    try out.flush();
    return error.Reported;
}

/// Whether the file at `path` is `output`'s: its size and MD5.
fn holds(io: std.Io, dir: std.Io.Dir, path: []const u8, output: Output, progress: *ui.Progress) !bool {
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => |e| return e,
    };
    if (stat.kind != .file or stat.size != output.size) return false;
    const hash = verify.hashFile(io, dir, path, progress) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.ExpectedFile => return false,
        else => |e| return e,
    };
    const hex = std.fmt.bytesToHex(hash.md5, .lower);
    return hash.size == output.size and std.ascii.eqlIgnoreCase(&hex, &output.md5);
}

fn md5Hex(data: []const u8) [32]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "a marker is written whole, read back and removed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expect(try read(a, io, tmp.dir) == null);

    const marker: Marker = .{
        .phase = .swapping,
        .workspace = ".zift-work-2",
        .packages = &.{ .{ .name = "first.zip", .size = 10 }, .{ .name = "second.tar.zst", .size = 1 << 40 } },
        .current = 1,
        .outputs = &.{.{ .path = "dir/a", .work = ".zift-work-2/staged/dir/a", .size = 4, .md5 = md5Hex("abXd") }},
        .removals = &.{"old.txt"},
    };
    try write(a, io, tmp.dir, marker);
    // Only the marker is left: the file it's written to first is gone.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, file_name ++ ".partial", .{}));
    const back = (try read(a, io, tmp.dir)).?;
    try std.testing.expectEqual(@as(u32, 1), back.format);
    try std.testing.expectEqual(Phase.swapping, back.phase);
    try std.testing.expectEqualStrings(".zift-work-2", back.workspace);
    try std.testing.expectEqual(@as(usize, 2), back.packages.len);
    try std.testing.expectEqualStrings("second.tar.zst", back.packages[1].name);
    try std.testing.expectEqual(@as(u64, 1 << 40), back.packages[1].size);
    try std.testing.expectEqual(@as(usize, 1), back.current);
    try std.testing.expectEqual(@as(usize, 1), back.outputs.len);
    try std.testing.expectEqualStrings("dir/a", back.outputs[0].path);
    try std.testing.expectEqualStrings(".zift-work-2/staged/dir/a", back.outputs[0].work);
    try std.testing.expectEqual(@as(u64, 4), back.outputs[0].size);
    try std.testing.expectEqualStrings(&md5Hex("abXd"), &back.outputs[0].md5);
    try std.testing.expectEqual(@as(usize, 1), back.removals.len);
    try std.testing.expectEqualStrings("old.txt", back.removals[0]);

    // Written again, it replaces the one there.
    try write(a, io, tmp.dir, .{ .phase = .building, .workspace = ".zift-work", .packages = marker.packages, .current = 0 });
    const again = (try read(a, io, tmp.dir)).?;
    try std.testing.expectEqual(Phase.building, again.phase);
    try std.testing.expectEqual(@as(usize, 0), again.outputs.len);

    remove(io, tmp.dir);
    try std.testing.expect(try read(a, io, tmp.dir) == null);
    // Removing it twice is fine.
    remove(io, tmp.dir);

    // A damaged marker, or one from another format, is an error rather than a guess.
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "{\"format\":1,\"phase\":\"swap" });
    try std.testing.expectError(error.InvalidPackageMarker, read(a, io, tmp.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "{\"format\":2,\"phase\":\"building\",\"workspace\":\".zift-work\",\"packages\":[{\"name\":\"a.zip\",\"size\":1}],\"current\":0}" });
    try std.testing.expectError(error.InvalidPackageMarker, read(a, io, tmp.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = "{\"format\":1,\"phase\":\"building\",\"workspace\":\".zift-work\",\"packages\":[{\"name\":\"a.zip\",\"size\":1}],\"current\":1}" });
    try std.testing.expectError(error.InvalidPackageMarker, read(a, io, tmp.dir));
}

test "only Zift's own work folder names count as work folders" {
    for ([_][]const u8{ ".zift-work", ".zift-work-1", ".zift-work-7", ".zift-work-1023" }) |name| {
        try std.testing.expect(isWorkspaceName(name));
    }
    for ([_][]const u8{ "", ".zift-work-", ".zift-work-x", ".zift-work-7x", ".zift-workx", ".zift-work/x", "save-data", "..", "../.zift-work", ".zift-work-7/.." }) |name| {
        try std.testing.expect(!isWorkspaceName(name));
    }
}

/// `files` written into `dir`, with the folders they need.
fn writeFiles(io: std.Io, dir: std.Io.Dir, files: []const [2][]const u8) !void {
    for (files) |file| {
        if (std.fs.path.dirnamePosix(file[0])) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
}

test "finishSwap moves the built files left in the work folder into place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Cut short after `a` was swapped in: `b` and `dir/c` are still in the work folder.
    try writeFiles(io, tmp.dir, &.{
        .{ "a", "abXd" },
        .{ "b", "old b" },
        .{ "old.txt", "remove me" },
        .{ "keep.txt", "kept" },
        .{ ".zift-work/staged/b", "new b" },
        .{ ".zift-work/attempts/retry-1/staged/dir/c", "new c" },
        // The game's old `a`, where the swap put it.
        .{ ".zift-work/backups/0", "abcd" },
    });
    const marker: Marker = .{
        .phase = .swapping,
        .workspace = ".zift-work",
        .packages = &.{.{ .name = "delta.tar.zst", .size = 100 }},
        .current = 0,
        .outputs = &.{
            .{ .path = "a", .work = ".zift-work/staged/a", .size = 4, .md5 = md5Hex("abXd") },
            .{ .path = "b", .work = ".zift-work/staged/b", .size = 5, .md5 = md5Hex("new b") },
            .{ .path = "dir/c", .work = ".zift-work/attempts/retry-1/staged/dir/c", .size = 5, .md5 = md5Hex("new c") },
        },
        .removals = &.{ "old.txt", "never-there.txt" },
    };
    try write(a, io, tmp.dir, marker);

    var output: std.Io.Writer.Allocating = .init(a);
    try finishSwap(a, io, tmp.dir, marker, &output.writer);
    try std.testing.expectEqualStrings("abXd", try tmp.dir.readFileAlloc(io, "a", a, .limited(64)));
    try std.testing.expectEqualStrings("new b", try tmp.dir.readFileAlloc(io, "b", a, .limited(64)));
    try std.testing.expectEqualStrings("new c", try tmp.dir.readFileAlloc(io, "dir/c", a, .limited(64)));
    try std.testing.expectEqualStrings("kept", try tmp.dir.readFileAlloc(io, "keep.txt", a, .limited(64)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "old.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".zift-work", .{}));
    try std.testing.expect(try read(a, io, tmp.dir) == null);
}

test "finishSwap changes nothing when a built file isn't as the marker says" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFiles(io, tmp.dir, &.{
        .{ "b", "old b" },
        .{ "c", "old c" },
        .{ "old.txt", "remove me" },
        // Damaged: the same size, another MD5.
        .{ ".zift-work/staged/b", "new B" },
    });
    const marker: Marker = .{
        .phase = .swapping,
        .workspace = ".zift-work",
        .packages = &.{.{ .name = "delta.tar.zst", .size = 100 }},
        .current = 0,
        .outputs = &.{
            .{ .path = "b", .work = ".zift-work/staged/b", .size = 5, .md5 = md5Hex("new b") },
            // In neither place.
            .{ .path = "c", .work = ".zift-work/staged/c", .size = 5, .md5 = md5Hex("new c") },
        },
        .removals = &.{"old.txt"},
    };
    try write(a, io, tmp.dir, marker);

    var output: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.Reported, finishSwap(a, io, tmp.dir, marker, &output.writer));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "The update that was cut short can't be finished: 2 new files aren't as the update left them:\n" ++
        "  b: the copy built in .zift-work is damaged\n" ++
        "  c: it's neither in .zift-work nor in place\n" ++
        "Nothing more was changed. Some game files are new and some aren't, so the game may not start. " ++
        "To repair it, install the game again into a new folder, or, after reinstalling it over this folder, " ++
        "delete .zift-package-update and the .zift-work folders in the game folder.\n") != null);
    try std.testing.expectEqualStrings("old b", try tmp.dir.readFileAlloc(io, "b", a, .limited(64)));
    try std.testing.expectEqualStrings("old c", try tmp.dir.readFileAlloc(io, "c", a, .limited(64)));
    try std.testing.expectEqualStrings("remove me", try tmp.dir.readFileAlloc(io, "old.txt", a, .limited(64)));
    try std.testing.expectEqualStrings("new B", try tmp.dir.readFileAlloc(io, ".zift-work/staged/b", a, .limited(64)));
    // Still unfinished.
    try std.testing.expectEqual(Phase.swapping, (try read(a, io, tmp.dir)).?.phase);

    // A marker that names another folder as its work folder isn't followed.
    const elsewhere: Marker = .{
        .phase = .swapping,
        .workspace = "save-data",
        .packages = marker.packages,
        .current = 0,
        .outputs = &.{.{ .path = "b", .work = "save-data/b", .size = 5, .md5 = md5Hex("new b") }},
    };
    try writeFiles(io, tmp.dir, &.{.{ "save-data/b", "new b" }});
    try std.testing.expectError(error.InvalidPackageMarker, finishSwap(a, io, tmp.dir, elsewhere, &output.writer));
    try std.testing.expectEqualStrings("old b", try tmp.dir.readFileAlloc(io, "b", a, .limited(64)));
    try std.testing.expectEqualStrings("new b", try tmp.dir.readFileAlloc(io, "save-data/b", a, .limited(64)));
}
