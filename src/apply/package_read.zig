//! Reads hdiff update packages (HPack's layout, as the game's own updater ships them)
//! without changing anything: what each one holds, whether it fits the game, which
//! version it leads to, and how much free space applying it needs.

const std = @import("std");

const archive = @import("archive.zig");
const integrity_run = @import("integrity_run.zig");
const transaction = @import("transaction.zig");
const fs = @import("../core/fs.zig");
const hdiff = @import("../hdiff.zig");
const integrations = @import("../integrations.zig");
const manifest_mod = @import("../core/manifest.zig");
const pkg_version = @import("../integrations/pkg_version.zig");
const tar_zstd = @import("../archive/tar.zig");
const ui = @import("../ui.zig");
const versions = @import("../integrations/versions.zig");
const zip = @import("../archive/zip.zig");

pub const Kind = enum { zip, tar_zstd };

pub const Misfit = struct {
    path: []const u8,
    /// Listed in an Audio_*_pkg_version and not in pkg_version. Each list comes from the
    /// package when it has one, else from the game as the earlier packages leave it.
    voice: bool,
    expected_size: u64,
    /// Null when the file is missing.
    found_size: ?u64,
};

pub const Info = struct {
    path: []const u8,
    kind: Kind,
    size: u64,
    patches: usize,
    full_files: usize,
    deletions: usize,
    /// Deletions naming files that aren't there; they're ignored.
    absent_deletions: usize,
    /// From Zift's own `.zift-source-v1.json`, when the package has one.
    source_version: ?[]const u8,
    misfits: []const Misfit,
    space_required: u64,
    /// Its `pkg_version` and `Audio_*_pkg_version` files, whichever it has: what
    /// `packageVoicePaths` needs when it's applied.
    manifests: []const manifest_mod.MetadataFile,
};

/// Where the version the packages lead to comes from: a package's `version_info`, a package's
/// `resources.assets` (whole or patched), or, when no package states or changes it, the game's
/// own version, which the packages leave as it is (`unchanged`, as for a voice pack).
pub const VersionSource = enum { version_info, resources_assets, unchanged };

pub const Summary = struct {
    packages: []const Info,
    /// From the last package that states the version (`version_info`) or changes it
    /// (`resources.assets`): a later package's change beats an earlier `version_info`. When
    /// none does, the game's own version, which they leave as it is (`version_from` is
    /// `unchanged`).
    target_version: []const u8,
    version_from: VersionSource,
    /// The largest single package's need: they apply one after another.
    space_required: u64,
};

pub const ReadRequest = struct {
    /// At least one, in the order they apply.
    paths: []const []const u8,
    directory: []const u8,
    /// Off while finishing a cut-short swap: a half-swapped game can't be compared.
    check_fit: bool = true,
    /// Set to the index of the package an error is about. Left alone when the game folder
    /// can't be opened.
    failed: ?*usize = null,
    out: *std.Io.Writer,
};

/// Reads every package in `request.paths` against the game in `request.directory` and
/// changes nothing. The version comes from the last package that states it
/// (`version_info`) or changes it (`resources.assets`). A changed `resources.assets` is
/// built as a copy in a work folder in the game folder, which is removed again; with
/// `check_fit` off, a change the game's file already has is skipped. When no package states
/// or changes it, the packages leave the game's own version as it is (`unchanged`).
/// Errors: `error.NotAnUpdatePackage`, `error.PackageDamaged`, `error.PackageVersionUnknown`
/// (no package states or changes the version, and the game's own can't be read either),
/// `error.SamePackageTwice`, and `error.SourcePreflightFailed` when that `resources.assets`
/// patch doesn't fit the game's file. Errors reading the game's file lists are returned as
/// they are. Progress ("Reading") goes to `request.out`. Everything returned is allocated
/// with `allocator`.
pub fn read(allocator: std.mem.Allocator, io: std.Io, request: ReadRequest) !Summary {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var game = try std.Io.Dir.cwd().openDir(io, request.directory, .{ .access_sub_paths = true });
    defer game.close(io);
    const installed = try integrations.detectIdentity(scratch, io, request.directory);

    // Every package is opened before any is read, so one given twice is refused before the long reads.
    const packages = try scratch.alloc(Package, request.paths.len);
    var opened: usize = 0;
    defer for (packages[0..opened]) |package| package.file.close(io);
    for (request.paths, packages, 0..) |path, *package, index| {
        setFailed(request, index);
        package.* = try open(io, path);
        opened += 1;
        for (packages[0..index]) |earlier| {
            if (earlier.identity.eql(package.identity)) return error.SamePackageTwice;
        }
    }

    const contents = try scratch.alloc(Contents, packages.len);
    const infos = try scratch.alloc(Info, packages.len);
    var left: Left = .empty;
    var lists: GameLists = .{ .io = io, .directory = request.directory, .software = if (installed) |value| value.software else null };
    var space: u64 = 0;
    for (packages, contents, infos, 0..) |package, *content, *info, index| {
        setFailed(request, index);
        content.* = try readContents(scratch, io, package, request.directory, installed, request.out);
        info.* = try describe(scratch, io, game, package, content.*, infos[0..index], &left, &lists, request.check_fit);
        space = @max(space, info.space_required);
    }
    const target = try targetVersion(scratch, io, game, request, packages, contents, installed);
    return copySummary(allocator, .{
        .packages = infos,
        .target_version = target.full,
        .version_from = target.from,
        .space_required = space,
    });
}

/// The paths an `Audio_*_pkg_version` lists and `pkg_version` doesn't: the voice-pack files.
/// The keys are allocated with `allocator`.
pub fn voicePaths(allocator: std.mem.Allocator, manifests: []const manifest_mod.MetadataFile) !std.StringHashMapUnmanaged(void) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var main: std.StringHashMapUnmanaged(void) = .empty;
    for (manifests) |file| {
        if (!isMainList(file.path) or isBlank(file.bytes)) continue;
        for ((try pkg_version.parse(scratch, file.bytes)).entries) |entry| try main.put(scratch, entry.path, {});
    }

    var voice: std.StringHashMapUnmanaged(void) = .empty;
    errdefer {
        var keys = voice.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        voice.deinit(allocator);
    }
    for (manifests) |file| {
        if (!pkg_version.isAudioPkgVersion(file.path) or isBlank(file.bytes)) continue;
        for ((try pkg_version.parse(scratch, file.bytes)).entries) |entry| {
            if (main.contains(entry.path) or voice.contains(entry.path)) continue;
            const key = try allocator.dupe(u8, entry.path);
            voice.put(allocator, key, {}) catch |err| {
                allocator.free(key);
                return err;
            };
        }
    }
    return voice;
}

/// The file lists that decide which files are voice-pack files, one family at a time: the
/// package's `pkg_version` when it has one, else `before`'s; the package's
/// `Audio_*_pkg_version` files when it has any, else `before`'s. `before` is the game's lists
/// (`gameManifests`) as any earlier packages leave them. Pass the result to `voicePaths`.
pub fn voiceManifests(
    allocator: std.mem.Allocator,
    package: []const manifest_mod.MetadataFile,
    before: []const manifest_mod.MetadataFile,
) ![]const manifest_mod.MetadataFile {
    const has_main = hasMainList(package);
    const has_audio = hasAudioList(package);
    var files: std.ArrayList(manifest_mod.MetadataFile) = .empty;
    errdefer files.deinit(allocator);
    for (package) |file| {
        if (isMainList(file.path) or pkg_version.isAudioPkgVersion(file.path)) try files.append(allocator, file);
    }
    for (before) |file| {
        if ((isMainList(file.path) and !has_main) or (pkg_version.isAudioPkgVersion(file.path) and !has_audio))
            try files.append(allocator, file);
    }
    return files.toOwnedSlice(allocator);
}

