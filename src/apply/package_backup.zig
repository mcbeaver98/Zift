//! The backup `zift.applyPackages` writes before a package's swap when "Back up" is on: the
//! game's files that package replaces or deletes, as they were, in a tar.zst (zstd level 1, as
//! HPack writes it). There's no restore command: a player unpacks it into the game folder.

const std = @import("std");

const pkg_version = @import("../integrations/pkg_version.zig");
const tar_zstd = @import("../archive/tar.zig");
const ui = @import("../ui.zig");

/// HPack's level: fast, since the game's files are mostly compressed already.
const zstd_level = 1;

/// Writes `backup_path` (tar + zstd level 1, replacing any file of that name) holding each of
/// `paths` that exists in `directory`, as it is now. Returns the bytes added. Paths given twice
/// are saved once, and folders are left out. It's written under another name first, so a
/// backup that fails part-way leaves an older one of that name as it was, and it's on the disk
/// before it takes its name: a power cut during the swap after it can't leave it cut short.
/// `progress` counts each file's bytes.
pub fn write(
    allocator: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    backup_path: []const u8,
    paths: []const []const u8,
    progress: ?*ui.Progress,
) !u64 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const files = try existing(scratch, io, directory, paths);
    const cwd = std.Io.Dir.cwd();
    const partial = try std.fmt.allocPrint(scratch, "{s}.partial", .{backup_path});
    cwd.deleteFile(io, partial) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    errdefer cwd.deleteFile(io, partial) catch {};

    var added: u64 = 0;
    {
        const builder = try tar_zstd.Builder.init(scratch, io, directory, partial, zstd_level);
        defer builder.deinit();
        for (files) |file| {
            try builder.add(.{ .path = file.path, .size = file.size, .data = .file }, progress);
            added += file.size;
        }
        try builder.finish();
        try builder.encoder.file.sync(io);
    }
    try cwd.rename(partial, cwd, backup_path, io);
    return added;
}

/// The sizes of the files `write` would add (for the space check).
pub fn size(io: std.Io, directory: []const u8, paths: []const []const u8) !u64 {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    var total: u64 = 0;
    for (try existing(arena.allocator(), io, directory, paths)) |file| total +|= file.size;
    return total;
}

/// The game's own file lists, `pkg_version` and `Audio_*_pkg_version`, that `directory` has.
pub fn gameLists(allocator: std.mem.Allocator, io: std.Io, directory: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);
    var lists: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .file and pkg_version.isMetadataFile(entry.name))
            try lists.append(allocator, try allocator.dupe(u8, entry.name));
    }
    return lists.toOwnedSlice(allocator);
}

const Present = struct { path: []const u8, size: u64 };

/// Each of `paths` that's a file in `directory`, once.
fn existing(allocator: std.mem.Allocator, io: std.Io, directory: []const u8, paths: []const []const u8) ![]const Present {
    var dir = try std.Io.Dir.cwd().openDir(io, directory, .{ .access_sub_paths = true });
    defer dir.close(io);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var files: std.ArrayList(Present) = .empty;
    for (paths) |path| {
        if ((try seen.getOrPut(allocator, path)).found_existing) continue;
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => |e| return e,
        };
        if (stat.kind == .file) try files.append(allocator, .{ .path = path, .size = stat.size });
    }
    return files.toOwnedSlice(allocator);
}

test "a backup holds each file that's there once, and replaces an older one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "game/dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/a", .data = "alpha" });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/dir/b", .data = "bravo" });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/backup.tar.zst", .data = "an older backup" });
    const game = try std.fs.path.join(a, &.{ root, "game" });
    const backup = try std.fs.path.join(a, &.{ game, "backup.tar.zst" });
    // Missing files and folders are left out, and a path given twice is saved once.
    const paths: []const []const u8 = &.{ "a", "dir/b", "missing", "dir", "a" };

    try std.testing.expectEqual(@as(u64, 10), try size(io, game, paths));
    try std.testing.expectEqual(@as(u64, 10), try write(a, io, game, backup, paths, null));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/backup.tar.zst.partial", .{}));

    var output: std.Io.Writer.Allocating = .init(a);
    try @import("../extract.zig").extract(a, io, .{
        .archive_path = backup,
        .destination = try std.fs.path.join(a, &.{ root, "unpacked" }),
        .strip_single_folder = false,
        .out = &output.writer,
    });
    try std.testing.expectEqualStrings("alpha", try tmp.dir.readFileAlloc(io, "unpacked/a", a, .limited(64)));
    try std.testing.expectEqualStrings("bravo", try tmp.dir.readFileAlloc(io, "unpacked/dir/b", a, .limited(64)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "unpacked/missing", .{}));
}
