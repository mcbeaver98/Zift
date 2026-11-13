//! Zift as a library: the parts ZZZPSTools and other front ends use.

const std = @import("std");

const apply = @import("apply.zig");
const apply_options = @import("apply_options.zig");
const clean_mod = @import("clean.zig");
const cli = @import("cli.zig");
const classify = @import("format/detect.zig");
const extract_mod = @import("extract.zig");
const integrations = @import("integrations.zig");
const interrupt = @import("interrupt.zig");
const package_apply = @import("apply/package.zig");
const package_marker = @import("apply/package_marker.zig");
const package_read = @import("apply/package_read.zig");
const prompter = @import("prompter.zig");
const reasons = @import("reasons.zig");
const storage = @import("storage.zig");
const ui = @import("ui.zig");
const ziff = @import("format/ziff.zig");
const ziff_file = @import("format/ziff_file.zig");

pub const Prompter = prompter.Prompter;
pub const ToggleItem = prompter.ToggleItem;
pub const PathKind = prompter.PathKind;
pub const PathHint = prompter.PathHint;
pub const ScriptedPrompter = prompter.Scripted;
pub const TerminalPrompter = cli.TerminalPrompter;
pub const ApplyOptions = apply_options.ApplyOptions;
pub const ApplyRequest = apply.Request;
pub const apply_option_definitions = apply_options.definitions;
pub const Software = integrations.Software;
pub const Identity = integrations.Identity;

/// Plain words for an error, or null when it has no wording yet.
pub const reasonText = reasons.text;
/// Writes `Reason: <plain words>`, plus a code for bug reports when the error has no wording yet.
pub const writeReason = reasons.writeField;

/// Makes Ctrl+C stop Zift's work. A front end with its own Ctrl+C handler calls `requestStop` instead.
pub const installInterruptHandler = interrupt.install;
/// Stops the running backup or update at the next safe point, with `error.Interrupted`.
pub const requestStop = interrupt.request;
/// Clears a stop request before starting the next operation.
pub const clearStop = interrupt.reset;
/// Whether Ctrl+C was pressed (or `requestStop` called) since the last `clearStop`.
pub const stopRequested = interrupt.requested;

/// Switches the Windows console to UTF-8 output, so paths with any letters show correctly.
/// `deinit` puts the previous setting back.
pub const ConsoleEncoding = @import("console.zig").OutputEncoding;

/// Lets Zift draw colors and live progress on `writer`, which writes to `file`.
pub fn initConsole(io: std.Io, file: std.Io.File, writer: *std.Io.Writer, no_color: bool) void {
    ui.initStream(io, file, writer, no_color);
}

/// One progress display's numbers (bytes and files, done and in all), for a front end that
/// draws its own progress. A total of 0 means not known.
pub const ProgressReport = ui.ProgressReport;
/// What an operation is doing within its overall numbers; a `ProgressReport`'s `step`.
pub const ProgressStep = ui.ProgressStep;
/// Where `watchProgress` sends a writer's progress numbers.
pub const ProgressWatch = ui.ProgressWatch;
/// Every progress display Zift draws on a writer also reports its numbers to a watcher; its
/// text is drawn exactly as before. Null stops it. Up to 4 writers at once
/// (`error.TooManyWatched`). Call it before an operation starts or after it ends, never during one.
pub const watchProgress = ui.watchProgress;

/// The software and version installed in `directory`, if Zift recognizes it.
/// The version is allocated with `allocator`.
pub fn detectIdentity(allocator: std.mem.Allocator, io: std.Io, directory: []const u8) !?Identity {
    return integrations.detectIdentity(allocator, io, directory);
}

pub const ZiffInfo = struct {
    software: ?Software,
    source_version: []const u8,
    target_version: []const u8,
    source_bytes: u64,
    target_bytes: u64,
};

/// Reads only the header of a `.ziff`: which software and versions it updates between.
/// The versions are allocated with `allocator`.
pub fn readZiffInfo(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !ZiffInfo {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
    defer file.close(io);
    var preamble_bytes: [ziff.preamble_size]u8 = undefined;
    if (try file.readPositionalAll(io, &preamble_bytes, 0) != preamble_bytes.len) return error.NotAZiff;
    const preamble = ziff.decodePreamble(&preamble_bytes) catch |err| switch (err) {
        error.InvalidMagic => return error.NotAZiff,
        else => |e| return e,
    };
    if (!preamble.finalized) return error.UnfinishedZiff;
    if (preamble.header_len > ziff_file.max_header_bytes) return error.HeaderTooLarge;
    const header_bytes = try allocator.alloc(u8, @intCast(preamble.header_len));
    defer allocator.free(header_bytes);
    if (try file.readPositionalAll(io, header_bytes, ziff.preamble_size) != header_bytes.len) return error.TruncatedZiff;
    const header = try ziff.decodeHeader(allocator, header_bytes);
    return .{
        .software = integrations.fromIntegrationId(header.software_id),
        .source_version = header.source_identity,
        .target_version = header.target_identity,
        .source_bytes = header.source_bytes,
        .target_bytes = header.target_bytes,
    };
}

/// Applies a `.ziff` delta. Other delta formats still ask some questions directly on
/// the terminal, so they're refused here.
pub fn applyDelta(allocator: std.mem.Allocator, io: std.Io, request: ApplyRequest) !void {
    const parent = std.fs.path.dirname(request.delta_path) orelse ".";
    var dir = std.Io.Dir.cwd().openDir(io, parent, .{}) catch |err|
        return apply.reportDeltaReadError(request.out, request.delta_path, err);
    defer dir.close(io);
    const kind = classify.classify(io, dir, std.fs.path.basename(request.delta_path)) catch |err|
        return apply.reportDeltaReadError(request.out, request.delta_path, err);
    if (kind != .ziff) return error.OnlyZiffSupported;
    return apply.run(allocator, io, request);
}

const inplace = @import("apply/inplace.zig");
/// A `.ziff` that will have run before the one being checked, and the targets it leaves as they are.
pub const ZiffEarlier = struct { delta_path: []const u8, leave: []const []const u8 = &.{} };
pub const ZiffCheckRequest = struct {
    delta_path: []const u8,
    directory_path: []const u8,
    /// Updates that will have run first, in order: the folder is seen as they would leave it.
    earlier: []const ZiffEarlier = &.{},
};
pub const ZiffCantReason = inplace.CantReason;
pub const ZiffCant = inplace.Cant;
pub const ZiffShared = inplace.Shared;
pub const ZiffCheck = inplace.Check;

/// What applying the `.ziff` at `request.delta_path` to `request.directory_path` would meet,
/// without changing anything (no `.zift-work` is made): the targets it can't produce as things
/// stand (`cant`, with why), and the targets shared with another folder (`shared`, hard links,
/// which `ApplyRequest.copy_shared` gives their own copy). For an update of this `.ziff` that was
/// stopped part-way, targets already holding their final content don't count.
/// With `earlier`, the folder is seen as those updates would leave it, and an update stopped
/// part-way is taken to be the first of them. Nothing is written. A file an update left is known
/// to hold old content (recorded in `.zift-work`, and read here) while it's as it was left,
/// whatever its size. `extra_bytes` is the update's working space, as the apply would estimate it.
/// `error.OnlyZiffSupported` for another kind of file, `error.DifferentInterruptedPackage` when
/// another `.ziff`'s update was stopped part-way there. Everything returned is allocated with
/// `allocator`.
pub fn checkZiff(allocator: std.mem.Allocator, io: std.Io, request: ZiffCheckRequest) !ZiffCheck {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var install = try std.Io.Dir.cwd().openDir(io, request.directory_path, .{ .access_sub_paths = true, .iterate = true });
    defer install.close(io);
    var view = try inplace.View.init(arena.allocator(), io, install);
    for (request.earlier) |earlier| {
        const before = try openZiffForCheck(arena.allocator(), io, earlier.delta_path);
        defer before.close(io);
        try view.after(before.opened.directory, earlier.leave);
    }
    const update = try openZiffForCheck(arena.allocator(), io, request.delta_path);
    defer update.close(io);
    return inplace.check(allocator, io, update.package, update.opened, install, &view);
}

/// The files an update of `directory_path` left as they were and that still are, so they hold old
/// content. Everything returned is allocated with `allocator`.
pub fn ziffLeftFiles(allocator: std.mem.Allocator, io: std.Io, directory_path: []const u8) ![]const []const u8 {
    var install = try std.Io.Dir.cwd().openDir(io, directory_path, .{ .access_sub_paths = true });
    defer install.close(io);
    return inplace.leftStill(allocator, io, install);
}

/// Whether the `.ziff` at `delta_path` is the one whose update of `directory_path` was stopped
/// part-way (`applyDelta` with any other is `error.DifferentInterruptedPackage`). Reads only.
/// `error.OnlyZiffSupported` for another kind of file.
pub fn ziffIsStopped(allocator: std.mem.Allocator, io: std.Io, delta_path: []const u8, directory_path: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const update = try openZiffForCheck(arena.allocator(), io, delta_path);
    defer update.close(io);
    var install = try std.Io.Dir.cwd().openDir(io, directory_path, .{ .access_sub_paths = true });
    defer install.close(io);
    return inplace.isStopped(arena.allocator(), io, update.package, update.opened, install);
}

const OpenedZiff = struct {
    package: std.Io.File,
    opened: *ziff_file.Opened,

    fn close(self: OpenedZiff, io: std.Io) void {
        self.opened.deinit();
        self.package.close(io);
    }
};

/// Opens the `.ziff` at `path`; `error.OnlyZiffSupported` for another kind of file.
fn openZiffForCheck(arena: std.mem.Allocator, io: std.Io, path: []const u8) !OpenedZiff {
    const fs = @import("core/fs.zig");
    var container = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{});
    defer container.close(io);
    const name = std.fs.path.basename(path);
    if (try classify.classify(io, container, name) != .ziff) return error.OnlyZiffSupported;
    const package = try fs.openReadContentAuthority(io, container, name);
    errdefer package.close(io);
    const opened = try arena.create(ziff_file.Opened);
    opened.* = try ziff_file.openFile(arena, io, package);
    return .{ .package = package, .opened = opened };
}

pub const UpdateFileKind = enum { ziff, archive };

/// From the first bytes: a `.ziff`, or a ZIP or zstd archive (an hdiff package, or not:
/// `readPackages` tells). `error.NotAnUpdateFile` otherwise.
pub fn updateFileKind(io: std.Io, path: []const u8) !UpdateFileKind {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
    defer file.close(io);
    if (try classify.classifyFile(io, file) == .ziff) return .ziff;
    var magic: [4]u8 = undefined;
    if (try file.readPositionalAll(io, &magic, 0) == magic.len and package_read.archiveKind(magic) != null) return .archive;
    return error.NotAnUpdateFile;
}

pub const PackageMisfit = package_read.Misfit;
pub const PackageInfo = package_read.Info;
pub const PackagesSummary = package_read.Summary;
pub const PackageVersionSource = package_read.VersionSource;
pub const ReadPackagesRequest = package_read.ReadRequest;

/// Reads hdiff update packages (`.zip` or `.tar.zst` with `hdifffiles.txt` and
/// `deletefiles.txt`), in the order they apply, against the game in `request.directory`,
/// and changes nothing. Each package is read whole once, so a damaged or cut-short one is
/// found here. Says which version they lead to (the game's own, `.unchanged`, when no package
/// states or changes it, as with a voice pack), which patched files don't fit the game (game
/// or voice-pack files), and the free space applying them needs.
/// `error.NotAnUpdatePackage`, `error.PackageDamaged`, `error.PackageVersionUnknown` (no
/// version from the packages, and the game's can't be read either) or
/// `error.SamePackageTwice` (and `error.SourcePreflightFailed` when the version can only come
/// from a `resources.assets` patch that doesn't fit the game's file), with `request.failed`
/// naming the package. Everything returned is allocated with `allocator`.
pub fn readPackages(allocator: std.mem.Allocator, io: std.Io, request: ReadPackagesRequest) !PackagesSummary {
    return package_read.read(allocator, io, request);
}

pub const PackageOptions = package_apply.Options;
pub const PackageCheckMode = package_apply.CheckMode;
pub const PackageRequest = package_apply.ApplyRequest;
pub const PackageResult = package_apply.Result;

