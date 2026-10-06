//! Copying a directory aside before it is updated.

const std = @import("std");
const builtin = @import("builtin");
const interrupt = @import("interrupt.zig");
const ui = @import("ui.zig");

const sep = std.fs.path.sep_str;

/// Zift's resumable-update workspace. It's never part of a backup.
pub const work_name = ".zift-work";

pub const Totals = struct { bytes: u64 = 0, files: usize = 0 };

fn isWorkDirectory(entry: std.Io.Dir.Walker.Entry) bool {
    return std.mem.eql(u8, entry.path, work_name);
}

/// Size and file count of everything a backup would copy. `root` must be opened with `.iterate = true`.
pub fn measure(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir) !Totals {
    var walker = try root.walkSelectively(allocator);
    defer walker.deinit();
    var totals: Totals = .{};
    while (try walker.next(io)) |entry| {
        try interrupt.check();
        switch (entry.kind) {
            .directory => if (!isWorkDirectory(entry)) try walker.enter(io, entry),
            .file => {
                const stat = try entry.dir.statFile(io, entry.basename, .{});
                totals.bytes +|= stat.size;
                totals.files += 1;
            },
            else => {},
        }
    }
    return totals;
}

/// Copies every file and folder of `source` into `dest`, except Zift's work folder.
/// `source` must be opened with `.iterate = true`. Ctrl+C stops it with `error.Interrupted`.
pub fn copyTree(
    allocator: std.mem.Allocator,
    io: std.Io,
    source: std.Io.Dir,
    dest: std.Io.Dir,
    progress: ?*ui.Operation,
) !void {
    const buffer = try allocator.alloc(u8, 1024 * 1024);
    defer allocator.free(buffer);
    var walker = try source.walkSelectively(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        try interrupt.check();
        switch (entry.kind) {
            .directory => if (!isWorkDirectory(entry)) {
                try dest.createDirPath(io, entry.path);
                try walker.enter(io, entry);
            },
            .file => try copyFile(io, entry.dir, entry.basename, dest, entry.path, buffer, progress),
            else => {},
        }
    }
}

fn copyFile(
    io: std.Io,
    source_dir: std.Io.Dir,
    source_name: []const u8,
    dest_root: std.Io.Dir,
    dest_path: []const u8,
    buffer: []u8,
    progress: ?*ui.Operation,
) !void {
    var input = try source_dir.openFile(io, source_name, .{});
    defer input.close(io);
    var output = try dest_root.createFile(io, dest_path, .{ .exclusive = true });
    defer output.close(io);
    var offset: u64 = 0;
    while (true) {
        try interrupt.check();
        const count = try input.readPositionalAll(io, buffer, offset);
        if (count == 0) break;
        try output.writePositionalAll(io, buffer[0..count], offset);
        offset += count;
        if (progress) |operation| operation.complete(count, 0);
    }
    if (progress) |operation| operation.complete(0, 1);
}

/// Space the backup drive needs: the copy, plus the update itself when it's the same drive.
pub fn neededBytes(backup_bytes: u64, update_extra_bytes: u64, same_volume: bool) u64 {
    return backup_bytes +| (if (same_volume) update_extra_bytes else 0);
}

/// Whether two absolute paths are on the same drive. Outside Windows this can't be told
/// from the path, so it answers yes, which asks for more space rather than less.
pub fn sameVolume(a_real: []const u8, b_real: []const u8) bool {
    if (builtin.target.os.tag != .windows) return true;
    const a = std.fs.path.diskDesignator(a_real);
    const b = std.fs.path.diskDesignator(b_real);
    if (a.len == 0 or b.len == 0) return true;
    return std.ascii.eqlIgnoreCase(a, b);
}

fn isSeparator(char: u8) bool {
    return char == '/' or (builtin.target.os.tag == .windows and char == '\\');
}