/// The game's own file lists that `packageVoicePaths` needs for `packages` (`Summary.packages`),
/// read from the game in `directory` before any of them is applied: none when every package
/// carries both families of lists, since the game's are used only for a family a package lacks.
pub fn listsBeforePackages(
    allocator: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    software: ?integrations.Software,
    packages: []const Info,
) ![]const manifest_mod.MetadataFile {
    for (packages) |info| {
        if (!hasMainList(info.manifests) or !hasAudioList(info.manifests))
            return gameManifests(allocator, io, directory, software);
    }
    return &.{};
}

/// The voice-pack files of `packages[index]`, classed as `read` classes its misfits: by its own
/// lists, one family at a time, else by `game_lists` (`listsBeforePackages`) as the packages
/// before it leave them. The keys are allocated with `allocator`.
pub fn packageVoicePaths(
    allocator: std.mem.Allocator,
    game_lists: []const manifest_mod.MetadataFile,
    packages: []const Info,
    index: usize,
) !std.StringHashMapUnmanaged(void) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const own = packages[index].manifests;
    const before: []const manifest_mod.MetadataFile = if (hasMainList(own) and hasAudioList(own))
        &.{}
    else
        try manifestsBefore(scratch, game_lists, packages[0..index]);
    return voicePaths(allocator, try voiceManifests(scratch, own, before));
}

/// The game's own file lists (for Zenless Zone Zero, `pkg_version` and its
/// `Audio_*_pkg_version` files), for the software Zift detected there. None when the software
/// is unknown or the game has no `pkg_version`; lists that can't be read are an error.
pub fn gameManifests(
    allocator: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    software: ?integrations.Software,
) ![]const manifest_mod.MetadataFile {
    const state = try integrations.loadExpected(allocator, io, software orelse return &.{}, directory);
    return if (state) |value| value.metadata else &.{};
}

/// HPack's notes, which aren't game files: `README.txt`, and anything under `.Gale/`.
pub fn isNote(path: []const u8) bool {
    return std.mem.eql(u8, path, "README.txt") or std.mem.startsWith(u8, path, ".Gale/");
}

/// What a file's first bytes say it is: null when it's neither a ZIP nor zstd-compressed.
pub fn archiveKind(magic: [4]u8) ?Kind {
    if (archive.isZstdFrameStart(std.mem.readInt(u32, &magic, .little))) return .tar_zstd;
    if (std.mem.eql(u8, &magic, "PK\x03\x04") or std.mem.eql(u8, &magic, "PK\x05\x06")) return .zip;
    return null;
}

/// A package file, held open while it's read.
const Package = struct {
    path: []const u8,
    file: std.Io.File,
    size: u64,
    kind: Kind,
    identity: fs.ObjectIdentity,
};

/// What a package holds.
const Contents = struct {
    controls: archive.StandardControls,
    entries: []const Entry,
    /// Its manifests, when it has a pkg_version.
    package: ?archive.PackageState,
    /// Its `pkg_version` and `Audio_*_pkg_version` files, whichever it has.
    manifests: []const manifest_mod.MetadataFile,
    version_info: ?[]const u8,
    /// A ZIP's file list, to unpack an entry again.
    central: ?zip.Archive,
};

const Entry = struct {
    path: []const u8,
    size: u64,
    /// The start of a `.hdiff`, enough for its header.
    hdiff_prefix: ?[]const u8,
};

/// What the packages read so far leave in the game: a path's new size, or null once deleted.
const Left = std.StringHashMapUnmanaged(?u64);

fn setFailed(request: ReadRequest, index: usize) void {
    if (request.failed) |failed| failed.* = index;
}

fn open(io: std.Io, path: []const u8) !Package {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
    errdefer file.close(io);
    const size = (try file.stat(io)).size;
    var magic: [4]u8 = undefined;
    const kind = (if (try file.readPositionalAll(io, &magic, 0) == magic.len) archiveKind(magic) else null) orelse
        return error.NotAnUpdatePackage;
    return .{ .path = path, .file = file, .size = size, .kind = kind, .identity = try fs.openFileIdentity(file) };
}

/// Reads the whole package once, so a damaged or cut-short one fails here, and checks its lists.
fn readContents(
    scratch: std.mem.Allocator,
    io: std.Io,
    package: Package,
    directory: []const u8,
    installed: ?integrations.Identity,
    out: *std.Io.Writer,
) !Contents {
    var counters: integrity_run.Counters = .{};
    const contents = (switch (package.kind) {
        .tar_zstd => readTar(scratch, io, package, directory, &counters, out),
        .zip => readZip(scratch, io, package, installed, &counters, out),
    }) catch |err| return packageError(err);
    // Every listed patch has its `.hdiff`, and no path is written twice.
    _ = archive.standardTargetPaths(scratch, contents.entries, contents.controls) catch |err| return packageError(err);
    // Lists Zift didn't load as the package's manifests (it has no pkg_version) are checked here.
    if (contents.package == null) for (contents.manifests) |file| {
        if (!isBlank(file.bytes)) _ = pkg_version.parse(scratch, file.bytes) catch |err| return packageError(err);
    };
    return contents;
}

fn readTar(
    scratch: std.mem.Allocator,
    io: std.Io,
    package: Package,
    directory: []const u8,
    counters: *integrity_run.Counters,
    out: *std.Io.Writer,
) !Contents {
    var operation: ui.Operation = .{ .io = io, .writer = out };
    defer operation.stop();
    var progress: ui.Progress = .{ .io = io, .writer = out, .label = "Reading", .indeterminate = true, .operation = &operation };
    try progress.start();
    // Hashes every entry on the way, which finds truncation and zstd damage.
    const scan = archive.scanStandardTar(scratch, io, package.file, package.size, directory, counters, &progress) catch |err| {
        progress.abort();
        return err;
    };
    try progress.finish();
    if (scan.controls.method != .hdiff) return error.NotAnUpdatePackage;

    const entries = try scratch.alloc(Entry, scan.entries.len);
    for (scan.entries, entries) |scanned, *entry| {
        entry.* = .{ .path = scanned.path, .size = scanned.size, .hdiff_prefix = scanned.hdiff_prefix };
    }
    var manifests: std.ArrayList(manifest_mod.MetadataFile) = .empty;
    for (scan.metadata) |file| {
        if (pkg_version.isPkgVersionFamily(file.path)) try manifests.append(scratch, file);
    }
    return .{
        .controls = scan.controls,
        .entries = entries,
        .package = scan.package,
        .manifests = manifests.items,
        .version_info = if (scan.identity.target_version) |version| version.full else null,
        .central = null,
    };
}