/// Applies hdiff update packages, in the order given, to the game in `request.directory_path`.
/// They're all read whole first, and refused when a game file doesn't fit one of them (or a
/// voice-pack file, unless `skip_voice_misfits`). Without `request.options`, HPack's menu and
/// "Start the update?" are asked once through `request.prompter` (no: `error.Aborted`). Each
/// package is then applied in turn: every file is built and checked against its file lists
/// before anything changes, so a game file that fails stops it with nothing of that package
/// changed, and a voice-pack file that fails is left as it was (`result.skipped_voice`). When a
/// package after the first fails, the ones before it stay applied (`request.applied` counts
/// them) and `request.out` names those still to apply. `README.txt` and `.Gale/` aren't
/// installed. HPack's options: Back up saves the files each package replaces or deletes into
/// `<name>_backup.tar.zst` in the game folder before its swap (`result.backups`; two packages
/// that would get the same backup name are refused before anything changes), and once
/// every package is applied come Clean (StreamingAssets), the check (`result.check_problems`)
/// and Delete package (`result.deleted_packages`, only when the game reports the new version),
/// whose problems are warnings on `request.out`, not errors. Refusals are explained on
/// `request.out` (`error.Reported`); errors reading the packages are `readPackages`' own.
/// A swap a crash or power cut left cut short, or that couldn't be put back after it failed
/// (`unfinishedUpdateKind` says `.package`), is finished first, from its work folder, when the
/// same packages are given in the same order (`result.finished_cut_short`); the packages after
/// it are then applied as usual, and when none is left nothing is asked and the steps
/// afterwards run with `PackageOptions`' defaults. An error returned after that finishing (the
/// packages after it refused, the menu cancelled, Ctrl+C) still leaves the game moved forward:
/// `request.applied` is then more than 0. Ctrl+C during a swap lets it finish: with packages
/// still to apply it then stops (`error.Interrupted`, naming them), and otherwise the steps
/// afterwards are skipped (`result.stopped_after_swap`), as they are when Ctrl+C stops one of
/// them; the update stands either way. Everything returned is allocated with `allocator`.
pub fn applyPackages(allocator: std.mem.Allocator, io: std.Io, request: PackageRequest) !PackageResult {
    return package_apply.apply(allocator, io, request);
}

pub const UnfinishedKind = enum { ziff, package };