fn samePathText(a: []const u8, b: []const u8) bool {
    return if (builtin.target.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

/// Whether `child` is `parent` itself or somewhere beneath it.
pub fn isInside(parent: []const u8, child: []const u8) bool {
    const base = std.mem.trimEnd(u8, parent, if (builtin.target.os.tag == .windows) "/\\" else "/");
    if (child.len < base.len or !samePathText(child[0..base.len], base)) return false;
    return child.len == base.len or isSeparator(child[base.len]);
}

/// Windows wraps dragged paths that contain spaces in quotes.
pub fn trimQuotes(path: []const u8) []const u8 {
    if (path.len >= 2 and path[0] == '"' and path[path.len - 1] == '"') return path[1 .. path.len - 1];
    return path;
}

/// `<parent>/<name> (<version> backup)`, next to the folder being updated.
pub fn suggestedPath(allocator: std.mem.Allocator, directory_real: []const u8, version: []const u8) ![]u8 {
    const parent = std.fs.path.dirname(directory_real) orelse directory_real;
    const name = std.fs.path.basename(directory_real);
    const folder = if (version.len != 0)
        try std.fmt.allocPrint(allocator, "{s} ({s} backup)", .{ name, version })
    else
        try std.fmt.allocPrint(allocator, "{s} (backup)", .{name});
    defer allocator.free(folder);
    return std.fs.path.join(allocator, &.{ parent, folder });
}

pub const Problem = enum { inside_source, not_empty, not_directory };

pub fn problemText(problem: Problem) []const u8 {
    return switch (problem) {
        .inside_source => "The backup folder can't be inside the folder being updated.",
        .not_empty => "The backup folder must be new or empty.",
        .not_directory => "That path is a file, not a folder.",
    };
}

/// Why `dest_abs` can't hold a backup of `source_real`, or null when it can.
pub fn checkDestination(io: std.Io, source_real: []const u8, dest_abs: []const u8) !?Problem {
    if (isInside(source_real, dest_abs)) return .inside_source;
    const stat = std.Io.Dir.cwd().statFile(io, dest_abs, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    if (stat.kind != .directory) return .not_directory;
    var dir = try std.Io.Dir.cwd().openDir(io, dest_abs, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    if (try it.next(io) != null) return .not_empty;
    return null;
}

test "measure and copy skip Zift's work folder and keep file contents" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "game/Data/sub");
    try tmp.dir.createDirPath(io, "game/.zift-work");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/a.txt", .data = "alpha" });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/Data/sub/b.bin", .data = "bravo!" });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/.zift-work/journal", .data = "skip me" });
    try tmp.dir.createDir(io, "backup", .default_dir);

    var game = try tmp.dir.openDir(io, "game", .{ .iterate = true });
    defer game.close(io);
    const totals = try measure(allocator, io, game);
    try std.testing.expectEqual(@as(u64, 11), totals.bytes);
    try std.testing.expectEqual(@as(usize, 2), totals.files);

    var target = try tmp.dir.openDir(io, "backup", .{});
    defer target.close(io);
    try copyTree(allocator, io, game, target, null);
    const a = try target.readFileAlloc(io, "a.txt", allocator, .limited(64));
    defer allocator.free(a);
    try std.testing.expectEqualStrings("alpha", a);
    const b = try target.readFileAlloc(io, "Data/sub/b.bin", allocator, .limited(64));
    defer allocator.free(b);
    try std.testing.expectEqualStrings("bravo!", b);
    try std.testing.expectError(error.FileNotFound, target.statFile(io, ".zift-work", .{}));
}

test "copy stops when Ctrl+C is pressed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "game");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/a.txt", .data = "alpha" });
    try tmp.dir.createDir(io, "backup", .default_dir);
    var game = try tmp.dir.openDir(io, "game", .{ .iterate = true });
    defer game.close(io);
    var target = try tmp.dir.openDir(io, "backup", .{});
    defer target.close(io);

    interrupt.request();
    defer interrupt.reset();
    try std.testing.expectError(error.Interrupted, copyTree(allocator, io, game, target, null));
    const kept = try game.readFileAlloc(io, "a.txt", allocator, .limited(64));
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("alpha", kept);
}