fn readZip(
    scratch: std.mem.Allocator,
    io: std.Io,
    package: Package,
    installed: ?integrations.Identity,
    counters: *integrity_run.Counters,
    out: *std.Io.Writer,
) !Contents {
    var buffer: [64 * 1024]u8 = undefined;
    var reader = package.file.reader(io, &buffer);
    const central = try zip.readCentral(scratch, &reader);
    // Before the long read, so a full game handed over by mistake is refused at once.
    const controls = try archive.readStandardZipControls(scratch, &reader, central);
    if (controls.method != .hdiff) return error.NotAnUpdatePackage;

    // Every entry is unpacked, its size and CRC-32 checked, and the bytes dropped.
    var total: u64 = 0;
    for (central.entries) |entry| total +|= entry.zip_entry.uncompressed_size;
    var operation: ui.Operation = .{ .io = io, .writer = out };
    defer operation.stop();
    var progress: ui.Progress = .{ .io = io, .writer = out, .label = "Reading", .total_files = central.entries.len, .total_bytes = total, .operation = &operation };
    try progress.start();
    var sink_buffer: [64 * 1024]u8 = undefined;
    var sink: std.Io.Writer.Discarding = .init(&sink_buffer);
    for (central.entries) |entry| {
        zip.extractEntryToWriterProgress(&reader, entry, &sink.writer, &progress) catch |err| {
            progress.abort();
            return err;
        };
        progress.finishFile() catch |err| {
            progress.abort();
            return err;
        };
    }
    try progress.finish();

    const software = if (controls.source_identity orelse installed) |value| value.software else null;
    const identity = try archive.standardIdentityZip(scratch, &reader, central, installed, software);
    const state = try archive.packageStateZip(scratch, &reader, central, software);
    const listed = try archive.pathSet(scratch, controls.hdiff_paths);
    const entries = try scratch.alloc(Entry, central.entries.len);
    var manifests: std.ArrayList(manifest_mod.MetadataFile) = .empty;
    for (central.entries, entries) |zipped, *entry| {
        entry.* = .{
            .path = zipped.path,
            .size = zipped.zip_entry.uncompressed_size,
            .hdiff_prefix = if (archive.standardTargetPath(.hdiff, listed, zipped.path) != null)
                try archive.confirmedZipHdiffPrefix(scratch, &reader, zipped, counters)
            else
                null,
        };
        if (pkg_version.isPkgVersionFamily(zipped.path)) try manifests.append(scratch, .{
            .path = zipped.path,
            .bytes = try zip.extractEntryAlloc(scratch, &reader, zipped, 128 * 1024 * 1024),
        });
    }
    return .{
        .controls = controls,
        .entries = entries,
        .package = state,
        .manifests = manifests.items,
        .version_info = if (identity.target_version) |version| version.full else null,
        .central = central,
    };
}

/// A problem with what's in the package is `error.PackageDamaged`. Problems reading it at
/// all (access, the drive, memory, Ctrl+C) keep their own words.
fn packageError(err: anyerror) anyerror {
    return switch (err) {
        error.NotAnUpdatePackage,
        error.PackageDamaged,
        error.OutOfMemory,
        error.Interrupted,
        error.Canceled,
        error.AccessDenied,
        error.PermissionDenied,
        error.FileBusy,
        error.DeviceBusy,
        error.FileLocksUnsupported,
        error.InputOutput,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.NoDevice,
        error.NetworkNotFound,
        error.AntivirusInterference,
        error.NoSpaceLeft,
        error.FileNotFound,
        error.NotDir,
        error.IsDir,
        error.SymLinkLoop,
        error.NameTooLong,
        error.BadPathName,
        error.Unexpected,
        => err,
        else => error.PackageDamaged,
    };
}

/// Counts what a package writes and deletes, checks its patches against the game as the
/// earlier packages leave it (header sizes only, no hashing), and adds up the space it needs.
fn describe(
    scratch: std.mem.Allocator,
    io: std.Io,
    game: std.Io.Dir,
    package: Package,
    contents: Contents,
    earlier: []const Info,
    left: *Left,
    lists: *GameLists,
    check_fit: bool,
) !Info {
    const Written = struct { path: []const u8, size: u64 };
    const listed = try archive.pathSet(scratch, contents.controls.hdiff_paths);
    var tally: archive.SpaceTally = .{};
    var misfits: std.ArrayList(Misfit) = .empty;
    var written: std.ArrayList(Written) = .empty;
    var patches: usize = 0;
    var full_files: usize = 0;
    for (contents.entries) |entry| {
        if (archive.isStandardControl(.hdiff, entry.path) or isNote(entry.path)) continue;
        if (archive.standardTargetPath(.hdiff, listed, entry.path)) |target| {
            const header = try patchHeader(entry);
            patches += 1;
            tally.addPatch(entry.size, header.target_size, archive.authoritativeTargetMd5(contents.package, target) != null);
            if (check_fit) {
                const found = try sizeBefore(io, game, left.*, target);
                if (found == null or found.? != header.source_size) {
                    try misfits.append(scratch, .{
                        .path = target,
                        .voice = false,
                        .expected_size = header.source_size,
                        .found_size = found,
                    });
                    // It can only be left as it is (or the update is refused), so the
                    // packages after this one see it as it was.
                    continue;
                }
            }
            try written.append(scratch, .{ .path = target, .size = header.target_size });
        } else {
            full_files += 1;
            tally.addFull(entry.size);
            try written.append(scratch, .{ .path = entry.path, .size = entry.size });
        }
    }
    if (misfits.items.len != 0) {
        // The game's lists are read only when the package lacks one of its own.
        const before: []const manifest_mod.MetadataFile = if (hasMainList(contents.manifests) and hasAudioList(contents.manifests))
            &.{}
        else
            try manifestsBefore(scratch, try lists.files(scratch), earlier);
        const voice = try voicePaths(scratch, try voiceManifests(scratch, contents.manifests, before));
        for (misfits.items) |*misfit| misfit.voice = voice.contains(misfit.path);
    }

    var absent: usize = 0;
    for (contents.controls.removals) |path| {
        if (try sizeBefore(io, game, left.*, path) == null) absent += 1;
    }
    // Deletions first, then what it writes: a path it deletes and writes keeps the new file.
    for (contents.controls.removals) |path| try left.put(scratch, path, null);
    for (written.items) |file| try left.put(scratch, file.path, file.size);

    return .{
        .path = package.path,
        .kind = package.kind,
        .size = package.size,
        .patches = patches,
        .full_files = full_files,
        .deletions = contents.controls.removals.len,
        .absent_deletions = absent,
        .source_version = if (contents.controls.source_identity) |source|
            (if (source.version.len != 0) source.version else null)
        else
            null,
        .misfits = misfits.items,
        .space_required = tally.required(),
        .manifests = contents.manifests,
    };
}

fn patchHeader(entry: Entry) !hdiff.Info {
    return hdiff.infoPrefix(entry.hdiff_prefix orelse return error.PackageDamaged) catch return error.PackageDamaged;
}

/// The size of `path` once the earlier packages are applied, or null when it's missing.
fn sizeBefore(io: std.Io, game: std.Io.Dir, left: Left, path: []const u8) !?u64 {
    if (left.get(path)) |size| return size;
    const stat = game.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => |e| return e,
    };
    return if (stat.kind == .file) stat.size else null;
}