/// Which kind of update of `directory` was stopped part-way, leaving some files updated and
/// some not, or null when none was:
/// - `.ziff`: a `.ziff` update stopped by Ctrl+C, an error or a crash. `applyDelta` with the
///   same `.ziff` finishes it.
/// - `.package`: an hdiff package's swap cut short by a crash or power cut, or one that failed
///   and couldn't be put back. `applyPackages` with the same packages, in the same order,
///   finishes it when its work folder still holds what the swap needs, and otherwise explains.
/// `error.InvalidPackageMarker` when the record of a package update in progress can't be read.
pub fn unfinishedUpdateKind(io: std.Io, directory: []const u8) !?UnfinishedKind {
    var dir = std.Io.Dir.cwd().openDir(io, directory, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer dir.close(io);
    if (try @import("apply/inplace.zig").unfinished(io, dir)) return .ziff;
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const marker = (try package_marker.read(arena.allocator(), io, dir)) orelse return null;
    // A stop while building changed nothing in the game; the next apply removes what it left.
    return if (marker.phase == .swapping) .package else null;
}

/// Whether an update of `directory` was stopped part-way, of either kind (`unfinishedUpdateKind`).
pub fn unfinishedUpdate(io: std.Io, directory: []const u8) !bool {
    return (try unfinishedUpdateKind(io, directory)) != null;
}

pub const ArchiveKind = extract_mod.Kind;
pub const ArchiveInfo = extract_mod.Info;
pub const ExtractRequest = extract_mod.Request;

/// Whether `path` is a `.zip` or `.tar.zst`, and (ZIP only) its size once unpacked.
pub const inspectArchive = extract_mod.inspect;

/// Unpacks a whole `.zip` or `.tar.zst` into a new or empty folder, such as a full game
/// client. A ZIP's size is checked against the free space first. Problems are explained
/// on `request.out` (`error.Reported`); if unpacking stops part-way, what it unpacked is removed.
pub const extractArchive = extract_mod.extract;

/// Free space on the drive holding the folder `path`, or null when Windows can't tell.
pub fn freeSpace(io: std.Io, path: []const u8) anyerror!?u64 {
    return storage.available(io, path);
}

pub const CleanRequest = struct {
    directory: []const u8,
    complete: bool = false,
    verify: bool = false,
    assume_yes: bool = false,
    /// List each file and folder to remove before asking, not only how many.
    list_files: bool = false,
    prompter: Prompter,
    out: *std.Io.Writer,
};

/// Removes files the installed software doesn't list, then checks (or with `verify`, hashes) the rest.
pub fn clean(allocator: std.mem.Allocator, io: std.Io, request: CleanRequest) !void {
    return clean_mod.run(allocator, io, request.directory, request.complete, request.assume_yes, request.verify, request.list_files, request.prompter, request.out);
}

pub const VerifyRequest = struct {
    directory: []const u8,
    out: *std.Io.Writer,
};

/// Checks every file the installed software's own list names (for Zenless Zone Zero,
/// `pkg_version`): there, the right size and the right hash. Changes nothing. Each problem
/// is printed on `request.out`; returns whether there were any. `error.Reported` (explained
/// on `out`) when the folder has no such list with hashes.
pub fn verify(allocator: std.mem.Allocator, io: std.Io, request: VerifyRequest) !bool {
    return clean_mod.verifyOnly(allocator, io, request.directory, request.out);
}

/// Helpers for programs that test their own use of Zift.
pub const testing = struct {
    pub const File = struct { path: []const u8, data: []const u8 };

    /// Writes a ZIP holding `files` at `path`.
    pub fn writeZip(allocator: std.mem.Allocator, io: std.Io, path: []const u8, files: []const File) !void {
        var builder = try @import("archive/zip.zig").Builder.init(allocator, io, std.fs.path.dirname(path) orelse ".", path, .deflate);
        defer builder.deinit();
        for (files) |file| try builder.add(.{ .path = file.path, .size = file.data.len, .data = .{ .bytes = file.data } }, null);
        try builder.finish();
    }

    pub const Ziff = struct {
        software: Software = .zzz,
        source_version: []const u8,
        target_version: []const u8,
        /// What the update writes, sorted by path. Other files are left as they are.
        files: []const File,
    };

    /// Writes a complete `.ziff` at `path` that writes `update.files` into the folder it's applied to.
    pub fn writeZiff(allocator: std.mem.Allocator, io: std.Io, path: []const u8, update: Ziff) !void {
        const ids = @import("core/ids.zig");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const files = try scratch.alloc(ziff.FileEntry, update.files.len);
        const ops = try scratch.alloc(ziff.Op, update.files.len);
        const units = try scratch.alloc(ziff.Unit, update.files.len);
        var target_bytes: u64 = 0;
        for (update.files, files, ops, units, 0..) |file, *entry, *op, *unit, index| {
            entry.* = .{ .path = file.path, .size = file.data.len, .digest = ids.Digest.of(file.data) };
            op.* = .{ .kind = .full, .target = @intCast(index), .arg = @intCast(index) };
            unit.* = .{ .kind = .raw, .payload_offset = 0, .payload_len = file.data.len, .target = @intCast(index), .source_first = 0, .source_count = 0 };
            target_bytes += file.data.len;
        }
        var dir = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{});
        defer dir.close(io);
        const name = std.fs.path.basename(path);
        var offset = try ziff_file.begin(scratch, io, dir, name, .{
            .software_id = integrations.integrationId(update.software),
            .source_identity = update.source_version,
            .target_identity = update.target_version,
            .source_fingerprint = ziff.logicalFingerprint(&[_]ziff.FileEntry{}),
            .target_fingerprint = ziff.logicalFingerprint(files),
            .target_bytes = target_bytes,
            .unit_count = @intCast(update.files.len),
        });
        var output = try dir.openFile(io, name, .{ .mode = .read_write, .allow_directory = false });
        for (update.files, units) |file, *unit| {
            unit.payload_offset = offset;
            try output.writePositionalAll(io, file.data, offset);
            offset += file.data.len;
        }
        output.close(io);
        try ziff_file.finish(scratch, io, dir, name, .{ .files = files, .ops = ops, .units = units, .sources = &.{}, .removed = &.{} });
    }

    /// A file a `.ziff` changes (`old` is its version before; null for a file it adds).
    pub const Changed = struct { path: []const u8, old: ?[]const u8, new: []const u8 };

    pub const Delta = struct {
        software: Software = .zzz,
        source_version: []const u8,
        target_version: []const u8,
        files: []const Changed,
    };

    /// Writes a real `.ziff` at `path`, made from a pretend old folder (each `old`) and new
    /// folder (each `new`) as Zift's own creation does, so a changed file is patched from old
    /// content. A file's `new` should reuse old content (old plus a tail, say) so its unit reads
    /// it; every file is in one group, so a file can be made from another's old content.
    pub fn writeDelta(allocator: std.mem.Allocator, io: std.Io, path: []const u8, delta: Delta) !void {
        const tree = @import("tree.zig");
        const plan = @import("plan.zig");
        const ziff_plan = @import("create/ziff_plan.zig");
        const ziff_create = @import("create/ziff.zig");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const old_path = try std.fmt.allocPrint(a, "{s}.old", .{path});
        const new_path = try std.fmt.allocPrint(a, "{s}.new", .{path});
        const cwd = std.Io.Dir.cwd();
        defer cwd.deleteTree(io, old_path) catch {};
        defer cwd.deleteTree(io, new_path) catch {};
        for (delta.files) |file| {
            if (file.old) |old| try writePath(a, io, old_path, file.path, old);
            try writePath(a, io, new_path, file.path, file.new);
        }
        try cwd.createDirPath(io, old_path);
        var old = try tree.inventory(a, io, old_path, null, null);
        var new = try tree.inventory(a, io, new_path, null, null);
        var changed: std.ArrayList(plan.Change) = .empty;
        var added: std.ArrayList(u32) = .empty;
        for (delta.files) |file| {
            const target = new.findIndex(file.path) orelse return error.DeltaFileMissing;
            // A file whose old and new content are the same is kept, as Zift's own creation does.
            if (file.old) |before| {
                if (std.mem.eql(u8, before, file.new)) {
                    // its fingerprint, as creation's own comparison would have found it
                    new.files[target].digest = @import("core/ids.zig").Digest.of(file.new);
                } else try changed.append(a, .{ .source = old.findIndex(file.path) orelse return error.DeltaFileMissing, .target = target });
            } else try added.append(a, target);
        }
        const sources = try a.alloc(u32, old.files.len);
        for (sources, 0..) |*index, i| index.* = @intCast(i);
        var targets: std.ArrayList(u32) = .empty;
        for (changed.items) |change| try targets.append(a, change.target);
        try targets.appendSlice(a, added.items);
        var groups = [_]plan.Group{.{ .source = sources, .target = targets.items }};
        var prepared = try ziff_plan.build(a, io, &old, &new, .{ .changed = changed.items, .added = added.items, .removed = &.{}, .groups = &groups }, delta.software, delta.source_version, delta.target_version);
        defer prepared.deinit();
        _ = try ziff_create.create(a, io, &prepared.header, &prepared.directory, .{ .source_root = old_path, .target_root = new_path, .source_manifest = prepared.source_manifest, .container_path = path }, .{ .target_observations = &new });
    }

    fn writePath(allocator: std.mem.Allocator, io: std.Io, root: []const u8, sub_path: []const u8, data: []const u8) !void {
        const full = try std.fs.path.join(allocator, &.{ root, sub_path });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = data });
    }

    /// Makes `new_path` a second name (hard link) of the file at `existing_path`, as the
    /// LiveAudio tool does with game sound files. Windows only.
    pub fn hardLink(allocator: std.mem.Allocator, existing_path: []const u8, new_path: []const u8) !void {
        return @import("core/fs.zig").hardLinkPath(allocator, existing_path, new_path);
    }

    /// Starts applying the `.ziff` at `delta_path` to `directory` and stops it, as Ctrl+C
    /// would, once its first file is written: an update stopped part-way, which `applyDelta`
    /// with the same `.ziff` finishes.
    pub fn stopUpdatePartWay(allocator: std.mem.Allocator, io: std.Io, delta_path: []const u8, directory: []const u8) !void {
        const fs = @import("core/fs.zig");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var install = try std.Io.Dir.cwd().openDir(io, directory, .{ .access_sub_paths = true, .iterate = true });
        defer install.close(io);
        var container = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(delta_path) orelse ".", .{});
        defer container.close(io);
        var package = try fs.openReadContentAuthority(io, container, std.fs.path.basename(delta_path));
        defer package.close(io);
        var opened = try ziff_file.openFile(arena.allocator(), io, package);
        defer opened.deinit();
        const Stop = struct {
            fn event(_: ?*anyopaque, name: []const u8, _: u64) !void {
                if (std.mem.eql(u8, name, "after-output-write")) interrupt.request();
            }
        };
        defer interrupt.reset();
        if (inplace.run(arena.allocator(), io, package, &opened, install, .{ .event = Stop.event })) |_| {
            return error.UpdateNotStopped;
        } else |err| if (err != error.Interrupted) return err;
    }

    /// Starts applying the `.ziff` at `delta_path` to `directory` leaving `leave`, and stops it,
    /// as Ctrl+C would, once `after` files are written: late enough to pass a checkpoint.
    pub fn stopUpdateLeaving(allocator: std.mem.Allocator, io: std.Io, delta_path: []const u8, directory: []const u8, leave: []const []const u8, after: usize) !void {
        const fs = @import("core/fs.zig");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var install = try std.Io.Dir.cwd().openDir(io, directory, .{ .access_sub_paths = true, .iterate = true });
        defer install.close(io);
        var container = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(delta_path) orelse ".", .{});
        defer container.close(io);
        var package = try fs.openReadContentAuthority(io, container, std.fs.path.basename(delta_path));
        defer package.close(io);
        var opened = try ziff_file.openFile(arena.allocator(), io, package);
        defer opened.deinit();
        const Stop = struct {
            seen: usize = 0,
            limit: usize,
            fn event(context: ?*anyopaque, name: []const u8, _: u64) !void {
                const self: *@This() = @ptrCast(@alignCast(context.?));
                if (!std.mem.eql(u8, name, "output-synced")) return;
                self.seen += 1;
                if (self.seen == self.limit) interrupt.request();
            }
        };
        var stop: Stop = .{ .limit = after };
        defer interrupt.reset();
        if (inplace.run(arena.allocator(), io, package, &opened, install, .{ .event = Stop.event, .event_context = &stop, .leave = leave })) |_| {
            return error.UpdateNotStopped;
        } else |err| if (err != error.Interrupted) return err;
    }

    /// Applies the package at `package_path` and stops it as a crash would, after the first
    /// file is swapped in: a cut-short swap that `applyPackages` with the same package finishes.
    /// HPack's options are the defaults, and nothing is asked.
    pub fn stopPackageSwapPartWay(allocator: std.mem.Allocator, io: std.Io, package_path: []const u8, directory: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var none: prompter.Scripted = .{ .answers = &.{} };
        var output: std.Io.Writer.Discarding = .init(&.{});
        if (package_apply.applyWith(arena.allocator(), io, .{
            .package_paths = &.{package_path},
            .directory_path = directory,
            .options = .{},
            .prompter = none.prompter(),
            .out = &output.writer,
        }, .{ .crash_after_publish = 1 })) |_| {
            return error.UpdateNotStopped;
        } else |err| if (err != error.SimulatedCrash) return err;
    }

    /// A game file the package updates with an HDIFF13 patch.
    pub const Patch = struct { path: []const u8, old: []const u8, new: []const u8 };

    pub const PackageFormat = enum { zip, tar_zstd };

    /// What `writeHdiffPackage` puts in an HPack-style update package: the layout the
    /// game's own updater ships, with `deletefiles.txt`, `hdifffiles.txt` and the file lists.
    pub const HdiffPackage = struct {
        format: PackageFormat = .tar_zstd,
        /// Written whole.
        files: []const File = &.{},
        /// HDIFF13 (stored) patches from `old` to `new`, made with Zift's own writer.
        patches: []const Patch = &.{},
        deletions: []const []const u8 = &.{},
        /// Game files the new manifests list too, which the package doesn't change.
        unchanged: []const File = &.{},
        /// Paths (from files, patches or unchanged) listed in Audio_Chinese_pkg_version
        /// instead of pkg_version. A path that is in none of those three is ignored.
        voice: []const []const u8 = &.{},
        version_info: ?[]const u8 = null,
        readme: bool = true,
        /// Entries written as they are and listed nowhere, such as `.Gale/info.json`.
        extra: []const File = &.{},
        /// When set, these lines replace the generated pkg_version (to test wrong MD5s).
        pkg_version: ?[]const u8 = null,
        /// When set, these bytes replace the generated `deletefiles.txt`
        /// (to test CRLF line ends, blank lines or a missing final newline).
        deletefiles: ?[]const u8 = null,
        /// When set, these bytes replace the generated `Audio_Chinese_pkg_version`,
        /// which is then written even when `voice` is empty.
        audio_pkg_version: ?[]const u8 = null,
    };

    /// Writes a package at `path` the way the game's updater ships one. Its entries come in
    /// this order: `deletefiles.txt`, one `<path>.hdiff` per patch, `hdifffiles.txt` (no
    /// final newline), `pkg_version`, `Audio_Chinese_pkg_version` (only with `voice` files or
    /// an `audio_pkg_version`), `version_info` (only when given), `files`, `extra`, and
    /// `README.txt` (unless `readme` is off).
    pub fn writeHdiffPackage(allocator: std.mem.Allocator, io: std.Io, path: []const u8, package: HdiffPackage) !void {
        const hdiff = @import("hdiff.zig");
        const ids = @import("core/ids.zig");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();

        // The patches first, in a folder of their own next to the package that is removed afterwards.
        const patch_bytes = try scratch.alloc([]const u8, package.patches.len);
        if (package.patches.len != 0) {
            const work_path = try std.fmt.allocPrint(scratch, "{s}.patch-work", .{path});
            try std.Io.Dir.cwd().createDirPath(io, work_path);
            defer std.Io.Dir.cwd().deleteTree(io, work_path) catch {};
            var work = try std.Io.Dir.cwd().openDir(io, work_path, .{});
            defer work.close(io);
            const old_path = try std.fs.path.join(scratch, &.{ work_path, "old" });
            const new_path = try std.fs.path.join(scratch, &.{ work_path, "new" });
            const patch_path = try std.fs.path.join(scratch, &.{ work_path, "patch" });
            for (package.patches, patch_bytes) |patch, *bytes| {
                try work.writeFile(io, .{ .sub_path = "old", .data = patch.old });
                try work.writeFile(io, .{ .sub_path = "new", .data = patch.new });
                try work.writeFile(io, .{ .sub_path = "patch", .data = "" });
                var progress: hdiff.Progress = .{};
                _ = try hdiff.createAt(
                    scratch,
                    io,
                    .{ .path = old_path, .size = patch.old.len, .digest = ids.Digest.of(patch.old) },
                    .{ .path = new_path, .size = patch.new.len, .digest = ids.Digest.of(patch.new) },
                    patch_path,
                    0,
                    .{ .format = .h13, .compression = .stored },
                    &progress,
                );
                bytes.* = try work.readFileAlloc(io, "patch", scratch, .limited(64 * 1024 * 1024));
            }
        }

        var deleted: std.Io.Writer.Allocating = .init(scratch);
        for (package.deletions) |deletion| try deleted.writer.print("{s}\n", .{deletion});
        var patched: std.Io.Writer.Allocating = .init(scratch);
        for (package.patches, 0..) |patch, index| {
            if (index != 0) try patched.writer.writeByte('\n');
            try patched.writer.print("{{\"remoteName\": {f}}}", .{std.json.fmt(patch.path, .{})});
        }
        var main_list: std.Io.Writer.Allocating = .init(scratch);
        var voice_list: std.Io.Writer.Allocating = .init(scratch);
        for (package.files) |file| try writeManifestRow(listFor(package.voice, file.path, &main_list, &voice_list), file.path, file.data);
        for (package.patches) |patch| try writeManifestRow(listFor(package.voice, patch.path, &main_list, &voice_list), patch.path, patch.new);
        for (package.unchanged) |file| try writeManifestRow(listFor(package.voice, file.path, &main_list, &voice_list), file.path, file.data);

        var builder = try @import("archive/writer.zig").Builder.init(allocator, io, std.fs.path.dirname(path) orelse ".", path, switch (package.format) {
            .zip => .zip_deflate,
            .tar_zstd => .tar_zstd,
        }, .{});
        defer builder.deinit();
        try addBytes(&builder, "deletefiles.txt", package.deletefiles orelse deleted.written());
        for (package.patches, patch_bytes) |patch, bytes| {
            try addBytes(&builder, try std.fmt.allocPrint(scratch, "{s}.hdiff", .{patch.path}), bytes);
        }
        try addBytes(&builder, "hdifffiles.txt", patched.written());
        try addBytes(&builder, "pkg_version", package.pkg_version orelse main_list.written());
        if (package.audio_pkg_version != null or package.voice.len != 0)
            try addBytes(&builder, "Audio_Chinese_pkg_version", package.audio_pkg_version orelse voice_list.written());
        if (package.version_info) |version| try addBytes(&builder, "version_info", version);
        for (package.files) |file| try addBytes(&builder, file.path, file.data);
        for (package.extra) |file| try addBytes(&builder, file.path, file.data);
        if (package.readme) try addBytes(&builder, "README.txt", "Made by writeHdiffPackage.");
        try builder.finish();
    }

    fn addBytes(builder: *@import("archive/writer.zig").Builder, path: []const u8, bytes: []const u8) !void {
        try builder.add(.{ .path = path, .size = bytes.len, .data = .{ .bytes = bytes } }, null);
    }

    /// Where the manifest row for `path` goes: voice files have their own list.
    fn listFor(voice: []const []const u8, path: []const u8, main_list: *std.Io.Writer.Allocating, voice_list: *std.Io.Writer.Allocating) *std.Io.Writer {
        for (voice) |voice_path| if (std.mem.eql(u8, voice_path, path)) return &voice_list.writer;
        return &main_list.writer;
    }

    fn writeManifestRow(writer: *std.Io.Writer, path: []const u8, data: []const u8) !void {
        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(data, &digest, .{});
        try writer.print("{{\"remoteName\": {f}, \"md5\": \"{x}\", \"fileSize\": {d}}}\n", .{ std.json.fmt(path, .{}), digest, data.len });
    }
};

test "the testing helpers make a ZIP and a .ziff that update a fake client's version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const zip_path = try std.fs.path.join(allocator, &.{ root, "client.zip" });
    try testing.writeZip(allocator, io, zip_path, &.{
        .{ .path = "ZenlessZoneZeroBeta.exe", .data = "exe" },
        .{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .data = "app_version {\"DispatchVersion\":\"CNBetaWin3.3.3\"}" },
    });
    const game = try std.fs.path.join(allocator, &.{ root, "game" });
    var output: std.Io.Writer.Allocating = .init(allocator);
    try extractArchive(allocator, io, .{ .archive_path = zip_path, .destination = game, .out = &output.writer });
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try detectIdentity(allocator, io, game)).?.version);

    const ziff_path = try std.fs.path.join(allocator, &.{ root, "update.ziff" });
    try testing.writeZiff(allocator, io, ziff_path, .{
        .source_version = "CNBetaWin3.3.3",
        .target_version = "CNBetaWin3.3.4",
        .files = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .data = "app_version {\"DispatchVersion\":\"CNBetaWin3.3.4\"}" }},
    });
    const info = try readZiffInfo(allocator, io, ziff_path);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", info.target_version);
    var script: ScriptedPrompter = .{ .answers = &.{} };
    try applyDelta(allocator, io, .{ .delta_path = ziff_path, .directory_path = game, .options = .{}, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer });
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try detectIdentity(allocator, io, game)).?.version);
    _ = try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(allocator, &.{ game, "ZenlessZoneZeroBeta.exe" }), .{});
}

