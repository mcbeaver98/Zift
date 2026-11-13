const std = @import("std");

const classify = @import("format/detect.zig");
const archive_delta = @import("apply/archive.zig");
const inplace = @import("apply/inplace.zig");
const ziff_file = @import("format/ziff_file.zig");
const fs = @import("core/fs.zig");
const profile = @import("profile.zig");
const integrity_run = @import("apply/integrity_run.zig");
const ziff = @import("format/ziff.zig");
const integrations = @import("integrations.zig");
const storage = @import("storage.zig");
const ui = @import("ui.zig");
const reasons = @import("reasons.zig");
const prompter_mod = @import("prompter.zig");
const Prompter = prompter_mod.Prompter;
const apply_options = @import("apply_options.zig");
const ApplyOptions = apply_options.ApplyOptions;
const backup = @import("backup.zig");

pub const Request = struct {
    delta_path: []const u8,
    directory_path: []const u8,
    /// Null shows the pre-update menu through `prompter`.
    options: ?ApplyOptions = null,
    assume_yes: bool = false,
    prompter: Prompter,
    out: *std.Io.Writer,
    /// `.ziff` only: a target shared with another folder (a hard link) gets its own copy first,
    /// so the other folder's file keeps the old content. Off: such a target is refused.
    copy_shared: bool = false,
    /// `.ziff` only: targets to leave as they are (paths relative to the game folder, either
    /// slash, any letter case). Their files aren't written or checked, and the update can still
    /// finish. A path that isn't a target of the `.ziff` is `error.NotAnUpdateTarget`.
    leave: []const []const u8 = &.{},
    /// `.ziff` only: filled with what the menu or `options` settled, before anything is applied,
    /// without the backup folder, so later updates can go on with the same answers.
    chosen: ?*ApplyOptions = null,
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, request: Request) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const out = request.out;
    const delta_path = request.delta_path;
    const parent_path = std.fs.path.dirname(delta_path) orelse ".";
    const container_path = std.fs.path.basename(delta_path);
    var container_dir = std.Io.Dir.cwd().openDir(io, parent_path, .{}) catch |err| {
        return reportDeltaReadError(out, delta_path, err);
    };
    defer container_dir.close(io);

    const kind = classify.classify(io, container_dir, container_path) catch |err| {
        return reportDeltaReadError(out, delta_path, err);
    };
    switch (kind) {
        .archive => {
            const options = try resolveOptions(scratch, io, request, "Apply delta", "", false);
            var integrity: integrity_run.Counters = .{};
            archive_delta.applyTrackedFromDir(
                allocator,
                io,
                container_dir,
                container_path,
                delta_path,
                request.directory_path,
                .{
                    .assume_yes = request.assume_yes,
                    .verify_md5 = options.verify,
                    .force = options.force,
                    .prompter = request.prompter,
                },
                out,
                &integrity,
            ) catch |err| {
                const snapshot = integrity.snapshot();
                reportIntegrityRun(out, snapshot) catch return err;
                if (err == error.CompletedWithErrors) try ui.complete(out, true);
                return err;
            };
            try reportIntegrityRun(out, integrity.snapshot());
            try out.writeByte('\n');
            return ui.complete(out, false);
        },
        .ziff => return applyZiff(allocator, scratch, io, container_dir, container_path, request),
    }
}

fn menuTitle(allocator: std.mem.Allocator, header: ziff.Header) ![]const u8 {
    if (header.source_identity.len == 0 or header.target_identity.len == 0) return "Apply delta";
    return std.fmt.allocPrint(allocator, "Update {s} -> {s}", .{ header.source_identity, header.target_identity });
}

/// The options to use: given ones (checked), or the user's menu choices.
fn resolveOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: Request,
    title: []const u8,
    source_version: []const u8,
    backup_allowed: bool,
) !ApplyOptions {
    if (request.options) |given| {
        var options = given;
        if (options.backup_dir) |dir| {
            if (!backup_allowed) {
                try ui.writeErrorPrefix(request.out);
                try request.out.writeAll(" --backup only works with Ziff deltas; nothing was changed\n");
                return error.Reported;
            } else {
                options.backup_dir = (try checkBackupFolder(allocator, io, request.directory_path, dir, request.out)) orelse return error.Reported;
            }
        }
        return options;
    }
    var items: [apply_options.definitions.len]prompter_mod.ToggleItem = undefined;
    var keys: [apply_options.definitions.len]apply_options.Key = undefined;
    const menu = apply_options.menuItems(&items, &keys, backup_allowed);
    try request.prompter.toggles(title, menu);
    const choice = apply_options.picked(menu, &keys);
    return .{
        .verify = choice.verify,
        .force = choice.force,
        .backup_dir = if (choice.backup)
            try askBackupFolder(allocator, io, request.prompter, request.out, request.directory_path, source_version)
        else
            null,
    };
}

fn realPathAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &buffer);
    return allocator.dupe(u8, buffer[0..len]);
}

/// Resolves `raw` against the current folder. Prints why it can't hold a backup and returns null.
/// A folder that isn't empty passes here: that only matters on a fresh run, which `prepareBackup` checks.
fn checkBackupFolder(
    allocator: std.mem.Allocator,
    io: std.Io,
    directory_path: []const u8,
    raw: []const u8,
    out: *std.Io.Writer,
) !?[]const u8 {
    const source_real = try realPathAlloc(allocator, io, directory_path);
    const cwd_real = try realPathAlloc(allocator, io, ".");
    const dest = try std.fs.path.resolveAlloc(allocator, &.{ cwd_real, backup.trimQuotes(raw) });
    const problem = backup.checkDestination(io, source_real, dest) catch |err| return refuseFolder(out, dest, try folderErrorText(err));
    if (problem) |found| if (found != .not_empty) return refuseFolder(out, dest, backup.problemText(found));
    probeFolder(io, dest) catch |err| return refuseFolder(out, dest, try folderErrorText(err));
    return dest;
}

fn refuseFolder(out: *std.Io.Writer, dest: []const u8, reason: []const u8) !?[]const u8 {
    try ui.writeWarningLine(out, reason);
    try ui.writeField(out, "Folder:", dest);
    return null;
}

