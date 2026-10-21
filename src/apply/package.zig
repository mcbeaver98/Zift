//! Applies hdiff update packages for `zift.applyPackages`: reads them all with `package_read`,
//! refuses them when one doesn't fit the game, asks HPack's questions once, applies each in turn
//! through `archive.zig`'s package mode, then runs HPack's steps afterwards once (Clean, the
//! check, Delete package).

const std = @import("std");
const builtin = @import("builtin");

const archive = @import("archive.zig");
const package_marker = @import("package_marker.zig");
const package_read = @import("package_read.zig");
const clean_mod = @import("../clean.zig");
const interrupt = @import("../interrupt.zig");
const manifest_mod = @import("../core/manifest.zig");
const integrations = @import("../integrations.zig");
const prompter_mod = @import("../prompter.zig");
const Prompter = prompter_mod.Prompter;
const reasons = @import("../reasons.zig");
const storage = @import("../storage.zig");
const ui = @import("../ui.zig");
const verify = @import("../verify.zig");

/// The check after the update: none, every listed file there with the right size, or also
/// their MD5 hashes.
pub const CheckMode = enum { none, basic, full };

/// HPack's apply options. The defaults are its own.
pub const Options = struct {
    backup: bool = false,
    delete_packages: bool = false,
    clean: bool = true,
    /// With `clean` on, `none` still checks the sizes (`basic`): Clean's own check did before.
    check: CheckMode = .none,
};

pub const ApplyRequest = struct {
    package_paths: []const []const u8,
    directory_path: []const u8,
    /// Null shows HPack's menu and "Start the update?" through `prompter`.
    options: ?Options = null,
    /// Leave voice-pack files that don't fit as they are. Game files that don't fit always refuse.
    skip_voice_misfits: bool = false,
    /// Set to how many packages were fully applied, counting one whose cut-short swap was
    /// finished first. It can be more than 0 when an error is returned: the game has then moved
    /// forward anyway. For example, after a cut-short swap is finished, the packages after it
    /// may be refused, the menu cancelled (`error.Aborted`), or Ctrl+C pressed.
    applied: ?*usize = null,
    prompter: Prompter,
    out: *std.Io.Writer,
};

/// What happened besides the files the update wrote.
pub const Result = struct {
    /// Voice-pack files left as they were: those that didn't fit, and those that failed. Each
    /// is named once, however many packages left it.
    skipped_voice: []const []const u8 = &.{},
    /// Problems the check after the update found (warnings, not failures).
    check_problems: usize = 0,
    /// The backup files written ("Back up"), one per package, in the order they were applied.
    backups: []const []const u8 = &.{},
    /// How many packages were deleted afterwards ("Delete package").
    deleted_packages: usize = 0,
    /// Ctrl+C during the swap: the swap finished, and the steps after it were skipped.
    stopped_after_swap: bool = false,
    /// A swap an earlier update left cut short was finished first.
    finished_cut_short: bool = false,
};

/// Applies the hdiff packages in `request.package_paths`, in that order, to the game in
/// `request.directory_path`. They're all read whole first, each against the game as the ones
/// before it leave it; a game file one of them doesn't fit refuses them all, and so does a
/// voice-pack file unless `skip_voice_misfits`. Then (without `options`) HPack's menu and
/// "Start the update?", once for all of them (no: `error.Aborted`). Each package is applied in
/// turn with its own work folder and swap: every file is built and checked against its file
/// lists before anything in the game changes; a game file that fails stops it there, and a
/// voice-pack file that fails is left as it was. With Back up, the files each swap replaces or
/// deletes are saved right before it, as `<name without .zip/.tar.zst>_backup.tar.zst` in the
/// game folder; two packages that would get the same backup name are refused once the menu is
/// answered, before anything changes. When a package after the first fails or is refused, the
/// ones before it stay applied, `out` names those still to apply, and the error is returned;
/// `request.applied` counts the packages applied. Once every package is applied: Clean, the
/// check, then Delete package (only when the game reports the version they lead to). The
/// update is complete by then, so their problems are explained on `out` as warnings, not
/// returned. Refusals are explained on `out` (`error.Reported`); errors reading the packages
/// are `readPackages`' own.
///
/// While it works, the game folder holds a marker (`package_marker`). What an earlier apply
/// left is dealt with first: a work folder a stop while building left is removed (unless it's
/// a link, or a stopped `.ziff` update's), and a swap a crash cut short, or that couldn't be
/// put back, is finished from its work folder (`finished_cut_short`) when the request gives
/// the same packages in the same order (otherwise it's explained, `error.Reported`); the
/// packages after it are then applied as usual. When none is left, nothing is asked and the
/// steps afterwards run with `Options`' defaults. An error after that finishing still leaves
/// the game moved forward, as `request.applied` shows. Ctrl+C during a swap lets it finish;
/// then with packages still to apply `out` names them and it's `error.Interrupted`, and
/// without, the steps afterwards are skipped (`stopped_after_swap`), as they are when Ctrl+C
/// stops one of them. Everything returned is allocated with `allocator`.
pub fn apply(allocator: std.mem.Allocator, io: std.Io, request: ApplyRequest) !Result {
    return applyWith(allocator, io, request, .{});
}

/// What tests swap; `apply` uses the defaults.
pub const Hooks = struct {
    free_space: *const fn (std.Io, []const u8) anyerror!?u64 = storage.available,
    /// Removes a package ("Delete package").
    delete_file: *const fn (std.Io, []const u8) anyerror!void = deleteFile,
    /// Every swap stops as a crash would after that many files (`archive.PackageMode`).
    crash_after_publish: ?usize = null,
    /// Ctrl+C after that many files of every swap (`archive.PackageMode`).
    stop_after_publish: ?usize = null,
    /// Every swap fails after that many files, so it's put back (`archive.PackageMode`).
    fail_after_publish: ?usize = null,
    /// Putting a swap back fails at once (`archive.PackageMode`).
    rollback_conflict: bool = false,
};

fn deleteFile(io: std.Io, path: []const u8) anyerror!void {
    return std.Io.Dir.cwd().deleteFile(io, path);
}

/// `apply` with test hooks (`zift.testing` uses it too).
pub fn applyWith(allocator: std.mem.Allocator, io: std.Io, request: ApplyRequest, hooks: Hooks) !Result {
    if (request.applied) |applied| applied.* = 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var result: Result = .{};

    // A swap an earlier update left cut short is finished first.
    const finished = try settleLeftover(scratch, io, request);
    const first = if (finished) |marker| marker.current + 1 else 0;
    if (finished != null) {
        result.finished_cut_short = true;
        if (request.applied) |applied| applied.* = first;
        // Ctrl+C while it was finished.
        if (interrupt.requested()) {
            if (try stoppedAfterSwap(request.out, request.package_paths, first - 1, &.{}, &.{}, first)) return error.Interrupted;
            try stopAfterSwap(request.out, .{}, &result);
            return result;
        }
    }
    // What's still to apply.
    var rest = request;
    rest.package_paths = request.package_paths[first..];
    if (rest.package_paths.len == 0) {
        // Finishing is what the game needs to work, so nothing is asked: the steps afterwards
        // run with HPack's defaults (Clean on, no check, nothing deleted, so no version needed).
        const installed = try integrations.detectIdentity(scratch, io, request.directory_path);
        try afterwards(scratch, io, rest, .{}, if (installed) |value| value.software else null, "", hooks, &result);
        return result;
    }

    const summary = try package_read.read(scratch, io, .{
        .paths = rest.package_paths,
        .directory = request.directory_path,
        .out = request.out,
    });
    try refuseMisfits(summary.packages, request.skip_voice_misfits, request.out);
    const installed = try integrations.detectIdentity(scratch, io, request.directory_path);
    const software = if (installed) |value| value.software else null;
    // As `read` saw them: before the first package changes them.
    const game_lists = try package_read.listsBeforePackages(scratch, io, request.directory_path, software, summary.packages);
    const options = request.options orelse try askOptions(scratch, rest, summary, installed);
    if (options.backup) try refuseSameBackups(rest.package_paths, request.out);

    var run: Run = .{
        .allocator = allocator,
        .scratch = scratch,
        .io = io,
        .request = rest,
        .hooks = hooks,
        .options = options,
        .packages = summary.packages,
        .ids = if (finished) |marker| marker.packages else try packageIds(scratch, summary.packages),
        .first = first,
        .game_lists = game_lists,
    };
    for (0..summary.packages.len) |index| {
        const position = first + index;
        run.applyPackage(index) catch |err| {
            // The packages before it stay applied.
            if (position != 0) writeStopped(request.out, request.package_paths, position, run.skipped_voice.list.items, run.backups.items, first) catch {};
            return err;
        };
        if (request.applied) |applied| applied.* = position + 1;
        if (interrupt.requested()) {
            // Ctrl+C during that swap: it finished, and nothing after it runs.
            if (try stoppedAfterSwap(request.out, request.package_paths, position, run.skipped_voice.list.items, run.backups.items, first)) return error.Interrupted;
            try stopAfterSwap(request.out, options, &result);
            break;
        }
    }

    // Every package has been applied.
    if (!result.stopped_after_swap) try afterwards(scratch, io, rest, options, software, summary.target_version, hooks, &result);
    result.skipped_voice = try copyPaths(allocator, run.skipped_voice.list.items);
    errdefer freePaths(allocator, result.skipped_voice);
    result.backups = try copyPaths(allocator, run.backups.items);
    return result;
}

/// The packages' file names and sizes, as the marker records them.
fn packageIds(scratch: std.mem.Allocator, packages: []const package_read.Info) ![]const package_marker.PackageId {
    const ids = try scratch.alloc(package_marker.PackageId, packages.len);
    for (packages, ids) |info, *id| id.* = .{ .name = std.fs.path.basename(info.path), .size = info.size };
    return ids;
}

/// What an earlier apply left in the game folder (`package_marker`). A stop while building left
/// its work folder: it's removed, if it has a name Zift gives its work folders, and so is the
/// marker. A crash cut a swap short: it's finished when `request` gives the same packages, in
/// the same order (else explained, `error.Reported`), and the marker is returned. Null when
/// there's no swap to finish.
fn settleLeftover(scratch: std.mem.Allocator, io: std.Io, request: ApplyRequest) !?package_marker.Marker {
    var dir = try std.Io.Dir.cwd().openDir(io, request.directory_path, .{});
    defer dir.close(io);
    const marker = (try package_marker.read(scratch, io, dir)) orelse return null;
    const out = request.out;
    switch (marker.phase) {
        .building => {
            if (package_marker.isWorkspaceName(marker.workspace)) try removeLeftWork(scratch, io, dir, marker.workspace, out);
            package_marker.remove(io, dir);
            return null;
        },
        .swapping => {
            if (!try samePackages(io, request.package_paths, marker.packages)) {
                try out.writeAll("The game's last update was cut short while swapping files from ");
                for (marker.packages, 0..) |id, index| {
                    if (index != 0) try out.writeAll(", ");
                    try out.writeAll(id.name);
                }
                try out.writeAll(". Finish it with those same files.\n");
                try out.flush();
                return error.Reported;
            }
            try package_marker.finishSwap(scratch, io, dir, marker, out);
            return marker;
        },
    }
}