test "unpacking a zip reports its files to a watcher" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const zip_path = try std.fs.path.join(allocator, &.{ root, "client.zip" });
    const contents = [_]testing.File{
        .{ .path = "ZenlessZoneZeroBeta.exe", .data = "exe" },
        .{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .data = "app_version {\"DispatchVersion\":\"CNBetaWin3.3.3\"}" },
    };
    try testing.writeZip(allocator, io, zip_path, &contents);
    const Watcher = struct {
        latest: ?ProgressReport = null,
        fn record(context: ?*anyopaque, numbers: ProgressReport) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.latest = numbers;
        }
    };
    var watcher: Watcher = .{};
    var output: std.Io.Writer.Allocating = .init(allocator);
    try watchProgress(&output.writer, .{ .context = &watcher, .report = Watcher.record });
    defer watchProgress(&output.writer, null) catch unreachable;
    try extractArchive(allocator, io, .{ .archive_path = zip_path, .destination = try std.fs.path.join(allocator, &.{ root, "game" }), .out = &output.writer });
    const latest = watcher.latest.?;
    try std.testing.expectEqualStrings("Unpacking", latest.label);
    try std.testing.expectEqual(@as(u64, 2), latest.total_files);
    try std.testing.expectEqual(@as(u64, 2), latest.done_files);
    try std.testing.expect(latest.ended);
    try std.testing.expectEqual(@as(u64, contents[0].data.len + contents[1].data.len), latest.total_bytes);
}

test "verify reports missing and changed files, and removes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta.exe", .data = "1" });
    try tmp.dir.createDirPath(io, "ZenlessZoneZeroBeta_Data/StreamingAssets");
    try tmp.dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta_Data/StreamingAssets/a.blk", .data = "2" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta_Data/StreamingAssets/extra.blk", .data = "not listed" });
    // md5("1") and md5("2").
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_version", .data = "{\"remoteName\":\"ZenlessZoneZeroBeta.exe\",\"md5\":\"c4ca4238a0b923820dcc509a6f75849b\",\"fileSize\":1}\n" ++
        "{\"remoteName\":\"ZenlessZoneZeroBeta_Data/StreamingAssets/a.blk\",\"md5\":\"c81e728d9d4c2f636f067f89cc14862c\",\"fileSize\":1}\n" });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.testing.expect(!try verify(allocator, io, .{ .directory = root, .out = &output.writer }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Complete!") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta_Data/StreamingAssets/a.blk", .data = "3" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_version", .data = "{\"remoteName\":\"ZenlessZoneZeroBeta.exe\",\"md5\":\"c4ca4238a0b923820dcc509a6f75849b\",\"fileSize\":1}\n" ++
        "{\"remoteName\":\"ZenlessZoneZeroBeta_Data/StreamingAssets/a.blk\",\"md5\":\"c81e728d9d4c2f636f067f89cc14862c\",\"fileSize\":1}\n" ++
        "{\"remoteName\":\"ZenlessZoneZeroBeta_Data/StreamingAssets/b.blk\",\"md5\":\"c81e728d9d4c2f636f067f89cc14862c\",\"fileSize\":1}\n" });
    output.clearRetainingCapacity();
    try std.testing.expect(try verify(allocator, io, .{ .directory = root, .out = &output.writer }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "ZenlessZoneZeroBeta_Data/StreamingAssets/a.blk has the wrong MD5") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "ZenlessZoneZeroBeta_Data/StreamingAssets/b.blk is missing") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Verify found 2 problems.") != null);
    // Nothing was removed or repaired.
    try std.testing.expectEqualStrings("not listed", try tmp.dir.readFileAlloc(io, "ZenlessZoneZeroBeta_Data/StreamingAssets/extra.blk", allocator, .limited(16)));
    try std.testing.expectEqualStrings("3", try tmp.dir.readFileAlloc(io, "ZenlessZoneZeroBeta_Data/StreamingAssets/a.blk", allocator, .limited(16)));

    // Without the game's file list there's nothing to check against.
    try tmp.dir.deleteFile(io, "pkg_version");
    output.clearRetainingCapacity();
    try std.testing.expectError(error.Reported, verify(allocator, io, .{ .directory = root, .out = &output.writer }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "No complete file list with hashes was found") != null);
}

test "clean can list the files it would remove before asking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta.exe", .data = "1" });
    try tmp.dir.createDirPath(io, "ZenlessZoneZeroBeta_Data/StreamingAssets");
    try tmp.dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta_Data/StreamingAssets/a.blk", .data = "2" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk", .data = "leftover" });
    // md5("1") and md5("2").
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_version", .data = "{\"remoteName\":\"ZenlessZoneZeroBeta.exe\",\"md5\":\"c4ca4238a0b923820dcc509a6f75849b\",\"fileSize\":1}\n" ++
        "{\"remoteName\":\"ZenlessZoneZeroBeta_Data/StreamingAssets/a.blk\",\"md5\":\"c81e728d9d4c2f636f067f89cc14862c\",\"fileSize\":1}\n" });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    var output: std.Io.Writer.Allocating = .init(allocator);
    var declined: ScriptedPrompter = .{ .answers = &.{.{ .yes_no = false }} };
    try std.testing.expectError(error.Aborted, clean(allocator, io, .{ .directory = root, .list_files = true, .prompter = declined.prompter(), .out = &output.writer }));
    const listed = std.mem.indexOf(u8, output.written(), "    ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk\n") orelse return error.TestExpectedListedFile;
    try std.testing.expect(listed > std.mem.indexOf(u8, output.written(), "Files to remove:").?);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "a.blk") == null);
    try std.testing.expectEqualStrings("leftover", try tmp.dir.readFileAlloc(io, "ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk", allocator, .limited(16)));

    // Zift's own CLI only shows how many.
    output.clearRetainingCapacity();
    var again: ScriptedPrompter = .{ .answers = &.{.{ .yes_no = false }} };
    try std.testing.expectError(error.Aborted, clean(allocator, io, .{ .directory = root, .prompter = again.prompter(), .out = &output.writer }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "old.blk") == null);
}

test "clean on its own checks the listed files afterwards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta.exe", .data = "1" });
    try tmp.dir.createDirPath(io, "ZenlessZoneZeroBeta_Data/StreamingAssets");
    try tmp.dir.writeFile(io, .{ .sub_path = "ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk", .data = "leftover" });
    // md5("1") and md5("2"); a.blk isn't in the game.
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg_version", .data = "{\"remoteName\":\"ZenlessZoneZeroBeta.exe\",\"md5\":\"c4ca4238a0b923820dcc509a6f75849b\",\"fileSize\":1}\n" ++
        "{\"remoteName\":\"ZenlessZoneZeroBeta_Data/StreamingAssets/a.blk\",\"md5\":\"c81e728d9d4c2f636f067f89cc14862c\",\"fileSize\":1}\n" });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    var output: std.Io.Writer.Allocating = .init(allocator);
    var none: ScriptedPrompter = .{ .answers = &.{} };
    try std.testing.expectError(error.CompletedWithErrors, clean(allocator, io, .{ .directory = root, .assume_yes = true, .list_files = true, .prompter = none.prompter(), .out = &output.writer }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk", .{}));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output.written(), "a.blk is missing"));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Check found 1 problem.") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Completed with errors (shown above).") != null);
}

test "an update stopped part-way is unfinished until the same .ziff finishes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "game/ZenlessZoneZeroBeta_Data");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta.exe", .data = "exe" });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/resources.assets", .data = "app_version {\"DispatchVersion\":\"CNBetaWin3.3.3\"}" });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const game = try std.fs.path.join(allocator, &.{ root, "game" });
    const ziff_path = try std.fs.path.join(allocator, &.{ root, "update.ziff" });
    try testing.writeZiff(allocator, io, ziff_path, .{
        .source_version = "CNBetaWin3.3.3",
        .target_version = "CNBetaWin3.3.4",
        .files = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .data = "app_version {\"DispatchVersion\":\"CNBetaWin3.3.4\"}" }},
    });
    try std.testing.expect(!try unfinishedUpdate(io, game));

    // Ctrl+C at "Continue?" stops it before anything is written.
    const StopAtContinue = struct {
        fn yesNo(_: ?*anyopaque, _: []const u8, _: bool) anyerror!bool {
            requestStop();
            return true;
        }
        fn choose(_: ?*anyopaque, _: []const u8, _: []const []const u8, _: usize) anyerror!usize {
            return error.TestUnexpectedQuestion;
        }
        fn text(_: ?*anyopaque, _: []const u8, _: ?[]const u8) anyerror![]const u8 {
            return error.TestUnexpectedQuestion;
        }
        fn toggles(_: ?*anyopaque, _: []const u8, _: []prompter.ToggleItem) anyerror!void {
            return error.TestUnexpectedQuestion;
        }
        const vtable: Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = text, .toggles = toggles };
    };
    defer clearStop();
    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.testing.expectError(error.Interrupted, applyDelta(allocator, io, .{ .delta_path = ziff_path, .directory_path = game, .options = .{}, .prompter = .{ .context = null, .vtable = &StopAtContinue.vtable }, .out = &output.writer }));
    clearStop();
    try std.testing.expect(!try unfinishedUpdate(io, game));

    // Stopped once it has started writing.
    try testing.stopUpdatePartWay(allocator, io, ziff_path, game);
    try std.testing.expect(try unfinishedUpdate(io, game));

    var script: ScriptedPrompter = .{ .answers = &.{} };
    try applyDelta(allocator, io, .{ .delta_path = ziff_path, .directory_path = game, .options = .{}, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer });
    try std.testing.expect(!try unfinishedUpdate(io, game));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try detectIdentity(allocator, io, game)).?.version);
}

/// `count` copies of `line`: a file whose content a changed version can reuse.
fn repeated(allocator: std.mem.Allocator, line: []const u8, count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    for (0..count) |_| try out.writer.writeAll(line);
    return out.toOwnedSlice();
}

fn findCant(found: ZiffCheck, path: []const u8) ?ZiffCant {
    for (found.cant) |cant| if (std.mem.eql(u8, cant.path, path)) return cant;
    return null;
}

test "checkZiff lists what can't be produced and changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const crash_old = try repeated(allocator, "crash handler 3.3.4 build\n", 600);
    const voice_old = try repeated(allocator, "voice bank 3.3.4\n", 600);
    const fine_old = try repeated(allocator, "game data 3.3.4\n", 600);
    const voice = "Game_Data/StreamingAssets/Audio/Windows/Full/Cn/voice.pck";
    const ziff_path = try std.fs.path.join(allocator, &.{ root, "update.ziff" });
    try testing.writeDelta(allocator, io, ziff_path, .{ .source_version = "1", .target_version = "2", .files = &.{
        .{ .path = "UnityCrashHandler64.exe", .old = crash_old, .new = try std.mem.concat(allocator, u8, &.{ crash_old, "v2" }) },
        .{ .path = voice, .old = voice_old, .new = try std.mem.concat(allocator, u8, &.{ voice_old, "v2" }) },
        .{ .path = "made_from_crash.bin", .old = null, .new = try std.mem.concat(allocator, u8, &.{ crash_old, "x" }) },
        .{ .path = "fine.bin", .old = fine_old, .new = try std.mem.concat(allocator, u8, &.{ fine_old, "v2" }) },
    } });
    // The game: no crash handler, a voice file shorter than the update's source, the rest as expected.
    try tmp.dir.createDirPath(io, "game/Game_Data/StreamingAssets/Audio/Windows/Full/Cn");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ voice, .data = voice_old[0 .. voice_old.len / 2] });
    try tmp.dir.writeFile(io, .{ .sub_path = "game/fine.bin", .data = fine_old });
    const game = try std.fs.path.join(allocator, &.{ root, "game" });

    const found = try checkZiff(allocator, io, .{ .delta_path = ziff_path, .directory_path = game });
    try std.testing.expectEqual(@as(usize, 3), found.cant.len);
    const crash = findCant(found, "UnityCrashHandler64.exe").?;
    try std.testing.expectEqual(ZiffCantReason.missing, crash.reason);
    try std.testing.expectEqualStrings("UnityCrashHandler64.exe", crash.from);
    const short = findCant(found, voice).?;
    try std.testing.expectEqual(ZiffCantReason.different_version, short.reason);
    try std.testing.expectEqualStrings(voice, short.from);
    const made = findCant(found, "made_from_crash.bin").?;
    try std.testing.expectEqual(ZiffCantReason.depends_on, made.reason);
    try std.testing.expectEqualStrings("UnityCrashHandler64.exe", made.from);
    try std.testing.expectEqual(@as(usize, 0), found.shared.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/.zift-work", .{}));
    try std.testing.expectEqualStrings(fine_old, try tmp.dir.readFileAlloc(io, "game/fine.bin", allocator, .unlimited));
}

