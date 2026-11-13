//! Questions an operation may ask, answered by whichever front end runs it:
//! Zift's terminal, ZZZPSTools' CLI, or a GUI.

const std = @import("std");

pub const ToggleItem = struct {
    label: []const u8,
    description: []const u8,
    checked: bool,
};

pub const PathKind = enum { file, folder };

pub const PathHint = struct {
    kind: PathKind,
    /// For a file: the endings that fit, lowercase with the dot (".ziff", ".tar.zst"). Empty: any.
    types: []const []const u8 = &.{},
};

pub const Prompter = struct {
    context: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        yesNo: *const fn (context: ?*anyopaque, label: []const u8, default: bool) anyerror!bool,
        choose: *const fn (context: ?*anyopaque, label: []const u8, choices: []const []const u8, default: usize) anyerror!usize,
        text: *const fn (context: ?*anyopaque, label: []const u8, default: ?[]const u8) anyerror![]const u8,
        toggles: *const fn (context: ?*anyopaque, title: []const u8, items: []ToggleItem) anyerror!void,
        /// A text question whose answer is a path. Null: asked as `text`.
        path: ?*const fn (context: ?*anyopaque, label: []const u8, default: ?[]const u8, hint: PathHint) anyerror![]const u8 = null,
    };

    pub fn yesNo(self: Prompter, label: []const u8, default: bool) !bool {
        return self.vtable.yesNo(self.context, label, default);
    }

    /// Returns the index of the picked choice.
    pub fn choose(self: Prompter, label: []const u8, choices: []const []const u8, default: usize) !usize {
        std.debug.assert(default < choices.len);
        return self.vtable.choose(self.context, label, choices, default);
    }

    /// The answer lives as long as the front end's allocator.
    pub fn text(self: Prompter, label: []const u8, default: ?[]const u8) ![]const u8 {
        return self.vtable.text(self.context, label, default);
    }

    /// A text question whose answer is a path. A front end without `path` asks it as `text`.
    pub fn path(self: Prompter, label: []const u8, default: ?[]const u8, hint: PathHint) ![]const u8 {
        const ask = self.vtable.path orelse return self.vtable.text(self.context, label, default);
        return ask(self.context, label, default, hint);
    }

    /// Lets the user tick and untick `items` in place, then returns.
    pub fn toggles(self: Prompter, title: []const u8, items: []ToggleItem) !void {
        return self.vtable.toggles(self.context, title, items);
    }
};

/// Zift's final "Continue?" question: a blank line, then ask unless `assume_yes`.
pub fn confirm(p: Prompter, out: *std.Io.Writer, assume_yes: bool) !bool {
    try out.writeByte('\n');
    if (assume_yes) return true;
    return p.yesNo("Continue?", false);
}

/// Test helper: answers prompts from a fixed script, in order.
pub const Scripted = struct {
    answers: []const Answer,
    index: usize = 0,

    pub const Answer = union(enum) {
        yes_no: bool,
        choose: usize,
        text: []const u8,
        /// Final checked state for each item, in order.
        toggles: []const bool,
    };

    pub fn prompter(self: *Scripted) Prompter {
        return .{ .context = self, .vtable = &vtable };
    }

    pub fn finished(self: Scripted) bool {
        return self.index == self.answers.len;
    }

    const vtable: Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = text, .toggles = toggles };

    fn next(context: ?*anyopaque, comptime tag: std.meta.Tag(Answer)) !@FieldType(Answer, @tagName(tag)) {
        const self: *Scripted = @ptrCast(@alignCast(context.?));
        if (self.index >= self.answers.len) return error.UnexpectedPrompt;
        const answer = self.answers[self.index];
        if (answer != tag) return error.UnexpectedPrompt;
        self.index += 1;
        return @field(answer, @tagName(tag));
    }

    fn yesNo(context: ?*anyopaque, _: []const u8, _: bool) anyerror!bool {
        return next(context, .yes_no);
    }

    fn choose(context: ?*anyopaque, _: []const u8, choices: []const []const u8, _: usize) anyerror!usize {
        const index = try next(context, .choose);
        if (index >= choices.len) return error.UnexpectedPrompt;
        return index;
    }

    fn text(context: ?*anyopaque, _: []const u8, _: ?[]const u8) anyerror![]const u8 {
        return next(context, .text);
    }

    fn toggles(context: ?*anyopaque, _: []const u8, items: []ToggleItem) anyerror!void {
        const states = try next(context, .toggles);
        if (states.len != items.len) return error.UnexpectedPrompt;
        for (items, states) |*item, state| item.checked = state;
    }
};