/// Makes sure the backup folder can be created there, without leaving a new one behind.
fn probeFolder(io: std.Io, dest: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(io, dest, .{})) |_| return else |err| if (err != error.FileNotFound) return err;
    try cwd.createDirPath(io, dest);
    cwd.deleteDir(io, dest) catch {};
}

fn folderErrorText(err: anyerror) ![]const u8 {
    return switch (err) {
        error.OutOfMemory => err,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "Can't create the backup folder there: access denied. Pick a folder you can write to.",
        error.FileNotFound, error.NoDevice => "Can't create the backup folder there: that drive or folder doesn't exist.",
        error.NoSpaceLeft => "Can't create the backup folder there: the drive is full.",
        error.BadPathName, error.NameTooLong, error.InvalidUtf8, error.InvalidWtf8 => "That isn't a valid folder path.",
        else => "Can't create the backup folder there.",
    };
}

/// The folder the user picks, or null when they skip the backup. Cancelling is `error.Aborted`.
fn askBackupFolder(
    allocator: std.mem.Allocator,
    io: std.Io,
    prompter: Prompter,
    out: *std.Io.Writer,
    directory_path: []const u8,
    source_version: []const u8,
) !?[]const u8 {
    const source_real = try realPathAlloc(allocator, io, directory_path);
    const suggestion = try backup.suggestedPath(allocator, source_real, source_version);
    while (true) {
        const raw = switch (try prompter.choose("Backup folder", &.{ suggestion, "Another folder...", "Skip the backup" }, 0)) {
            0 => suggestion,
            1 => try prompter.path("Type or drag the backup folder here", null, .{ .kind = .folder }),
            else => return null,
        };
        if (try checkBackupFolder(allocator, io, directory_path, raw, out)) |dest| return dest;
        if (try askWhatNow(prompter) == .skip) return null;
    }
}

const WhatNow = enum { pick_another, skip };

/// After a problem with the backup folder: pick another, skip the backup, or cancel (`error.Aborted`).
fn askWhatNow(prompter: Prompter) !WhatNow {
    return switch (try prompter.choose("What now?", &.{ "Pick another folder", "Skip the backup", "Cancel the update" }, 0)) {
        0 => .pick_another,
        1 => .skip,
        else => error.Aborted,
    };
}

fn systemFreeSpace(io: std.Io, path: []const u8) anyerror!?u64 {
    return storage.available(io, path);
}

fn writeSpaceError(out: *std.Io.Writer, dest: []const u8, needed: u64, free: u64, same_volume: bool) !void {
    var needed_buffer: [64]u8 = undefined;
    var free_buffer: [64]u8 = undefined;
    const drive = std.fs.path.diskDesignator(dest);
    try ui.writeErrorPrefix(out);
    try out.print(" Not enough space on {s}. {s} {s}, {s} free.\n", .{
        if (drive.len != 0) drive else dest,
        if (same_volume) "Backup and update need" else "Backup needs",
        try ui.bytes(&needed_buffer, needed),
        try ui.bytes(&free_buffer, free),
    });
}