test "checkZiff returns shared targets with their size, unless they can't be produced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const s_old = try repeated(allocator, "shared sound 3.3.4\n", 600);
    const t_old = try repeated(allocator, "short shared sound 3.3.4\n", 600);
    const ziff_path = try std.fs.path.join(allocator, &.{ root, "update.ziff" });
    try testing.writeDelta(allocator, io, ziff_path, .{ .source_version = "1", .target_version = "2", .files = &.{
        .{ .path = "s.pck", .old = s_old, .new = try std.mem.concat(allocator, u8, &.{ s_old, "v2" }) },
        .{ .path = "t.pck", .old = t_old, .new = try std.mem.concat(allocator, u8, &.{ t_old, "v2" }) },
    } });
    try tmp.dir.createDirPath(io, "game");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/s.pck", .data = s_old });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/t.pck", .data = t_old[0 .. t_old.len / 2] });
    try testing.hardLink(allocator, try std.fs.path.join(allocator, &.{ root, "outside", "s.pck" }), try std.fs.path.join(allocator, &.{ root, "game", "s.pck" }));
    try testing.hardLink(allocator, try std.fs.path.join(allocator, &.{ root, "outside", "t.pck" }), try std.fs.path.join(allocator, &.{ root, "game", "t.pck" }));
    const game = try std.fs.path.join(allocator, &.{ root, "game" });

    const found = try checkZiff(allocator, io, .{ .delta_path = ziff_path, .directory_path = game });
    try std.testing.expectEqual(@as(usize, 1), found.shared.len);
    try std.testing.expectEqualStrings("s.pck", found.shared[0].path);
    try std.testing.expectEqual(@as(u64, s_old.len), found.shared[0].size);
    try std.testing.expectEqual(@as(u64, s_old.len), found.shared_bytes);
    try std.testing.expectEqual(@as(usize, 1), found.cant.len);
    try std.testing.expectEqual(ZiffCantReason.different_version, findCant(found, "t.pck").?.reason);
}

/// Test fixture: a game folder and a `.ziff` in a tmp folder, applied with the in-place apply
/// directly so a test can stop or fail it on purpose.
extern "kernel32" fn SetFileAttributesW(name: [*:0]const u16, attributes: u32) callconv(.winapi) std.os.windows.BOOL;

/// Windows only: sets or clears a file's read-only attribute.
fn setReadOnly(a: std.mem.Allocator, path: []const u8, on: bool) !void {
    if (comptime @import("builtin").os.tag != .windows) return error.SkipZigTest;
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
    // FILE_ATTRIBUTE_READONLY, FILE_ATTRIBUTE_NORMAL
    if (SetFileAttributesW(wide, if (on) 0x1 else 0x80) == .FALSE) return error.Unexpected;
}

const Scene = struct {
    a: std.mem.Allocator,
    io: std.Io,
    tmp: *std.testing.TmpDir,
    root: []const u8,
    package: std.Io.File = undefined,
    opened: ziff_file.Opened = undefined,
    install: std.Io.Dir = undefined,

    fn init(a: std.mem.Allocator, tmp: *std.testing.TmpDir) !Scene {
        return .{ .a = a, .io = std.testing.io, .tmp = tmp, .root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path }) };
    }
    fn path(s: Scene, name: []const u8) ![]const u8 {
        return std.fs.path.join(s.a, &.{ s.root, name });
    }
    fn put(s: Scene, name: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(name)) |parent| try s.tmp.dir.createDirPath(s.io, parent);
        try s.tmp.dir.writeFile(s.io, .{ .sub_path = name, .data = data });
    }
    fn read(s: Scene, name: []const u8) ![]const u8 {
        return s.tmp.dir.readFileAlloc(s.io, name, s.a, .unlimited);
    }
    /// Writes the `.ziff` and opens it and the game folder.
    fn delta(s: *Scene, files: []const testing.Changed) !void {
        try testing.writeDelta(s.a, s.io, try s.path("update.ziff"), .{ .source_version = "1", .target_version = "2", .files = files });
        try s.tmp.dir.createDirPath(s.io, "game");
        s.package = try @import("core/fs.zig").openReadContentAuthority(s.io, s.tmp.dir, "update.ziff");
        s.opened = try ziff_file.openFile(s.a, s.io, s.package);
        s.install = try s.tmp.dir.openDir(s.io, "game", .{ .access_sub_paths = true, .iterate = true });
    }
    fn close(s: *Scene) void {
        s.install.close(s.io);
        s.opened.deinit();
        s.package.close(s.io);
    }
    fn apply(s: *Scene, options: inplace.Options) !inplace.Stats {
        return inplace.run(s.a, s.io, s.package, &s.opened, s.install, options);
    }
    fn check(s: Scene) !ZiffCheck {
        return checkZiff(s.a, s.io, .{ .delta_path = try s.path("update.ziff"), .directory_path = try s.path("game") });
    }
};

/// `len` pseudo-random bytes from `seed`: content no other test file shares.
fn noise(allocator: std.mem.Allocator, seed: u64, len: usize) ![]u8 {
    const bytes = try allocator.alloc(u8, len);
    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().bytes(bytes);
    return bytes;
}

/// Fails the `n`th file the apply opens for writing, before anything is written to it.
const FailNth = struct {
    n: usize,
    seen: usize = 0,
    fn event(raw: ?*anyopaque, name: []const u8, _: u64) !void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (!std.mem.eql(u8, name, "output-opened")) return;
        self.seen += 1;
        if (self.seen == self.n) return error.AccessDenied;
    }
};

test "the owner's case: a stopped update with errors, finished and shrunk files after them, then check and apply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Scene.init(a, &tmp);
    // Random content, so each file can only be made from its own old version.
    const crash_old = try noise(a, 1, 12000);
    const shared_old = try noise(a, 2, 12000);
    const shrink_old = try noise(a, 3, 12000);
    const voice_old = try noise(a, 4, 12000);
    const fine_old = try noise(a, 5, 12000);
    const shrink_new = try std.mem.concat(a, u8, &.{ "v2:", shrink_old[shrink_old.len / 2 ..] });
    const fine_new = try std.mem.concat(a, u8, &.{ fine_old, "v2" });
    try s.delta(&.{
        .{ .path = "Audio/a_crash.exe", .old = crash_old, .new = try std.mem.concat(a, u8, &.{ crash_old, "v2" }) },
        .{ .path = "Audio/b_shared.pck", .old = shared_old, .new = try std.mem.concat(a, u8, &.{ shared_old, "v2" }) },
        .{ .path = "Audio/c_shrink.bin", .old = shrink_old, .new = shrink_new },
        .{ .path = "Audio/d_voice.pck", .old = voice_old, .new = try std.mem.concat(a, u8, &.{ voice_old, "v2" }) },
        .{ .path = "Audio/e_fine.bin", .old = fine_old, .new = fine_new },
    });
    defer s.close();
    try s.put("outside/b_shared.pck", shared_old);
    try s.tmp.dir.createDirPath(s.io, "game/Audio");
    try testing.hardLink(a, try s.path("outside/b_shared.pck"), try s.path("game/Audio/b_shared.pck"));
    try s.put("game/Audio/c_shrink.bin", shrink_old);
    try s.put("game/Audio/d_voice.pck", voice_old[0 .. voice_old.len / 2]);
    try s.put("game/Audio/e_fine.bin", fine_old);
    // Two runs as the old Zift did them: errors, so `next` stays at the first file.
    try std.testing.expect((try s.apply(.{ .verify_finished = true })).errors != 0);
    try std.testing.expect((try s.apply(.{ .verify_finished = true })).errors != 0);
    try std.testing.expectEqualStrings(shrink_new, try s.read("game/Audio/c_shrink.bin"));

    const found = try s.check();
    try std.testing.expectEqual(@as(usize, 2), found.cant.len);
    try std.testing.expectEqual(ZiffCantReason.missing, findCant(found, "Audio/a_crash.exe").?.reason);
    try std.testing.expectEqual(ZiffCantReason.different_version, findCant(found, "Audio/d_voice.pck").?.reason);
    try std.testing.expectEqual(@as(usize, 1), found.shared.len);
    try std.testing.expectEqualStrings("Audio/b_shared.pck", found.shared[0].path);

    const finished = try s.apply(.{ .verify_finished = true, .copy_shared = true, .leave = &.{ "Audio/a_crash.exe", "Audio/d_voice.pck" } });
    try std.testing.expectEqual(@as(u64, 0), finished.errors);
    try std.testing.expect(!try unfinishedUpdate(s.io, try s.path("game")));
    try std.testing.expectEqualStrings(shared_old, try s.read("outside/b_shared.pck"));
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ shared_old, "v2" }), try s.read("game/Audio/b_shared.pck"));
    try std.testing.expectEqualStrings(shrink_new, try s.read("game/Audio/c_shrink.bin"));
    try std.testing.expectEqualStrings(fine_new, try s.read("game/Audio/e_fine.bin"));
}

test "a finished target that gained a second name isn't redone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Scene.init(a, &tmp);
    const f_old = try repeated(a, "file f, version one\n", 800);
    const t_old = try repeated(a, "file t, version one\n", 800);
    const x_old = try repeated(a, "file x, version one\n", 800);
    const f_new = try repeated(a, "F REWRITTEN, other!\n", 800);
    const t_new = try std.mem.concat(a, u8, &.{ f_old, t_old });
    try s.delta(&.{
        .{ .path = "a_fail", .old = x_old, .new = try std.mem.concat(a, u8, &.{ x_old, "v2" }) },
        .{ .path = "b_t", .old = t_old, .new = t_new },
        .{ .path = "c_f", .old = f_old, .new = f_new },
    });
    defer s.close();
    try s.put("game/a_fail", x_old);
    try s.put("game/b_t", t_old);
    try s.put("game/c_f", f_old);
    var fault: FailNth = .{ .n = 1 };
    try std.testing.expect((try s.apply(.{ .event = FailNth.event, .event_context = &fault })).errors != 0);
    try std.testing.expectEqualStrings(t_new, try s.read("game/b_t"));
    // Another program gives the finished file a second name, as LiveAudio's setup does.
    try s.tmp.dir.createDirPath(s.io, "outside");
    try testing.hardLink(a, try s.path("game/b_t"), try s.path("outside/b_t"));

    const found = try s.check();
    try std.testing.expectEqual(@as(usize, 0), found.cant.len);
    try std.testing.expectEqual(@as(usize, 0), found.shared.len);
    const resumed = try s.apply(.{ .verify_finished = true });
    try std.testing.expectEqual(@as(u64, 0), resumed.errors);
    try std.testing.expectEqualStrings(t_new, try s.read("game/b_t"));
    try std.testing.expectEqualStrings(f_new, try s.read("game/c_f"));
}

test "a resumed update can leave a file another file is made from" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Scene.init(a, &tmp);
    const l_old = try repeated(a, "left file, version one, line\n", 600);
    const x_new = try std.mem.concat(a, u8, &.{ l_old[0 .. l_old.len / 2], "reader tail" });
    try s.delta(&.{
        .{ .path = "a_left", .old = l_old, .new = try std.mem.concat(a, u8, &.{ "A COMPLETELY NEW HEADER THAT REPLACES THE START\n", l_old[l_old.len / 2 ..] }) },
        .{ .path = "b_reader", .old = null, .new = x_new },
    });
    defer s.close();
    try s.put("game/a_left", l_old);
    // Stopped as soon as the work folder is ready: resumable, nothing written.
    const Stop = struct {
        fn event(_: ?*anyopaque, name: []const u8, _: u64) !void {
            if (std.mem.eql(u8, name, "workspace-ready")) interrupt.request();
        }
    };
    defer interrupt.reset();
    try std.testing.expectError(error.Interrupted, s.apply(.{ .event = Stop.event }));
    interrupt.reset();
    const resumed = try s.apply(.{ .leave = &.{"a_left"}, .verify_finished = true });
    try std.testing.expectEqual(@as(u64, 0), resumed.errors);
    try std.testing.expectEqualStrings(l_old, try s.read("game/a_left"));
    try std.testing.expectEqualStrings(x_new, try s.read("game/b_reader"));
}