/// The game's own file lists, read the first time a package needs them.
const GameLists = struct {
    io: std.Io,
    directory: []const u8,
    software: ?integrations.Software,
    loaded: ?[]const manifest_mod.MetadataFile = null,

    fn files(self: *GameLists, scratch: std.mem.Allocator) ![]const manifest_mod.MetadataFile {
        if (self.loaded == null) self.loaded = try gameManifests(scratch, self.io, self.directory, self.software);
        return self.loaded.?;
    }
};

/// The game's file lists once the earlier packages are applied: each list an earlier
/// package carries takes the place of the game's of the same name.
fn manifestsBefore(
    scratch: std.mem.Allocator,
    game_files: []const manifest_mod.MetadataFile,
    earlier: []const Info,
) ![]const manifest_mod.MetadataFile {
    var files: std.ArrayList(manifest_mod.MetadataFile) = .empty;
    try files.appendSlice(scratch, game_files);
    for (earlier) |info| for (info.manifests) |file| {
        for (files.items) |*have| {
            if (std.mem.eql(u8, have.path, file.path)) {
                have.* = file;
                break;
            }
        } else try files.append(scratch, file);
    };
    return files.items;
}

fn isMainList(path: []const u8) bool {
    return std.mem.eql(u8, path, "pkg_version");
}

fn hasMainList(files: []const manifest_mod.MetadataFile) bool {
    for (files) |file| if (isMainList(file.path)) return true;
    return false;
}

fn hasAudioList(files: []const manifest_mod.MetadataFile) bool {
    for (files) |file| if (pkg_version.isAudioPkgVersion(file.path)) return true;
    return false;
}

fn isBlank(bytes: []const u8) bool {
    return std.mem.trim(u8, bytes, " \t\r\n").len == 0;
}

const Target = struct { full: []const u8, from: VersionSource };

/// The version the packages lead to: from the last package that states it (`version_info`)
/// or changes it (`resources.assets`), so a later package's change beats an earlier
/// `version_info`. When none does, they leave the game (`installed`) at its own version
/// (`unchanged`); `error.PackageVersionUnknown` when that can't be read.
fn targetVersion(
    scratch: std.mem.Allocator,
    io: std.Io,
    game: std.Io.Dir,
    request: ReadRequest,
    packages: []const Package,
    contents: []const Contents,
    installed: ?integrations.Identity,
) !Target {
    var index = contents.len;
    while (index != 0) {
        index -= 1;
        setFailed(request, index);
        if (contents[index].version_info) |full| return .{ .full = full, .from = .version_info };
        if (try resourcesChange(contents[index])) |change| {
            const full = try patchedVersion(scratch, io, game, request, packages[0 .. index + 1], contents[0 .. index + 1], change.target);
            setFailed(request, index);
            return .{ .full = full orelse return error.PackageVersionUnknown, .from = .resources_assets };
        }
    }
    setFailed(request, contents.len -| 1);
    const own = if (installed) |value| value.version else "";
    if (own.len == 0) return error.PackageVersionUnknown;
    return .{ .full = own, .from = .unchanged };
}

/// How a package changes a `<Name>_Data/resources.assets`: a whole new one, or a patch.
const Change = struct {
    target: []const u8,
    entry: Entry,
    patch: ?hdiff.Info,
};

fn resourcesChange(contents: Contents) !?Change {
    for (contents.entries) |entry| {
        if (isResourcesAssets(entry.path)) return .{ .target = entry.path, .entry = entry, .patch = null };
        if (!std.mem.endsWith(u8, entry.path, ".hdiff")) continue;
        const target = entry.path[0 .. entry.path.len - ".hdiff".len];
        if (!isResourcesAssets(target)) continue;
        for (contents.controls.hdiff_paths) |listed| {
            if (std.mem.eql(u8, listed, target)) return .{ .target = target, .entry = entry, .patch = try patchHeader(entry) };
        }
    }
    return null;
}

fn isResourcesAssets(path: []const u8) bool {
    const name = "/resources.assets";
    if (!std.mem.endsWith(u8, path, "_Data" ++ name)) return false;
    return (std.mem.indexOfScalar(u8, path, '/') orelse return false) == path.len - name.len;
}

/// Applies each package's change to `target` (a `resources.assets`) in turn, starting from
/// the game's file, to copies in a work folder in the game folder, and reads the version the
/// result names. The work folder is removed again. With `check_fit` off, a patch the file
/// doesn't fit is taken as already applied.
fn patchedVersion(
    scratch: std.mem.Allocator,
    io: std.Io,
    game: std.Io.Dir,
    request: ReadRequest,
    packages: []const Package,
    contents: []const Contents,
    target: []const u8,
) !?[]const u8 {
    var workspace = try transaction.Workspace.create(scratch, io, game, &.{});
    defer archive.cleanupArchiveWorkspace(io, game, &workspace);
    // Paths in the game folder of the files made, removed before the folder.
    var made: std.ArrayList([]const u8) = .empty;
    defer for (made.items) |path| game.deleteFile(io, path) catch {};

    var current = try std.fs.path.join(scratch, &.{ request.directory, target });
    for (packages, contents, 0..) |package, content, index| {
        const change = (try resourcesChange(content)) orelse continue;
        if (!std.mem.eql(u8, change.target, target)) continue;
        setFailed(request, index);
        const name = try std.fmt.allocPrint(scratch, "{s}/resources-{d}", .{ workspace.name, index });
        const result = try std.fs.path.join(scratch, &.{ request.directory, name });
        if (change.patch) |patch| {
            // A patch fits only the exact file it was made from. While a cut-short swap is
            // finished (`check_fit` off), the game's file may already have this change: then
            // the step is skipped and the file read as it is.
            const fits = if (std.Io.Dir.cwd().statFile(io, current, .{})) |source|
                source.size == patch.source_size
            else |err| switch (err) {
                error.FileNotFound, error.NotDir => false,
                else => |e| return e,
            };
            if (!fits) {
                if (!request.check_fit) continue;
                return error.SourcePreflightFailed;
            }
            const diff_name = try std.fmt.allocPrint(scratch, "{s}.hdiff", .{name});
            const diff = try std.fs.path.join(scratch, &.{ request.directory, diff_name });
            try made.append(scratch, diff_name);
            try unpack(scratch, io, package, content, change.entry.path, diff);
            try made.append(scratch, name);
            var progress: hdiff.Progress = .{};
            hdiff.applyAt(scratch, io, current, diff, 0, change.entry.size, result, &progress) catch |err| {
                if (err != error.HDiffApplyFailed) return err;
                if (!request.check_fit) continue;
                return error.SourcePreflightFailed;
            };
        } else {
            try made.append(scratch, name);
            try unpack(scratch, io, package, content, change.entry.path, result);
        }
        current = result;
    }

    var file = std.Io.Dir.cwd().openFile(io, current, .{ .allow_directory = false }) catch |err| switch (err) {
        // Only when every step was skipped and the game has no such file.
        error.FileNotFound => return error.SourcePreflightFailed,
        else => |e| return e,
    };
    defer file.close(io);
    const version = try versions.versionFromFile(scratch, io, file) orelse return null;
    return version.full;
}