const ZiffConfirmation = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    delta_path: []const u8,
    directory_path: []const u8,
    header: *const ziff.Header,
    assume_yes: bool,
    force: bool,
    verify_finished: bool,
    progress: *ui.Operation,
    delta_bytes: u64,
    prompter: Prompter,
    /// Where to copy the directory first. Cleared when the user skips the backup.
    backup_dir: ?[]const u8,
    /// The folder was typed in the menu, so a problem found later asks again instead of stopping.
    backup_asked: bool = false,
    /// This run created the backup folder, so it removes it again if the update is declined.
    backup_created: bool = false,
    /// Free-space lookup. Tests replace it.
    free_space: *const fn (std.Io, []const u8) anyerror!?u64 = systemFreeSpace,

    fn issue(raw_context: ?*anyopaque, problem: inplace.Issue) void {
        const context: *ZiffConfirmation = @ptrCast(@alignCast(raw_context.?));
        context.progress.fileError(problem.action, problem.path, problem.err) catch {};
    }

    fn callback(raw_context: ?*anyopaque, preview: inplace.Preview) !bool {
        const context: *ZiffConfirmation = @ptrCast(@alignCast(raw_context.?));
        context.progress.finish();
        const header = context.header;
        if (!context.force and !preview.resuming and !preview.already_completed) {
            if (integrations.fromIntegrationId(header.software_id)) |software| {
                const installed = try integrations.detectIdentity(context.allocator, context.io, context.directory_path);
                defer if (installed) |value| context.allocator.free(value.version);
                if (!try integrations.checkSourceCompatibility(.{ .software = software, .version = header.source_identity }, installed, context.out)) {
                    if (!try context.prompter.yesNo("Apply anyway?", false)) return false;
                }
            }
        }
        var backup_totals: backup.Totals = .{};
        if (context.backup_dir != null) {
            if (preview.resuming or preview.already_completed) {
                try ui.writeWarningLine(context.out, if (preview.already_completed)
                    "Back up skipped: this update was already applied."
                else
                    "Back up skipped: this update was already started, so the folder is partly updated.");
                context.backup_dir = null;
            } else {
                backup_totals = try context.prepareBackup(preview);
            }
        }
        try ui.writeHeading(context.out, "Apply delta:");
        try context.out.writeByte('\n');
        if (integrations.fromIntegrationId(header.software_id)) |software| {
            try ui.writeField(context.out, "    Software:", integrations.displayName(software));
        }
        try ui.writeDeltaField(context.out, if (header.source_identity.len == 0) "generic Source" else header.source_identity, if (header.target_identity.len == 0) "generic Target" else header.target_identity);
        try ui.writeField(context.out, "    Method:", "Ziff");
        try ui.writeField(context.out, "    File:", context.delta_path);
        try ui.writeField(context.out, "    Directory:", context.directory_path);
        try ui.writeField(context.out, "    Verification:", if (context.verify_finished) "Hashes" else "Sizes");
        if (context.backup_dir) |dir| try ui.writeField(context.out, "    Backup:", dir);
        var size_buffer: [64]u8 = undefined;
        try context.out.writeByte('\n');
        try ui.writeField(context.out, "Delta size:", try ui.bytes(&size_buffer, context.delta_bytes));
        try ui.writeField(context.out, "Target size:", try ui.bytes(&size_buffer, header.target_bytes));
        try ui.writeField(context.out, "Peak extra space (estimated):", try ui.bytes(&size_buffer, preview.estimated_extra_bytes));
        if (preview.available_bytes) |available| {
            try ui.writeField(context.out, "Space available:", try ui.bytes(&size_buffer, available));
        }
        if (preview.forced) try ui.writeWarningLine(context.out, "Low disk space; continuing with -f.");
        if (preview.already_completed) try context.out.writeAll("Already applied.\n") else if (preview.resuming) try context.out.writeAll("Resuming interrupted apply.\n");
        const confirmed = prompter_mod.confirm(context.prompter, context.out, context.assume_yes) catch |err| {
            context.removeNewBackupFolder();
            return err;
        };
        if (!confirmed) {
            context.removeNewBackupFolder();
            return false;
        }
        if (context.backup_dir) |dir| try context.copyBackup(dir, backup_totals);
        context.progress.start("Applying");
        return true;
    }

    /// Measures the folder and makes sure the backup drive has room. The user can pick
    /// another folder, skip the backup, or cancel (`error.Aborted`). Nothing is copied yet.
    fn prepareBackup(self: *ZiffConfirmation, preview: inplace.Preview) !backup.Totals {
        var install = try std.Io.Dir.cwd().openDir(self.io, self.directory_path, .{ .iterate = true });
        defer install.close(self.io);
        const totals = try backup.measure(self.allocator, self.io, install);
        const source_real = try realPathAlloc(self.allocator, self.io, self.directory_path);
        while (self.backup_dir) |dest| {
            if (try backup.checkDestination(self.io, source_real, dest) == .not_empty) {
                try ui.writeWarningLine(self.out, backup.problemText(.not_empty));
                try ui.writeField(self.out, "Folder:", dest);
                if (!self.backup_asked) return error.Reported;
                try self.pickAnotherOrSkip();
                continue;
            }
            const existed = if (std.Io.Dir.cwd().statFile(self.io, dest, .{})) |_| true else |err| switch (err) {
                error.FileNotFound => false,
                else => return err,
            };
            try std.Io.Dir.cwd().createDirPath(self.io, dest);
            self.backup_created = !existed;
            const same_volume = backup.sameVolume(source_real, dest);
            const needed = backup.neededBytes(totals.bytes, preview.estimated_extra_bytes, same_volume);
            const free = (self.free_space(self.io, dest) catch null) orelse {
                try ui.writeWarningLine(self.out, "Free space on the backup drive is unknown; continuing.");
                return totals;
            };
            if (free >= needed) return totals;
            try writeSpaceError(self.out, dest, needed, free, same_volume);
            self.removeNewBackupFolder();
            try self.pickAnotherOrSkip();
        }
        return totals;
    }

    fn pickAnotherOrSkip(self: *ZiffConfirmation) !void {
        self.backup_dir = switch (try askWhatNow(self.prompter)) {
            .pick_another => try askBackupFolder(self.allocator, self.io, self.prompter, self.out, self.directory_path, self.header.source_identity),
            .skip => null,
        };
    }

    /// Removes the backup folder if this run created it. Only an empty folder is removed.
    fn removeNewBackupFolder(self: *ZiffConfirmation) void {
        if (self.backup_created) if (self.backup_dir) |dir| std.Io.Dir.cwd().deleteDir(self.io, dir) catch {};
        self.backup_created = false;
    }

    fn copyBackup(self: *ZiffConfirmation, dest: []const u8, totals: backup.Totals) !void {
        var install = try std.Io.Dir.cwd().openDir(self.io, self.directory_path, .{ .iterate = true });
        defer install.close(self.io);
        var target = try std.Io.Dir.cwd().openDir(self.io, dest, .{});
        defer target.close(self.io);
        self.progress.start("Backing up");
        self.progress.totals(totals.bytes, totals.files);
        backup.copyTree(self.allocator, self.io, install, target, self.progress) catch |err| {
            self.progress.stop();
            try ui.writeErrorPrefix(self.out);
            try self.out.writeAll(" backup stopped before it finished, so the backup folder is incomplete; the game folder has not been changed\n");
            try ui.writeField(self.out, "Backup folder:", dest);
            try reasons.writeField(self.out, err);
            try self.out.writeAll("Delete the incomplete backup folder before backing up again.\n");
            return if (err == error.Interrupted) error.Interrupted else error.Reported;
        };
        self.progress.finish();
    }
};

fn applyZiff(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    container_dir: std.Io.Dir,
    container_path: []const u8,
    request: Request,
) !void {
    const out = request.out;
    const delta_path = request.delta_path;
    const directory_path = request.directory_path;
    var progress: ui.Operation = .{ .io = io, .writer = out };
    defer progress.stop();
    var install_dir = std.Io.Dir.cwd().openDir(io, directory_path, .{ .access_sub_paths = true, .iterate = true }) catch |err| {
        return reportZiffApplyError(out, delta_path, directory_path, err);
    };
    defer install_dir.close(io);
    var package = fs.openReadContentAuthority(io, container_dir, container_path) catch |err| {
        return reportZiffApplyError(out, delta_path, directory_path, err);
    };
    defer package.close(io);
    var opened = ziff_file.openFile(allocator, io, package) catch |err| {
        return reportZiffApplyError(out, delta_path, directory_path, err);
    };
    defer opened.deinit();
    const options = try resolveOptions(scratch, io, request, try menuTitle(scratch, opened.header), opened.header.source_identity, true);
    if (request.chosen) |chosen| {
        chosen.* = options;
        chosen.backup_dir = null;
    }
    progress.start("Checking");
    var confirmation: ZiffConfirmation = .{
        .allocator = scratch,
        .io = io,
        .out = out,
        .delta_path = delta_path,
        .directory_path = directory_path,
        .header = &opened.header,
        .assume_yes = request.assume_yes,
        .force = options.force,
        .verify_finished = options.verify,
        .progress = &progress,
        .delta_bytes = opened.file_size,
        .prompter = request.prompter,
        .backup_dir = options.backup_dir,
        .backup_asked = request.options == null,
    };
    var span = profile.begin(io, "apply: byte-in-place");
    defer span.end(io);
    const stats = inplace.run(allocator, io, package, &opened, install_dir, .{
        .issue = ZiffConfirmation.issue,
        .issue_context = &confirmation,
        .verify_finished = options.verify,
        .available_space = storage.available(io, directory_path) catch null,
        .force_space = options.force,
        .copy_shared = request.copy_shared,
        .leave = request.leave,
        .confirm = ZiffConfirmation.callback,
        .confirm_context = &confirmation,
        .progress = &progress,
    }) catch |err| {
        progress.stop();
        return reportZiffApplyError(out, delta_path, directory_path, err);
    };
    if (stats.errors == 0) progress.finish() else progress.stop();
    try reportZiffSuccess(out, stats);
}