test "the check doesn't list a file made from a finished file's kept content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Scene.init(a, &tmp);
    const f_old = try repeated(a, "file f, version one\n", 800);
    const b_new = try std.mem.concat(a, u8, &.{ f_old, "x" });
    try s.delta(&.{
        .{ .path = "a_file", .old = f_old, .new = try std.mem.concat(a, u8, &.{ f_old, "v2" }) },
        .{ .path = "b_made_from_a", .old = null, .new = b_new },
    });
    defer s.close();
    try s.put("game/a_file", f_old);
    var fault: FailNth = .{ .n = 2 };
    try std.testing.expect((try s.apply(.{ .event = FailNth.event, .event_context = &fault })).errors != 0);

    try std.testing.expectEqual(@as(usize, 0), (try s.check()).cant.len);
    try std.testing.expectEqual(@as(u64, 0), (try s.apply(.{ .verify_finished = true })).errors);
    try std.testing.expectEqualStrings(b_new, try s.read("game/b_made_from_a"));
}

test "the check lists unchanged files that are missing or another size, and leave accepts them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Scene.init(a, &tmp);
    const g_old = try repeated(a, "changed file v1\n", 600);
    const kept = try repeated(a, "kept file\n", 600);
    const sized = try repeated(a, "kept, other size\n", 600);
    try s.delta(&.{
        .{ .path = "g", .old = g_old, .new = try std.mem.concat(a, u8, &.{ g_old, "v2" }) },
        .{ .path = "kept", .old = kept, .new = kept },
        .{ .path = "sized", .old = sized, .new = sized },
    });
    defer s.close();
    try s.put("game/g", g_old);
    try s.put("game/sized", sized[0 .. sized.len / 2]);
    for (s.opened.directory.ops) |op| {
        if (!std.mem.eql(u8, s.opened.directory.files[op.target].path, "g")) try std.testing.expectEqual(ziff.OpKind.keep, op.kind);
    }

    const found = try s.check();
    try std.testing.expectEqual(@as(usize, 2), found.cant.len);
    try std.testing.expectEqual(ZiffCantReason.missing, findCant(found, "kept").?.reason);
    try std.testing.expectEqual(ZiffCantReason.different_version, findCant(found, "sized").?.reason);
    const stats = try s.apply(.{ .leave = &.{ "kept", "sized" }, .verify_finished = true });
    try std.testing.expectEqual(@as(u64, 0), stats.errors);
    try std.testing.expect(!try unfinishedUpdate(s.io, try s.path("game")));
}

/// A `.ziff` called `name` next to the scene's game, changing `files`.
fn sceneStep(s: Scene, name: []const u8, files: []const testing.Changed) ![]const u8 {
    const delta_path = try s.path(name);
    try testing.writeDelta(s.a, s.io, delta_path, .{ .source_version = "1", .target_version = "2", .files = files });
    return delta_path;
}

test "checkZiff sees the game as earlier steps leave it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const v1 = try repeated(a, "file a, version one\n", 600);
    const v2 = try std.mem.concat(a, u8, &.{ v1, try repeated(a, "file a, version two\n", 600) });
    const v3 = try std.mem.concat(a, u8, &.{ v2, "version three" });
    const step1 = try sceneStep(s, "step1.ziff", &.{.{ .path = "a", .old = v1, .new = v2 }});
    const step2 = try sceneStep(s, "step2.ziff", &.{.{ .path = "a", .old = v2, .new = v3 }});
    try s.put("game/a", v1);
    const game = try s.path("game");

    const alone = try checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game });
    try std.testing.expectEqual(ZiffCantReason.different_version, findCant(alone, "a").?.reason);

    const after = try checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game, .earlier = &.{.{ .delta_path = step1 }} });
    try std.testing.expectEqual(@as(usize, 0), after.cant.len);
    // Nothing changed.
    try std.testing.expectEqualStrings(v1, try s.read("game/a"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(s.io, "game/.zift-work", .{}));
}

test "a file left by an earlier step counts as old even when its size fits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const long = try repeated(a, "sound bank line\n", 700);
    const short = try repeated(a, "sound bank line\n", 300);
    const step1 = try sceneStep(s, "step1.ziff", &.{.{ .path = "s", .old = long, .new = try std.mem.concat(a, u8, &.{ long, "v2" }) }});
    const step2 = try sceneStep(s, "step2.ziff", &.{.{ .path = "s", .old = short, .new = try std.mem.concat(a, u8, &.{ short, "v3" }) }});
    try s.put("game/s", try repeated(a, "sound bank line\n", 400));
    const game = try s.path("game");

    // Step 1 can't make it, and by size alone step 2 could.
    try std.testing.expectEqual(ZiffCantReason.different_version, findCant(try checkZiff(a, s.io, .{ .delta_path = step1, .directory_path = game }), "s").?.reason);
    try std.testing.expectEqual(@as(usize, 0), (try checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game })).cant.len);

    const after = try checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game, .earlier = &.{.{ .delta_path = step1, .leave = &.{"s"} }} });
    try std.testing.expectEqual(ZiffCantReason.different_version, findCant(after, "s").?.reason);
}

/// Applies `delta_path` to `game` leaving `leave`, answering nothing.
fn applyLeaving(s: Scene, delta_path: []const u8, game: []const u8, leave: []const []const u8) !void {
    var script: ScriptedPrompter = .{ .answers = &.{} };
    var output: std.Io.Writer.Discarding = .init(&.{});
    try applyDelta(s.a, s.io, .{ .delta_path = delta_path, .directory_path = game, .options = .{ .force = true, .verify = true }, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer, .leave = leave });
}

test "a stop past a left file's turn is listed again, and the update finishes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    var files: std.ArrayList(testing.Changed) = .empty;
    const crash_old = try repeated(a, "crash handler, version one\n", 700);
    try files.append(a, .{ .path = "UnityCrashHandler64.exe", .old = crash_old, .new = try std.mem.concat(a, u8, &.{ crash_old, "v2" }) });
    for (0..80) |number| {
        const name = try std.fmt.allocPrint(a, "data/g{d:0>3}", .{number});
        const old = try repeated(a, try std.fmt.allocPrint(a, "{s} line\n", .{name}), 700);
        try s.put(try std.fmt.allocPrint(a, "game/{s}", .{name}), old);
        try files.append(a, .{ .path = name, .old = old, .new = try std.mem.concat(a, u8, &.{ old, "v2" }) });
    }
    const update = try sceneStep(s, "update.ziff", files.items);
    const game = try s.path("game");
    try testing.stopUpdateLeaving(a, s.io, update, game, &.{"UnityCrashHandler64.exe"}, 60);
    try std.testing.expect(try unfinishedUpdate(s.io, game));

    // The check still lists it, past `next` though it is.
    const found = try checkZiff(a, s.io, .{ .delta_path = update, .directory_path = game });
    try std.testing.expectEqual(ZiffCantReason.missing, findCant(found, "UnityCrashHandler64.exe").?.reason);
    // Even told nothing, the apply remembers it and finishes.
    try applyLeaving(s, update, game, &.{});
    try std.testing.expect(!try unfinishedUpdate(s.io, game));
}

test "files left stay known to later updates, while they're as they were" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const long = try repeated(a, "sound bank line\n", 700);
    const short = try repeated(a, "sound bank line\n", 300);
    const step1 = try sceneStep(s, "step1.ziff", &.{.{ .path = "s", .old = long, .new = try std.mem.concat(a, u8, &.{ long, "v2" }) }});
    const step2 = try sceneStep(s, "step2.ziff", &.{.{ .path = "s", .old = short, .new = try std.mem.concat(a, u8, &.{ short, "v3" }) }});
    try s.put("game/s", try repeated(a, "sound bank line\n", 400));
    const game = try s.path("game");
    try applyLeaving(s, step1, game, &.{"s"});

    // It fits by size, but it was left, so it's listed rather than patched.
    const found = try checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game });
    try std.testing.expectEqual(ZiffCantReason.different_version, findCant(found, "s").?.reason);

    // Someone replaced it since: it no longer counts.
    try s.put("game/s", try repeated(a, "sound bank line\n", 500));
    try std.testing.expectEqual(@as(usize, 0), (try checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game })).cant.len);
}

test "an update that writes a left file whole clears it, and one declined doesn't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const long = try repeated(a, "sound bank line\n", 700);
    const whole = try noise(a, 21, 30000);
    const other = try repeated(a, "another file\n", 700);
    const step1 = try sceneStep(s, "step1.ziff", &.{.{ .path = "s", .old = long, .new = try std.mem.concat(a, u8, &.{ long, "v2" }) }});
    const step2 = try sceneStep(s, "step2.ziff", &.{
        .{ .path = "s", .old = null, .new = whole },
        .{ .path = "other", .old = other, .new = try std.mem.concat(a, u8, &.{ other, "v3" }) },
    });
    const step3 = try sceneStep(s, "step3.ziff", &.{.{ .path = "s", .old = whole, .new = try std.mem.concat(a, u8, &.{ whole, "v4" }) }});
    try s.put("game/s", "too short");
    try s.put("game/other", other);
    const game = try s.path("game");
    try applyLeaving(s, step1, game, &.{"s"});

    // A no at "Continue?" changes nothing, so the file still counts as left.
    var declining: ScriptedPrompter = .{ .answers = &.{.{ .yes_no = false }} };
    var output: std.Io.Writer.Discarding = .init(&.{});
    _ = applyDelta(a, s.io, .{ .delta_path = step2, .directory_path = game, .options = .{ .force = true }, .prompter = declining.prompter(), .out = &output.writer }) catch {};
    try std.testing.expect(findCant(try checkZiff(a, s.io, .{ .delta_path = step3, .directory_path = game }), "s") != null);

    try applyLeaving(s, step2, game, &.{});
    try std.testing.expectEqualStrings(whole, try s.read("game/s"));
    try std.testing.expectEqual(@as(usize, 0), (try checkZiff(a, s.io, .{ .delta_path = step3, .directory_path = game })).cant.len);
}

test "a later step that writes a left file whole fixes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const long = try repeated(a, "sound bank line\n", 700);
    const whole = try noise(a, 11, 30000);
    const step1 = try sceneStep(s, "step1.ziff", &.{.{ .path = "s", .old = long, .new = try std.mem.concat(a, u8, &.{ long, "v2" }) }});
    // A `.ziff` holds at least one changed file, so `other` is here for that.
    const other = try repeated(a, "another file\n", 700);
    const step2 = try sceneStep(s, "step2.ziff", &.{
        .{ .path = "s", .old = null, .new = whole },
        .{ .path = "other", .old = other, .new = try std.mem.concat(a, u8, &.{ other, "v3" }) },
    });
    const step3 = try sceneStep(s, "step3.ziff", &.{.{ .path = "s", .old = whole, .new = try std.mem.concat(a, u8, &.{ whole, "v4" }) }});
    try s.put("game/s", "too short");
    try s.put("game/other", other);
    const game = try s.path("game");

    const second = try checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game, .earlier = &.{.{ .delta_path = step1, .leave = &.{"s"} }} });
    try std.testing.expectEqual(@as(usize, 0), second.cant.len);
    const third = try checkZiff(a, s.io, .{ .delta_path = step3, .directory_path = game, .earlier = &.{ .{ .delta_path = step1, .leave = &.{"s"} }, .{ .delta_path = step2 } } });
    try std.testing.expectEqual(@as(usize, 0), third.cant.len);
}

test "a target made from a left file is depends_on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const long = try repeated(a, "sound bank line\n", 700);
    const old = try noise(a, 12, 30000);
    const step1 = try sceneStep(s, "step1.ziff", &.{.{ .path = "s", .old = long, .new = try std.mem.concat(a, u8, &.{ long, "v2" }) }});
    const step2 = try sceneStep(s, "step2.ziff", &.{
        .{ .path = "s", .old = old, .new = try std.mem.concat(a, u8, &.{ old, "v3" }) },
        .{ .path = "t", .old = null, .new = try std.mem.concat(a, u8, &.{ old, "x" }) },
    });
    try s.put("game/s", old);
    const game = try s.path("game");

    const after = try checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game, .earlier = &.{.{ .delta_path = step1, .leave = &.{"s"} }} });
    const t = findCant(after, "t").?;
    try std.testing.expectEqual(ZiffCantReason.depends_on, t.reason);
    try std.testing.expectEqualStrings("s", t.from);
}