/// Deletes the work folder `name` (a Zift work-folder name) that a stop while building left,
/// when it's a plain folder: not a link or junction, and not a stopped `.ziff` update's
/// (`.zift-work` holding `state`, which that update needs to finish). Otherwise it's left as
/// it is, and `out` says why.
fn removeLeftWork(scratch: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, out: *std.Io.Writer) !void {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => |e| return e,
    };
    if (stat.kind != .directory) {
        try out.print("Left {s} as it is: a stopped update named it as its work folder, but it isn't a plain folder (it may be a link). Delete it yourself if nothing needs it.\n", .{name});
        return out.flush();
    }
    if (std.mem.eql(u8, name, inplace_work) and try exists(io, dir, try std.fmt.allocPrint(scratch, "{s}/state", .{name}))) {
        try out.print("Left {s} as it is: it holds the progress of a stopped .ziff update, which needs it. Finish that update with the same .ziff file.\n", .{name});
        return out.flush();
    }
    try dir.deleteTree(io, name);
    try out.print("Removed the work folder a stopped update left behind ({s}).\n", .{name});
    try out.flush();
}

const inplace_work = @import("inplace.zig").work_name;

fn exists(io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
    _ = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => |e| return e,
    };
    return true;
}

/// Whether `paths` are the packages `ids` names: the same file names and sizes, in order.
fn samePackages(io: std.Io, paths: []const []const u8, ids: []const package_marker.PackageId) !bool {
    if (paths.len != ids.len) return false;
    for (paths, ids) |path, id| {
        if (!std.mem.eql(u8, std.fs.path.basename(path), id.name)) return false;
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => return false,
            else => |e| return e,
        };
        if (stat.kind != .file or stat.size != id.size) return false;
    }
    return true;
}

/// Ctrl+C during the swap of `package_paths[position]`, which finished. With packages still to
/// apply, `out` names them, with what the packages applied so far left and backed up (as
/// `writeStopped`), and it's true: the update stops there.
fn stoppedAfterSwap(
    out: *std.Io.Writer,
    package_paths: []const []const u8,
    position: usize,
    skipped_voice: []const []const u8,
    backups: []const []const u8,
    first: usize,
) !bool {
    if (position + 1 == package_paths.len) return false;
    try out.print("Stopped by Ctrl+C after {s} was applied. Still to apply: ", .{std.fs.path.basename(package_paths[position])});
    try writeNames(out, package_paths[position + 1 ..], .package);
    try out.writeAll(".\n");
    try writeKept(out, skipped_voice, backups, package_paths[first..]);
    return true;
}

/// Ctrl+C once every swap has finished: the update stands, and the steps after it are skipped
/// (`stopped_after_swap`), or the rest of them when it came during one.
fn stopAfterSwap(out: *std.Io.Writer, options: Options, result: *Result) !void {
    result.stopped_after_swap = true;
    if (!options.clean and options.check == .none and !options.delete_packages) return;
    try out.writeAll("Stopped by Ctrl+C once the update was applied: the steps after it were skipped or stopped. The update itself is complete.\n");
    try out.flush();
}

/// One request's packages, applied in order.
const Run = struct {
    /// Backs each package's own arena (`applyPackage`).
    allocator: std.mem.Allocator,
    /// For what's kept from every package, until the request ends.
    scratch: std.mem.Allocator,
    io: std.Io,
    request: ApplyRequest,
    hooks: Hooks,
    options: Options,
    /// `package_read.read`'s, in the order they apply.
    packages: []const package_read.Info,
    /// Every package of the request, for the marker: `packages`, after any whose cut-short
    /// swap was finished first.
    ids: []const package_marker.PackageId,
    /// Where `packages` start in `ids`.
    first: usize,
    /// The game's file lists before the first package (`package_read.listsBeforePackages`).
    game_lists: []const manifest_mod.MetadataFile,
    skipped_voice: PathSet = .{},
    /// With Back up, one per package applied so far, in order.
    backups: std.ArrayList([]const u8) = .empty,

    /// Applies `packages[index]` to the game as the packages before it left it, with its own
    /// work folder, swap and (with Back up) backup.
    fn applyPackage(run: *Run, index: usize) !void {
        const info = run.packages[index];
        // archive.zig never frees what it allocates: each package's work has an arena of its own.
        var arena = std.heap.ArenaAllocator.init(run.allocator);
        defer arena.deinit();
        const work = arena.allocator();

        // Only voice-pack misfits get this far, and only when they may be left.
        var leave: std.StringHashMapUnmanaged(void) = .empty;
        for (info.misfits) |misfit| {
            if (misfit.voice) try leave.put(work, misfit.path, {});
        }
        var voice_paths = try package_read.packageVoicePaths(work, run.game_lists, run.packages, index);
        var skipped_voice: std.ArrayList([]const u8) = .empty;
        const backup_path = if (run.options.backup) try backupPath(run.scratch, run.request.directory_path, info.path) else null;
        try archive.apply(work, run.io, info.path, run.request.directory_path, .{
            .assume_yes = true,
            .verify_md5 = true,
            .force = false,
            .prompter = run.request.prompter,
            .free_space = run.hooks.free_space,
            .package = .{
                .voice_paths = &voice_paths,
                .leave = &leave,
                .skipped_voice = &skipped_voice,
                .backup_path = backup_path,
                .ids = run.ids,
                .current = run.first + index,
                .crash_after_publish = run.hooks.crash_after_publish,
                .stop_after_publish = run.hooks.stop_after_publish,
                .fail_after_publish = run.hooks.fail_after_publish,
                .rollback_conflict = run.hooks.rollback_conflict,
            },
        }, run.request.out);
        for (skipped_voice.items) |path| try run.skipped_voice.add(run.scratch, path);
        if (backup_path) |path| try run.backups.append(run.scratch, path);
    }
};

/// Paths in the order they were first added, each once.
const PathSet = struct {
    list: std.ArrayList([]const u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// Adds a copy of `path` (allocated with `allocator`) unless it's there already.
    fn add(self: *PathSet, allocator: std.mem.Allocator, path: []const u8) !void {
        if (self.seen.contains(path)) return;
        const copy = try allocator.dupe(u8, path);
        try self.seen.put(allocator, copy, {});
        try self.list.append(allocator, copy);
    }
};

/// A package after the first (`package_paths[index]`) failed or was refused; the ones before it
/// stay applied. With them: the voice-pack files they left as they were (`skipped_voice`), and
/// the backups they wrote (`backups`, one per package from `package_paths[first]`: one whose
/// cut-short swap was finished first wrote none here).
fn writeStopped(
    out: *std.Io.Writer,
    package_paths: []const []const u8,
    index: usize,
    skipped_voice: []const []const u8,
    backups: []const []const u8,
    first: usize,
) !void {
    try out.writeAll("The update stopped after ");
    try writeNames(out, package_paths[0..index], .package);
    try out.writeAll(". Still to apply: ");
    try writeNames(out, package_paths[index..], .package);
    try out.writeAll(".\n");
    try writeKept(out, skipped_voice, backups, package_paths[first..]);
}

/// What the packages applied so far left as they were, and the backups they wrote:
/// `backups[i]` belongs to `backed_up[i]`, since Back up is on for all or none.
fn writeKept(out: *std.Io.Writer, skipped_voice: []const []const u8, backups: []const []const u8, backed_up: []const []const u8) !void {
    if (skipped_voice.len != 0) {
        try out.writeAll("Voice-pack files left as they were:\n");
        for (skipped_voice) |path| try out.print("  {s}\n", .{path});
    }
    for (backups, backed_up[0..backups.len]) |backup, path| {
        try out.print("The files {s} replaced or deleted are backed up in {s}.\n", .{ std.fs.path.basename(path), backup });
    }
    try out.flush();
}

const backup_suffix = "_backup.tar.zst";

/// The packages' file names, or their backups' (`backupPath`), separated by ", ".
fn writeNames(out: *std.Io.Writer, package_paths: []const []const u8, which: enum { package, backup }) !void {
    for (package_paths, 0..) |path, index| {
        if (index != 0) try out.writeAll(", ");
        const name = std.fs.path.basename(path);
        switch (which) {
            .package => try out.writeAll(name),
            .backup => try out.print("{s}" ++ backup_suffix, .{packageStem(name)}),
        }
    }
}

/// Back up names each package's backup after it (`backupPath`), so two packages whose names
/// differ only by `.zip` and `.tar.zst` (or come from different folders) would share one, and
/// the second would replace the first. That's refused before anything changes (explained,
/// `error.Reported`). Windows doesn't tell capitals apart in file names, so neither does this there.
fn refuseSameBackups(package_paths: []const []const u8, out: *std.Io.Writer) !void {
    for (package_paths, 0..) |path, index| {
        const stem = packageStem(std.fs.path.basename(path));
        for (package_paths[0..index]) |earlier| {
            const other = packageStem(std.fs.path.basename(earlier));
            const same = if (builtin.target.os.tag == .windows) std.ascii.eqlIgnoreCase(other, stem) else std.mem.eql(u8, other, stem);
            if (!same) continue;
            try out.print("Two packages would get the same backup name ({s}" ++ backup_suffix ++ "), so one backup would replace the other. Rename one of them, or turn Back up off.\n", .{other});
            try out.flush();
            return error.Reported;
        }
    }
}

/// "Back up"'s file for the package at `package_path`: its name without `.zip` or `.tar.zst`,
/// then `_backup.tar.zst`, in the game folder.
fn backupPath(allocator: std.mem.Allocator, directory_path: []const u8, package_path: []const u8) ![]const u8 {
    const name = try std.fmt.allocPrint(allocator, "{s}" ++ backup_suffix, .{packageStem(std.fs.path.basename(package_path))});
    return std.fs.path.join(allocator, &.{ directory_path, name });
}

/// HPack's steps once every package is applied: Clean, the check, then Delete package, once
/// the game reports `target_version`. Clean leaves checking to the check, so each problem is
/// listed once. The update is complete by now, so none of them fails it: each explains its
/// problems on `out` as warnings, and Ctrl+C during one skips the rest (`stopped_after_swap`)
/// instead of returning `error.Interrupted`.
fn afterwards(
    scratch: std.mem.Allocator,
    io: std.Io,
    request: ApplyRequest,
    options: Options,
    software: ?integrations.Software,
    target_version: []const u8,
    hooks: Hooks,
    result: *Result,
) !void {
    const out = request.out;
    if (options.clean) {
        clean_mod.runAfterUpdate(scratch, io, request.directory_path, request.prompter, out) catch |err| switch (err) {
            error.Interrupted => return stopAfterSwap(out, options, result),
            error.Canceled, error.OutOfMemory => return err,
            // Each file it couldn't remove is named already.
            error.CompletedWithErrors => {
                try out.writeAll("Clean couldn't remove some files (shown above). The update itself is complete.\n");
                try out.flush();
            },
            else => try warnUnfinished(out, "Clean", err),
        };
    }
    // See `Options.check`.
    const check: CheckMode = if (options.check == .none and options.clean) .basic else options.check;
    if (check != .none) {
        result.check_problems = checkFiles(scratch, io, request.directory_path, software, check, out) catch |err| switch (err) {
            error.Interrupted => return stopAfterSwap(out, options, result),
            error.Canceled, error.OutOfMemory => return err,
            else => blk: {
                try warnUnfinished(out, "The check", err);
                break :blk 0;
            },
        };
    }
    if (options.delete_packages) {
        // Ctrl+C the steps before it didn't notice.
        if (interrupt.requested()) return stopAfterSwap(out, options, result);
        if (try reportsVersion(scratch, io, request, target_version))
            result.deleted_packages = try deletePackages(io, request.package_paths, hooks, out);
    }
}

/// Whether the game now reports `target`, the version the packages lead to. Delete package
/// waits for it; when it isn't so, `out` says why every package is kept.
fn reportsVersion(scratch: std.mem.Allocator, io: std.Io, request: ApplyRequest, target: []const u8) !bool {
    const installed = integrations.detectIdentity(scratch, io, request.directory_path) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        // A version that can't be read isn't the one wanted.
        else => null,
    };
    const found = if (installed) |value| value.version else "";
    if (std.mem.eql(u8, found, target)) return true;
    const out = request.out;
    const one = request.package_paths.len == 1;
    try writeNames(out, request.package_paths, .package);
    try out.print(" {s} deleted: after the update the game reports {s}, not {s}, so the update may not have worked. Keep {s} until the game has been checked.\n", .{
        if (one) "wasn't" else "weren't",
        if (found.len != 0) found else "no version",
        target,
        if (one) "it" else "them",
    });
    try out.flush();
    return false;
}