fn reportZiffSuccess(out: *std.Io.Writer, stats: inplace.Stats) !void {
    try out.writeByte('\n');
    try ui.writeCount(out, "Files reconstructed:", stats.units_decoded);
    if (stats.resumed) try ui.writeCount(out, "Finished files recovered:", stats.units_recovered);
    try ui.writeCount(out, "Finished files checked:", stats.size_checks);
    try ui.writeCount(out, "Old files removed:", stats.old_files_removed);
    var buffer: [64]u8 = undefined;
    try ui.writeField(out, "Content written:", try ui.bytes(&buffer, stats.output_bytes));
    try ui.writeField(out, "Old bytes preserved:", try ui.bytes(&buffer, stats.preserved_bytes));
    if (stats.final_hash_bytes != 0) try ui.writeField(out, "Finished content hashed:", try ui.bytes(&buffer, stats.final_hash_bytes));
    try out.writeByte('\n');
    try ui.complete(out, stats.errors != 0);
}

fn reportIntegrityRun(out: *std.Io.Writer, snapshot: integrity_run.Snapshot) !void {
    if (!snapshot.hasEvents()) return;
    const Result = struct { label: []const u8, count: usize };
    const sections = [_]struct { label: []const u8, total: usize, results: []const Result }{
        .{ .label = "Reconstruction retries", .total = snapshot.reconstruction.started, .results = &.{
            .{ .label = "succeeded", .count = snapshot.reconstruction.succeeded },
            .{ .label = "failed", .count = snapshot.reconstruction.hardFailures() },
        } },
        .{ .label = "Verification rereads", .total = snapshot.verification.total(), .results = &.{
            .{ .label = "matched", .count = snapshot.verification.repaired },
            .{ .label = "mismatched", .count = snapshot.verification.confirmed_mismatch },
            .{ .label = "inconsistent", .count = snapshot.verification.inconsistent_mismatch },
            .{ .label = "read failures", .count = snapshot.verification.failed },
        } },
        .{ .label = "Inconsistent read retries", .total = snapshot.consistency.total(), .results = &.{
            .{ .label = "resolved", .count = snapshot.consistency.resolved },
            .{ .label = "unresolved", .count = snapshot.consistency.unresolved },
            .{ .label = "read failures", .count = snapshot.consistency.failed },
        } },
    };
    for (sections) |section| {
        if (section.total == 0) continue;
        try out.print("{s}: {d}", .{ section.label, section.total });
        var first = true;
        for (section.results) |result| {
            if (result.count == 0) continue;
            try out.writeAll(if (first) " (" else ", ");
            try out.print("{d} {s}", .{ result.count, result.label });
            first = false;
        }
        if (!first) try out.writeByte(')');
        try out.writeByte('\n');
    }
}

fn reportZiffApplyError(
    out: *std.Io.Writer,
    delta_path: []const u8,
    directory_path: []const u8,
    err: anyerror,
) anyerror {
    switch (err) {
        error.ApplyNotConfirmed => return error.Aborted,
        error.Aborted, error.Interrupted, error.InputRequired, error.Reported, error.OutOfMemory => return err,
        else => {},
    }

    ui.writeErrorPrefix(out) catch return err;
    switch (err) {
        error.UnsupportedSchema, error.UnsupportedRequiredFeature => out.writeAll(" unsupported Ziff format; try updating Zift\n") catch return err,
        error.InsufficientApplySpace => out.writeAll(" not enough disk space to apply Ziff delta\nUse -f to apply anyway.\n") catch return err,
        error.SourcePreflightFailed => out.writeAll(" source does not match this delta\n") catch return err,
        error.InstallChangedDuringConfirmation => out.writeAll(" source changed during confirmation\n") catch return err,
        else => out.writeAll(" cannot apply Ziff delta\n") catch return err,
    }
    ui.writeField(out, "File:", delta_path) catch return err;
    ui.writeField(out, "Directory:", directory_path) catch return err;
    reasons.writeField(out, err) catch return err;
    return error.Reported;
}

/// Explains in plain words why the delta file can't be read. Out of memory and Ctrl+C pass through.
pub fn reportDeltaReadError(out: *std.Io.Writer, delta_path: []const u8, err: anyerror) anyerror {
    switch (err) {
        error.OutOfMemory, error.Interrupted, error.Canceled => return err,
        else => {},
    }
    ui.writeErrorPrefix(out) catch return err;
    out.writeAll(" cannot read delta file\n") catch return err;
    ui.writeField(out, "File:", delta_path) catch return err;
    reasons.writeField(out, err) catch return err;
    return error.Reported;
}

test "Ziff compatibility confirmation is bypassed by force and bound recovery" {
    const io = std.testing.io;
    const header: ziff.Header = .{ .software_id = integrations.integrationId(.zzz), .source_identity = "expected" };
    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    for (0..3) |scenario| {
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        var progress: ui.Operation = .{ .io = io, .writer = &output.writer };
        defer progress.stop();
        var confirmation: ZiffConfirmation = .{
            .allocator = std.testing.allocator,
            .io = io,
            .out = &output.writer,
            .delta_path = "update.ziff",
            .directory_path = "missing-directory-that-must-not-be-inspected",
            .header = &header,
            .assume_yes = true,
            .force = scenario == 0,
            .verify_finished = false,
            .progress = &progress,
            .delta_bytes = 0,
            .prompter = script.prompter(),
            .backup_dir = null,
        };
        try std.testing.expect(try ZiffConfirmation.callback(&confirmation, .{
            .estimated_extra_bytes = 0,
            .available_bytes = null,
            .forced = false,
            .resuming = scenario == 1,
            .already_completed = scenario == 2,
        }));
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "Apply anyway?") == null);
    }
}

