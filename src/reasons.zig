//! Plain-language reasons for errors, so people never see raw error names.

const std = @import("std");

/// What went wrong, in plain words, or null when `err` has no wording yet.
pub fn text(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.FileNotFound => "A file or folder it needs is missing. Check the path, and that the drive is connected.",
        error.AccessDenied, error.PermissionDenied => "Windows denied access. Close the game and any program using these files, then try again.",
        error.FileBusy, error.DeviceBusy, error.FileLocksUnsupported => "A file is in use by another program. Close the game and any program using these files, then try again.",
        error.NoSpaceLeft => "The drive is full. Free up some space and try again.",
        error.ReadOnlyFileSystem => "The drive is read-only. Use a folder on a drive you can write to.",
        error.NotDir, error.IsDir, error.PathAncestorNotDirectory => "A file is where a folder should be, or a folder is where a file should be.",
        error.NameTooLong, error.BadPathName, error.InvalidUtf8, error.InvalidWtf8 => "A path is too long, or has characters Windows doesn't allow.",
        error.SymLinkLoop, error.UnsafePathAncestor => "A folder link (junction or symbolic link) is in the way. Use a normal folder.",
        error.NoDevice, error.NetworkNotFound => "The drive isn't available. Check that it's connected.",
        error.InputOutput => "The drive reported a read or write error. Check the drive and try again.",
        error.AntivirusInterference => "Antivirus software blocked a file. Add an exclusion for this folder and try again.",
        error.PathAlreadyExists => "Something with that name is already there.",
        error.DirNotEmpty => "The folder isn't empty.",
        error.OutOfMemory, error.SystemResources => "Windows ran out of memory. Close other programs and try again.",
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => "Too many files are open. Close other programs and try again.",
        error.Interrupted, error.Canceled => "Stopped by Ctrl+C.",
        error.NotAZiff, error.InvalidMagic => "This file isn't a .ziff update.",
        error.UnfinishedZiff, error.TruncatedZiff, error.UnexpectedEof, error.EndOfStream => "The file is incomplete. Download or copy it again.",
        error.UnsupportedSchema, error.UnsupportedRequiredFeature, error.UnsupportedContainerFlags, error.HeaderTooLarge => "This file was made by a newer version of Zift. Update and try again.",
        error.DigestMismatch,
        error.SizeMismatch,
        error.ZipCrcMismatch,
        error.ZipDecompressTruncated,
        error.ZipCompressedSizeMismatch,
        error.ZipUncompressedSizeMismatch,
        error.ZipBadCentralSig,
        error.ZipBadFileOffset,
        error.ZipNoEndRecord,
        error.ZstdChecksumMismatch,
        error.ZstdDecompressFailed,
        error.InvalidZstdStream,
        => "The file is damaged. Download or copy it again.",
        error.UnsafePath, error.UnsafeLogicalPath, error.DuplicateZipPath, error.DuplicateTarPath, error.PathTooLongForZip => "The archive has unsafe or repeated file names, so it can't be used.",
        error.UnsupportedCompressionMethod => "The archive uses a kind of compression Zift can't read. Repack it as an ordinary .zip or .tar.zst.",
        error.UnsupportedArchive => "This file isn't a .zip or .tar.zst archive.",
        error.UnsupportedArchiveEntry => "The archive contains links or special files, which Zift doesn't unpack.",
        error.DestinationNotEmpty => "The folder to unpack into must be new or empty.",
        error.SourcePreflightFailed => "The game folder doesn't match the version this update is for.",
        error.InsufficientApplySpace => "There isn't enough free space on the game's drive for this update.",
        error.InstallChangedDuringConfirmation, error.FileChangedDuringClean, error.ContainerChangedDuringClassification => "Files changed while Zift was working. Close the game and any program using the folder, then try again.",
        error.OnlyZiffSupported => "Only .ziff updates can be applied here.",
        error.NotAnUpdatePackage => "It isn't an update package: it has no hdifffiles.txt.",
        error.PackageDamaged => "The update package is damaged or incomplete. Download it again.",
        error.PackageVersionUnknown => "The update package doesn't say which game version it leads to, and the game's own version can't be read.",
        error.SamePackageTwice => "The same update package was given twice.",
        error.NotAnUpdateFile => "It isn't an update file (.ziff, .zip or .tar.zst).",
        error.RollbackConflict => "The update failed part-way, and the old files couldn't all be put back, so some files are new and some aren't.",
        error.PublicationOutcomeUnknown => "Windows couldn't confirm whether a file was replaced. Check the files before trying again.",
        error.InvalidPackageMarker =>"The game folder's record of an update in progress (.zift-package-update) is damaged or from a newer Zift, so the update can't be finished. Check the game files, and install the game again if they're wrong.",
        else => null,
    };
}

pub const unexpected = "Something unexpected went wrong.";

/// Writes `Reason: <plain words>` and a newline. An error with no wording yet gets
/// a second line with its code, for bug reports.
pub fn writeField(w: *std.Io.Writer, err: anyerror) !void {
    try w.writeAll("Reason: ");
    if (text(err)) |words| {
        try w.writeAll(words);
        try w.writeByte('\n');
        return;
    }
    try w.print("{s}\n        If it keeps happening, report it with this code: {s}\n", .{ unexpected, @errorName(err) });
}

/// One-line form for messages that already name a file: the plain words, or
/// "Something unexpected went wrong (code: <name>)." No newline.
pub fn writeInline(w: *std.Io.Writer, err: anyerror) !void {
    if (text(err)) |words| return w.writeAll(words);
    try w.print("Something unexpected went wrong (code: {s}).", .{@errorName(err)});
}

test "known errors get plain words and unknown ones a code for bug reports" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeField(&output.writer, error.AccessDenied);
    try std.testing.expectEqualStrings("Reason: Windows denied access. Close the game and any program using these files, then try again.\n", output.written());

    output.clearRetainingCapacity();
    try writeField(&output.writer, error.SomethingNobodyWorded);
    try std.testing.expectEqualStrings(
        "Reason: Something unexpected went wrong.\n" ++
            "        If it keeps happening, report it with this code: SomethingNobodyWorded\n",
        output.written(),
    );

    output.clearRetainingCapacity();
    try writeInline(&output.writer, error.SomethingNobodyWorded);
    try std.testing.expectEqualStrings("Something unexpected went wrong (code: SomethingNobodyWorded).", output.written());
    try std.testing.expect(text(error.NoSpaceLeft) != null);
    try std.testing.expect(text(error.SomethingNobodyWorded) == null);
    for ([_]anyerror{ error.NotAnUpdatePackage, error.PackageDamaged, error.PackageVersionUnknown, error.SamePackageTwice, error.NotAnUpdateFile, error.InvalidPackageMarker, error.RollbackConflict, error.PublicationOutcomeUnknown }) |package_error| {
        try std.testing.expect(text(package_error) != null);
    }
}