/// Unpacks the entry `name` of a package into a new file at `destination`.
fn unpack(
    scratch: std.mem.Allocator,
    io: std.Io,
    package: Package,
    contents: Contents,
    name: []const u8,
    destination: []const u8,
) !void {
    switch (package.kind) {
        .zip => {
            const entry = contents.central.?.find(name) orelse return error.PackageDamaged;
            var buffer: [64 * 1024]u8 = undefined;
            var reader = package.file.reader(io, &buffer);
            var file = try std.Io.Dir.cwd().createFile(io, destination, .{ .exclusive = true });
            defer file.close(io);
            var out_buffer: [64 * 1024]u8 = undefined;
            var writer = file.writer(io, &out_buffer);
            zip.extractEntryToWriterProgress(&reader, entry, &writer.interface, null) catch |err| return packageError(err);
            try writer.end();
        },
        .tar_zstd => {
            const stream = try tar_zstd.Stream.initBorrowed(scratch, io, package.file, 0, package.size);
            defer stream.deinit();
            while (stream.next() catch |err| return packageError(err)) |file| {
                if (file.kind != .file) continue;
                if (std.mem.eql(u8, file.name, name)) {
                    stream.extractCurrentTo(io, file, destination, null) catch |err| return packageError(err);
                    return;
                }
                stream.discardCurrent(file) catch |err| return packageError(err);
            }
            return error.PackageDamaged;
        },
    }
}

/// `summary` copied into `allocator`, away from the reading's scratch memory.
fn copySummary(allocator: std.mem.Allocator, summary: Summary) !Summary {
    const packages = try allocator.alloc(Info, summary.packages.len);
    for (summary.packages, packages) |info, *copy| {
        const misfits = try allocator.alloc(Misfit, info.misfits.len);
        for (info.misfits, misfits) |misfit, *misfit_copy| {
            misfit_copy.* = misfit;
            misfit_copy.path = try allocator.dupe(u8, misfit.path);
        }
        const manifests = try allocator.alloc(manifest_mod.MetadataFile, info.manifests.len);
        for (info.manifests, manifests) |file, *file_copy| file_copy.* = .{
            .path = try allocator.dupe(u8, file.path),
            .bytes = try allocator.dupe(u8, file.bytes),
        };
        copy.* = info;
        copy.path = try allocator.dupe(u8, info.path);
        copy.source_version = if (info.source_version) |version| try allocator.dupe(u8, version) else null;
        copy.misfits = misfits;
        copy.manifests = manifests;
    }
    return .{
        .packages = packages,
        .target_version = try allocator.dupe(u8, summary.target_version),
        .version_from = summary.version_from,
        .space_required = summary.space_required,
    };
}

const root = @import("../root.zig");
const zift_testing = root.testing;

const resources_333 = "app_version {\"DispatchVersion\":\"CNBetaWin3.3.3\"}";
const resources_334 = "app_version {\"DispatchVersion\":\"CNBetaWin3.3.4\"}";
const resources_335 = "app_version {\"DispatchVersion\":\"CNBetaWin3.3.5\"}";

// The test helpers below are pub so package.zig's tests can use them too.

pub fn testRoot(a: std.mem.Allocator, sub_path: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ ".zig-cache", "tmp", sub_path });
}

/// A `game` folder Zift recognises as Zenless Zone Zero CNBetaWin3.3.3, plus `files`.
pub fn writeGame(a: std.mem.Allocator, io: std.Io, tmp: std.Io.Dir, files: []const zift_testing.File) !void {
    try tmp.createDirPath(io, "game/ZenlessZoneZeroBeta_Data");
    try tmp.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta.exe", .data = "exe" });
    try tmp.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/resources.assets", .data = resources_333 });
    for (files) |file| {
        const path = try std.fmt.allocPrint(a, "game/{s}", .{file.path});
        if (std.fs.path.dirname(path)) |parent| try tmp.createDirPath(io, parent);
        try tmp.writeFile(io, .{ .sub_path = path, .data = file.data });
    }
}

pub fn packagePath(a: std.mem.Allocator, root_path: []const u8, name: []const u8, format: zift_testing.PackageFormat) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}{s}", .{ root_path, name, if (format == .zip) ".zip" else ".tar.zst" });
}

/// Every file and folder under `sub_path`, with each file's contents, sorted: to show nothing changed.
pub fn snapshot(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, sub_path: []const u8) ![]const u8 {
    var folder = try dir.openDir(io, sub_path, .{ .iterate = true });
    defer folder.close(io);
    var walker = try folder.walk(a);
    defer walker.deinit();
    var lines: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        try lines.append(a, if (entry.kind == .file)
            try std.fmt.allocPrint(a, "{s}={s}", .{ entry.path, try entry.dir.readFileAlloc(io, entry.basename, a, .limited(1 << 20)) })
        else
            try std.fmt.allocPrint(a, "{s}/", .{entry.path}));
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return std.mem.join(a, "\n", lines.items);
}

/// The unpacked size of the entry `name` in a package.
fn entrySize(a: std.mem.Allocator, io: std.Io, path: []const u8, format: zift_testing.PackageFormat, name: []const u8) !u64 {
    switch (format) {
        .tar_zstd => {
            const size = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
            const stream = try tar_zstd.Stream.init(a, io, path, 0, size);
            defer stream.deinit();
            while (try stream.next()) |file| {
                if (std.mem.eql(u8, file.name, name)) return file.size;
                try stream.discardCurrent(file);
            }
        },
        .zip => {
            var file = try std.Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
            defer file.close(io);
            var buffer: [64 * 1024]u8 = undefined;
            var reader = file.reader(io, &buffer);
            const central = try zip.readCentral(a, &reader);
            if (central.find(name)) |entry| return entry.zip_entry.uncompressed_size;
        },
    }
    return error.TestEntryMissing;
}

/// A pkg_version row for `path` holding `data`.
pub fn manifestRow(a: std.mem.Allocator, path: []const u8, data: []const u8) ![]u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &digest, .{});
    return std.fmt.allocPrint(a, "{{\"remoteName\": \"{s}\", \"md5\": \"{x}\", \"fileSize\": {d}}}\n", .{ path, digest, data.len });
}

/// Writes a copy of the tar.zst package at `path` to `copy_path`, without its entry `name`.
fn copyWithout(a: std.mem.Allocator, io: std.Io, root_path: []const u8, path: []const u8, name: []const u8, copy_path: []const u8) !void {
    const size = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
    const stream = try tar_zstd.Stream.init(a, io, path, 0, size);
    defer stream.deinit();
    var builder = try tar_zstd.Builder.init(a, io, root_path, copy_path, 3);
    defer builder.deinit();
    while (try stream.next()) |file| {
        const data = try stream.readCurrentAlloc(a, file, 1 << 20);
        if (std.mem.eql(u8, file.name, name)) continue;
        try builder.add(.{ .path = file.name, .size = data.len, .data = .{ .bytes = data } }, null);
    }
    try builder.finish();
}

fn expectMisfit(misfit: Misfit, path: []const u8, voice: bool, expected_size: u64, found_size: ?u64) !void {
    try std.testing.expectEqualStrings(path, misfit.path);
    try std.testing.expectEqual(voice, misfit.voice);
    try std.testing.expectEqual(expected_size, misfit.expected_size);
    try std.testing.expectEqual(found_size, misfit.found_size);
}