test "Ziff dispatch uses byte-in-place and final size checks" {
    const ids = @import("core/ids.zig");
    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);

    const bytes = "Ziff";
    var files = [_]ziff.FileEntry{.{
        .path = "target.bin",
        .size = bytes.len,
        .digest = ids.Digest.of(bytes),
    }};
    var ops = [_]ziff.Op{.{ .kind = .full, .target = 0, .arg = 0 }};
    var units = [_]ziff.Unit{.{
        .kind = .raw,
        .payload_offset = 0,
        .payload_len = bytes.len,
        .target = 0,
        .source_first = 0,
        .source_count = 0,
    }};
    const header: ziff.Header = .{
        .required_features = 0,
        .source_identity = "source",
        .target_identity = "target",
        .source_fingerprint = ziff.logicalFingerprint(&[_]ziff.FileEntry{}),
        .target_fingerprint = ziff.logicalFingerprint(&files),
        .target_bytes = bytes.len,
        .unit_count = 1,
    };
    const directory: ziff.Directory = .{
        .files = &files,
        .ops = &ops,
        .units = &units,
        .sources = &.{},
        .removed = &.{},
    };
    const payload_start = try ziff_file.begin(allocator, io, tmp.dir, "update.ziff", header);
    units[0].payload_offset = payload_start;
    var delta_file = try tmp.dir.openFile(io, "update.ziff", .{ .mode = .read_write, .allow_directory = false });
    try delta_file.writePositionalAll(io, bytes, payload_start);
    delta_file.close(io);
    try ziff_file.finish(allocator, io, tmp.dir, "update.ziff", directory);

    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer allocator.free(root);
    const delta_path = try std.fs.path.join(allocator, &.{ root, "update.ziff" });
    defer allocator.free(delta_path);
    const install_path = try std.fs.path.join(allocator, &.{ root, "install" });
    defer allocator.free(install_path);
    var output_bytes: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_bytes);
    try run(allocator, io, .{ .delta_path = delta_path, .directory_path = install_path, .options = .{}, .assume_yes = true, .prompter = script.prompter(), .out = &output });

    var install = try tmp.dir.openDir(io, "install", .{});
    defer install.close(io);
    const actual = try install.readFileAlloc(io, "target.bin", allocator, .limited(1024));
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(bytes, actual);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "Ziff") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "Mode:") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "Verification: Sizes") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "Verification rereads:") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "Files reconstructed:") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "Complete!") != null);
}

test "external archive integrity renderer exposes retry gaps and every reread outcome" {
    var output_bytes: [4096]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_bytes);
    const snapshot: integrity_run.Snapshot = .{
        .reconstruction = .{ .started = 101, .succeeded = 100 },
        .verification = .{
            .repaired = 303,
            .confirmed_mismatch = 404,
            .inconsistent_mismatch = 505,
            .failed = 606,
        },
        .consistency = .{
            .resolved = 707,
            .unresolved = 808,
            .failed = 909,
        },
    };
    try reportIntegrityRun(&output, snapshot);
    try std.testing.expectEqualStrings(
        "Reconstruction retries: 101 (100 succeeded, 1 failed)\n" ++
            "Verification rereads: 1818 (303 matched, 404 mismatched, 505 inconsistent, 606 read failures)\n" ++
            "Inconsistent read retries: 2424 (707 resolved, 808 unresolved, 909 read failures)\n",
        output.buffered(),
    );
    output = .fixed(&output_bytes);
    try reportIntegrityRun(&output, .{});
    try std.testing.expectEqualStrings("", output.buffered());
    try reportIntegrityRun(&output, .{ .verification = .{ .repaired = 1 } });
    try std.testing.expectEqualStrings("Verification rereads: 1 (1 matched)\n", output.buffered());
}

test "malformed recognized Ziff is rejected by the Ziff reader" {
    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);

    var malformed: [ziff.preamble_size]u8 = @splat(0);
    @memcpy(malformed[0..4], ziff.magic);
    std.mem.writeInt(u16, malformed[4..6], ziff.schema, .little);
    std.mem.writeInt(u16, malformed[6..8], 0x8000, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "malformed.ziff", .data = &malformed });

    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer allocator.free(root);
    const delta_path = try std.fs.path.join(allocator, &.{ root, "malformed.ziff" });
    defer allocator.free(delta_path);
    const install_path = try std.fs.path.join(allocator, &.{ root, "install" });
    defer allocator.free(install_path);
    var output_bytes: [2048]u8 = undefined;
    var output = std.Io.Writer.fixed(&output_bytes);
    try std.testing.expectError(
        error.Reported,
        run(allocator, io, .{ .delta_path = delta_path, .directory_path = install_path, .options = .{}, .assume_yes = true, .prompter = script.prompter(), .out = &output }),
    );
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "Ziff") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "Reason: This file was made by a newer version of Zift.") != null);

    std.mem.writeInt(u16, malformed[4..6], ziff.schema + 1, .little);
    std.mem.writeInt(u16, malformed[6..8], 0, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "malformed.ziff", .data = &malformed });
    output = .fixed(&output_bytes);
    try std.testing.expectError(error.Reported, run(allocator, io, .{ .delta_path = delta_path, .directory_path = install_path, .options = .{}, .assume_yes = true, .prompter = script.prompter(), .out = &output }));
    try std.testing.expect(std.mem.indexOf(u8, output.buffered(), "try updating Zift") != null);

    var install = try tmp.dir.openDir(io, "install", .{});
    defer install.close(io);
    _ = install.statFile(io, ".zift-work", .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |other| return other,
    };
    return error.UnexpectedWorkDirectory;
}

const TestPaths = struct {
    root: []u8,
    delta: []u8,
    install: []u8,
    backup: []u8,

    fn init(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) !TestPaths {
        const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
        return .{
            .root = root,
            .delta = try std.fs.path.join(allocator, &.{ root, "update.ziff" }),
            .install = try std.fs.path.join(allocator, &.{ root, "install" }),
            .backup = try std.fs.path.join(allocator, &.{ root, "backup" }),
        };
    }

    fn deinit(self: TestPaths, allocator: std.mem.Allocator) void {
        allocator.free(self.root);
        allocator.free(self.delta);
        allocator.free(self.install);
        allocator.free(self.backup);
    }
};