test "a stopped apply doesn't get in the way of checking a later step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const v1 = try repeated(a, "file a, version one\n", 600);
    const v2 = try std.mem.concat(a, u8, &.{ v1, "version two" });
    const step1 = try sceneStep(s, "step1.ziff", &.{.{ .path = "a", .old = v1, .new = v2 }});
    const step2 = try sceneStep(s, "step2.ziff", &.{.{ .path = "a", .old = v2, .new = try std.mem.concat(a, u8, &.{ v2, "version three" }) }});
    try s.put("game/a", v1);
    const game = try s.path("game");
    try testing.stopUpdatePartWay(a, s.io, step1, game);

    try std.testing.expectError(error.DifferentInterruptedPackage, checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game }));
    const after = try checkZiff(a, s.io, .{ .delta_path = step2, .directory_path = game, .earlier = &.{.{ .delta_path = step1 }} });
    try std.testing.expectEqual(@as(usize, 0), after.cant.len);
}

test "extra_bytes matches the apply's own estimate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Scene.init(a, &tmp);
    const x_old = try noise(a, 13, 200000);
    const y_old = try noise(a, 14, 90000);
    try s.delta(&.{
        .{ .path = "x", .old = x_old, .new = try std.mem.concat(a, u8, &.{ x_old, try noise(a, 15, 70000) }) },
        .{ .path = "y", .old = y_old, .new = try std.mem.concat(a, u8, &.{ try noise(a, 16, 5000), y_old }) },
        .{ .path = "new", .old = null, .new = try noise(a, 17, 40000) },
    });
    defer s.close();
    try s.put("game/x", x_old);
    try s.put("game/y", y_old);
    const found = try s.check();
    try std.testing.expectEqual(@as(usize, 0), found.cant.len);
    try std.testing.expect(found.extra_bytes != 0);

    const Capture = struct {
        extra: u64 = 0,
        fn confirm(context: ?*anyopaque, preview: inplace.Preview) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.extra = preview.estimated_extra_bytes;
            return false;
        }
    };
    var capture: Capture = .{};
    _ = s.apply(.{ .confirm = Capture.confirm, .confirm_context = &capture }) catch {};
    try std.testing.expectEqual(capture.extra, found.extra_bytes);
}

test "applyDelta reports what the menu chose" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const old = try repeated(a, "game file\n", 700);
    const update = try sceneStep(s, "update.ziff", &.{.{ .path = "a", .old = old, .new = try std.mem.concat(a, u8, &.{ old, "v2" }) }});
    try s.put("game/a", old);
    // This folder isn't a real game, so "Apply anyway?" comes before "Continue?".
    var script: ScriptedPrompter = .{ .answers = &.{ .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true }, .{ .yes_no = true } } };
    var output: std.Io.Writer.Discarding = .init(&.{});
    var chosen: ApplyOptions = .{};
    try applyDelta(a, s.io, .{ .delta_path = update, .directory_path = try s.path("game"), .prompter = script.prompter(), .out = &output.writer, .chosen = &chosen });
    try std.testing.expect(chosen.verify);
    try std.testing.expect(!chosen.force);
    try std.testing.expect(chosen.backup_dir == null);
}

test "ziffIsStopped tells the stopped file from any other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const old = try repeated(a, "game file\n", 700);
    const new = try std.mem.concat(a, u8, &.{ old, "v2" });
    const stopped = try sceneStep(s, "stopped.ziff", &.{.{ .path = "a", .old = old, .new = new }});
    const other = try sceneStep(s, "other.ziff", &.{.{ .path = "a", .old = new, .new = try std.mem.concat(a, u8, &.{ new, "v3" }) }});
    try s.put("game/a", old);
    const game = try s.path("game");

    try std.testing.expect(!try ziffIsStopped(a, s.io, stopped, game));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(s.io, "game/.zift-work", .{}));

    try testing.stopUpdatePartWay(a, s.io, stopped, game);
    try std.testing.expect(try ziffIsStopped(a, s.io, stopped, game));
    try std.testing.expect(!try ziffIsStopped(a, s.io, other, game));

    var script: ScriptedPrompter = .{ .answers = &.{} };
    var output: std.Io.Writer.Discarding = .init(&.{});
    try applyDelta(a, s.io, .{ .delta_path = stopped, .directory_path = game, .options = .{}, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer });
    try std.testing.expect(!try ziffIsStopped(a, s.io, stopped, game));
}

test "the check and the apply agree on working space when a file is left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Scene.init(a, &tmp);
    const left_old = try noise(a, 31, 200000);
    const x_old = try noise(a, 32, 200000);
    try s.delta(&.{
        .{ .path = "s", .old = left_old, .new = try std.mem.concat(a, u8, &.{ left_old, try noise(a, 33, 90000) }) },
        .{ .path = "x", .old = x_old, .new = try std.mem.concat(a, u8, &.{ x_old, try noise(a, 34, 70000) }) },
    });
    defer s.close();
    // Too short for this update, so it's left: it isn't written, so it takes no space.
    try s.put("game/s", left_old[0 .. left_old.len / 2]);
    try s.put("game/x", x_old);
    const found = try s.check();
    try std.testing.expectEqual(ZiffCantReason.different_version, findCant(found, "s").?.reason);

    const Capture = struct {
        extra: u64 = 0,
        fn confirm(context: ?*anyopaque, preview: inplace.Preview) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.extra = preview.estimated_extra_bytes;
            return false;
        }
    };
    var capture: Capture = .{};
    _ = s.apply(.{ .leave = &.{"s"}, .confirm = Capture.confirm, .confirm_context = &capture }) catch {};
    try std.testing.expectEqual(capture.extra, found.extra_bytes);
}

test "growth_bytes counts what's still to do" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    var files: std.ArrayList(testing.Changed) = .empty;
    for (0..80) |number| {
        const name = try std.fmt.allocPrint(a, "data/g{d:0>3}", .{number});
        const old = try repeated(a, try std.fmt.allocPrint(a, "{s} line\n", .{name}), 700);
        try s.put(try std.fmt.allocPrint(a, "game/{s}", .{name}), old);
        try files.append(a, .{ .path = name, .old = old, .new = try std.mem.concat(a, u8, &.{ old, try repeated(a, "more\n", 2000) }) });
    }
    const update = try sceneStep(s, "update.ziff", files.items);
    const game = try s.path("game");
    const before = try checkZiff(a, s.io, .{ .delta_path = update, .directory_path = game });
    try std.testing.expect(before.growth_bytes > 0);
    try testing.stopUpdateLeaving(a, s.io, update, game, &.{}, 60);
    const after = try checkZiff(a, s.io, .{ .delta_path = update, .directory_path = game });
    try std.testing.expect(after.growth_bytes < before.growth_bytes);
}

test "ziffLeftFiles lists what an update left, while it's as it was" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const s = try Scene.init(a, &tmp);
    const long = try repeated(a, "sound bank line\n", 700);
    const step = try sceneStep(s, "step.ziff", &.{.{ .path = "s", .old = long, .new = try std.mem.concat(a, u8, &.{ long, "v2" }) }});
    try s.put("game/s", "too short");
    const game = try s.path("game");
    try std.testing.expectEqual(@as(usize, 0), (try ziffLeftFiles(a, s.io, game)).len);
    try applyLeaving(s, step, game, &.{"s"});
    const left = try ziffLeftFiles(a, s.io, game);
    try std.testing.expectEqual(@as(usize, 1), left.len);
    try std.testing.expectEqualStrings("s", left[0]);
    try s.put("game/s", "replaced by someone");
    try std.testing.expectEqual(@as(usize, 0), (try ziffLeftFiles(a, s.io, game)).len);
}

test "a finished file that can't be opened for writing doesn't stop a resumed update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try Scene.init(a, &tmp);
    const x_old = try repeated(a, "file x, version one\n", 800);
    const r_old = try repeated(a, "file r, version one\n", 800);
    const r_new = try std.mem.concat(a, u8, &.{ r_old, "v2" });
    try s.delta(&.{
        .{ .path = "a_fail", .old = x_old, .new = try std.mem.concat(a, u8, &.{ x_old, "v2" }) },
        .{ .path = "b_read_only", .old = r_old, .new = r_new },
    });
    defer s.close();
    try s.put("game/a_fail", x_old);
    try s.put("game/b_read_only", r_old);
    var fault: FailNth = .{ .n = 1 };
    try std.testing.expect((try s.apply(.{ .event = FailNth.event, .event_context = &fault })).errors != 0);
    // The finished file is made read-only, as the game's own voice files are.
    const read_only = try s.path("game/b_read_only");
    try setReadOnly(a, read_only, true);
    defer setReadOnly(a, read_only, false) catch {};
    const resumed = try s.apply(.{ .verify_finished = true });
    try std.testing.expectEqual(@as(u64, 0), resumed.errors);
    try std.testing.expectEqualStrings(r_new, try s.read("game/b_read_only"));
}

test "a stopped .ziff update still reads as .ziff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try package_read.writeGame(allocator, io, tmp.dir, &.{});
    const root = try package_read.testRoot(allocator, &tmp.sub_path);
    const game = try std.fs.path.join(allocator, &.{ root, "game" });
    const ziff_path = try std.fs.path.join(allocator, &.{ root, "update.ziff" });
    try testing.writeZiff(allocator, io, ziff_path, .{
        .source_version = "CNBetaWin3.3.3",
        .target_version = "CNBetaWin3.3.4",
        .files = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .data = "app_version {\"DispatchVersion\":\"CNBetaWin3.3.4\"}" }},
    });
    try std.testing.expectEqual(@as(?UnfinishedKind, null), try unfinishedUpdateKind(io, game));
    try testing.stopUpdatePartWay(allocator, io, ziff_path, game);
    try std.testing.expectEqual(@as(?UnfinishedKind, .ziff), try unfinishedUpdateKind(io, game));
}

test "a package swap cut short is unfinished until the same package finishes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try package_read.writeGame(allocator, io, tmp.dir, &.{
        .{ .path = "a", .data = "abcd" },
        .{ .path = "old.txt", .data = "remove me" },
    });
    const root = try package_read.testRoot(allocator, &tmp.sub_path);
    const game = try std.fs.path.join(allocator, &.{ root, "game" });
    const update: testing.HdiffPackage = .{
        .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
        .files = &.{.{ .path = "dir/new.txt", .data = "new" }},
        .deletions = &.{"old.txt"},
        .version_info = "CNBetaWin3.3.4",
    };
    const package_path = try package_read.packagePath(allocator, root, "delta", .tar_zstd);
    try testing.writeHdiffPackage(allocator, io, package_path, update);
    const other = try package_read.packagePath(allocator, root, "other", .tar_zstd);
    try testing.writeHdiffPackage(allocator, io, other, update);
    try std.testing.expectEqual(@as(?UnfinishedKind, null), try unfinishedUpdateKind(io, game));

    try testing.stopPackageSwapPartWay(allocator, io, package_path, game);
    try std.testing.expectEqual(@as(?UnfinishedKind, .package), try unfinishedUpdateKind(io, game));
    try std.testing.expect(try unfinishedUpdate(io, game));
    _ = try tmp.dir.statFile(io, "game/.zift-package-update", .{});
    // Cut short after its first file: `a` is new, and dir/new.txt isn't there yet.
    try std.testing.expectEqualStrings("abXd", try tmp.dir.readFileAlloc(io, "game/a", allocator, .limited(16)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/dir/new.txt", .{}));

    // Another package can't finish it.
    var script: ScriptedPrompter = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.testing.expectError(error.Reported, applyPackages(allocator, io, .{
        .package_paths = &.{other},
        .directory_path = game,
        .prompter = script.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "The game's last update was cut short while swapping files from delta.tar.zst. Finish it with those same files.\n") != null);
    try std.testing.expectEqual(@as(?UnfinishedKind, .package), try unfinishedUpdateKind(io, game));

    // The same package finishes it, without asking anything: the game needs it.
    var applied: usize = 0;
    const result = try applyPackages(allocator, io, .{
        .package_paths = &.{package_path},
        .directory_path = game,
        .applied = &applied,
        .prompter = script.prompter(),
        .out = &output.writer,
    });
    try std.testing.expect(result.finished_cut_short);
    try std.testing.expectEqual(@as(usize, 1), applied);
    // Every file is new, and `a` was patched once.
    try std.testing.expectEqualStrings("abXd", try tmp.dir.readFileAlloc(io, "game/a", allocator, .limited(16)));
    try std.testing.expectEqualStrings("new", try tmp.dir.readFileAlloc(io, "game/dir/new.txt", allocator, .limited(16)));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try tmp.dir.readFileAlloc(io, "game/version_info", allocator, .limited(16)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/old.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/.zift-package-update", .{}));
    var listing = try tmp.dir.openDir(io, "game", .{ .iterate = true });
    defer listing.close(io);
    var entries = listing.iterate();
    while (try entries.next(io)) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".zift-work"));
    try std.testing.expectEqual(@as(?UnfinishedKind, null), try unfinishedUpdateKind(io, game));
}

/// One entry of a package written by `testing.writeHdiffPackage`, in the order it was stored.
const PackageEntry = struct { name: []const u8, data: []const u8 };

fn readPackageEntries(allocator: std.mem.Allocator, io: std.Io, path: []const u8, format: testing.PackageFormat) ![]const PackageEntry {
    var entries: std.ArrayList(PackageEntry) = .empty;
    switch (format) {
        .tar_zstd => {
            const size = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
            const stream = try @import("archive/tar.zig").Stream.init(allocator, io, path, 0, size);
            defer stream.deinit();
            while (try stream.next()) |file| {
                const name = try allocator.dupe(u8, file.name);
                try entries.append(allocator, .{ .name = name, .data = try stream.readCurrentAlloc(allocator, file, 1 << 20) });
            }
        },
        .zip => {
            const zip = @import("archive/zip.zig");
            var file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
            defer file.close(io);
            var buffer: [64 * 1024]u8 = undefined;
            var reader = file.reader(io, &buffer);
            const central = try zip.readCentral(allocator, &reader);
            for (central.entries) |entry| {
                try entries.append(allocator, .{ .name = entry.path, .data = try zip.extractEntryAlloc(allocator, &reader, entry, 1 << 20) });
            }
        },
    }
    return entries.items;
}

fn expectPackageNames(entries: []const PackageEntry, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, entries.len);
    for (expected, entries) |name, entry| try std.testing.expectEqualStrings(name, entry.name);
}

