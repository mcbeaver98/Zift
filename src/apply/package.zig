//! Applies hdiff update packages for `zift.applyPackages`: reads them with `package_read`,
//! refuses ones that don't fit the game, asks HPack's questions, applies them through
//! `archive.zig`'s package mode, then runs HPack's steps afterwards (Clean, the check, Delete
//! package).

const std = @import("std");

const archive = @import("archive.zig");
const package_read = @import("package_read.zig");
const clean_mod = @import("../clean.zig");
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
    check: CheckMode = .none,
};

pub const ApplyRequest = struct {
    package_paths: []const []const u8,
    directory_path: []const u8,
    /// Null shows HPack's menu and "Start the update?" through `prompter`.
    options: ?Options = null,
    /// Leave voice-pack files that don't fit as they are. Game files that don't fit always refuse.
    skip_voice_misfits: bool = false,
    /// Set to how many packages were fully applied.
    applied: ?*usize = null,
    prompter: Prompter,
    out: *std.Io.Writer,
};

/// What happened besides the files the update wrote. `stopped_after_swap` and
/// `finished_cut_short` keep their defaults until the steps they describe are added.
pub const Result = struct {
    /// Voice-pack files left as they were: those that didn't fit, and those that failed.
    skipped_voice: []const []const u8 = &.{},
    /// Problems the check after the update found (warnings, not failures).
    check_problems: usize = 0,
    /// The backup files written ("Back up").
    backups: []const []const u8 = &.{},
    /// How many packages were deleted afterwards ("Delete package").
    deleted_packages: usize = 0,
    /// Ctrl+C during the swap: the swap finished, and the steps after it were skipped.
    stopped_after_swap: bool = false,
    /// A swap an earlier update left cut short was finished first.
    finished_cut_short: bool = false,
};

/// Applies the hdiff package in `request.package_paths` to the game in
/// `request.directory_path`. It's read whole first; a game file it doesn't fit refuses it, and
/// so does a voice-pack file unless `skip_voice_misfits`. Then (without `options`) HPack's menu
/// and "Start the update?" (no: `error.Aborted`). Every file is built in a work folder and
/// checked against the package's file lists before anything in the game changes; a game file
/// that fails stops it there, and a voice-pack file that fails is left as it was. With Back up,
/// the files the swap replaces or deletes are saved right before it, as
/// `<name without .zip/.tar.zst>_backup.tar.zst` in the game folder. Once the update is
/// applied: Clean, the check, then Delete package. The update is complete by then, so their
/// problems are explained on `out` as warnings, not returned. Refusals are explained on `out`
/// (`error.Reported`); errors reading the package are `readPackages`' own. Everything returned
/// is allocated with `allocator`.
pub fn apply(allocator: std.mem.Allocator, io: std.Io, request: ApplyRequest) !Result {
    return applyWith(allocator, io, request, .{});
}

/// What tests swap; `apply` uses the defaults.
const Hooks = struct {
    free_space: *const fn (std.Io, []const u8) anyerror!?u64 = storage.available,
    /// Removes a package ("Delete package").
    delete_file: *const fn (std.Io, []const u8) anyerror!void = deleteFile,
};

fn deleteFile(io: std.Io, path: []const u8) anyerror!void {
    return std.Io.Dir.cwd().deleteFile(io, path);
}