/// A step after the update that couldn't finish; the update itself stands.
fn warnUnfinished(out: *std.Io.Writer, step: []const u8, err: anyerror) !void {
    try out.print("{s} didn't finish", .{step});
    if (err == error.Reported) {
        try out.writeAll(" (see above).");
    } else {
        try out.writeAll(": ");
        try reasons.writeInline(out, err);
    }
    try out.writeAll(" The update itself is complete.\n");
    try out.flush();
}

/// The check after the update: every file the game's lists name is there with the right size
/// (`basic`), or also has the right MD5 (`full`). Each problem is printed; returns how many.
fn checkFiles(
    scratch: std.mem.Allocator,
    io: std.Io,
    directory_path: []const u8,
    software: ?integrations.Software,
    mode: CheckMode,
    out: *std.Io.Writer,
) !usize {
    const view = if (software) |value|
        integrations.inspectInstall(scratch, io, value, directory_path) catch |err| return integrations.reportExpectedError(out, value, directory_path, err)
    else
        null;
    const state = (if (view) |value| value.state else null) orelse {
        try out.writeAll("The game files weren't checked: no file lists (pkg_version) were found for this game.\n");
        try out.flush();
        return 0;
    };
    var progress: ui.Progress = .{
        .io = io,
        .writer = out,
        .label = "Checking files",
        .total_bytes = if (mode == .full) verify.totalSize(state.expected) else 0,
        .total_files = state.expected.entries.len,
        .show_speed = mode == .full,
    };
    try progress.start();
    const problems = (if (mode == .full)
        verify.hashProblems(scratch, io, directory_path, state.expected.entries, &progress)
    else
        verify.sizeProblems(scratch, io, directory_path, state.expected.entries, &progress)) catch |err| {
        progress.abort();
        return err;
    };
    try progress.finish();
    if (problems.len == 1)
        try out.writeAll("The check found 1 problem:\n")
    else if (problems.len != 0)
        try out.print("The check found {d} problems:\n", .{problems.len});
    for (problems) |problem| try verify.printFailure(out, problem);
    try out.flush();
    return problems.len;
}

/// "Delete package", once the update has worked. A package that can't be deleted is named,
/// and the rest carry on. Returns how many were deleted.
fn deletePackages(io: std.Io, paths: []const []const u8, hooks: Hooks, out: *std.Io.Writer) !usize {
    var deleted: usize = 0;
    for (paths) |path| {
        hooks.delete_file(io, path) catch |err| {
            if (err == error.Canceled) return err;
            try out.print("Couldn't delete {s}: ", .{path});
            try reasons.writeInline(out, err);
            try out.writeAll(" Delete it yourself if you no longer need it.\n");
            continue;
        };
        deleted += 1;
    }
    try out.flush();
    return deleted;
}

/// A copy of `paths` allocated with `allocator`; `freePaths` frees it.
fn copyPaths(allocator: std.mem.Allocator, paths: []const []const u8) ![]const []const u8 {
    const copies = try allocator.alloc([]const u8, paths.len);
    var copied: usize = 0;
    errdefer {
        for (copies[0..copied]) |copy| allocator.free(copy);
        allocator.free(copies);
    }
    for (paths) |path| {
        copies[copied] = try allocator.dupe(u8, path);
        copied += 1;
    }
    return copies;
}

fn freePaths(allocator: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |path| allocator.free(path);
    allocator.free(paths);
}

/// Game files that don't fit refuse the packages, before any is applied; voice-pack files too
/// unless `skip_voice`. Each is listed with its sizes, under its package's name when there are
/// several.
fn refuseMisfits(packages: []const package_read.Info, skip_voice: bool, out: *std.Io.Writer) !void {
    var game: usize = 0;
    var voice: usize = 0;
    for (packages) |info| for (info.misfits) |misfit| {
        if (misfit.voice) voice += 1 else game += 1;
    };
    const several = packages.len > 1;
    if (game != 0) {
        if (several) {
            if (game == 1)
                try out.writeAll("These packages don't fit the game: 1 game file isn't what they expect.\n")
            else
                try out.print("These packages don't fit the game: {d} game files aren't what they expect.\n", .{game});
        } else if (game == 1)
            try out.writeAll("This package doesn't fit the game: 1 game file isn't what it expects.\n")
        else
            try out.print("This package doesn't fit the game: {d} game files aren't what it expects.\n", .{game});
        try writeMisfits(out, packages, false);
        try out.writeAll("Nothing was changed.\n");
        try out.flush();
        return error.Reported;
    }
    if (voice == 0 or skip_voice) return;
    const which = if (several) "these packages" else "this package";
    if (voice == 1)
        try out.print("1 voice-pack file doesn't match {s}; nothing was changed.\n", .{which})
    else
        try out.print("{d} voice-pack files don't match {s}; nothing was changed.\n", .{ voice, which });
    try writeMisfits(out, packages, true);
    try out.flush();
    return error.Reported;
}

/// The game files (or with `voice`, the voice-pack files) that don't fit, a row each.
fn writeMisfits(out: *std.Io.Writer, packages: []const package_read.Info, voice: bool) !void {
    const several = packages.len > 1;
    for (packages) |info| {
        var named = false;
        for (info.misfits) |misfit| {
            if (misfit.voice != voice) continue;
            if (several and !named) {
                try out.print("  In {s}:\n", .{std.fs.path.basename(info.path)});
                named = true;
            }
            try out.writeAll(if (several) "    " else "  ");
            if (misfit.found_size) |found|
                try out.print("{s}: expected {d} bytes, found {d}\n", .{ misfit.path, misfit.expected_size, found })
            else
                try out.print("{s}: missing\n", .{misfit.path});
        }
    }
}

/// HPack's menu, the check mode and "Start the update?" (no: `error.Aborted`), once for every
/// package. Back up and Delete package apply to each.
fn askOptions(
    scratch: std.mem.Allocator,
    request: ApplyRequest,
    summary: package_read.Summary,
    installed: ?integrations.Identity,
) !Options {
    var names: std.Io.Writer.Allocating = .init(scratch);
    try writeNames(&names.writer, request.package_paths, .package);
    var backup_names: std.Io.Writer.Allocating = .init(scratch);
    try writeNames(&backup_names.writer, request.package_paths, .backup);
    const from = if (installed) |value| (if (value.version.len != 0) value.version else null) else null;
    const title = try std.fmt.allocPrint(scratch, "Before updating the game {s} -> {s}\nwith {s}:", .{
        from orelse "the current version",
        summary.target_version,
        names.written(),
    });
    const defaults: Options = .{};
    var items = [_]prompter_mod.ToggleItem{
        .{
            .label = "Back up",
            .description = try std.fmt.allocPrint(scratch, "Save the files this update replaces or deletes into {s} in the game folder.", .{backup_names.written()}),
            .checked = defaults.backup,
        },
        .{
            .label = "Delete package",
            .description = try std.fmt.allocPrint(scratch, "Delete {s} once the update has worked.", .{names.written()}),
            .checked = defaults.delete_packages,
        },
        .{
            .label = "Clean",
            .description = "Afterwards, delete extra files in StreamingAssets that the game's file lists don't name.",
            .checked = defaults.clean,
        },
    };
    try request.prompter.toggles(title, &items);
    const modes = [_]CheckMode{ .none, .basic, .full };
    const check = try request.prompter.choose("Check the game files afterwards", &.{
        "None",
        "Basic: every listed file is there, with the right size",
        "Full: also check their MD5 hashes (slower)",
    }, @backingInt(defaults.check));
    if (!try request.prompter.yesNo("Start the update?", false)) return error.Aborted;
    return .{ .backup = items[0].checked, .delete_packages = items[1].checked, .clean = items[2].checked, .check = modes[check] };
}

/// A package's name without `.tar.zst` or `.zip`.
fn packageStem(name: []const u8) []const u8 {
    inline for (.{ ".tar.zst", ".zip" }) |extension| {
        if (std.ascii.endsWithIgnoreCase(name, extension)) return name[0 .. name.len - extension.len];
    }
    return name;
}

const zift_root = @import("../root.zig");
const zift_testing = zift_root.testing;

