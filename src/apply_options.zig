//! The options shown before an update, written once for every front end.

const std = @import("std");
const ToggleItem = @import("prompter.zig").ToggleItem;

pub const ApplyOptions = struct {
    /// Copy the directory here before updating. Null means no backup.
    backup_dir: ?[]const u8 = null,
    verify: bool = false,
    force: bool = false,
};

pub const Key = enum { backup, verify, force };

pub const Definition = struct {
    key: Key,
    label: []const u8,
    flag: []const u8,
    description: []const u8,
    default: bool,
};

pub const definitions = [_]Definition{
    .{ .key = .backup, .label = "Back up", .flag = "--backup <folder>", .description = "Copy the whole game folder to a folder you choose before updating.", .default = false },
    .{ .key = .verify, .label = "Verify", .flag = "-v", .description = "Check every file's hash after updating. Takes longer.", .default = true },
    .{ .key = .force, .label = "Force", .flag = "-f", .description = "Continue past version mismatches or low disk space. Can break the game.", .default = false },
};

pub fn definition(key: Key) Definition {
    for (definitions) |item| if (item.key == key) return item;
    unreachable;
}

/// What `-a` accepts. Back up needs a folder, so it's never on by default.
pub fn defaults() ApplyOptions {
    return .{ .verify = definition(.verify).default, .force = definition(.force).default };
}

/// Menu items in definition order. `keys` receives the matching key for each item.
pub fn menuItems(items: *[definitions.len]ToggleItem, keys: *[definitions.len]Key, include_backup: bool) []ToggleItem {
    var count: usize = 0;
    for (definitions) |item| {
        if (item.key == .backup and !include_backup) continue;
        items[count] = .{ .label = item.label, .description = item.description, .checked = item.default };
        keys[count] = item.key;
        count += 1;
    }
    return items[0..count];
}

pub const Picked = struct { backup: bool, verify: bool, force: bool };

pub fn picked(items: []const ToggleItem, keys: []const Key) Picked {
    var result: Picked = .{ .backup = false, .verify = false, .force = false };
    for (items, keys[0..items.len]) |item, key| switch (key) {
        .backup => result.backup = item.checked,
        .verify => result.verify = item.checked,
        .force => result.force = item.checked,
    };
    return result;
}

test "apply option definitions describe every option once, with Back up off by default" {
    try std.testing.expectEqual(@as(usize, 3), definitions.len);
    try std.testing.expectEqualStrings("Back up", definitions[0].label);
    try std.testing.expectEqualStrings("Copy the whole game folder to a folder you choose before updating.", definition(.backup).description);
    try std.testing.expectEqualStrings("Check every file's hash after updating. Takes longer.", definition(.verify).description);
    try std.testing.expectEqualStrings("Continue past version mismatches or low disk space. Can break the game.", definition(.force).description);
    try std.testing.expect(!definition(.backup).default);
    try std.testing.expect(definition(.verify).default);
    try std.testing.expect(!definition(.force).default);
    const d = defaults();
    try std.testing.expect(d.backup_dir == null and d.verify and !d.force);
}

test "menu items follow the definitions and can leave out Back up" {
    var items: [definitions.len]ToggleItem = undefined;
    var keys: [definitions.len]Key = undefined;
    const all = menuItems(&items, &keys, true);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("Verify", all[1].label);
    try std.testing.expect(all[1].checked);

    const without = menuItems(&items, &keys, false);
    try std.testing.expectEqual(@as(usize, 2), without.len);
    try std.testing.expectEqual(Key.verify, keys[0]);
    without[0].checked = false;
    without[1].checked = true;
    const result = picked(without, &keys);
    try std.testing.expect(!result.backup and !result.verify and result.force);
}