fn applyWith(allocator: std.mem.Allocator, io: std.Io, request: ApplyRequest, hooks: Hooks) !Result {
    if (request.applied) |applied| applied.* = 0;
    if (request.package_paths.len > 1) {
        // Several packages in one request are still to come.
        try request.out.writeAll("Applying several update packages at once isn't supported yet: apply them one at a time.\n");
        try request.out.flush();
        return error.Reported;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const summary = try package_read.read(scratch, io, .{
        .paths = request.package_paths,
        .directory = request.directory_path,
        .out = request.out,
    });
    const info = summary.packages[0];
    try refuseMisfits(info.misfits, request.skip_voice_misfits, request.out);
    const installed = try integrations.detectIdentity(scratch, io, request.directory_path);
    const options = request.options orelse try askOptions(scratch, request, summary, installed);
    const software = if (installed) |value| value.software else null;

    // Only voice-pack misfits get this far, and only when they may be left.
    var leave: std.StringHashMapUnmanaged(void) = .empty;
    for (info.misfits) |misfit| {
        if (misfit.voice) try leave.put(scratch, misfit.path, {});
    }
    var voice_paths = try package_read.packageVoicePaths(scratch, io, request.directory_path, software, info.manifests);
    var skipped_voice: std.ArrayList([]const u8) = .empty;
    var backups: std.ArrayList([]const u8) = .empty;
    const backup_path = if (options.backup) try backupPath(scratch, request.directory_path, info.path) else null;
    try archive.apply(scratch, io, info.path, request.directory_path, .{
        .assume_yes = true,
        .verify_md5 = true,
        .force = false,
        .prompter = request.prompter,
        .free_space = hooks.free_space,
        .package = .{
            .voice_paths = &voice_paths,
            .leave = &leave,
            .skipped_voice = &skipped_voice,
            .backup_path = backup_path,
        },
    }, request.out);
    if (request.applied) |applied| applied.* = 1;
    if (backup_path) |path| try backups.append(scratch, path);

    // Every package has been applied.
    var result: Result = .{};
    try afterwards(scratch, io, request, options, software, hooks, &result);
    result.skipped_voice = try copyPaths(allocator, skipped_voice.items);
    errdefer freePaths(allocator, result.skipped_voice);
    result.backups = try copyPaths(allocator, backups.items);
    return result;
}

/// "Back up"'s file for the package at `package_path`: its name without `.zip` or `.tar.zst`,
/// then `_backup.tar.zst`, in the game folder.
fn backupPath(allocator: std.mem.Allocator, directory_path: []const u8, package_path: []const u8) ![]const u8 {
    const name = try std.fmt.allocPrint(allocator, "{s}_backup.tar.zst", .{packageStem(std.fs.path.basename(package_path))});
    return std.fs.path.join(allocator, &.{ directory_path, name });
}

/// HPack's steps once every package is applied: Clean, the check, then Delete package. The
/// update is complete by now, so none of them fails it: each explains its problems on `out`
/// as warnings. (Ctrl+C still stops them with `error.Interrupted`.)
fn afterwards(
    scratch: std.mem.Allocator,
    io: std.Io,
    request: ApplyRequest,
    options: Options,
    software: ?integrations.Software,
    hooks: Hooks,
    result: *Result,
) !void {
    const out = request.out;
    if (options.clean) {
        // Normal scope (StreamingAssets), without asking, listing each file it removes.
        clean_mod.run(scratch, io, request.directory_path, false, true, false, true, request.prompter, out) catch |err| switch (err) {
            error.Interrupted, error.Canceled, error.OutOfMemory => return err,
            // Explained already: what Clean's own size check found, or a file it couldn't remove.
            error.CompletedWithErrors => {},
            else => try warnUnfinished(out, "Clean", err),
        };
    }
    if (options.check != .none) {
        result.check_problems = checkFiles(scratch, io, request.directory_path, software, options.check, out) catch |err| switch (err) {
            error.Interrupted, error.Canceled, error.OutOfMemory => return err,
            else => blk: {
                try warnUnfinished(out, "The check", err);
                break :blk 0;
            },
        };
    }
    if (options.delete_packages) result.deleted_packages = try deletePackages(io, request.package_paths, hooks, out);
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

/// Game files that don't fit refuse the package; voice-pack files too unless `skip_voice`.
/// Each is listed with its sizes.
fn refuseMisfits(misfits: []const package_read.Misfit, skip_voice: bool, out: *std.Io.Writer) !void {
    var game: usize = 0;
    for (misfits) |misfit| {
        if (!misfit.voice) game += 1;
    }
    if (game != 0) {
        if (game == 1)
            try out.writeAll("This package doesn't fit the game: 1 game file isn't what it expects.\n")
        else
            try out.print("This package doesn't fit the game: {d} game files aren't what it expects.\n", .{game});
        for (misfits) |misfit| if (!misfit.voice) try writeMisfit(out, misfit);
        try out.writeAll("Nothing was changed.\n");
        try out.flush();
        return error.Reported;
    }
    if (misfits.len == 0 or skip_voice) return;
    if (misfits.len == 1)
        try out.writeAll("1 voice-pack file doesn't match this package; nothing was changed.\n")
    else
        try out.print("{d} voice-pack files don't match this package; nothing was changed.\n", .{misfits.len});
    for (misfits) |misfit| try writeMisfit(out, misfit);
    try out.flush();
    return error.Reported;
}

fn writeMisfit(out: *std.Io.Writer, misfit: package_read.Misfit) !void {
    if (misfit.found_size) |found|
        try out.print("  {s}: expected {d} bytes, found {d}\n", .{ misfit.path, misfit.expected_size, found })
    else
        try out.print("  {s}: missing\n", .{misfit.path});
}

/// HPack's menu, the check mode and "Start the update?" (no: `error.Aborted`).
fn askOptions(
    scratch: std.mem.Allocator,
    request: ApplyRequest,
    summary: package_read.Summary,
    installed: ?integrations.Identity,
) !Options {
    const name = std.fs.path.basename(summary.packages[0].path);
    const from = if (installed) |value| (if (value.version.len != 0) value.version else null) else null;
    const title = try std.fmt.allocPrint(scratch, "Before updating the game {s} -> {s}\nwith {s}:", .{
        from orelse "the current version",
        summary.target_version,
        name,
    });
    const defaults: Options = .{};
    var items = [_]prompter_mod.ToggleItem{
        .{
            .label = "Back up",
            .description = try std.fmt.allocPrint(scratch, "Save the files this update replaces or deletes into {s}_backup.tar.zst in the game folder.", .{packageStem(name)}),
            .checked = defaults.backup,
        },
        .{
            .label = "Delete package",
            .description = try std.fmt.allocPrint(scratch, "Delete {s} once the update has worked.", .{name}),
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

const zift_testing = @import("../root.zig").testing;

/// Answers from `script`, and keeps what was asked (each list as it was shown).
const Recorder = struct {
    script: prompter_mod.Scripted,
    arena: std.mem.Allocator,
    toggles_title: []const u8 = "",
    toggle_items: []const prompter_mod.ToggleItem = &.{},
    choose_label: []const u8 = "",
    choices: []const []const u8 = &.{},
    choose_default: ?usize = null,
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
        .files = &.{.{ .path = voice_path, .data = "voice" }},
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
        try std.testing.expect(contains(output.written(), "Nothing was changed."));
        // Byte for byte as it was, with no work folder.
        try std.testing.expectEqualStrings(before, try package_read.snapshot(a, io, tmp.dir, "game"));
    }
}