/// Reading `paths` fails with `expected`, naming the package at `index`.
fn expectRefused(a: std.mem.Allocator, io: std.Io, paths: []const []const u8, game: []const u8, expected: anyerror, index: usize) !void {
    var failed: usize = 99;
    var output: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(expected, root.readPackages(a, io, .{ .paths = paths, .directory = game, .failed = &failed, .out = &output.writer }));
    try std.testing.expectEqual(index, failed);
}

test "readPackages describes ZIP and tar.zst packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try testRoot(a, &tmp.sub_path);
        try writeGame(a, io, tmp.dir, &.{
            .{ .path = "old.txt", .data = "remove me" },
            .{ .path = "a", .data = "abcd" },
            .{ .path = "same", .data = "kept" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try packagePath(a, root_path, "package", format);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .patches = &.{.{ .path = "a", .old = "abcd", .new = "abXd" }},
            .files = &.{.{ .path = "dir/new.txt", .data = "new" }},
            .deletions = &.{ "old.txt", "never-there.txt" },
            .unchanged = &.{.{ .path = "same", .data = "kept" }},
            .version_info = "CNBetaWin3.3.4",
        });
        const before = try snapshot(a, io, tmp.dir, "game");

        var output: std.Io.Writer.Allocating = .init(a);
        const summary = try root.readPackages(a, io, .{ .paths = &.{package_path}, .directory = game, .out = &output.writer });
        try std.testing.expectEqual(@as(usize, 1), summary.packages.len);
        const info = summary.packages[0];
        try std.testing.expectEqualStrings(package_path, info.path);
        try std.testing.expectEqual(@as(Kind, if (format == .zip) .zip else .tar_zstd), info.kind);
        try std.testing.expectEqual((try std.Io.Dir.cwd().statFile(io, package_path, .{})).size, info.size);
        try std.testing.expectEqual(@as(usize, 1), info.patches);
        // pkg_version, version_info and dir/new.txt; not the patch, the two lists or README.txt.
        try std.testing.expectEqual(@as(usize, 3), info.full_files);
        try std.testing.expectEqual(@as(usize, 2), info.deletions);
        try std.testing.expectEqual(@as(usize, 1), info.absent_deletions);
        try std.testing.expect(info.source_version == null);
        try std.testing.expectEqual(@as(usize, 0), info.misfits.len);
        try std.testing.expectEqualStrings("CNBetaWin3.3.4", summary.target_version);
        try std.testing.expectEqual(VersionSource.version_info, summary.version_from);

        var tally: archive.SpaceTally = .{};
        tally.addPatch(try entrySize(a, io, package_path, format, "a.hdiff"), "abXd".len, true);
        tally.addFull(try entrySize(a, io, package_path, format, "pkg_version"));
        tally.addFull("CNBetaWin3.3.4".len);
        tally.addFull("new".len);
        try std.testing.expectEqual(tally.required(), info.space_required);
        try std.testing.expectEqual(tally.required(), summary.space_required);
        try std.testing.expect(std.mem.indexOf(u8, output.written(), "Reading") != null);

        // Nothing in the game changed, and no work folder is left.
        try std.testing.expectEqualStrings(before, try snapshot(a, io, tmp.dir, "game"));
    }
}

test "readPackages reads the version from a patched resources.assets when there's no version_info" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try testRoot(a, &tmp.sub_path);
        try writeGame(a, io, tmp.dir, &.{});
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try packagePath(a, root_path, "package", format);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .patches = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .old = resources_333, .new = resources_334 }},
        });
        const before = try snapshot(a, io, tmp.dir, "game");

        var output: std.Io.Writer.Allocating = .init(a);
        const summary = try root.readPackages(a, io, .{ .paths = &.{package_path}, .directory = game, .out = &output.writer });
        try std.testing.expectEqualStrings("CNBetaWin3.3.4", summary.target_version);
        try std.testing.expectEqual(VersionSource.resources_assets, summary.version_from);
        // The game's own resources.assets is untouched, and the work folder is gone.
        try std.testing.expectEqualStrings(before, try snapshot(a, io, tmp.dir, "game"));
    }
}

test "readPackages refuses packages it can't use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try testRoot(a, &tmp.sub_path);
    try writeGame(a, io, tmp.dir, &.{});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });

    const good = try packagePath(a, root_path, "good", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, good, .{ .files = &.{.{ .path = "new.txt", .data = "new" }}, .version_info = "CNBetaWin3.3.4" });

    // A ZIP without hdifffiles.txt, such as a full game.
    const full_game = try packagePath(a, root_path, "full-game", .zip);
    try zift_testing.writeZip(a, io, full_game, &.{.{ .path = "ZenlessZoneZeroBeta.exe", .data = "exe" }});
    try expectRefused(a, io, &.{full_game}, game, error.NotAnUpdatePackage, 0);

    // A download cut short, after a package that's fine.
    const whole = try tmp.dir.readFileAlloc(io, "good.tar.zst", a, .limited(1 << 20));
    try tmp.dir.writeFile(io, .{ .sub_path = "cut.tar.zst", .data = whole[0 .. whole.len / 2] });
    const cut = try packagePath(a, root_path, "cut", .tar_zstd);
    try expectRefused(a, io, &.{ good, cut }, game, error.PackageDamaged, 1);

    // hdifffiles.txt names a patch the package doesn't have.
    const unlisted = try packagePath(a, root_path, "unlisted", .zip);
    {
        const list = "{\"remoteName\": \"b\"}";
        var builder = try @import("../archive/writer.zig").Builder.init(a, io, root_path, unlisted, .zip_deflate, .{});
        defer builder.deinit();
        try builder.add(.{ .path = "deletefiles.txt", .size = 0, .data = .{ .bytes = "" } }, null);
        try builder.add(.{ .path = "hdifffiles.txt", .size = list.len, .data = .{ .bytes = list } }, null);
        try builder.add(.{ .path = "version_info", .size = 14, .data = .{ .bytes = "CNBetaWin3.3.4" } }, null);
        try builder.finish();
    }
    try expectRefused(a, io, &.{unlisted}, game, error.PackageDamaged, 0);

    // Damage in a file no list names is found too: every ZIP entry's CRC-32 is checked.
    const payload = "a full file nothing else reads";
    {
        var builder = try @import("../archive/writer.zig").Builder.init(a, io, root_path, try packagePath(a, root_path, "stored", .zip), .zip_store, .{});
        defer builder.deinit();
        try builder.add(.{ .path = "deletefiles.txt", .size = 0, .data = .{ .bytes = "" } }, null);
        try builder.add(.{ .path = "hdifffiles.txt", .size = 0, .data = .{ .bytes = "" } }, null);
        try builder.add(.{ .path = "version_info", .size = 14, .data = .{ .bytes = "CNBetaWin3.3.4" } }, null);
        try builder.add(.{ .path = "big.bin", .size = payload.len, .data = .{ .bytes = payload } }, null);
        try builder.finish();
    }
    const stored = try tmp.dir.readFileAlloc(io, "stored.zip", a, .limited(1 << 20));
    var output: std.Io.Writer.Allocating = .init(a);
    _ = try root.readPackages(a, io, .{ .paths = &.{try packagePath(a, root_path, "stored", .zip)}, .directory = game, .out = &output.writer });
    stored[std.mem.indexOf(u8, stored, payload).?] ^= 0xff;
    try tmp.dir.writeFile(io, .{ .sub_path = "flipped.zip", .data = stored });
    try expectRefused(a, io, &.{try packagePath(a, root_path, "flipped", .zip)}, game, error.PackageDamaged, 0);

    // The same package twice.
    try expectRefused(a, io, &.{ good, good }, game, error.SamePackageTwice, 1);
}