/// A one-file Ziff that creates `target.bin` containing "Ziff".
fn writeTestZiff(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
    const ids = @import("core/ids.zig");
    const bytes = "Ziff";
    var files = [_]ziff.FileEntry{.{ .path = "target.bin", .size = bytes.len, .digest = ids.Digest.of(bytes) }};
    var ops = [_]ziff.Op{.{ .kind = .full, .target = 0, .arg = 0 }};
    var units = [_]ziff.Unit{.{ .kind = .raw, .payload_offset = 0, .payload_len = bytes.len, .target = 0, .source_first = 0, .source_count = 0 }};
    const header: ziff.Header = .{
        .required_features = 0,
        .source_identity = "source",
        .target_identity = "target",
        .source_fingerprint = ziff.logicalFingerprint(&[_]ziff.FileEntry{}),
        .target_fingerprint = ziff.logicalFingerprint(&files),
        .target_bytes = bytes.len,
        .unit_count = 1,
    };
    const directory: ziff.Directory = .{ .files = &files, .ops = &ops, .units = &units, .sources = &.{}, .removed = &.{} };
    const payload_start = try ziff_file.begin(allocator, io, dir, "update.ziff", header);
    units[0].payload_offset = payload_start;
    var delta_file = try dir.openFile(io, "update.ziff", .{ .mode = .read_write, .allow_directory = false });
    try delta_file.writePositionalAll(io, bytes, payload_start);
    delta_file.close(io);
    try ziff_file.finish(allocator, io, dir, "update.ziff", directory);
}

test "the pre-update menu decides verification when no options are given" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);

    var script: prompter_mod.Scripted = .{ .answers = &.{.{ .toggles = &.{ false, true, false } }} };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer });
    try std.testing.expect(script.finished());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Verification: Hashes") != null);
}

test "backup copies the folder before the update changes it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "install/old.txt", .data = "before" });
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);

    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .options = .{ .backup_dir = paths.backup }, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer });

    var saved = try tmp.dir.openDir(io, "backup", .{});
    defer saved.close(io);
    const old = try saved.readFileAlloc(io, "old.txt", allocator, .limited(64));
    defer allocator.free(old);
    try std.testing.expectEqualStrings("before", old);
    try std.testing.expectError(error.FileNotFound, saved.statFile(io, "target.bin", .{}));
    const updated = try tmp.dir.readFileAlloc(io, "install/target.bin", allocator, .limited(64));
    defer allocator.free(updated);
    try std.testing.expectEqualStrings("Ziff", updated);
}

test "a dragged backup path in quotes is accepted" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);
    const quoted = try std.fmt.allocPrint(allocator, "\"{s}\"", .{paths.backup});
    defer allocator.free(quoted);

    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .options = .{ .backup_dir = quoted }, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer });
    _ = try tmp.dir.statFile(io, "backup", .{});
}

test "a --backup folder inside the game folder is refused" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);
    const inside = try std.fs.path.join(allocator, &.{ paths.install, "backup" });
    defer allocator.free(inside);

    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.testing.expectError(error.Reported, run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .options = .{ .backup_dir = inside }, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "can't be inside") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "install/target.bin", .{}));
}

test "a re-run with the same backup folder skips the backup and still applies" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "install/old.txt", .data = "before" });
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);

    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    var first: std.Io.Writer.Allocating = .init(allocator);
    defer first.deinit();
    try run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .options = .{ .backup_dir = paths.backup }, .assume_yes = true, .prompter = script.prompter(), .out = &first.writer });

    var second: std.Io.Writer.Allocating = .init(allocator);
    defer second.deinit();
    try run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .options = .{ .backup_dir = paths.backup }, .assume_yes = true, .prompter = script.prompter(), .out = &second.writer });
    try std.testing.expect(std.mem.indexOf(u8, second.written(), "Back up skipped") != null);
}

test "a non-empty --backup folder stops a fresh update" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.createDir(io, "backup", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "backup/keep.txt", .data = "someone else's file" });
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);

    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.testing.expectError(error.Reported, run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .options = .{ .backup_dir = paths.backup }, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "must be new or empty") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "install/target.bin", .{}));
}

test "a backup folder that can't be created is refused in plain words, and the menu asks again" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker", .data = "a file, not a folder" });
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);
    const blocked = try std.fs.path.join(allocator, &.{ paths.root, "blocker", "backup" });
    defer allocator.free(blocked);

    var none: prompter_mod.Scripted = .{ .answers = &.{} };
    var flagged: std.Io.Writer.Allocating = .init(allocator);
    defer flagged.deinit();
    try std.testing.expectError(error.Reported, run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .options = .{ .backup_dir = blocked }, .assume_yes = true, .prompter = none.prompter(), .out = &flagged.writer }));
    try std.testing.expect(std.mem.indexOf(u8, flagged.written(), "Can't create the backup folder") != null);
    try std.testing.expect(std.mem.indexOf(u8, flagged.written(), "cannot apply Ziff delta") == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "install/target.bin", .{}));

    var script: prompter_mod.Scripted = .{ .answers = &.{ .{ .toggles = &.{ true, true, false } }, .{ .choose = 1 }, .{ .text = blocked }, .{ .choose = 0 }, .{ .choose = 1 }, .{ .text = paths.backup } } };
    var asked: std.Io.Writer.Allocating = .init(allocator);
    defer asked.deinit();
    try run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .assume_yes = true, .prompter = script.prompter(), .out = &asked.writer });
    try std.testing.expect(script.finished());
    try std.testing.expect(std.mem.indexOf(u8, asked.written(), "Can't create the backup folder") != null);
    _ = try tmp.dir.statFile(io, "backup", .{});
}

test "--backup with an archive delta stops instead of updating without a backup" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "update.zip", .data = "PK\x03\x04 not really a zip" });
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);
    const zip_path = try std.fs.path.join(allocator, &.{ paths.root, "update.zip" });
    defer allocator.free(zip_path);

    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.testing.expectError(error.Reported, run(allocator, io, .{ .delta_path = zip_path, .directory_path = paths.install, .options = .{ .backup_dir = paths.backup }, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "only works with Ziff deltas") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "continuing without a backup") == null);
}