/// Answers from `script`, and keeps what was asked (each list as it was shown).
const Recorder = struct {
    script: prompter_mod.Scripted,
    arena: std.mem.Allocator,
    toggles_title: []const u8 = "",
    toggle_items: []const prompter_mod.ToggleItem = &.{},
    choose_label: []const u8 = "",
    choices: []const []const u8 = &.{},
    choose_default: ?usize = null,
    toggles_asked: usize = 0,
    yes_no: std.ArrayList(Asked) = .empty,

    const Asked = struct { label: []const u8, default: bool };

    fn prompter(self: *Recorder) Prompter {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = text, .toggles = toggles };

    fn from(context: ?*anyopaque) *Recorder {
        return @ptrCast(@alignCast(context.?));
    }

    fn yesNo(context: ?*anyopaque, label: []const u8, default: bool) anyerror!bool {
        const self = from(context);
        try self.yes_no.append(self.arena, .{ .label = try self.arena.dupe(u8, label), .default = default });
        return self.script.prompter().yesNo(label, default);
    }

    fn choose(context: ?*anyopaque, label: []const u8, choices: []const []const u8, default: usize) anyerror!usize {
        const self = from(context);
        self.choose_label = try self.arena.dupe(u8, label);
        const copy = try self.arena.alloc([]const u8, choices.len);
        for (choices, copy) |choice, *kept| kept.* = try self.arena.dupe(u8, choice);
        self.choices = copy;
        self.choose_default = default;
        return self.script.prompter().choose(label, choices, default);
    }

    fn text(_: ?*anyopaque, _: []const u8, _: ?[]const u8) anyerror![]const u8 {
        return error.TestUnexpectedQuestion;
    }

    fn toggles(context: ?*anyopaque, title: []const u8, items: []prompter_mod.ToggleItem) anyerror!void {
        const self = from(context);
        self.toggles_asked += 1;
        self.toggles_title = try self.arena.dupe(u8, title);
        const copy = try self.arena.alloc(prompter_mod.ToggleItem, items.len);
        for (items, copy) |item, *kept| kept.* = .{
            .label = try self.arena.dupe(u8, item.label),
            .description = try self.arena.dupe(u8, item.description),
            .checked = item.checked,
        };
        self.toggle_items = copy;
        return self.script.prompter().toggles(title, items);
    }
};

fn expectItem(item: prompter_mod.ToggleItem, label: []const u8, description: []const u8, checked: bool) !void {
    try std.testing.expectEqualStrings(label, item.label);
    try std.testing.expectEqualStrings(description, item.description);
    try std.testing.expectEqual(checked, item.checked);
}

/// No `.zift-work` folder is left in the game folder.
fn expectNoWorkFolder(io: std.Io, dir: std.Io.Dir, game: []const u8) !void {
    var folder = try dir.openDir(io, game, .{ .iterate = true });
    defer folder.close(io);
    var iterator = folder.iterate();
    while (try iterator.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".zift-work")) return error.TestWorkFolderLeft;
    }
}

fn readGameFile(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ![]const u8 {
    return dir.readFileAlloc(io, try std.fmt.allocPrint(a, "game/{s}", .{path}), a, .limited(1 << 20));
}

const voice_path = "Audio/Full/Cn/voice.pck";

/// A package file that makes the game report another version afterwards, as a real update does
/// (the test game's version comes from its `resources.assets`).
fn reports(comptime version: []const u8) zift_testing.File {
    return .{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .data = "app_version {\"DispatchVersion\":\"" ++ version ++ "\"}" };
}

test "applyPackages shows HPack's menu and asks to start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const before = try package_read.snapshot(a, io, tmp.dir, "game");

    // "Start the update?" no: cancelled, and nothing changed.
    var recorder: Recorder = .{ .arena = a, .script = .{ .answers = &.{
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = false },
    } } };
    var output: std.Io.Writer.Allocating = .init(a);
    var applied: usize = 99;
    try std.testing.expectError(error.Aborted, apply(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .applied = &applied,
        .prompter = recorder.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expect(recorder.script.finished());
    try std.testing.expectEqualStrings("Before updating the game CNBetaWin3.3.3 -> CNBetaWin3.3.4\nwith delta.tar.zst:", recorder.toggles_title);
    try std.testing.expectEqual(@as(usize, 3), recorder.toggle_items.len);
    try expectItem(recorder.toggle_items[0], "Back up", "Save the files this update replaces or deletes into delta_backup.tar.zst in the game folder.", false);
    try expectItem(recorder.toggle_items[1], "Delete package", "Delete delta.tar.zst once the update has worked.", false);
    try expectItem(recorder.toggle_items[2], "Clean", "Afterwards, delete extra files in StreamingAssets that the game's file lists don't name.", true);
    try std.testing.expectEqualStrings("Check the game files afterwards", recorder.choose_label);
    try std.testing.expectEqual(@as(usize, 3), recorder.choices.len);
    try std.testing.expectEqualStrings("None", recorder.choices[0]);
    try std.testing.expectEqualStrings("Basic: every listed file is there, with the right size", recorder.choices[1]);
    try std.testing.expectEqualStrings("Full: also check their MD5 hashes (slower)", recorder.choices[2]);
    try std.testing.expectEqual(@as(?usize, 0), recorder.choose_default);
    try std.testing.expectEqual(@as(usize, 1), recorder.yes_no.items.len);
    try std.testing.expectEqualStrings("Start the update?", recorder.yes_no.items[0].label);
    try std.testing.expect(!recorder.yes_no.items[0].default);
    try std.testing.expectEqual(@as(usize, 0), applied);
    // Byte for byte as it was, with no work folder.
    try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));

    // A ZIP's name loses .zip the same way.
    try std.testing.expectEqualStrings("delta", packageStem("delta.zip"));
    try std.testing.expectEqualStrings("delta", packageStem("delta.tar.zst"));

    // Yes: applied.
    var accept: Recorder = .{ .arena = a, .script = .{ .answers = &.{
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    } } };
    _ = try apply(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .applied = &applied,
        .prompter = accept.prompter(),
        .out = &output.writer,
    });
    try std.testing.expect(accept.script.finished());
    try std.testing.expectEqual(@as(usize, 1), applied);
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
}

test "applyPackages applies a package without its README or Gale files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = "old.txt", .data = "remove me" },
            .{ .path = "same", .data = "kept" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", format);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .files = &.{.{ .path = "dir/new.txt", .data = "new" }},
            // never-there.txt isn't in the game: ignored.
            .deletions = &.{ "old.txt", "never-there.txt" },
            .unchanged = &.{.{ .path = "same", .data = "kept" }},
            .extra = &.{.{ .path = ".Gale/info.json", .data = "{}" }},
            .version_info = "CNBetaWin3.3.4",
        });

        // With the options given, nothing is asked.
        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        var applied: usize = 0;
        const result = try apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{},
            .applied = &applied,
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        try std.testing.expectEqual(@as(usize, 1), applied);
        try std.testing.expectEqual(@as(usize, 0), result.skipped_voice.len);
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
        try std.testing.expectEqualStrings("new", try readGameFile(a, io, tmp.dir, "dir/new.txt"));
        try std.testing.expectEqualStrings("kept", try readGameFile(a, io, tmp.dir, "same"));
        try std.testing.expectEqualStrings("CNBetaWin3.3.4", try readGameFile(a, io, tmp.dir, "version_info"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/old.txt", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/README.txt", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/.Gale", .{}));
        const pkg_version = try std.mem.concat(a, u8, &.{
            try package_read.manifestRow(a, "dir/new.txt", "new"),
            try package_read.manifestRow(a, "a", "abXd"),
            try package_read.manifestRow(a, "same", "kept"),
        });
        try std.testing.expectEqualStrings(pkg_version, try readGameFile(a, io, tmp.dir, "pkg_version"));
        try expectNoWorkFolder(io, tmp.dir, "game");
    }
}

test "a game file that doesn't fit refuses before anything changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{
        .{ .path = "a", .data = "abcd" },
        .{ .path = "game.dll", .data = "12345" },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{
            .{ .path = "a", .old = "abcd", .new = "abXd" },
            .{ .path = "game.dll", .old = "1234", .new = "12345678" },
        },
        .files = &.{.{ .path = "new.txt", .data = "new" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const before = try package_read.snapshot(a, io, tmp.dir, "game");

    // Refused before the menu: nothing is asked.
    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.Reported, apply(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .prompter = none.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "doesn't fit the game") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "game.dll: expected 4 bytes, found 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Nothing was changed.") != null);
    try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));
}

test "voice files that don't fit are left only when the caller allows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = voice_path, .data = "old voice!" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", format);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .patches = &.{
                .{ .path = "a", .old = "abcd", .new = "abXd" },
                .{ .path = voice_path, .old = "voice", .new = "voice, newer" },
            },
            .files = &.{.{ .path = "new.txt", .data = "new" }},
            .voice = &.{voice_path},
            .version_info = "CNBetaWin3.3.4",
        });
        const before = try package_read.snapshot(a, io, tmp.dir, "game");

        // Not allowed: refused, nothing changed.
        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        try std.testing.expectError(error.Reported, apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        }));
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "1 voice-pack file doesn't match this package; nothing was changed.") != null);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), voice_path ++ ": expected 5 bytes, found 10") != null);
        try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));

        // Allowed: the rest is applied, and the voice file stays as it was.
        const result = try apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{},
            .skip_voice_misfits = true,
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
        try std.testing.expectEqualStrings("new", try readGameFile(a, io, tmp.dir, "new.txt"));
        try std.testing.expectEqualStrings("old voice!", try readGameFile(a, io, tmp.dir, voice_path));
        try std.testing.expectEqual(@as(usize, 1), result.skipped_voice.len);
        try std.testing.expectEqualStrings(voice_path, result.skipped_voice[0]);
        try expectNoWorkFolder(io, tmp.dir, "game");
    }
}

test "a game file that fails its MD5 stops before the swap; a voice file is left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = voice_path, .data = "voice" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const before = try package_read.snapshot(a, io, tmp.dir, "game");
        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);

        // The package's pkg_version gives `a` another MD5 (same size): nothing changes.
        const bad_game = try package_read.packagePath(a, root_path, "bad-game", format);
        try zift_testing.writeHdiffPackage(a, io, bad_game, .{
            .format = format,
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .files = &.{.{ .path = "new.txt", .data = "new" }},
            .pkg_version = try std.mem.concat(a, u8, &.{
                try package_read.manifestRow(a, "a", "abYd"),
                try package_read.manifestRow(a, "new.txt", "new"),
            }),
            .version_info = "CNBetaWin3.3.4",
        });
        try std.testing.expectError(error.Reported, apply(a, io, .{
            .package_paths = &.{bad_game},
            .directory_path = game,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        }));
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "1 game file from this package failed its checks") != null);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "  a: the new file isn't what the package's file lists say") != null);
        try std.testing.expect(contains(output.written(), try std.fmt.allocPrint(a, "Nothing from {s} was changed. The package may be damaged: download it again.\n", .{std.fs.path.basename(bad_game)})));
        try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));

        // The audio list gives the voice file another MD5: the rest is applied without it.
        const bad_voice = try package_read.packagePath(a, root_path, "bad-voice", format);
        try zift_testing.writeHdiffPackage(a, io, bad_voice, .{
            .format = format,
            .patches = &.{
                .{ .path = "a", .old = "abcd", .new = "abXd" },
                .{ .path = voice_path, .old = "voice", .new = "voice, newer" },
            },
            .files = &.{.{ .path = "new.txt", .data = "new" }},
            .voice = &.{voice_path},
            .audio_pkg_version = try package_read.manifestRow(a, voice_path, "voice, NEWER"),
            .version_info = "CNBetaWin3.3.4",
        });
        const result = try apply(a, io, .{
            .package_paths = &.{bad_voice},
            .directory_path = game,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
        try std.testing.expectEqualStrings("new", try readGameFile(a, io, tmp.dir, "new.txt"));
        try std.testing.expectEqualStrings("voice", try readGameFile(a, io, tmp.dir, voice_path));
        try std.testing.expectEqual(@as(usize, 1), result.skipped_voice.len);
        try std.testing.expectEqualStrings(voice_path, result.skipped_voice[0]);
        try expectNoWorkFolder(io, tmp.dir, "game");
    }
}