test "readPackages leaves the game at its own version when no package states or changes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try testRoot(a, &tmp.sub_path);
        try writeGame(a, io, tmp.dir, &.{.{ .path = voice_path, .data = "old voice" }});
        try tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/resources.assets", .data = resources_334 });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        // A voice pack: no version_info, and resources.assets isn't touched.
        const voice = try packagePath(a, root_path, "voice", format);
        try zift_testing.writeHdiffPackage(a, io, voice, .{
            .format = format,
            .patches = &.{.{ .path = voice_path, .old = "old voice", .new = "new voice" }},
            .voice = &.{voice_path},
        });

        var output: std.Io.Writer.Allocating = .init(a);
        const summary = try root.readPackages(a, io, .{ .paths = &.{voice}, .directory = game, .out = &output.writer });
        try std.testing.expectEqualStrings("CNBetaWin3.3.4", summary.target_version);
        try std.testing.expectEqual(VersionSource.unchanged, summary.version_from);
        try std.testing.expectEqual(@as(usize, 0), summary.packages[0].misfits.len);

        // After a package that states the version, the voice pack leaves that one.
        const update = try packagePath(a, root_path, "update", format);
        try zift_testing.writeHdiffPackage(a, io, update, .{ .format = format, .files = &.{.{ .path = "new.txt", .data = "new" }}, .version_info = "CNBetaWin3.3.5" });
        const both = try root.readPackages(a, io, .{ .paths = &.{ update, voice }, .directory = game, .out = &output.writer });
        try std.testing.expectEqualStrings("CNBetaWin3.3.5", both.target_version);
        try std.testing.expectEqual(VersionSource.version_info, both.version_from);

        // A game whose own version can't be read either: nothing says which version it is.
        try tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/resources.assets", .data = "no version here" });
        try expectRefused(a, io, &.{voice}, game, error.PackageVersionUnknown, 0);
    }
}

const voice_path = "Audio/Full/Cn/voice.pck";

test "readPackages finds game and voice files that don't fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try testRoot(a, &tmp.sub_path);
        try writeGame(a, io, tmp.dir, &.{
            .{ .path = "game.dll", .data = "12345" },
            .{ .path = "odd.bin", .data = "oddity" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try packagePath(a, root_path, "package", format);
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .patches = &.{
                .{ .path = "game.dll", .old = "1234", .new = "12345678" },
                .{ .path = "Audio/Full/Cn/voice.pck", .old = "voice", .new = "voice, newer" },
                .{ .path = "odd.bin", .old = "odd", .new = "odder" },
            },
            .voice = &.{"Audio/Full/Cn/voice.pck"},
            // odd.bin is in neither list.
            .pkg_version = try manifestRow(a, "game.dll", "12345678"),
            .version_info = "CNBetaWin3.3.4",
        });

        var output: std.Io.Writer.Allocating = .init(a);
        const summary = try root.readPackages(a, io, .{ .paths = &.{package_path}, .directory = game, .out = &output.writer });
        const misfits = summary.packages[0].misfits;
        try std.testing.expectEqual(@as(usize, 3), misfits.len);
        try expectMisfit(misfits[0], "game.dll", false, 4, 5);
        try expectMisfit(misfits[1], "Audio/Full/Cn/voice.pck", true, 5, null);
        try expectMisfit(misfits[2], "odd.bin", false, 3, 6);

        const unchecked = try root.readPackages(a, io, .{ .paths = &.{package_path}, .directory = game, .check_fit = false, .out = &output.writer });
        try std.testing.expectEqual(@as(usize, 0), unchecked.packages[0].misfits.len);
    }
}

test "readPackages checks a later package against the earlier one's results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try testRoot(a, &tmp.sub_path);
    try writeGame(a, io, tmp.dir, &.{
        .{ .path = "a", .data = "abcd" },
        .{ .path = "b", .data = "bbbb" },
        .{ .path = "d", .data = "dddddd" },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const first = try packagePath(a, root_path, "first", .zip);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .format = .zip,
        .patches = &.{
            .{ .path = "a", .old = "abcd", .new = "abXd" },
            // Doesn't fit, so it can only stay as it is.
            .{ .path = "d", .old = "dd", .new = "ddd" },
        },
        .files = &.{.{ .path = "c", .data = "new c" }},
        .deletions = &.{"b"},
        .version_info = "CNBetaWin3.3.4",
    });
    const second = try packagePath(a, root_path, "second", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .patches = &.{
            .{ .path = "a", .old = "abXd", .new = "abXY" },
            .{ .path = "b", .old = "bbbb", .new = "bbbbb" },
            // c isn't in the game: only the first package writes it.
            .{ .path = "c", .old = "new c", .new = "newer c" },
            .{ .path = "d", .old = "dddddd", .new = "dddddd!" },
        },
        .version_info = "CNBetaWin3.3.5",
    });

    var output: std.Io.Writer.Allocating = .init(a);
    const summary = try root.readPackages(a, io, .{ .paths = &.{ first, second }, .directory = game, .out = &output.writer });
    try std.testing.expectEqual(@as(usize, 2), summary.packages.len);
    try std.testing.expectEqual(@as(usize, 1), summary.packages[0].misfits.len);
    try expectMisfit(summary.packages[0].misfits[0], "d", false, 2, 6);
    // The first package deletes b, so it's missing for the second; d is still the game's.
    const misfits = summary.packages[1].misfits;
    try std.testing.expectEqual(@as(usize, 1), misfits.len);
    try expectMisfit(misfits[0], "b", false, 4, null);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", summary.target_version);
    try std.testing.expectEqual(
        @max(summary.packages[0].space_required, summary.packages[1].space_required),
        summary.space_required,
    );
}

test "package lists with CRLF ends, blank lines and no final newline are read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]zift_testing.PackageFormat{ .zip, .tar_zstd }) |format| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root_path = try testRoot(a, &tmp.sub_path);
        try writeGame(a, io, tmp.dir, &.{
            .{ .path = "a", .data = "abcd" },
            .{ .path = "c", .data = "cccc" },
            .{ .path = "x.txt", .data = "x" },
            .{ .path = "y.txt", .data = "y" },
        });
        const game = try std.fs.path.join(a, &.{ root_path, "game" });
        const package_path = try packagePath(a, root_path, "package", format);
        // hdifffiles.txt is written with no final newline, as the real package's is.
        try zift_testing.writeHdiffPackage(a, io, package_path, .{
            .format = format,
            .patches = &.{
                .{ .path = "a", .old = "abcd", .new = "abXd" },
                .{ .path = "c", .old = "cccc", .new = "ccXc" },
            },
            .deletefiles = "x.txt\r\n\r\ny.txt\r\n",
            .version_info = "CNBetaWin3.3.4",
        });

        var output: std.Io.Writer.Allocating = .init(a);
        const summary = try root.readPackages(a, io, .{ .paths = &.{package_path}, .directory = game, .out = &output.writer });
        const info = summary.packages[0];
        try std.testing.expectEqual(@as(usize, 2), info.deletions);
        // Both are found in the game: their names were read without the \r.
        try std.testing.expectEqual(@as(usize, 0), info.absent_deletions);
        try std.testing.expectEqual(@as(usize, 2), info.patches);
        try std.testing.expectEqual(@as(usize, 0), info.misfits.len);
    }
}

