//! Applies hdiff update packages for `zift.applyPackages`: reads them with `package_read`,
//! refuses ones that don't fit the game, asks HPack's questions, and applies them through
//! `archive.zig`'s package mode.

const std = @import("std");

const archive = @import("archive.zig");
const package_read = @import("package_read.zig");
const integrations = @import("../integrations.zig");
const prompter_mod = @import("../prompter.zig");
const Prompter = prompter_mod.Prompter;
const storage = @import("../storage.zig");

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

/// What happened besides the files the update wrote. Only `skipped_voice` is filled in so far;
/// the other fields keep their defaults until the steps they describe are added.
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
/// that fails stops it there, and a voice-pack file that fails is left as it was. Refusals are
/// explained on `out` (`error.Reported`); errors reading the package are `readPackages`' own.
/// Everything returned is allocated with `allocator`.
pub fn apply(allocator: std.mem.Allocator, io: std.Io, request: ApplyRequest) !Result {
    return applyWith(allocator, io, request, .{});
}

/// What tests swap; `apply` uses the defaults.
const Hooks = struct {
    free_space: *const fn (std.Io, []const u8) anyerror!?u64 = storage.available,
};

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
    _ = options; // Back up, Delete package, Clean and the check aren't acted on yet.

    // Only voice-pack misfits get this far, and only when they may be left.
    var leave: std.StringHashMapUnmanaged(void) = .empty;
    for (info.misfits) |misfit| {
        if (misfit.voice) try leave.put(scratch, misfit.path, {});
    }
    var voice_paths = try package_read.packageVoicePaths(
        scratch,
        io,
        request.directory_path,
        if (installed) |value| value.software else null,
        info.manifests,
    );
    var skipped_voice: std.ArrayList([]const u8) = .empty;
    try archive.apply(scratch, io, info.path, request.directory_path, .{
        .assume_yes = true,
        .verify_md5 = true,
        .force = false,
        .prompter = request.prompter,
        .free_space = hooks.free_space,
        .package = .{ .voice_paths = &voice_paths, .leave = &leave, .skipped_voice = &skipped_voice },
    }, request.out);
    if (request.applied) |applied| applied.* = 1;

    const skipped = try allocator.alloc([]const u8, skipped_voice.items.len);
    for (skipped_voice.items, skipped) |path, *copy| copy.* = try allocator.dupe(u8, path);
    return .{ .skipped_voice = skipped };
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