test "a package made for another version is refused without asking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        // Zift's own record of the version a package starts from.
        .extra = &.{.{ .path = ".zift-source-v1.json", .data = "{\"software\":\"zzz\",\"version\":\"CNBetaWin3.3.2\"}" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const before = try package_read.snapshot(a, io, tmp.dir, "game");

    // Zift's command line would ask "Apply anyway?"; here nothing is asked.
    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.Reported, apply(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .options = .{},
        .prompter = none.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "This package was made for another version of the game, so nothing was changed.") != null);
    try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));
}

test "a deleted path the package also writes keeps the new file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "dir/new.txt", .data = "old" }});
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", format);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .files = &.{.{ .path = "dir/new.txt", .data = "new" }},
            .deletions = &.{"dir/new.txt"},
            .version_info = "CNBetaWin3.3.4",
        });

        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        _ = try apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        try std.testing.expectEqualStrings("new", try readGameFile(a, io, tmp.dir, "dir/new.txt"));
        try expectNoWorkFolder(io, tmp.dir, "game");
    }
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "Back up saves the files the package replaces or deletes, as they were" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        const old_list = try package_read.manifestRow(a, "a", "abcd");
        try package_read.writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = "old.txt", .data = "remove me" },
            .{ .path = "same", .data = "kept" },
            .{ .path = "pkg_version", .data = old_list },
            // An older backup of the same name is replaced.
            .{ .path = "delta_backup.tar.zst", .data = "an older backup" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", format);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .files = &.{.{ .path = "dir/new.txt", .data = "new" }},
            .deletions = &.{"old.txt"},
            .unchanged = &.{.{ .path = "same", .data = "kept" }},
            .version_info = "CNBetaWin3.3.4",
        });

        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        const result = try apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{ .backup = true },
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        // `delta.zip` and `delta.tar.zst` both give `delta_backup.tar.zst`.
        const backup = try std.fs.path.join(a, &.{ game, "delta_backup.tar.zst" });
        try std.testing.expectEqual(@as(usize, 1), result.backups.len);
        try std.testing.expectEqualStrings(backup, result.backups[0]);
        try std.testing.expect(contains(output.written(), "Backing up"));
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));

        // Unpacked, it holds the old files and lists, and nothing the update added or left alone.
        const unpacked = try std.fs.path.join(a, &.{ root_path, "unpacked" });
        try @import("../extract.zig").extract(a, io, .{
            .archive_path = backup,
            .destination = unpacked,
            .strip_single_folder = false,
            .out = &output.writer,
        });
        try std.testing.expectEqualStrings("abcd", try tmp.dir.readFileAlloc(io, "unpacked/a", a, .limited(1 << 20)));
        try std.testing.expectEqualStrings("remove me", try tmp.dir.readFileAlloc(io, "unpacked/old.txt", a, .limited(1 << 20)));
        try std.testing.expectEqualStrings(old_list, try tmp.dir.readFileAlloc(io, "unpacked/pkg_version", a, .limited(1 << 20)));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "unpacked/dir/new.txt", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "unpacked/same", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "unpacked/delta_backup.tar.zst", .{}));
        try expectNoWorkFolder(io, tmp.dir, "game");
    }
}

test "a backup that can't be written stops the update with nothing changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{
        .{ .path = "a", .data = "abcd" },
        // A folder where the backup goes.
        .{ .path = "delta_backup.tar.zst/kept.txt", .data = "kept" },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const before = try package_read.snapshot(a, io, tmp.dir, "game");

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.Reported, apply(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .options = .{ .backup = true },
        .prompter = none.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expect(contains(output.written(), "Couldn't back up the files this update replaces into "));
    try std.testing.expect(contains(output.written(), "Nothing was changed."));
    // Byte for byte as it was: no partial backup, and no work folder.
    try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));
}

/// Free space for the tests that set it.
const TestSpace = struct {
    var free: u64 = 0;

    fn available(_: std.Io, _: []const u8) anyerror!?u64 {
        return free;
    }
};

test "Back up counts in the free-space check" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", format);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .version_info = "CNBetaWin3.3.4",
        });
        var output: std.Io.Writer.Allocating = .init(a);
        const summary = try package_read.read(a, io, .{ .paths = &.{package_path}, .directory = game, .out = &output.writer });
        // One byte more than the update needs without a backup.
        TestSpace.free = summary.space_required + 1;
        const before = try package_read.snapshot(a, io, tmp.dir, "game");
        var none: prompter_mod.Scripted = .{ .answers = &.{} };

        // With Back up, the backup of `a` doesn't fit as well: refused, nothing changed.
        try std.testing.expectError(error.Reported, applyWith(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{ .backup = true },
            .prompter = none.prompter(),
            .out = &output.writer,
        }, .{ .free_space = TestSpace.available }));
        try std.testing.expect(contains(output.written(), "Not enough free space to update the game: it needs "));
        try std.testing.expect(contains(output.written(), " is free. Free up space and run it again."));
        // Packages have no way past it, so -f isn't offered.
        try std.testing.expect(!contains(output.written(), "Use -f"));
        try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));

        // Without it, the update fits.
        _ = try applyWith(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        }, .{ .free_space = TestSpace.available });
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    }
}

test "Delete package removes the package only once the update has worked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{
        .{ .path = "a", .data = "abcd" },
        .{ .path = "game.dll", .data = "12345" },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const misfit = try package_read.packagePath(a, root_path, "misfit", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, misfit, .{
        .patches = &.{.{ .path = "game.dll", .old = "1234", .new = "12345678" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const good = try package_read.packagePath(a, root_path, "good", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, good, .{
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .files = &.{reports("CNBetaWin3.3.4")},
        .version_info = "CNBetaWin3.3.4",
    });
    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);

    // A game file that doesn't fit: refused, and the package stays.
    try std.testing.expectError(error.Reported, apply(a, io, .{
        .package_paths = &.{misfit},
        .directory_path = game,
        .options = .{ .delete_packages = true },
        .prompter = none.prompter(),
        .out = &output.writer,
    }));
    _ = try std.Io.Dir.cwd().statFile(io, misfit, .{});

    // Applied: deleted.
    const result = try apply(a, io, .{
        .package_paths = &.{good},
        .directory_path = game,
        .options = .{ .delete_packages = true },
        .prompter = none.prompter(),
        .out = &output.writer,
    });
    try std.testing.expectEqual(@as(usize, 1), result.deleted_packages);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, good, .{}));
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
}

fn refuseDelete(_: std.Io, _: []const u8) anyerror!void {
    return error.AccessDenied;
}

test "a package that can't be deleted is named, and the update still stands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .files = &.{reports("CNBetaWin3.3.4")},
        .version_info = "CNBetaWin3.3.4",
    });

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    const result = try applyWith(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .options = .{ .delete_packages = true },
        .prompter = none.prompter(),
        .out = &output.writer,
    }, .{ .delete_file = refuseDelete });
    try std.testing.expectEqual(@as(usize, 0), result.deleted_packages);
    const expected = try std.fmt.allocPrint(a, "Couldn't delete {s}: Windows denied access. Close the game and any program using these files, then try again. Delete it yourself if you no longer need it.\n", .{package_path});
    try std.testing.expect(contains(output.written(), expected));
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
}

test "Clean afterwards removes extra StreamingAssets files and lists them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const stale = "ZenlessZoneZeroBeta_Data/StreamingAssets/stale.blk";
    for ([_]bool{ false, true }) |clean| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = stale, .data = "stale" },
            // Outside Clean's scope.
            .{ .path = "remielle.exe", .data = "launcher" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .version_info = "CNBetaWin3.3.4",
        });

        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        _ = try apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{ .clean = clean },
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
        try std.testing.expectEqualStrings("launcher", try readGameFile(a, io, tmp.dir, "remielle.exe"));
        if (clean) {
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/" ++ stale, .{}));
            try std.testing.expect(contains(output.written(), stale));
        } else {
            try std.testing.expectEqualStrings("stale", try readGameFile(a, io, tmp.dir, stale));
            try std.testing.expect(!contains(output.written(), stale));
        }
    }
}

test "Basic and Full checks report problems without failing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const Case = struct { check: CheckMode, listed: zift_testing.File, problems: usize };
    const cases = [_]Case{
        // Listed with another MD5 (the same size): only Full sees it.
        .{ .check = .basic, .listed = .{ .path = "same", .data = "kepX" }, .problems = 0 },
        .{ .check = .full, .listed = .{ .path = "same", .data = "kepX" }, .problems = 1 },
        // Listed, and not in the game.
        .{ .check = .basic, .listed = .{ .path = "gone", .data = "gone" }, .problems = 1 },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = "same", .data = "kept" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .unchanged = &.{case.listed},
            .version_info = "CNBetaWin3.3.4",
        });

        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        const result = try apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{ .clean = false, .check = case.check },
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        try std.testing.expectEqual(case.problems, result.check_problems);
        try std.testing.expect(contains(output.written(), "Checking files"));
        if (case.problems == 0) {
            try std.testing.expect(!contains(output.written(), "The check found"));
        } else {
            const heading = std.mem.indexOf(u8, output.written(), "The check found 1 problem:\n") orelse return error.TestHeadingMissing;
            try std.testing.expect(contains(output.written()[heading..], case.listed.path));
        }
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    }
}