test "updateFileKind tells a .ziff from an archive" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try testRoot(a, &tmp.sub_path);

    const ziff_path = try std.fs.path.join(a, &.{ root_path, "update.ziff" });
    try zift_testing.writeZiff(a, io, ziff_path, .{
        .source_version = "CNBetaWin3.3.3",
        .target_version = "CNBetaWin3.3.4",
        .files = &.{.{ .path = "a", .data = "abXd" }},
    });
    try std.testing.expectEqual(root.UpdateFileKind.ziff, try root.updateFileKind(io, ziff_path));

    const zip_path = try packagePath(a, root_path, "package", .zip);
    try zift_testing.writeZip(a, io, zip_path, &.{.{ .path = "a", .data = "abXd" }});
    try std.testing.expectEqual(root.UpdateFileKind.archive, try root.updateFileKind(io, zip_path));

    const tar_path = try packagePath(a, root_path, "package", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, tar_path, .{ .files = &.{.{ .path = "a", .data = "abXd" }} });
    try std.testing.expectEqual(root.UpdateFileKind.archive, try root.updateFileKind(io, tar_path));

    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not an update" });
    try std.testing.expectError(error.NotAnUpdateFile, root.updateFileKind(io, try std.fs.path.join(a, &.{ root_path, "notes.txt" })));
    try tmp.dir.writeFile(io, .{ .sub_path = "tiny.bin", .data = "PK" });
    try std.testing.expectError(error.NotAnUpdateFile, root.updateFileKind(io, try std.fs.path.join(a, &.{ root_path, "tiny.bin" })));
}

test "readPackages reads the version of a half-swapped game when not checking fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try testRoot(a, &tmp.sub_path);
    // The cut-short swap already put the new resources.assets in place; it's another size.
    const new_resources = resources_334 ++ " (new)";
    try writeGame(a, io, tmp.dir, &.{});
    try tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/resources.assets", .data = new_resources });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try packagePath(a, root_path, "package", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .old = resources_333, .new = new_resources }},
    });
    const before = try snapshot(a, io, tmp.dir, "game");

    var output: std.Io.Writer.Allocating = .init(a);
    const summary = try root.readPackages(a, io, .{ .paths = &.{package_path}, .directory = game, .check_fit = false, .out = &output.writer });
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", summary.target_version);
    try std.testing.expectEqual(VersionSource.resources_assets, summary.version_from);
    try std.testing.expectEqualStrings(before, try snapshot(a, io, tmp.dir, "game"));

    // Checking fit, the same game is refused: the patch doesn't fit its resources.assets.
    try expectRefused(a, io, &.{package_path}, game, error.SourcePreflightFailed, 0);
    try std.testing.expectEqualStrings(before, try snapshot(a, io, tmp.dir, "game"));
}

test "readPackages takes the version from a later package's resources.assets over an earlier version_info" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try testRoot(a, &tmp.sub_path);
    try writeGame(a, io, tmp.dir, &.{});
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const first = try packagePath(a, root_path, "first", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, first, .{
        .files = &.{.{ .path = "new.txt", .data = "new" }},
        .version_info = "CNBetaWin3.3.4",
    });
    const second = try packagePath(a, root_path, "second", .zip);
    try zift_testing.writeHdiffPackage(a, io, second, .{
        .format = .zip,
        .patches = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .old = resources_333, .new = resources_335 }},
    });

    var output: std.Io.Writer.Allocating = .init(a);
    const summary = try root.readPackages(a, io, .{ .paths = &.{ first, second }, .directory = game, .out = &output.writer });
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", summary.target_version);
    try std.testing.expectEqual(VersionSource.resources_assets, summary.version_from);
}

test "readPackages classes voice files by the game's audio list when the package has none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try testRoot(a, &tmp.sub_path);
    try writeGame(a, io, tmp.dir, &.{
        .{ .path = "game.dll", .data = "12345" },
        .{ .path = "pkg_version", .data = try manifestRow(a, "game.dll", "12345") },
        .{ .path = "Audio_Chinese_pkg_version", .data = try manifestRow(a, "Audio/Full/Cn/voice.pck", "old voice") },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const package_path = try packagePath(a, root_path, "package", .tar_zstd);
    // The package has a pkg_version, without the voice file, and no audio list.
    try zift_testing.writeHdiffPackage(a, io, package_path, .{
        .patches = &.{.{ .path = "Audio/Full/Cn/voice.pck", .old = "voice", .new = "voice, newer" }},
        .pkg_version = try manifestRow(a, "game.dll", "12345678"),
        .version_info = "CNBetaWin3.3.4",
    });

    var output: std.Io.Writer.Allocating = .init(a);
    const summary = try root.readPackages(a, io, .{ .paths = &.{package_path}, .directory = game, .out = &output.writer });
    const misfits = summary.packages[0].misfits;
    try std.testing.expectEqual(@as(usize, 1), misfits.len);
    try expectMisfit(misfits[0], "Audio/Full/Cn/voice.pck", true, 5, null);
}

test "readPackages classes voice files by the game's lists when the package has no manifests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_path = try testRoot(a, &tmp.sub_path);
    try writeGame(a, io, tmp.dir, &.{
        .{ .path = "game.dll", .data = "12345" },
        .{ .path = "pkg_version", .data = try manifestRow(a, "game.dll", "12345") },
        .{ .path = "Audio_Chinese_pkg_version", .data = try manifestRow(a, "Audio/Full/Cn/voice.pck", "old voice") },
    });
    const game = try std.fs.path.join(a, &.{ root_path, "game" });
    const with_lists = try packagePath(a, root_path, "with-lists", .tar_zstd);
    try zift_testing.writeHdiffPackage(a, io, with_lists, .{
        .patches = &.{
            .{ .path = "game.dll", .old = "1234", .new = "12345678" },
            .{ .path = "Audio/Full/Cn/voice.pck", .old = "voice", .new = "voice, newer" },
        },
        .version_info = "CNBetaWin3.3.4",
    });
    const package_path = try packagePath(a, root_path, "package", .tar_zstd);
    try copyWithout(a, io, root_path, with_lists, "pkg_version", package_path);

    var output: std.Io.Writer.Allocating = .init(a);
    const summary = try root.readPackages(a, io, .{ .paths = &.{package_path}, .directory = game, .out = &output.writer });
    const misfits = summary.packages[0].misfits;
    try std.testing.expectEqual(@as(usize, 2), misfits.len);
    try expectMisfit(misfits[0], "game.dll", false, 4, 5);
    try expectMisfit(misfits[1], "Audio/Full/Cn/voice.pck", true, 5, null);

    // A game file list that can't be read is an error, not "no voice files".
    try tmp.dir.writeFile(io, .{ .sub_path = "game/pkg_version", .data = "not a file list\n" });
    try std.testing.expectError(error.InvalidExpectedState, root.readPackages(a, io, .{ .paths = &.{package_path}, .directory = game, .out = &output.writer }));
}