fn noFreeSpace(_: std.Io, path: []const u8) anyerror!?u64 {
    return if (std.mem.endsWith(u8, path, "backup")) 0 else std.math.maxInt(u64);
}

fn unknownFreeSpace(_: std.Io, _: []const u8) anyerror!?u64 {
    return null;
}

fn testConfirmation(
    allocator: std.mem.Allocator,
    io: std.Io,
    output: *std.Io.Writer,
    progress: *ui.Operation,
    header: *const ziff.Header,
    script: *prompter_mod.Scripted,
    install: []const u8,
    backup_dir: []const u8,
    free_space: *const fn (std.Io, []const u8) anyerror!?u64,
) ZiffConfirmation {
    return .{
        .allocator = allocator,
        .io = io,
        .out = output,
        .delta_path = "update.ziff",
        .directory_path = install,
        .header = header,
        .assume_yes = true,
        .force = true,
        .verify_finished = false,
        .progress = progress,
        .delta_bytes = 0,
        .prompter = script.prompter(),
        .backup_dir = backup_dir,
        .free_space = free_space,
    };
}

const test_preview: inplace.Preview = .{ .estimated_extra_bytes = 0, .available_bytes = null, .forced = false, .resuming = false, .already_completed = false };

test "not enough backup space offers another folder, skipping, or cancelling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "install/old.txt", .data = "before" });
    const paths = try TestPaths.init(allocator, &tmp);
    const other = try std.fs.path.join(allocator, &.{ paths.root, "elsewhere" });
    const header: ziff.Header = .{};

    var output: std.Io.Writer.Allocating = .init(allocator);
    var progress: ui.Operation = .{ .io = io, .writer = &output.writer };
    defer progress.stop();

    var skip: prompter_mod.Scripted = .{ .answers = &.{.{ .choose = 1 }} };
    var skipping = testConfirmation(allocator, io, &output.writer, &progress, &header, &skip, paths.install, paths.backup, noFreeSpace);
    try std.testing.expect(try ZiffConfirmation.callback(&skipping, test_preview));
    try std.testing.expect(skipping.backup_dir == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Not enough space on ") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "backup", .{}));

    var cancel: prompter_mod.Scripted = .{ .answers = &.{.{ .choose = 2 }} };
    var cancelling = testConfirmation(allocator, io, &output.writer, &progress, &header, &cancel, paths.install, paths.backup, noFreeSpace);
    try std.testing.expectError(error.Aborted, ZiffConfirmation.callback(&cancelling, test_preview));

    var move: prompter_mod.Scripted = .{ .answers = &.{ .{ .choose = 0 }, .{ .choose = 1 }, .{ .text = other } } };
    var moving = testConfirmation(allocator, io, &output.writer, &progress, &header, &move, paths.install, paths.backup, noFreeSpace);
    try std.testing.expect(try ZiffConfirmation.callback(&moving, test_preview));
    try std.testing.expect(move.finished());
    const copied = try tmp.dir.readFileAlloc(io, "elsewhere/old.txt", allocator, .limited(64));
    try std.testing.expectEqualStrings("before", copied);
}

test "unknown free space warns and still backs up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "install/old.txt", .data = "before" });
    const paths = try TestPaths.init(allocator, &tmp);
    const header: ziff.Header = .{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    var progress: ui.Operation = .{ .io = io, .writer = &output.writer };
    defer progress.stop();

    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    var confirmation = testConfirmation(allocator, io, &output.writer, &progress, &header, &script, paths.install, paths.backup, unknownFreeSpace);
    try std.testing.expect(try ZiffConfirmation.callback(&confirmation, test_preview));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Free space on the backup drive is unknown") != null);
    _ = try tmp.dir.statFile(io, "backup/old.txt", .{});
}

test "Back up is skipped when an update resumes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    const paths = try TestPaths.init(allocator, &tmp);
    const header: ziff.Header = .{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    var progress: ui.Operation = .{ .io = io, .writer = &output.writer };
    defer progress.stop();

    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    var confirmation = testConfirmation(allocator, io, &output.writer, &progress, &header, &script, paths.install, paths.backup, unknownFreeSpace);
    var resuming = test_preview;
    resuming.resuming = true;
    try std.testing.expect(try ZiffConfirmation.callback(&confirmation, resuming));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Back up skipped") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "backup", .{}));
}

test "a skipped backup says partly updated only when the update was partly applied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    const paths = try TestPaths.init(allocator, &tmp);
    const header: ziff.Header = .{};
    var progress_output: std.Io.Writer.Allocating = .init(allocator);
    var progress: ui.Operation = .{ .io = io, .writer = &progress_output.writer };
    defer progress.stop();
    var script: prompter_mod.Scripted = .{ .answers = &.{} };

    var finished_output: std.Io.Writer.Allocating = .init(allocator);
    var finished = testConfirmation(allocator, io, &finished_output.writer, &progress, &header, &script, paths.install, paths.backup, unknownFreeSpace);
    var completed = test_preview;
    completed.already_completed = true;
    try std.testing.expect(try ZiffConfirmation.callback(&finished, completed));
    try std.testing.expect(std.mem.indexOf(u8, finished_output.written(), "Back up skipped") != null);
    try std.testing.expect(std.mem.indexOf(u8, finished_output.written(), "partly updated") == null);

    var partial_output: std.Io.Writer.Allocating = .init(allocator);
    var partial = testConfirmation(allocator, io, &partial_output.writer, &progress, &header, &script, paths.install, paths.backup, unknownFreeSpace);
    var resuming = test_preview;
    resuming.resuming = true;
    try std.testing.expect(try ZiffConfirmation.callback(&partial, resuming));
    try std.testing.expect(std.mem.indexOf(u8, partial_output.written(), "partly updated") != null);
}