/// The pkg_version row a package lists for `path` holding `data`.
fn expectedManifestRow(allocator: std.mem.Allocator, path: []const u8, data: []const u8) ![]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &digest, .{});
    return std.fmt.allocPrint(allocator, "{{\"remoteName\": \"{s}\", \"md5\": \"{x}\", \"fileSize\": {d}}}\n", .{ path, digest, data.len });
}

test "writeHdiffPackage makes packages Zift's command line applies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    for ([_]testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "game");
        try tmp.dir.writeFile(io, .{ .sub_path = "game/old.txt", .data = "remove me" });
        try tmp.dir.writeFile(io, .{ .sub_path = "game/a", .data = "abcd" });
        try tmp.dir.writeFile(io, .{ .sub_path = "game/same", .data = "kept" });
        const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
        const game = try std.fs.path.join(allocator, &.{ root, "game" });
        const extension = if (format == .zip) ".zip" else ".tar.zst";
        const package_path = try std.fmt.allocPrint(allocator, "{s}/package{s}", .{ root, extension });

        try testing.writeHdiffPackage(allocator, io, package_path, .{
            .format = format,
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .files = &.{.{ .path = "dir/new.txt", .data = "new" }},
            .deletions = &.{"old.txt"},
            .unchanged = &.{.{ .path = "same", .data = "kept" }},
            .version_info = "CNBetaWin3.3.4",
        });
        // The patch scratch folder is gone: only the game and the package are left.
        var listing = try tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer listing.close(io);
        var left: usize = 0;
        var iterator = listing.iterate();
        while (try iterator.next(io)) |_| left += 1;
        try std.testing.expectEqual(@as(usize, 2), left);

        var script: ScriptedPrompter = .{ .answers = &.{} };
        var output: std.Io.Writer.Allocating = .init(allocator);
        try apply.run(allocator, io, .{ .delta_path = package_path, .directory_path = game, .options = .{}, .assume_yes = true, .prompter = script.prompter(), .out = &output.writer });

        try std.testing.expectEqualStrings("abXd", try tmp.dir.readFileAlloc(io, "game/a", allocator, .limited(16)));
        try std.testing.expectEqualStrings("new", try tmp.dir.readFileAlloc(io, "game/dir/new.txt", allocator, .limited(16)));
        try std.testing.expectEqualStrings("kept", try tmp.dir.readFileAlloc(io, "game/same", allocator, .limited(16)));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/old.txt", .{}));
        const pkg_version = try tmp.dir.readFileAlloc(io, "game/pkg_version", allocator, .limited(4096));
        try std.testing.expect(std.mem.indexOf(u8, pkg_version, try expectedManifestRow(allocator, "a", "abXd")) != null);
        try std.testing.expect(std.mem.indexOf(u8, pkg_version, "\"remoteName\": \"same\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, pkg_version, "\"remoteName\": \"dir/new.txt\"") != null);

        // The entries come in the order a real package has them.
        const entries = try readPackageEntries(allocator, io, package_path, format);
        try expectPackageNames(entries, &.{ "deletefiles.txt", "a.hdiff", "hdifffiles.txt", "pkg_version", "version_info", "dir/new.txt", "README.txt" });
        try std.testing.expectEqualStrings("old.txt\n", entries[0].data);
        try std.testing.expect(std.mem.startsWith(u8, entries[1].data, "HDIFF13"));
        try std.testing.expectEqualStrings("{\"remoteName\": \"a\"}", entries[2].data);
        try std.testing.expectEqualStrings("CNBetaWin3.3.4", entries[4].data);

        // Voice files go to their own list, extra entries are listed nowhere, and the README is optional.
        const voice_path = try std.fmt.allocPrint(allocator, "{s}/voice{s}", .{ root, extension });
        try testing.writeHdiffPackage(allocator, io, voice_path, .{
            .format = format,
            .patches = &.{.{ .path = "voice.bin", .old = "old voice", .new = "new voice" }},
            .files = &.{.{ .path = "x", .data = "xx" }},
            .deletions = &.{ "gone", "dir/gone" },
            .unchanged = &.{.{ .path = "keep", .data = "k" }},
            .voice = &.{ "voice.bin", "keep" },
            .extra = &.{.{ .path = ".Gale/info.json", .data = "{}" }},
            .readme = false,
        });
        const voice_entries = try readPackageEntries(allocator, io, voice_path, format);
        try expectPackageNames(voice_entries, &.{ "deletefiles.txt", "voice.bin.hdiff", "hdifffiles.txt", "pkg_version", "Audio_Chinese_pkg_version", "x", ".Gale/info.json" });
        try std.testing.expectEqualStrings("gone\ndir/gone\n", voice_entries[0].data);
        try std.testing.expectEqualStrings(try expectedManifestRow(allocator, "x", "xx"), voice_entries[3].data);
        try std.testing.expectEqualStrings(
            try std.mem.concat(allocator, u8, &.{ try expectedManifestRow(allocator, "voice.bin", "new voice"), try expectedManifestRow(allocator, "keep", "k") }),
            voice_entries[4].data,
        );

        // The overrides replace what would have been generated, and an audio list is written even with no voice files.
        const override_path = try std.fmt.allocPrint(allocator, "{s}/override{s}", .{ root, extension });
        try testing.writeHdiffPackage(allocator, io, override_path, .{
            .format = format,
            .files = &.{.{ .path = "x", .data = "xx" }},
            .deletions = &.{"gone"},
            .deletefiles = "one\r\n\r\ntwo",
            .pkg_version = "not a list\n",
            .audio_pkg_version = "audio\n",
        });
        const override_entries = try readPackageEntries(allocator, io, override_path, format);
        try expectPackageNames(override_entries, &.{ "deletefiles.txt", "hdifffiles.txt", "pkg_version", "Audio_Chinese_pkg_version", "x", "README.txt" });
        try std.testing.expectEqualStrings("one\r\n\r\ntwo", override_entries[0].data);
        try std.testing.expectEqualStrings("", override_entries[1].data);
        try std.testing.expectEqualStrings("not a list\n", override_entries[2].data);
        try std.testing.expectEqualStrings("audio\n", override_entries[3].data);
    }
}

test "every public library function compiles" {
    // Functions no other test calls are only type-checked when referenced.
    std.testing.refAllDecls(@This());
}

/// The same complete one-file Ziff the apply tests use, with ZZZ versions in its header.
fn writeZzzZiff(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
    const ids = @import("core/ids.zig");
    const bytes = "Ziff";
    var files = [_]ziff.FileEntry{.{ .path = "target.bin", .size = bytes.len, .digest = ids.Digest.of(bytes) }};
    var ops = [_]ziff.Op{.{ .kind = .full, .target = 0, .arg = 0 }};
    var units = [_]ziff.Unit{.{ .kind = .raw, .payload_offset = 0, .payload_len = bytes.len, .target = 0, .source_first = 0, .source_count = 0 }};
    const header: ziff.Header = .{
        .software_id = integrations.integrationId(.zzz),
        .source_identity = "CNBetaWin3.3.3",
        .target_identity = "CNBetaWin3.3.4",
        .source_fingerprint = ziff.logicalFingerprint(&[_]ziff.FileEntry{}),
        .target_fingerprint = ziff.logicalFingerprint(&files),
        .target_bytes = bytes.len,
        .unit_count = 1,
    };
    const payload_start = try ziff_file.begin(allocator, io, dir, "update.ziff", header);
    units[0].payload_offset = payload_start;
    var delta_file = try dir.openFile(io, "update.ziff", .{ .mode = .read_write, .allow_directory = false });
    try delta_file.writePositionalAll(io, bytes, payload_start);
    delta_file.close(io);
    try ziff_file.finish(allocator, io, dir, "update.ziff", .{ .files = &files, .ops = &ops, .units = &units, .sources = &.{}, .removed = &.{} });
}

test "readZiffInfo reports software, versions and sizes from the header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeZzzZiff(allocator, io, tmp.dir);
    const path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "update.ziff" });

    const info = try readZiffInfo(allocator, io, path);
    try std.testing.expectEqual(@as(?Software, .zzz), info.software);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", info.source_version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", info.target_version);
    try std.testing.expectEqual(@as(u64, 0), info.source_bytes);
    try std.testing.expectEqual(@as(u64, "Ziff".len), info.target_bytes);
}

test "library callers can stop a backup with requestStop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeZzzZiff(allocator, io, tmp.dir);
    try tmp.dir.createDir(io, "game", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "game/old.txt", .data = "before" });
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    var script: ScriptedPrompter = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(allocator);
    requestStop();
    defer clearStop();
    try std.testing.expectError(error.Interrupted, applyDelta(allocator, io, .{
        .delta_path = try std.fs.path.join(allocator, &.{ root, "update.ziff" }),
        .directory_path = try std.fs.path.join(allocator, &.{ root, "game" }),
        .options = .{ .backup_dir = try std.fs.path.join(allocator, &.{ root, "backup" }), .force = true },
        .assume_yes = true,
        .prompter = script.prompter(),
        .out = &output.writer,
    }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "game/target.bin", .{}));
}

test "applyDelta explains a missing update file in plain words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "game", .default_dir);
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    var script: ScriptedPrompter = .{ .answers = &.{} };
    for ([_][]const u8{ "missing.ziff", "no-such-folder/missing.ziff" }) |name| {
        var output: std.Io.Writer.Allocating = .init(allocator);
        try std.testing.expectError(error.Reported, applyDelta(allocator, io, .{
            .delta_path = try std.fs.path.join(allocator, &.{ root, name }),
            .directory_path = try std.fs.path.join(allocator, &.{ root, "game" }),
            .options = .{},
            .assume_yes = true,
            .prompter = script.prompter(),
            .out = &output.writer,
        }));
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "Reason: A file or folder it needs is missing.") != null);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "FileNotFound") == null);
    }
}

test "readZiffInfo and applyDelta refuse files that aren't Ziff deltas" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "update.zip", .data = "PK\x03\x04 not really a zip" });
    try tmp.dir.createDir(io, "game", .default_dir);
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const zip_path = try std.fs.path.join(allocator, &.{ root, "update.zip" });
    const game_path = try std.fs.path.join(allocator, &.{ root, "game" });

    try std.testing.expectError(error.NotAZiff, readZiffInfo(allocator, io, zip_path));
    var script: ScriptedPrompter = .{ .answers = &.{} };
    var output: std.Io.Writer.Allocating = .init(allocator);
    try std.testing.expectError(error.OnlyZiffSupported, applyDelta(allocator, io, .{
        .delta_path = zip_path,
        .directory_path = game_path,
        .options = .{},
        .assume_yes = true,
        .prompter = script.prompter(),
        .out = &output.writer,
    }));
}