test "with Clean on, each problem is listed once, by the check" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const Case = struct { clean: bool, check: CheckMode, problems: usize };
    const cases = [_]Case{
        .{ .clean = true, .check = .basic, .problems = 1 },
        .{ .clean = true, .check = .full, .problems = 1 },
        // Clean checked the sizes on its own before, so None still does.
        .{ .clean = true, .check = .none, .problems = 1 },
        .{ .clean = false, .check = .none, .problems = 0 },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            // Listed, and not in the game.
            .unchanged = &.{.{ .path = "gone", .data = "gone" }},
            .version_info = "CNBetaWin3.3.4",
        });

        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        const result = try apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{ .clean = case.clean, .check = case.check },
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        try std.testing.expectEqual(case.problems, result.check_problems);
        try std.testing.expectEqual(case.problems, std.mem.count(u8, output.written(), "gone is missing"));
        try std.testing.expect(!contains(output.written(), ui.completed_with_errors));
    }
}

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn CloseHandle(handle: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;

test "a file Clean can't remove is named, and the update stands" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const stale = "ZenlessZoneZeroBeta_Data/StreamingAssets/stale.blk";
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{
        .{ .path = "a", .data = "abcd" },
        .{ .path = stale, .data = "stale" },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .version_info = "CNBetaWin3.3.4",
    });
    // Another program has it open and lets others read it but not delete it, so Clean sees it
    // and Windows won't delete it.
    const generic_read = 0x80000000;
    const share_read_write = 0x1 | 0x2;
    const open_existing = 3;
    const held = CreateFileW(try std.unicode.utf8ToUtf16LeAllocZ(a, try std.fs.path.join(a, &.{ game, stale })), generic_read, share_read_write, null, open_existing, 0, null);
    if (held == std.os.windows.INVALID_HANDLE_VALUE) return error.CantHoldOpen;
    defer _ = CloseHandle(held);

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    _ = try apply(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .options = .{ .clean = true },
        .prompter = none.prompter(),
        .out = &output.writer,
    });
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expectEqualStrings("stale", try readGameFile(a, io, tmp.dir, stale));
    try std.testing.expect(contains(output.written(), "Cleaning: " ++ stale));
    try std.testing.expect(contains(output.written(), "Clean couldn't remove some files (shown above). The update itself is complete.\n"));
    try std.testing.expect(!contains(output.written(), ui.completed_with_errors));
}

test "the steps after the update only warn when they can't run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{
        .{ .path = "a", .data = "abcd" },
        // A damaged list the package doesn't replace: once the game has a pkg_version, Clean
        // and the check can't read the game's lists.
        .{ .path = "Audio_English_pkg_version", .data = "not a file list" },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .files = &.{ .{ .path = voice_path, .data = "voice" }, reports("CNBetaWin3.3.4") },
        .voice = &.{voice_path},
        .version_info = "CNBetaWin3.3.4",
    });

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    var applied: usize = 0;
    const result = try apply(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .options = .{ .clean = true, .check = .basic, .delete_packages = true },
        .applied = &applied,
        .prompter = none.prompter(),
        .out = &output.writer,
    });
    try std.testing.expectEqual(@as(usize, 1), applied);
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expectEqualStrings("voice", try readGameFile(a, io, tmp.dir, voice_path));
    try std.testing.expect(contains(output.written(), "invalid Zenless Zone Zero manifest data"));
    try std.testing.expect(contains(output.written(), "Clean didn't finish (see above). The update itself is complete.\n"));
    try std.testing.expect(contains(output.written(), "The check didn't finish (see above). The update itself is complete.\n"));
    try std.testing.expectEqual(@as(usize, 0), result.check_problems);
    // The update worked, so the package goes.
    try std.testing.expectEqual(@as(usize, 1), result.deleted_packages);
}

/// Rewrites the package at `path` with bytes after the end of its entry `name`, an HDIFF13
/// patch: its header still fits the game, but the patch no longer applies.
fn lengthenPatch(a: std.mem.Allocator, io: std.Io, root_path: []const u8, path: []const u8, format: zift_testing.PackageFormat, name: []const u8) !void {
    const Builder = @import("../archive/writer.zig").Builder;
    const Copy = struct {
        fn add(builder: *Builder, allocator: std.mem.Allocator, entry_path: []const u8, data: []const u8, lengthened: []const u8) !void {
            const bytes = if (std.mem.eql(u8, entry_path, lengthened)) try std.mem.concat(allocator, u8, &.{ data, "trailing bytes" }) else data;
            try builder.add(.{ .path = entry_path, .size = bytes.len, .data = .{ .bytes = bytes } }, null);
        }
    };
    const cwd = std.Io.Dir.cwd();
    const copy_path = try std.fmt.allocPrint(a, "{s}.copy", .{path});
    {
        var builder = try Builder.init(a, io, root_path, copy_path, if (format == .zip) .zip_deflate else .tar_zstd, .{});
        defer builder.deinit();
        switch (format) {
            .tar_zstd => {
                const tar_zstd = @import("../archive/tar.zig");
                const size = (try cwd.statFile(io, path, .{})).size;
                const stream = try tar_zstd.Stream.init(a, io, path, 0, size);
                defer stream.deinit();
                while (try stream.next()) |file| {
                    const data = try stream.readCurrentAlloc(a, file, 1 << 20);
                    try Copy.add(&builder, a, file.name, data, name);
                }
            },
            .zip => {
                const zip = @import("../archive/zip.zig");
                var file = try cwd.openFile(io, path, .{ .allow_directory = false });
                defer file.close(io);
                var buffer: [64 * 1024]u8 = undefined;
                var reader = file.reader(io, &buffer);
                const central = try zip.readCentral(a, &reader);
                for (central.entries) |entry| try Copy.add(&builder, a, entry.path, try zip.extractEntryAlloc(a, &reader, entry, 1 << 20), name);
            },
        }
        try builder.finish();
    }
    try cwd.rename(copy_path, cwd, path, io);
}

test "a game file whose patch fails to build stops before the swap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", format);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .files = &.{.{ .path = "new.txt", .data = "new" }},
            .version_info = "CNBetaWin3.3.4",
        });
        try lengthenPatch(a, io, root_path, package_path, format, "a.hdiff");
        const before = try package_read.snapshot(a, io, tmp.dir, "game");

        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        try std.testing.expectError(error.Reported, apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        }));
        try std.testing.expect(contains(output.written(), "1 game file from this package failed its checks:\n"));
        try std.testing.expect(contains(output.written(), "  a: the patch couldn't be applied\n"));
        try std.testing.expect(contains(output.written(), try std.fmt.allocPrint(a, "Nothing from {s} was changed.", .{std.fs.path.basename(package_path)})));
        // Byte for byte as it was, with no work folder.
        try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));
    }
}

/// The file `path` inside the backup at `backup`, unpacked into `<root_path>/<folder>`.
fn readBackedUp(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, root_path: []const u8, backup: []const u8, folder: []const u8, path: []const u8) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(a);
    try @import("../extract.zig").extract(a, io, .{
        .archive_path = backup,
        .destination = try std.fs.path.join(a, &.{ root_path, folder }),
        .strip_single_folder = false,
        .out = &output.writer,
    });
    return dir.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, path }), a, .limited(1 << 20));
}

test "two packages apply in order with one menu" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const first = try package_read.packagePath(a, root_path, "first", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const second = try package_read.packagePath(a, root_path, "second", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .patches = &.{.{ .path = "a", .old = "abXd", .new = "abXY" }},
        .files = &.{reports("CNBetaWin3.3.5")},
        .version_info = "CNBetaWin3.3.5",
    });

    // Back up, Delete package and Clean on.
    var recorder: Recorder = .{ .arena = a, .script = .{ .answers = &.{
        .{ .toggles = &.{ true, true, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    } } };
    var output: std.Io.Writer.Allocating = .init(a);
    var applied: usize = 99;
    const result = try apply(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .applied = &applied,
        .prompter = recorder.prompter(),
        .out = &output.writer,
    });
    // One menu and one "Start the update?" for both, naming each.
    try std.testing.expect(recorder.script.finished());
    try std.testing.expectEqual(@as(usize, 1), recorder.toggles_asked);
    try std.testing.expectEqualStrings("Before updating the game CNBetaWin3.3.3 -> CNBetaWin3.3.5\nwith first.zip, second.tar.zst:", recorder.toggles_title);
    try expectItem(recorder.toggle_items[0], "Back up", "Save the files this update replaces or deletes into first_backup.tar.zst, second_backup.tar.zst in the game folder.", false);
    try expectItem(recorder.toggle_items[1], "Delete package", "Delete first.zip, second.tar.zst once the update has worked.", false);
    try std.testing.expectEqual(@as(usize, 1), recorder.yes_no.items.len);
    try std.testing.expectEqualStrings("Start the update?", recorder.yes_no.items[0].label);

    try std.testing.expectEqual(@as(usize, 2), applied);
    try std.testing.expectEqualStrings("abXY", try readGameFile(a, io, tmp.dir, "a"));
    // Each package has its own backup, of the game as the one before it left it.
    try std.testing.expectEqual(@as(usize, 2), result.backups.len);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ game, "first_backup.tar.zst" }), result.backups[0]);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ game, "second_backup.tar.zst" }), result.backups[1]);
    try std.testing.expectEqualStrings("abcd", try readBackedUp(a, io, tmp.dir, root_path, result.backups[0], "first-backup", "a"));
    try std.testing.expectEqualStrings("abXd", try readBackedUp(a, io, tmp.dir, root_path, result.backups[1], "second-backup", "a"));
    // Both are deleted once both have worked.
    try std.testing.expectEqual(@as(usize, 2), result.deleted_packages);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, first, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, second, .{}));
    try expectNoWorkFolder(io, tmp.dir, "game");
}

test "a failing second package leaves the first applied and names what's left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const first = try package_read.packagePath(a, root_path, "first", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .version_info = "CNBetaWin3.3.4",
    });
    // Its pkg_version gives `a` another MD5 (the same size): it stops before its swap.
    const second = try package_read.packagePath(a, root_path, "second", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .patches = &.{.{ .path = "a", .old = "abXd", .new = "abXY" }},
        .pkg_version = try package_read.manifestRow(a, "a", "abXZ"),
        .version_info = "CNBetaWin3.3.5",
    });

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    var applied: usize = 99;
    try std.testing.expectError(error.Reported, apply(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .options = .{ .delete_packages = true },
        .applied = &applied,
        .prompter = none.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expectEqual(@as(usize, 1), applied);
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expect(contains(output.written(), "  a: the new file isn't what the package's file lists say\n"));
    // Only the failing package is unchanged: the first one was applied.
    try std.testing.expect(contains(output.written(), "Nothing from second.tar.zst was changed. The package may be damaged: download it again.\n"));
    try std.testing.expect(!contains(output.written(), "Nothing was changed."));
    try std.testing.expect(contains(output.written(), "The update stopped after first.zip. Still to apply: second.tar.zst.\n"));
    // Nothing afterwards: neither package is deleted.
    _ = try std.Io.Dir.cwd().statFile(io, first, .{});
    _ = try std.Io.Dir.cwd().statFile(io, second, .{});
    try expectNoWorkFolder(io, tmp.dir, "game");
}

test "a game file a later package doesn't fit refuses them all before anything changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const first = try package_read.packagePath(a, root_path, "first", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .version_info = "CNBetaWin3.3.4",
    });
    // Made from a 5-byte `a`, and the first package leaves 4 bytes.
    const second = try package_read.packagePath(a, root_path, "second", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .patches = &.{.{ .path = "a", .old = "abXdX", .new = "abXYZ" }},
        .version_info = "CNBetaWin3.3.5",
    });
    const before = try package_read.snapshot(a, io, tmp.dir, "game");

    // Refused before the menu: nothing is asked.
    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    var applied: usize = 99;
    try std.testing.expectError(error.Reported, apply(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .applied = &applied,
        .prompter = none.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expectEqual(@as(usize, 0), applied);
    try std.testing.expect(contains(output.written(), "These packages don't fit the game: 1 game file isn't what they expect.\n" ++
        "  In second.tar.zst:\n" ++
        "    a: expected 5 bytes, found 4\n" ++
        "Nothing was changed.\n"));
    try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));
}