test "scripted prompter answers in order and rejects unexpected prompts" {
    var script: Scripted = .{ .answers = &.{
        .{ .yes_no = true },
        .{ .choose = 1 },
        .{ .text = "D:\\Backup" },
        .{ .toggles = &.{ false, true } },
    } };
    const p = script.prompter();
    try std.testing.expect(try p.yesNo("Continue?", false));
    try std.testing.expectEqual(@as(usize, 1), try p.choose("Pick", &.{ "a", "b" }, 0));
    try std.testing.expectEqualStrings("D:\\Backup", try p.text("Folder", null));
    var items = [_]ToggleItem{
        .{ .label = "A", .description = "a", .checked = true },
        .{ .label = "B", .description = "b", .checked = false },
    };
    try p.toggles("Title", &items);
    try std.testing.expect(!items[0].checked and items[1].checked);
    try std.testing.expect(script.finished());
    try std.testing.expectError(error.UnexpectedPrompt, p.yesNo("Again?", false));

    var wrong: Scripted = .{ .answers = &.{.{ .text = "x" }} };
    try std.testing.expectError(error.UnexpectedPrompt, wrong.prompter().yesNo("Continue?", false));
}

test "confirm skips the question when assume_yes is set" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var none: Scripted = .{ .answers = &.{} };
    try std.testing.expect(try confirm(none.prompter(), &output.writer, true));
    try std.testing.expectEqualStrings("\n", output.written());

    var no: Scripted = .{ .answers = &.{.{ .yes_no = false }} };
    try std.testing.expect(!try confirm(no.prompter(), &output.writer, false));
    try std.testing.expect(no.finished());
}

test "a path question is a text question to a front end that doesn't know paths" {
    var script: Scripted = .{ .answers = &.{.{ .text = "D:\\Backup" }} };
    const p = script.prompter();
    try std.testing.expectEqualStrings("D:\\Backup", try p.path("Folder", null, .{ .kind = .folder }));
    try std.testing.expect(script.finished());
}

test "a front end that knows paths gets the hint" {
    const Knows = struct {
        label: []const u8 = "",
        default: ?[]const u8 = null,
        hint: PathHint = .{ .kind = .folder },
        text_called: bool = false,

        const vtable: Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = text, .toggles = toggles, .path = path };
        fn yesNo(_: ?*anyopaque, _: []const u8, _: bool) anyerror!bool {
            return error.UnexpectedPrompt;
        }
        fn choose(_: ?*anyopaque, _: []const u8, _: []const []const u8, _: usize) anyerror!usize {
            return error.UnexpectedPrompt;
        }
        fn text(context: ?*anyopaque, _: []const u8, _: ?[]const u8) anyerror![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.text_called = true;
            return "";
        }
        fn toggles(_: ?*anyopaque, _: []const u8, _: []ToggleItem) anyerror!void {
            return error.UnexpectedPrompt;
        }
        fn path(context: ?*anyopaque, label: []const u8, default: ?[]const u8, hint: PathHint) anyerror![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.label = label;
            self.default = default;
            self.hint = hint;
            return "answer";
        }
    };
    var knows: Knows = .{};
    const p: Prompter = .{ .context = &knows, .vtable = &Knows.vtable };
    const got = try p.path("Update file", "x", .{ .kind = .file, .types = &.{ ".ziff", ".zip" } });
    try std.testing.expectEqualStrings("answer", got);
    try std.testing.expectEqualStrings("Update file", knows.label);
    try std.testing.expectEqualStrings("x", knows.default.?);
    try std.testing.expectEqual(PathKind.file, knows.hint.kind);
    try std.testing.expectEqual(@as(usize, 2), knows.hint.types.len);
    try std.testing.expectEqualStrings(".ziff", knows.hint.types[0]);
    try std.testing.expectEqualStrings(".zip", knows.hint.types[1]);
    try std.testing.expect(!knows.text_called);
}