test "space needed counts the update only on the same drive" {
    try std.testing.expectEqual(@as(u64, 140), neededBytes(100, 40, true));
    try std.testing.expectEqual(@as(u64, 100), neededBytes(100, 40, false));
    if (builtin.target.os.tag == .windows) {
        try std.testing.expect(sameVolume("C:\\Games\\ZZZ", "c:\\Backups"));
        try std.testing.expect(!sameVolume("C:\\Games\\ZZZ", "D:\\Backups"));
    } else {
        try std.testing.expect(sameVolume("/games/zzz", "/mnt/backups"));
    }
}

test "inside checks respect folder boundaries" {
    const game = sep ++ "x" ++ sep ++ "game";
    try std.testing.expect(isInside(game, game));
    try std.testing.expect(isInside(game, game ++ sep ++ "backup"));
    try std.testing.expect(isInside(game ++ sep, game ++ sep ++ "backup"));
    try std.testing.expect(!isInside(game, game ++ "2"));
    try std.testing.expect(!isInside(game, sep ++ "x" ++ sep ++ "gam"));
    if (builtin.target.os.tag == .windows) try std.testing.expect(isInside("C:\\Games\\ZZZ", "c:\\games\\zzz\\backup"));
}

test "quotes from a dragged path are removed" {
    try std.testing.expectEqualStrings("D:\\My Backup", trimQuotes("\"D:\\My Backup\""));
    try std.testing.expectEqualStrings("D:\\Backup", trimQuotes("D:\\Backup"));
    try std.testing.expectEqualStrings("\"", trimQuotes("\""));
}

test "suggested backup folder sits next to the game folder" {
    const allocator = std.testing.allocator;
    const game = sep ++ "games" ++ sep ++ "ZZZ";
    const with_version = try suggestedPath(allocator, game, "CNBetaWin3.3.3");
    defer allocator.free(with_version);
    try std.testing.expectEqualStrings(sep ++ "games" ++ sep ++ "ZZZ (CNBetaWin3.3.3 backup)", with_version);
    const without_version = try suggestedPath(allocator, game, "");
    defer allocator.free(without_version);
    try std.testing.expectEqualStrings(sep ++ "games" ++ sep ++ "ZZZ (backup)", without_version);
}

test "backup destination must be outside the source and new or empty" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "game/inner");
    try tmp.dir.createDirPath(io, "empty");
    try tmp.dir.createDirPath(io, "full");
    try tmp.dir.writeFile(io, .{ .sub_path = "full/x.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "x" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const allocator = std.testing.allocator;
    const game = try std.fs.path.join(allocator, &.{ root, "game" });
    defer allocator.free(game);
    const inner = try std.fs.path.join(allocator, &.{ root, "game", "inner" });
    defer allocator.free(inner);
    const empty = try std.fs.path.join(allocator, &.{ root, "empty" });
    defer allocator.free(empty);
    const full = try std.fs.path.join(allocator, &.{ root, "full" });
    defer allocator.free(full);
    const file = try std.fs.path.join(allocator, &.{ root, "file.txt" });
    defer allocator.free(file);
    const missing = try std.fs.path.join(allocator, &.{ root, "new" });
    defer allocator.free(missing);

    try std.testing.expectEqual(@as(?Problem, .inside_source), try checkDestination(io, game, inner));
    try std.testing.expectEqual(@as(?Problem, null), try checkDestination(io, game, empty));
    try std.testing.expectEqual(@as(?Problem, .not_empty), try checkDestination(io, game, full));
    try std.testing.expectEqual(@as(?Problem, .not_directory), try checkDestination(io, game, file));
    try std.testing.expectEqual(@as(?Problem, null), try checkDestination(io, game, missing));
}