test "a later package's voice files are classed by an earlier package's audio list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    // The game has no file lists of its own.
    try package_read.writeGame(a, io, tmp.dir, &.{
        .{ .path = "a", .data = "abcd" },
        .{ .path = voice_path, .data = "voice" },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    // Its Audio_Chinese_pkg_version names the voice file.
    const first = try package_read.packagePath(a, root_path, "first", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{
            .{ .path = "a", .old = "abcd", .new = "abXd" },
            .{ .path = voice_path, .old = "voice", .new = "voice, newer" },
        },
        .voice = &.{voice_path},
        .version_info = "CNBetaWin3.3.4",
    });
    // No audio list, and a pkg_version without the voice file, whose patch fails to build.
    const second = try package_read.packagePath(a, root_path, "second", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .patches = &.{
            .{ .path = "a", .old = "abXd", .new = "abXY" },
            .{ .path = voice_path, .old = "voice, newer", .new = "voice, newest" },
        },
        .pkg_version = try package_read.manifestRow(a, "a", "abXY"),
        .version_info = "CNBetaWin3.3.5",
    });
    try lengthenPatch(a, io, root_path, second, .tar_zstd, voice_path ++ ".hdiff");

    // A voice file, by the first package's list: left as the first package made it.
    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    var applied: usize = 99;
    const result = try apply(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .options = .{},
        .applied = &applied,
        .prompter = none.prompter(),
        .out = &output.writer,
    });
    try std.testing.expectEqual(@as(usize, 2), applied);
    try std.testing.expectEqualStrings("abXY", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expectEqualStrings("voice, newer", try readGameFile(a, io, tmp.dir, voice_path));
    try std.testing.expectEqual(@as(usize, 1), result.skipped_voice.len);
    try std.testing.expectEqualStrings(voice_path, result.skipped_voice[0]);
}

test "a voice file left by two packages is listed once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    // The voice file isn't there, so neither package's patch of it fits.
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const first = try package_read.packagePath(a, root_path, "first", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{
            .{ .path = "a", .old = "abcd", .new = "abXd" },
            .{ .path = voice_path, .old = "voice", .new = "voice, newer" },
        },
        .voice = &.{voice_path},
        .version_info = "CNBetaWin3.3.4",
    });
    const second = try package_read.packagePath(a, root_path, "second", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .patches = &.{
            .{ .path = "a", .old = "abXd", .new = "abXY" },
            .{ .path = voice_path, .old = "voice, newer", .new = "voice, newest" },
        },
        .voice = &.{voice_path},
        .version_info = "CNBetaWin3.3.5",
    });

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    const result = try apply(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .options = .{},
        .skip_voice_misfits = true,
        .prompter = none.prompter(),
        .out = &output.writer,
    });
    try std.testing.expectEqualStrings("abXY", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/" ++ voice_path, .{}));
    try std.testing.expectEqual(@as(usize, 1), result.skipped_voice.len);
    try std.testing.expectEqualStrings(voice_path, result.skipped_voice[0]);
}

test "Back up refuses two packages that would get the same backup name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    // Their names differ only by .zip and .tar.zst: both backups would be update_backup.tar.zst.
    const first = try package_read.packagePath(a, root_path, "update", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const second = try package_read.packagePath(a, root_path, "update", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .files = &.{.{ .path = "new.txt", .data = "new" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const before = try package_read.snapshot(a, io, tmp.dir, "game");
    const refusal = "Two packages would get the same backup name (update_backup.tar.zst), so one backup would replace the other. Rename one of them, or turn Back up off.\n";

    // Back up ticked in the menu: refused once it's answered, before anything changes.
    var recorder: Recorder = .{ .arena = a, .script = .{ .answers = &.{
        .{ .toggles = &.{ true, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    } } };
    var output: std.Io.Writer.Allocating = .init(a);
    var applied: usize = 99;
    try std.testing.expectError(error.Reported, apply(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .applied = &applied,
        .prompter = recorder.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expect(recorder.script.finished());
    try std.testing.expect(contains(output.written(), refusal));
    try std.testing.expectEqual(@as(usize, 0), applied);
    try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));

    // Without Back up, both apply.
    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    output.clearRetainingCapacity();
    _ = try apply(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .options = .{},
        .applied = &applied,
        .prompter = none.prompter(),
        .out = &output.writer,
    });
    try std.testing.expectEqual(@as(usize, 2), applied);
    try std.testing.expect(!contains(output.written(), "same backup name"));
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expectEqualStrings("new", try readGameFile(a, io, tmp.dir, "new.txt"));
}

test "Delete package keeps the packages when the game doesn't report the new version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    // Its version_info says 3.3.4, but it leaves the game's resources.assets at 3.3.3.
    const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .version_info = "CNBetaWin3.3.4",
    });

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    const result = try applyWith(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .options = .{ .delete_packages = true },
        .prompter = none.prompter(),
        .out = &output.writer,
    }, .{ .delete_file = refuseDelete });
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expectEqual(@as(usize, 0), result.deleted_packages);
    // Not even tried: `refuseDelete` would have been named.
    try std.testing.expect(!contains(output.written(), "Couldn't delete"));
    try std.testing.expect(contains(output.written(), "delta.tar.zst wasn't deleted: after the update the game reports CNBetaWin3.3.3, not CNBetaWin3.3.4, so the update may not have worked. Keep it until the game has been checked.\n"));
    _ = try std.Io.Dir.cwd().statFile(io, package_path, .{});
}

test "when a later package fails, what the earlier ones left and backed up is named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{
        .{ .path = "a", .data = "abcd" },
        .{ .path = voice_path, .data = "voice" },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    // Its voice patch fails to build, so the voice file is left as it was.
    const first = try package_read.packagePath(a, root_path, "first", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{
            .{ .path = "a", .old = "abcd", .new = "abXd" },
            .{ .path = voice_path, .old = "voice", .new = "voice, newer" },
        },
        .voice = &.{voice_path},
        .version_info = "CNBetaWin3.3.4",
    });
    try lengthenPatch(a, io, root_path, first, .zip, voice_path ++ ".hdiff");
    // Its pkg_version gives `a` another MD5: it stops before its swap.
    const second = try package_read.packagePath(a, root_path, "second", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .patches = &.{.{ .path = "a", .old = "abXd", .new = "abXY" }},
        .pkg_version = try package_read.manifestRow(a, "a", "abXZ"),
        .version_info = "CNBetaWin3.3.5",
    });

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    var applied: usize = 99;
    try std.testing.expectError(error.Reported, apply(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .options = .{ .backup = true },
        .applied = &applied,
        .prompter = none.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expectEqual(@as(usize, 1), applied);
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expectEqualStrings("voice", try readGameFile(a, io, tmp.dir, voice_path));
    const backup = try std.fs.path.join(a, &.{ game, "first_backup.tar.zst" });
    _ = try std.Io.Dir.cwd().statFile(io, backup, .{});
    // Right after the "stopped" line: the voice file the first package left, and its backup.
    const expected = try std.fmt.allocPrint(a, "The update stopped after first.zip. Still to apply: second.tar.zst.\n" ++
        "Voice-pack files left as they were:\n" ++
        "  " ++ voice_path ++ "\n" ++
        "The files first.zip replaced or deleted are backed up in {s}.\n", .{backup});
    try std.testing.expect(contains(output.written(), expected));
}

/// The game folder's package marker, or null.
fn readMarker(a: std.mem.Allocator, io: std.Io, game: []const u8) !?package_marker.Marker {
    var dir = try std.Io.Dir.cwd().openDir(io, game, .{});
    defer dir.close(io);
    return package_marker.read(a, io, dir);
}

/// Keeps what's written, and raises the stop flag, as Ctrl+C would, once `trigger` has been
/// written: to stop a step that has no test hook part-way.
const StopWhen = struct {
    seen: std.Io.Writer.Allocating,
    trigger: []const u8,
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn init(a: std.mem.Allocator, trigger: []const u8) StopWhen {
        return .{ .seen = .init(a), .trigger = trigger };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *StopWhen = @alignCast(@fieldParentPtr("writer", w));
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.seen.writer.writeAll(bytes);
            written += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| try self.seen.writer.writeAll(pattern);
        written += pattern.len * splat;
        if (contains(self.seen.written(), self.trigger)) interrupt.request();
        return written;
    }
};

test "a work folder left by a stop while building is removed at the next apply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_][]const u8{ ".zift-work-7", "save-data" }) |workspace| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        const left = try std.fmt.allocPrint(a, "{s}/staged/a", .{workspace});
        try package_read.writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = left, .data = "half built" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .version_info = "CNBetaWin3.3.4",
        });
        {
            var dir = try tmp.dir.openDir(io, "game", .{});
            defer dir.close(io);
            try package_marker.write(a, io, dir, .{
                .phase = .building,
                .workspace = workspace,
                .packages = &.{.{ .name = "delta.tar.zst", .size = 1 }},
                .current = 0,
            });
        }

        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        _ = try apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
        try std.testing.expect(try readMarker(a, io, game) == null);
        if (std.mem.eql(u8, workspace, ".zift-work-7")) {
            try std.testing.expect(contains(output.written(), "Removed the work folder a stopped update left behind (.zift-work-7).\n"));
            try expectNoWorkFolder(io, tmp.dir, "game");
        } else {
            // Not a name Zift gives its work folders: left alone.
            try std.testing.expectEqualStrings("half built", try readGameFile(a, io, tmp.dir, left));
            try std.testing.expect(!contains(output.written(), "Removed the work folder"));
        }
    }
}