test "a stopped backup says the backup folder is incomplete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "install/old.txt", .data = "before" });
    try tmp.dir.createDir(io, "backup", .default_dir);
    const paths = try TestPaths.init(allocator, &tmp);
    const header: ziff.Header = .{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    var progress: ui.Operation = .{ .io = io, .writer = &output.writer };
    defer progress.stop();

    var script: prompter_mod.Scripted = .{ .answers = &.{} };
    var confirmation = testConfirmation(allocator, io, &output.writer, &progress, &header, &script, paths.install, paths.backup, unknownFreeSpace);
    @import("interrupt.zig").request();
    defer @import("interrupt.zig").reset();
    try std.testing.expectError(error.Interrupted, confirmation.copyBackup(paths.backup, .{ .bytes = 6, .files = 1 }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "incomplete") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "game folder has not been changed") != null);
}

test "answering no at Continue? removes a backup folder it created and keeps one the user made" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.createDir(io, "mine", .default_dir);
    const paths = try TestPaths.init(allocator, &tmp);
    const mine = try std.fs.path.join(allocator, &.{ paths.root, "mine" });
    const header: ziff.Header = .{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    var progress: ui.Operation = .{ .io = io, .writer = &output.writer };
    defer progress.stop();

    var decline_new: prompter_mod.Scripted = .{ .answers = &.{.{ .yes_no = false }} };
    var created = testConfirmation(allocator, io, &output.writer, &progress, &header, &decline_new, paths.install, paths.backup, unknownFreeSpace);
    created.assume_yes = false;
    try std.testing.expect(!try ZiffConfirmation.callback(&created, test_preview));
    try std.testing.expect(decline_new.finished());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "backup", .{}));

    var decline_mine: prompter_mod.Scripted = .{ .answers = &.{.{ .yes_no = false }} };
    var existing = testConfirmation(allocator, io, &output.writer, &progress, &header, &decline_mine, paths.install, mine, unknownFreeSpace);
    existing.assume_yes = false;
    try std.testing.expect(!try ZiffConfirmation.callback(&existing, test_preview));
    _ = try tmp.dir.statFile(io, "mine", .{});
}

test "the backup folder question can skip the backup or cancel the update" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker", .data = "a file, not a folder" });
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);
    const blocked = try std.fs.path.join(allocator, &.{ paths.root, "blocker", "backup" });
    defer allocator.free(blocked);

    var cancel: prompter_mod.Scripted = .{ .answers = &.{ .{ .toggles = &.{ true, true, false } }, .{ .choose = 1 }, .{ .text = blocked }, .{ .choose = 2 } } };
    var cancelled: std.Io.Writer.Allocating = .init(allocator);
    defer cancelled.deinit();
    try std.testing.expectError(error.Aborted, run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .assume_yes = true, .prompter = cancel.prompter(), .out = &cancelled.writer }));
    try std.testing.expect(cancel.finished());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "install/target.bin", .{}));

    var skip: prompter_mod.Scripted = .{ .answers = &.{ .{ .toggles = &.{ true, true, false } }, .{ .choose = 1 }, .{ .text = blocked }, .{ .choose = 1 } } };
    var skipped: std.Io.Writer.Allocating = .init(allocator);
    defer skipped.deinit();
    try run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .assume_yes = true, .prompter = skip.prompter(), .out = &skipped.writer });
    try std.testing.expect(skip.finished());
    try std.testing.expect(std.mem.indexOf(u8, skipped.written(), "    Backup:") == null);
    _ = try tmp.dir.statFile(io, "install/target.bin", .{});
}

test "the first Backup folder question can skip the backup" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);

    var script: prompter_mod.Scripted = .{ .answers = &.{ .{ .toggles = &.{ true, true, false } }, .{ .choose = 2 } } };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer });
    try std.testing.expect(script.finished());
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "    Backup:") == null);
    _ = try tmp.dir.statFile(io, "install/target.bin", .{});
}

test "the first Backup folder question can use the suggested folder" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "install/old.txt", .data = "before" });
    try writeTestZiff(allocator, io, tmp.dir);
    const paths = try TestPaths.init(allocator, &tmp);
    defer paths.deinit(allocator);

    var script: prompter_mod.Scripted = .{ .answers = &.{ .{ .toggles = &.{ true, true, false } }, .{ .choose = 0 } } };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try run(allocator, io, .{ .delta_path = paths.delta, .directory_path = paths.install, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer });
    try std.testing.expect(script.finished());
    const copied = try tmp.dir.readFileAlloc(io, "install (source backup)/old.txt", allocator, .limited(64));
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("before", copied);
}

test "the typed backup folder question asks for a folder" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "install", .default_dir);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const paths = try TestPaths.init(arena, &tmp);

    const Recorder = struct {
        folder: []const u8,
        path_calls: usize = 0,
        label: []const u8 = "",
        default: ?[]const u8 = null,
        hint: prompter_mod.PathHint = .{ .kind = .file },

        const vtable: Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = text, .toggles = toggles, .path = path };
        fn yesNo(_: ?*anyopaque, _: []const u8, _: bool) anyerror!bool {
            return error.UnexpectedPrompt;
        }
        fn choose(_: ?*anyopaque, _: []const u8, _: []const []const u8, _: usize) anyerror!usize {
            return 1;
        }
        fn text(_: ?*anyopaque, _: []const u8, _: ?[]const u8) anyerror![]const u8 {
            return error.UnexpectedPrompt;
        }
        fn toggles(_: ?*anyopaque, _: []const u8, _: []prompter_mod.ToggleItem) anyerror!void {
            return error.UnexpectedPrompt;
        }
        fn path(context: ?*anyopaque, label: []const u8, default: ?[]const u8, hint: prompter_mod.PathHint) anyerror![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.path_calls += 1;
            self.label = label;
            self.default = default;
            self.hint = hint;
            return self.folder;
        }
    };
    var recorder: Recorder = .{ .folder = paths.backup };
    const p: Prompter = .{ .context = &recorder, .vtable = &Recorder.vtable };
    var output: std.Io.Writer.Allocating = .init(arena);
    const got = try askBackupFolder(arena, io, p, &output.writer, paths.install, "1.0");
    try std.testing.expect(got != null);
    try std.testing.expectEqual(@as(usize, 1), recorder.path_calls);
    try std.testing.expectEqualStrings("Type or drag the backup folder here", recorder.label);
    try std.testing.expect(recorder.default == null);
    try std.testing.expectEqual(prompter_mod.PathKind.folder, recorder.hint.kind);
    try std.testing.expect(std.mem.endsWith(u8, got.?, "backup"));
}