test "Ctrl+C during the swap lets it finish and skips the steps after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    defer interrupt.reset();
    const stale = "ZenlessZoneZeroBeta_Data/StreamingAssets/stale.blk";
    // Ctrl+C during the swap, after its first file; then during Clean.
    for ([_]bool{ false, true }) |during_clean| {
        interrupt.reset();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = "old.txt", .data = "remove me" },
            .{ .path = stale, .data = "stale" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .files = &.{ .{ .path = "dir/new.txt", .data = "new" }, reports("CNBetaWin3.3.4") },
            .deletions = &.{"old.txt"},
            .version_info = "CNBetaWin3.3.4",
        });

        var stopper: StopWhen = .init(a, if (during_clean) "Scanning" else "never written");
        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        const result = try applyWith(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            // Every step after the swap is on.
            .options = .{ .clean = true, .check = .basic, .delete_packages = true },
            .prompter = none.prompter(),
            .out = &stopper.writer,
        }, .{ .stop_after_publish = if (during_clean) null else 1 });
        const output = stopper.seen.written();
        try std.testing.expect(result.stopped_after_swap);
        // The swap finished: every file is new.
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
        try std.testing.expectEqualStrings("new", try readGameFile(a, io, tmp.dir, "dir/new.txt"));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/old.txt", .{}));
        // What came after it was skipped: Clean (or the rest of it), the check and Delete package.
        try std.testing.expectEqualStrings("stale", try readGameFile(a, io, tmp.dir, stale));
        try std.testing.expect(!contains(output, "Checking files"));
        try std.testing.expectEqual(@as(usize, 0), result.deleted_packages);
        _ = try std.Io.Dir.cwd().statFile(io, package_path, .{});
        try std.testing.expect(contains(output, "Stopped by Ctrl+C once the update was applied: the steps after it were skipped or stopped. The update itself is complete.\n"));
        try std.testing.expect(try readMarker(a, io, game) == null);
        try expectNoWorkFolder(io, tmp.dir, "game");
    }
}

test "Ctrl+C during a swap with packages left stops after that package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    defer interrupt.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const first = try package_read.packagePath(a, root_path, "first", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .files = &.{.{ .path = "new.txt", .data = "new" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const second = try package_read.packagePath(a, root_path, "second", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .patches = &.{.{ .path = "a", .old = "abXd", .new = "abXY" }},
        .files = &.{reports("CNBetaWin3.3.5")},
        .version_info = "CNBetaWin3.3.5",
    });

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    var applied: usize = 99;
    try std.testing.expectError(error.Interrupted, applyWith(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .options = .{ .delete_packages = true },
        .applied = &applied,
        .prompter = none.prompter(),
        .out = &output.writer,
    }, .{ .stop_after_publish = 1 }));
    // The first package's swap finished; the second wasn't started.
    try std.testing.expectEqual(@as(usize, 1), applied);
    try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expectEqualStrings("new", try readGameFile(a, io, tmp.dir, "new.txt"));
    try std.testing.expect(contains(output.written(), "Stopped by Ctrl+C after first.zip was applied. Still to apply: second.tar.zst.\n"));
    _ = try std.Io.Dir.cwd().statFile(io, first, .{});
    _ = try std.Io.Dir.cwd().statFile(io, second, .{});
    try std.testing.expect(try readMarker(a, io, game) == null);
    try expectNoWorkFolder(io, tmp.dir, "game");
}

test "Ctrl+C while building changes nothing and leaves no work folder or marker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    defer interrupt.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try package_read.packagePath(a, root_path, "delta", .zip);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .format = .zip,
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .files = &.{.{ .path = "new.txt", .data = "new" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const before = try package_read.snapshot(a, io, tmp.dir, "game");
    var none: prompter_mod.Scripted = .{ .answers = &.{} };

    // Before it starts.
    zift_root.requestStop();
    var output: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.Interrupted, apply(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .options = .{},
        .prompter = none.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));

    // While staging, once the work folder and the marker are there.
    zift_root.clearStop();
    var stopper: StopWhen = .init(a, "Staging");
    try std.testing.expectError(error.Interrupted, apply(a, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .options = .{},
        .prompter = none.prompter(),
        .out = &stopper.writer,
    }));
    try std.testing.expect(contains(stopper.seen.written(), "Staging"));
    try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));
}

test "finishing a cut-short swap goes on with the packages after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try package_read.testRoot(a, &tmp.sub_path);
    try package_read.writeGame(a, io, tmp.dir, &.{.{ .path = "a", .data = "abcd" }});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const first = try package_read.packagePath(a, root_path, "first", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .files = &.{ .{ .path = "new.txt", .data = "new" }, reports("CNBetaWin3.3.4") },
        .version_info = "CNBetaWin3.3.4",
    });
    const second = try package_read.packagePath(a, root_path, "second", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .patches = &.{.{ .path = "a", .old = "abXd", .new = "abXY" }},
        .files = &.{reports("CNBetaWin3.3.5")},
        .version_info = "CNBetaWin3.3.5",
    });

    // Cut short during the first package's swap, after its first file.
    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.SimulatedCrash, applyWith(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .options = .{},
        .prompter = none.prompter(),
        .out = &output.writer,
    }, .{ .crash_after_publish = 1 }));
    const marker = (try readMarker(a, io, game)).?;
    try std.testing.expectEqual(package_marker.Phase.swapping, marker.phase);
    try std.testing.expectEqual(@as(usize, 0), marker.current);

    // The first is finished from its work folder; the menu is for the one still to apply.
    var recorder: Recorder = .{ .arena = a, .script = .{ .answers = &.{
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    } } };
    var applied: usize = 99;
    output.clearRetainingCapacity();
    const result = try apply(a, io, .{
        .package_paths = &.{ first, second },
        .directory_path = game,
        .applied = &applied,
        .prompter = recorder.prompter(),
        .out = &output.writer,
    });
    try std.testing.expect(result.finished_cut_short);
    try std.testing.expect(contains(output.written(), "Finishing the update that was cut short while swapping files.\n"));
    try std.testing.expect(recorder.script.finished());
    try std.testing.expectEqual(@as(usize, 1), recorder.toggles_asked);
    try std.testing.expectEqualStrings("Before updating the game CNBetaWin3.3.4 -> CNBetaWin3.3.5\nwith second.tar.zst:", recorder.toggles_title);
    try std.testing.expectEqual(@as(usize, 2), applied);
    try std.testing.expectEqualStrings("abXY", try readGameFile(a, io, tmp.dir, "a"));
    try std.testing.expectEqualStrings("new", try readGameFile(a, io, tmp.dir, "new.txt"));
    try std.testing.expect(try readMarker(a, io, game) == null);
    try expectNoWorkFolder(io, tmp.dir, "game");
}

test "a swap that can't be put back keeps its marker, and one that is put back doesn't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]bool{ true, false }) |conflict| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = "old.txt", .data = "remove me" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .files = &.{.{ .path = "dir/new.txt", .data = "new" }},
            .deletions = &.{"old.txt"},
            .version_info = "CNBetaWin3.3.4",
        });
        const before = try package_read.snapshot(a, io, tmp.dir, "game");

        // The swap fails after its first file, and putting it back fails or works.
        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        const result = applyWith(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        }, .{ .fail_after_publish = 1, .rollback_conflict = conflict });
        if (conflict) {
            try std.testing.expectError(error.Reported, result);
            // In plain words, with what to do; never the error's name or the command line's
            // developer advice. (The line before it gives the swap's own cause, here the test's.)
            try std.testing.expect(contains(output.written(), "The update failed part-way through swapping files, and the old files couldn't all be put back, so some game files are new and some aren't. " ++
                "Run the update again with the same packages to finish the swap. If that can't finish it, " ++ package_marker.repair_advice ++ "\n"));
            for ([_][]const u8{ "RollbackConflict", "rollback failed", "Inspect the destination", "error:", "Reason:" }) |developer| {
                try std.testing.expect(!contains(output.written(), developer));
            }
            // Part old, part new: unfinished, as after a crash, with its recovery data kept.
            try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/dir/new.txt", .{}));
            try std.testing.expectEqual(package_marker.Phase.swapping, (try readMarker(a, io, game)).?.phase);
            try std.testing.expectEqual(@as(?zift_root.UnfinishedKind, .package), try zift_root.unfinishedUpdateKind(io, game));
            _ = try tmp.dir.statFile(io, "game/.zift-work/backups/RECOVERY_REQUIRED", .{});
        } else {
            try std.testing.expectError(error.SimulatedSwapFailure, result);
            // Everything is put back: no marker, no work folder, and nothing changed.
            try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));
            try std.testing.expectEqual(@as(?zift_root.UnfinishedKind, null), try zift_root.unfinishedUpdateKind(io, game));
        }
    }
}

test "a work folder a stopped update named is kept when it isn't Zift's to delete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const Case = struct { workspace: []const u8, left: zift_testing.File, message: []const u8 };
    const cases = [_]Case{
        // A stopped .ziff update's progress, which that update needs to finish.
        .{
            .workspace = ".zift-work",
            .left = .{ .path = ".zift-work/state", .data = "a .ziff update's progress" },
            .message = "Left .zift-work as it is: it holds the progress of a stopped .ziff update, which needs it. Finish that update with the same .ziff file.\n",
        },
        // Not a folder (a link or junction stats the same way: not a directory).
        .{
            .workspace = ".zift-work-7",
            .left = .{ .path = ".zift-work-7", .data = "not a folder" },
            .message = "Left .zift-work-7 as it is: a stopped update named it as its work folder, but it isn't a plain folder (it may be a link). Delete it yourself if nothing needs it.\n",
        },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try package_read.testRoot(a, &tmp.sub_path);
        try package_read.writeGame(a, io, tmp.dir, &.{ .{ .path = "a", .data = "abcd" }, case.left });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try package_read.packagePath(a, root_path, "delta", .tar_zstd);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .version_info = "CNBetaWin3.3.4",
        });
        {
            var dir = try tmp.dir.openDir(io, "game", .{});
            defer dir.close(io);
            try package_marker.write(a, io, dir, .{
                .phase = .building,
                .workspace = case.workspace,
                .packages = &.{.{ .name = "delta.tar.zst", .size = 1 }},
                .current = 0,
            });
        }

        var none: prompter_mod.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(a);
        _ = try apply(a, io, .{
            .package_paths = &.{package_path},
            .directory_path = game,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        });
        // Left as it was, and said so; the marker is gone and the package applied.
        try std.testing.expectEqualStrings(case.left.data, try readGameFile(a, io, tmp.dir, case.left.path));
        try std.testing.expect(contains(output.written(), case.message));
        try std.testing.expect(!contains(output.written(), "Removed the work folder"));
        try std.testing.expect(try readMarker(a, io, game) == null);
        try std.testing.expectEqualStrings("abXd", try readGameFile(a, io, tmp.dir, "a"));
    }
}
