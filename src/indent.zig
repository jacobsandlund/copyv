const std = @import("std");
const repeat = @import("testing.zig").repeat;

pub const DebugIndent = enum { off, basic, verbose };
pub const FileTypeIndentDefault = struct { width: u8, char: u8 };
/// What an `indent` command says: where a slice's style comes from, or the
/// style itself. One vocabulary, so that a command is exactly one of these.
pub const Setting = union(enum) {
    /// The destination file's style where the file shows one, and otherwise
    /// the source's.
    auto,
    /// The destination's style: the file's where it shows one, and otherwise
    /// the one the slice is already in.
    ours,
    /// The source's style, whatever the destination file looks like.
    theirs,
    /// Tabs, with their width where one is stated. A width left out is
    /// chosen as under `auto`.
    tabs: ?usize,
    /// Spaces, likewise.
    spaces: ?usize,

    pub fn char(self: Setting) ?u8 {
        return switch (self) {
            .tabs => '\t',
            .spaces => ' ',
            .auto, .ours, .theirs => null,
        };
    }

    pub fn width(self: Setting) ?usize {
        return switch (self) {
            .tabs, .spaces => |stated| stated,
            .auto, .ours, .theirs => null,
        };
    }
};

pub const Indent = struct {
    enabled: bool = true,
    /// What the slice's tag and the file's directives ask for. `char` and
    /// `width` are a style itself: one detected, or the one chosen for a
    /// slice.
    setting: Setting = .auto,
    start_chars: []const u8 = "",
    start_width: ?usize = null,
    width: ?usize = null,
    char: ?u8 = null,
};
pub const Context = struct {
    file_type: FileTypeIndentDefault,
    previous_style: ?Indent = null,
    debug: DebugIndent = .off,
    name: []const u8 = "",
    line_number: usize = 0,
};

const common_width_threshold = 6;
const uncommon_width_threshold = 32;
const indent_char_count_threshold = 10;
const max_lines_to_check = 1000;
const indent_char_count_min = 4;
const max_indent_width = 16;
const minimum_detected_shift_count = 3;

/// The space widths nearly all code is indented with. Any other width has to
/// show more evidence before it is believed, unless it is the default of the
/// file's type.
pub const common_space_widths = [_]usize{ 2, 4, 8 };

/// The widths believed on ordinary evidence: the common ones, and the file
/// type's default where that is another, such as the three spaces of Ada.
const ExpectedWidths = struct {
    buffer: [common_space_widths.len + 1]usize,
    len: usize,

    fn init(file_type: FileTypeIndentDefault) ExpectedWidths {
        const is_common = std.mem.findScalar(usize, &common_space_widths, file_type.width) != null;
        return .{
            .buffer = common_space_widths ++ [_]usize{file_type.width},
            .len = common_space_widths.len + @intFromBool(!is_common),
        };
    }

    fn items(self: *const ExpectedWidths) []const usize {
        return self.buffer[0..self.len];
    }

    fn contains(self: *const ExpectedWidths, width: usize) bool {
        return std.mem.findScalar(usize, self.items(), width) != null;
    }
};
const line_whitespace = " \t\r";

pub fn getIndentStart(whitespace: []const u8, width: usize) usize {
    return std.mem.count(u8, whitespace, "\t") * width +
        std.mem.count(u8, whitespace, " ");
}

pub fn detect(context: Context, indent: *Indent, bytes: []const u8) void {
    detectInFile(context, indent, bytes, bytes);
}

/// Detects indentation for `slice`, a region of `file` starting at a line
/// boundary. `start_width` comes from the slice itself, while `char` and
/// `width` scan the slice's lines first and then the rest of the file
/// (wrapping around to line 1), so a short slice inherits evidence from its
/// surroundings instead of falling back to the file type default.
pub fn detectInFile(context: Context, indent: *Indent, file: []const u8, slice: []const u8) void {
    const offset = slice.ptr - file.ptr;
    std.debug.assert(offset + slice.len <= file.len);
    detectStyle(context, indent, WrappingLines.init(file, if (offset == file.len) 0 else offset));
    if (indent.start_width == null) detectStart(context, indent, slice);
}

pub fn detectStyle(context: Context, indent: *Indent, lines: anytype) void {
    if (indent.char == null) _ = detectChar(context, indent, lines);
    if (indent.width == null) _ = detectWidth(context, indent, lines);
}

/// Detects the style `lines` are written in, returning only what their own
/// evidence establishes and never a previous style or file type default.
///
/// Spaces count as a style only together with a width: space-led lines without
/// a repeated shift are alignment or comment continuations, not indentation. A
/// tab's width cannot be observed, so tabs are returned without one.
pub fn detectConclusiveStyle(context: Context, lines: anytype) Indent {
    var indent = Indent{};
    if (!detectChar(context, &indent, lines)) return .{};
    if (indent.char.? == '\t') return .{ .char = '\t' };
    if (!detectWidth(context, &indent, lines)) return .{};
    return .{ .char = indent.char, .width = indent.width };
}

/// As `detectConclusiveStyle`, over every line of `bytes`.
pub fn detectConclusiveStyleOfText(context: Context, bytes: []const u8) Indent {
    return detectConclusiveStyle(context, WrappingLines.init(bytes, 0));
}

/// Yields lines of `bytes[start..]`, then wraps around to the lines of
/// `bytes[0..start]`. `discontinuity` is true while the first wrapped line is
/// current, letting scans reset any line-to-line state at the seam.
pub const WrappingLines = struct {
    tail: std.mem.SplitIterator(u8, .scalar),
    head: ?std.mem.SplitIterator(u8, .scalar),
    in_head: bool = false,
    discontinuity: bool = false,

    pub fn init(bytes: []const u8, start: usize) WrappingLines {
        std.debug.assert(start == 0 or bytes[start - 1] == '\n');
        return .{
            .tail = std.mem.splitScalar(u8, bytes[start..], '\n'),
            .head = if (start == 0) null else std.mem.splitScalar(u8, bytes[0 .. start - 1], '\n'),
        };
    }

    pub fn next(self: *WrappingLines) ?[]const u8 {
        self.discontinuity = false;
        if (!self.in_head) {
            if (self.tail.next()) |line| return line;
            self.in_head = true;
            self.discontinuity = true;
        }
        if (self.head) |*head| if (head.next()) |line| return line;
        return null;
    }
};

/// Returns whether the character came from the lines' own evidence rather than
/// from a fallback.
fn detectChar(context: Context, indent: *Indent, input: anytype) bool {
    const Reason = enum { threshold, majority, previous_revision, file_type_default };
    var reason: Reason = undefined;
    var spaces_count: usize = 0;
    var tabs_count: usize = 0;
    var i: usize = 0;
    var lines = input;
    const found: ?u8 = while (lines.next()) |line| : (i += 1) {
        if (i >= max_lines_to_check) break null;
        if (std.mem.findNone(u8, line, line_whitespace) == null) continue;
        if (std.mem.startsWith(u8, line, " ")) {
            spaces_count += 1;
            if (spaces_count >= indent_char_count_threshold) {
                reason = .threshold;
                break ' ';
            }
        } else if (std.mem.startsWith(u8, line, "\t")) {
            tabs_count += 1;
            if (tabs_count >= indent_char_count_threshold) {
                reason = .threshold;
                break '\t';
            }
        }
    } else null;
    indent.char = found orelse blk: {
        if (spaces_count + tabs_count >= indent_char_count_min) {
            reason = .majority;
            if (tabs_count > spaces_count) break :blk '\t';
            if (spaces_count > tabs_count) break :blk ' ';
        }
        if (context.previous_style) |previous| {
            reason = .previous_revision;
            break :blk previous.char.?;
        }
        reason = .file_type_default;
        break :blk context.file_type.char;
    };
    if (context.debug != .off) {
        std.log.info("{s}[{d}]: indent char={s} ({t}, spaces={d}, tabs={d}, lines={d})", .{
            context.name, context.line_number, if (indent.char.? == ' ') "space" else "tab",
            reason,       spaces_count,        tabs_count,
            i,
        });
    }
    return reason == .threshold or reason == .majority;
}

fn detectStart(context: Context, indent: *Indent, bytes: []const u8) void {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var i: usize = 0;
    while (lines.next()) |line| : (i += 1) {
        if (i >= max_lines_to_check) break;
        if (std.mem.findNone(u8, line, line_whitespace)) |index| {
            indent.start_chars = line[0..index];
            indent.start_width = getIndentStart(indent.start_chars, indent.width.?);
            break;
        }
    }
    if (indent.start_width == null) indent.start_width = 0;
    if (context.debug != .off) {
        std.log.info("{s}[{d}]: indent start_width={d} (lines={d})", .{
            context.name, context.line_number, indent.start_width.?, i,
        });
    }
}

/// Returns whether the width came from the lines' own evidence rather than from
/// a fallback.
fn detectWidth(context: Context, indent: *Indent, input: anytype) bool {
    const Reason = enum { tab_default, threshold, insufficient_evidence, max_count, max_count_tie_breaker, tie_default };
    var reason: Reason = undefined;
    var indent_counts: [max_indent_width]usize = @splat(0);
    var deindent_counts: [max_indent_width]usize = @splat(0);
    var i: usize = 0;
    const previous = context.previous_style orelse Indent{};
    const fallback_width = if (previous.char == indent.char) previous.width.? else context.file_type.width;
    const expected_widths = ExpectedWidths.init(context.file_type);
    if (indent.char.? == '\t') {
        indent.width = fallback_width;
        reason = .tab_default;
    } else {
        var last_indent: ?usize = null;
        var last_content: []const u8 = "a";
        var last_line: []const u8 = "";
        var lines = input;
        const threshold_width = while (lines.next()) |line| : (i += 1) {
            if (i >= max_lines_to_check) break null;
            if (lines.discontinuity) last_indent = null;
            if (std.mem.findNone(u8, line, line_whitespace)) |index| {
                if (last_indent != null and index != last_indent.?) {
                    const shift = @as(isize, @intCast(index)) - @as(isize, @intCast(last_indent.?));
                    if (last_content[0] != '*' and last_content[0] != '-' and
                        !std.mem.startsWith(u8, last_content, "/*"))
                    {
                        const magnitude = @abs(shift);
                        if (magnitude < max_indent_width) {
                            if (shift > 0) indent_counts[magnitude] += 1 else deindent_counts[magnitude] += 1;
                            if (context.debug == .verbose) {
                                std.log.info("{s}[{d}]: shift {s}{d} prev: \"{s}\"", .{
                                    context.name, context.line_number, if (shift > 0) "+" else "-", magnitude, last_line,
                                });
                                std.log.info("{s}[{d}]: shift {s}{d} curr: \"{s}\"", .{
                                    context.name, context.line_number, if (shift > 0) "+" else "-", magnitude, line,
                                });
                            }
                            const threshold: usize = if (expected_widths.contains(magnitude)) common_width_threshold else uncommon_width_threshold;
                            if (indent_counts[magnitude] >= threshold) {
                                reason = .threshold;
                                break magnitude;
                            }
                        }
                    }
                }
                last_indent = index;
                last_content = line[index..];
            }
            last_line = line;
        } else null;
        indent.width = threshold_width orelse blk: {
            var best_shift: usize = context.file_type.width;
            var best_count: usize = 0;
            var tie = false;
            // Uncommon shifts below their threshold are often alignment.
            // They provide no evidence for or against an expected indent width.
            for (expected_widths.items()) |shift| {
                const count = indent_counts[shift];
                if (count == best_count and count > 0) tie = true;
                if (count > best_count) {
                    best_count = count;
                    best_shift = shift;
                    tie = false;
                }
            }
            if (best_count < minimum_detected_shift_count) {
                reason = .insufficient_evidence;
                break :blk fallback_width;
            }
            if (tie) {
                var deindent_best: usize = 0;
                var deindent_count: usize = 0;
                for (expected_widths.items()) |shift| {
                    if (indent_counts[shift] != best_count) continue;
                    const count = deindent_counts[shift];
                    if (count > deindent_count) {
                        deindent_count = count;
                        deindent_best = shift;
                    }
                }
                if (deindent_count >= minimum_detected_shift_count) {
                    reason = .max_count_tie_breaker;
                    break :blk deindent_best;
                }
                reason = .tie_default;
                break :blk fallback_width;
            }
            reason = .max_count;
            break :blk best_shift;
        };
    }
    if (context.debug != .off) {
        std.log.info("{s}[{d}]: indent width={d} ({t}, indent_counts={any}, deindent_counts={any}, lines={d})", .{
            context.name, context.line_number, indent.width.?, reason, indent_counts, deindent_counts, i,
        });
    }
    return reason == .threshold or reason == .max_count or reason == .max_count_tie_breaker;
}

const max_easy_whitespace_len = 64 - max_indent_width;
const tabs_followed_by_spaces: [max_easy_whitespace_len + max_indent_width]u8 =
    @as([max_easy_whitespace_len]u8, @splat('\t')) ++ @as([max_indent_width]u8, @splat(' '));
const spaces: [max_easy_whitespace_len]u8 = @splat(' ');

pub fn getWhitespace(allocator: std.mem.Allocator, char: u8, len: usize) ![]const u8 {
    if (len <= max_easy_whitespace_len) return if (char == ' ') spaces[0..len] else tabs_followed_by_spaces[0..len];
    const whitespace = try allocator.alloc(u8, len);
    @memset(whitespace, char);
    return whitespace;
}

pub fn getMixedWhitespace(allocator: std.mem.Allocator, tabs: usize, space_count: usize) ![]const u8 {
    if (space_count <= max_indent_width and tabs <= max_easy_whitespace_len) {
        return tabs_followed_by_spaces[max_easy_whitespace_len - tabs .. max_easy_whitespace_len + space_count];
    }
    const whitespace = try allocator.alloc(u8, tabs + space_count);
    @memset(whitespace[0..tabs], '\t');
    @memset(whitespace[tabs..], ' ');
    return whitespace;
}

pub fn match(
    allocator: std.mem.Allocator,
    context: Context,
    output: *std.ArrayList(u8),
    bytes: []const u8,
    desired: Indent,
    current_override: Indent,
    suspicious_lines: *std.ArrayList(usize),
) !void {
    if (!desired.enabled) return output.appendSlice(allocator, bytes);
    var current = current_override;
    detect(context, &current, bytes);
    const current_width = current.width.?;
    const current_start = current.start_width.?;
    const current_char = current.char.?;
    const desired_width = desired.width.?;
    const desired_start = desired.start_width.?;
    const desired_char = desired.char.?;
    const same_style = current_width == desired_width and current_char == desired_char;
    const use_prefixes = same_style and getIndentStart(current.start_chars, current_width) == current_start and
        getIndentStart(desired.start_chars, desired_width) == desired_start;
    if (same_style and current_start == desired_start and
        (!use_prefixes or std.mem.eql(u8, current.start_chars, desired.start_chars)))
    {
        return output.appendSlice(allocator, bytes);
    }
    if (context.debug != .off) {
        std.log.info("{s}[{d}]: reindent current=({c},{d},{d}) desired=({c},{d},{d})", .{
            context.name, context.line_number, current_char,  current_width, current_start,
            desired_char, desired_width,       desired_start,
        });
    }

    const desired_prefix = if (getIndentStart(desired.start_chars, desired_width) == desired_start)
        desired.start_chars
    else if (desired_char == ' ')
        try getWhitespace(allocator, ' ', desired_start)
    else
        try getMixedWhitespace(allocator, desired_start / desired_width, desired_start % desired_width);
    const simple = current_char == desired_char and
        ((desired_char == ' ' and current_width == desired_width) or
            (desired_char == '\t' and current_start % current_width == 0 and desired_start % desired_width == 0));
    var add: usize = 0;
    var remove: usize = 0;
    var add_bytes: []const u8 = "";
    var add_columns: usize = 0;
    if (simple) {
        const desired_level = if (desired_char == '\t') desired_start / desired_width else desired_start;
        const current_level = if (desired_char == '\t') current_start / current_width else current_start;
        if (desired_level > current_level) {
            add = desired_level - current_level;
            add_bytes = try getWhitespace(allocator, desired_char, add);
            add_columns = getIndentStart(add_bytes, desired_width);
        } else remove = current_level - desired_level;
    }

    var previous_original_indent: ?usize = null;
    var previous_output_indent: ?usize = null;
    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |full_line| {
        line_number += 1;
        const has_return = full_line.len > 0 and full_line[full_line.len - 1] == '\r';
        const line = full_line[0 .. full_line.len - @intFromBool(has_return)];
        const line_start = std.mem.findNone(u8, line, line_whitespace) orelse line.len;
        const line_width = std.mem.count(u8, line[0..line_start], "\t") * current_width +
            std.mem.count(u8, line[0..line_start], " ");
        const use_simple = simple and (current_char != ' ' or std.mem.findScalar(u8, line[0..line_start], '\t') == null);
        var output_indent: usize = line_width;
        if (use_prefixes and std.mem.startsWith(u8, line, current.start_chars)) {
            if (line.len > 0) try output.appendSlice(allocator, desired.start_chars);
            try output.appendSlice(allocator, line[current.start_chars.len..]);
            output_indent = line_width - current_start + desired_start;
        } else if (use_simple) {
            if (add > 0) {
                if (line_start > 0 or (line.len > 0 and current_start == 0)) try output.appendSlice(allocator, add_bytes);
                try output.appendSlice(allocator, line);
                output_indent = line_width + add_columns;
            } else {
                const start = @min(remove, line_start);
                try output.appendSlice(allocator, line[start..]);
                output_indent = line_width - getIndentStart(line[0..start], current_width);
            }
        } else {
            output_indent = desired_start;
            if (line_width > current_start) {
                const over_start = line_width - current_start;
                if (over_start % current_width != 0 and previous_original_indent != null) {
                    const delta = @as(isize, @intCast(line_width)) - @as(isize, @intCast(previous_original_indent.?));
                    output_indent = @intCast(@max(0, @as(isize, @intCast(previous_output_indent.?)) + delta));
                } else {
                    const levels = over_start / current_width;
                    const remainder = over_start % current_width;
                    output_indent = desired_start + levels * desired_width + remainder;
                }
            }
            if (line_start > 0 or (line.len > 0 and current_start == 0)) {
                // Keep the actual tag prefix, including spaces that precede tab-indented source text.
                const relative_width = if (output_indent >= desired_start) relative: {
                    try output.appendSlice(allocator, desired_prefix);
                    break :relative output_indent - desired_start;
                } else output_indent;
                const relative = if (desired_char == ' ')
                    try getWhitespace(allocator, ' ', relative_width)
                else
                    try getMixedWhitespace(allocator, relative_width / desired_width, relative_width % desired_width);
                try output.appendSlice(allocator, relative);
            }
            try output.appendSlice(allocator, line[line_start..]);
        }
        if (line_start < line.len) {
            const start_delta = @as(isize, @intCast(desired_start)) - @as(isize, @intCast(current_start));
            const actual_delta = @as(isize, @intCast(output_indent)) - @as(isize, @intCast(line_width));
            if (@abs(actual_delta - start_delta) > desired_width * 2) {
                try suspicious_lines.append(allocator, line_number);
            }
            previous_original_indent = line_width;
            previous_output_indent = output_indent;
        }
        if (has_return) try output.append(allocator, '\r');
        if (lines.peek() != null) try output.append(allocator, '\n');
    }
}

pub const max_reported_line_ranges = 20;

pub fn formatLineRanges(allocator: std.mem.Allocator, line_numbers: []const usize, offset: usize) ![]const u8 {
    std.debug.assert(line_numbers.len != 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buffer: [48]u8 = undefined;
    var i: usize = 0;
    var ranges: usize = 0;
    while (i < line_numbers.len) {
        var j = i;
        while (j + 1 < line_numbers.len and line_numbers[j + 1] == line_numbers[j] + 1) j += 1;
        if (ranges == max_reported_line_ranges) {
            var remaining: usize = 0;
            while (i < line_numbers.len) {
                var k = i;
                while (k + 1 < line_numbers.len and line_numbers[k + 1] == line_numbers[k] + 1) k += 1;
                remaining += 1;
                i = k + 1;
            }
            try out.appendSlice(allocator, std.mem.print(&buffer, ", and {d} more", .{remaining}) catch unreachable);
            break;
        }
        if (ranges > 0) try out.appendSlice(allocator, ", ");
        const start = line_numbers[i] + offset;
        const end = line_numbers[j] + offset;
        const piece = if (start == end)
            std.mem.print(&buffer, "{d}", .{start}) catch unreachable
        else
            std.mem.print(&buffer, "{d}-{d}", .{ start, end }) catch unreachable;
        try out.appendSlice(allocator, piece);
        ranges += 1;
        i = j + 1;
    }
    return out.toOwnedSlice(allocator);
}

fn runMatch(bytes: []const u8, desired: Indent, current: Indent) ![]const u8 {
    var suspicious: std.ArrayList(usize) = .empty;
    defer suspicious.deinit(std.testing.allocator);
    var output: std.ArrayList(u8) = .empty;
    try match(std.testing.allocator, .{ .file_type = .{ .width = 4, .char = ' ' } }, &output, bytes, desired, current, &suspicious);
    return output.toOwnedSlice(std.testing.allocator);
}

test "character, start, and width detection" {
    var indent: Indent = .{};
    detect(.{ .file_type = .{ .width = 4, .char = ' ' } }, &indent, "root\n    one\n        two\n    three\n        four\n    five\n        six\n");
    try std.testing.expectEqual(' ', indent.char.?);
    try std.testing.expectEqual(0, indent.start_width.?);
    try std.testing.expectEqual(4, indent.width.?);

    var tabs: Indent = .{};
    detect(.{ .file_type = .{ .width = 8, .char = '\t' } }, &tabs, "root\n\tone\n\t\ttwo\n\tthree\n");
    try std.testing.expectEqual('\t', tabs.char.?);
    try std.testing.expectEqual(8, tabs.width.?);
    try std.testing.expectEqual(0, tabs.start_width.?);
    try std.testing.expectEqual(10, getIndentStart("\t  ", 8));
}

test "one wrapped argument cannot override file type width" {
    var indent: Indent = .{};
    detect(.{ .file_type = .{ .width = 4, .char = ' ' } }, &indent, "TOKEN(a)\nTOKEN(b)\nTYPE_TRAIT_1(long_name,\n             Continuation)\nTOKEN(c)\n");
    try std.testing.expectEqual(4, indent.width.?);
}

test "width detection requires repeated evidence and ignores comment transitions" {
    var repeated: Indent = .{};
    detect(.{ .file_type = .{ .width = 2, .char = ' ' } }, &repeated, "root\n    a\nroot\n    b\nroot\n    c\n");
    try std.testing.expectEqual(4, repeated.width.?);

    var comments: Indent = .{};
    detect(.{ .file_type = .{ .width = 2, .char = ' ' } }, &comments, "/* comment\n             aligned\n * bullet\n           aligned\n - item\n         aligned\nroot\n");
    try std.testing.expectEqual(2, comments.width.?);
}

test "deleting unrelated flat lines does not change detected width" {
    const before =
        "TOKEN(a)\nTOKEN(b)\nTOKEN(c)\nTYPE_TRAIT(long_name,\n             Continuation)\nTOKEN(d)\n";
    const after = "TOKEN(a)\nTYPE_TRAIT(long_name,\n             Continuation)\nTOKEN(d)\n";
    var before_indent: Indent = .{};
    var after_indent: Indent = .{};
    const context: Context = .{ .file_type = .{ .width = 4, .char = ' ' } };
    detect(context, &before_indent, before);
    detect(context, &after_indent, after);
    try std.testing.expectEqual(before_indent.width, after_indent.width);
    try std.testing.expectEqual(@as(?usize, 4), before_indent.width);
}

test "blank files and character majority use stable fallbacks" {
    var blank: Indent = .{};
    detect(.{ .file_type = .{ .width = 3, .char = '\t' } }, &blank, " \t\n\n   \n");
    try std.testing.expectEqual(0, blank.start_width.?);
    try std.testing.expectEqual('\t', blank.char.?);
    try std.testing.expectEqual(3, blank.width.?);

    var majority: Indent = .{};
    detect(.{ .file_type = .{ .width = 4, .char = '\t' } }, &majority, " space\n space\n space\n space\n\ttab\n");
    try std.testing.expectEqual(' ', majority.char.?);
}

test "match identity and simple prefix" {
    const identity = "  one\n    two\n\n";
    const same = try runMatch(identity, .{ .width = 2, .char = ' ', .start_width = 2 }, .{ .width = 2, .char = ' ', .start_width = 2 });
    defer std.testing.allocator.free(same);
    try std.testing.expectEqualStrings(identity, same);
    const shifted = try runMatch("one\n  two\n", .{ .width = 2, .char = ' ', .start_width = 2 }, .{ .width = 2, .char = ' ', .start_width = 0 });
    defer std.testing.allocator.free(shifted);
    try std.testing.expectEqualStrings("  one\n    two\n", shifted);
}

test "complex width conversion preserves continuation alignment" {
    const source =
        "  call(\n" ++
        "    UNSAFE_BUFFERS(\n" ++
        "                           static_cast<int>(value)));\n" ++
        "      nested;\n";
    const converted = try runMatch(source, .{ .width = 4, .char = ' ', .start_width = 4 }, .{ .width = 2, .char = ' ', .start_width = 2 });
    defer std.testing.allocator.free(converted);
    try std.testing.expectEqualStrings(
        "    call(\n" ++
            "        UNSAFE_BUFFERS(\n" ++
            "                               static_cast<int>(value)));\n" ++
            "            nested;\n",
        converted,
    );
}

test "complex width conversion rescales exact nesting levels" {
    const converted = try runMatch("  one\n    two\n      three\nzero\n", .{ .width = 4, .char = ' ', .start_width = 4 }, .{ .width = 2, .char = ' ', .start_width = 2 });
    defer std.testing.allocator.free(converted);
    try std.testing.expectEqualStrings("    one\n        two\n            three\nzero\n", converted);
}

test "spaces and tabs convert with remainders" {
    const converted = try runMatch("  one\n     aligned\n", .{ .width = 4, .char = '\t', .start_width = 4 }, .{ .width = 2, .char = ' ', .start_width = 2 });
    defer std.testing.allocator.free(converted);
    try std.testing.expectEqualStrings("\tone\n\t   aligned\n", converted);
}

test "char threshold beats later majority" {
    var indent: Indent = .{};
    detect(.{ .file_type = .{ .width = 4, .char = ' ' } }, &indent, repeat("  a\n", 10) ++ repeat("\tb\n", 20));
    try std.testing.expectEqual(' ', indent.char.?);
}

test "width threshold wins over file type default" {
    var indent: Indent = .{};
    detect(.{ .file_type = .{ .width = 4, .char = ' ' } }, &indent, repeat("r\n  a\n", 6) ++ repeat("r\n    b\n", 12));
    try std.testing.expectEqual(2, indent.width.?);
}

test "width tie uses deindents only with repeated evidence" {
    var strong: Indent = .{};
    detect(
        .{ .file_type = .{ .width = 8, .char = ' ' } },
        &strong,
        "a\n  b\n      c\n  d\n    e\n  f\n      g\n  h\n    i\n  j\n      k\n  l\n",
    );
    try std.testing.expectEqual(4, strong.width.?);

    var weak: Indent = .{};
    detect(.{ .file_type = .{ .width = 8, .char = ' ' } }, &weak, repeat("a\n  b\n      c\n", 3));
    try std.testing.expectEqual(8, weak.width.?);
}

test "detection stops at max_lines_to_check" {
    var indent: Indent = .{};
    detect(.{ .file_type = .{ .width = 4, .char = ' ' } }, &indent, repeat("x\n", max_lines_to_check) ++ repeat("r\n  a\n", 6));
    try std.testing.expectEqual(' ', indent.char.?);
    try std.testing.expectEqual(4, indent.width.?);
}

test "short slice inherits width evidence from the rest of the file" {
    const file =
        "function a() {\n" ++
        "    one;\n" ++
        "    if (x) {\n" ++
        "        two;\n" ++
        "    }\n" ++
        "}\n" ++
        "function target() {\n" ++
        "    return x ||\n" ++
        "        y;\n" ++
        "}\n";
    const offset = std.mem.find(u8, file, "function target").?;
    var slice_only: Indent = .{};
    detect(.{ .file_type = .{ .width = 2, .char = ' ' } }, &slice_only, file[offset..]);
    try std.testing.expectEqual(2, slice_only.width.?);

    var indent: Indent = .{};
    detectInFile(.{ .file_type = .{ .width = 2, .char = ' ' } }, &indent, file, file[offset..]);
    try std.testing.expectEqual(4, indent.width.?);
    try std.testing.expectEqual(0, indent.start_width.?);
}

test "incoming revision uses the previous style only for inconclusive evidence" {
    const context = Context{
        .file_type = .{ .char = ' ', .width = 4 },
        .previous_style = .{ .char = ' ', .width = 2 },
    };
    var sparse = Indent{};
    detect(context, &sparse, "call(\n             value);");
    try std.testing.expectEqual(2, sparse.width.?);

    var changed = Indent{};
    detect(context, &changed, repeat("root\n    nested\n", 6));
    try std.testing.expectEqual(4, changed.width.?);

    var tabs = Indent{};
    detect(context, &tabs, repeat("\troot\n\t\tnested\n", 4));
    try std.testing.expectEqual('\t', tabs.char.?);
    try std.testing.expectEqual(4, tabs.start_width.?);

    const unterminated = "root\n    last";
    var deleted = Indent{};
    detectInFile(context, &deleted, unterminated, unterminated[unterminated.len..]);
    try std.testing.expectEqual(0, deleted.start_width.?);
    try std.testing.expectEqual(2, deleted.width.?);
}

test "an uncommon width needs more evidence than a common one" {
    const context = Context{ .file_type = .{ .width = 2, .char = ' ' } };
    inline for (.{ 3, 6, 15 }) |width| {
        const pair = "root\n" ++ repeat(" ", width) ++ "nested\n";
        const below_threshold = repeat(pair, 31);
        try std.testing.expectEqual(@as(?usize, null), detectConclusiveStyleOfText(context, below_threshold).width);
        try std.testing.expectEqual(@as(?usize, width), detectConclusiveStyleOfText(context, below_threshold ++ pair).width);

        // A longer run of alignment near the slice precedes real nesting.
        // Exercise both the decision at end of input and the early exit.
        for ([_][]const u8{ below_threshold ++ repeat("root\n    nested\n", 3), below_threshold ++ repeat("root\n    nested\n", 6) }) |mixed| {
            try std.testing.expectEqual(@as(?usize, 4), detectConclusiveStyleOfText(context, mixed).width);
        }
    }
}

test "a file type's default width needs no more evidence than a common one" {
    const ada = Context{ .file_type = .{ .width = 3, .char = ' ' } };
    const c = Context{ .file_type = .{ .width = 2, .char = ' ' } };
    const few_threes = repeat("root\n   nested\n", 4);
    try std.testing.expectEqual(@as(?usize, 3), detectConclusiveStyleOfText(ada, few_threes).width);
    try std.testing.expectEqual(@as(?usize, null), detectConclusiveStyleOfText(c, few_threes).width);

    // GNAT style nests by three and continues a statement by two.
    const gnat = repeat("begin\n   Call\n     (Argument);\n   Other;\nend;\n", 8);
    try std.testing.expectEqual(@as(?usize, 3), detectConclusiveStyleOfText(ada, gnat).width);

    const few_twos = repeat("root\n  nested\n", 4);
    try std.testing.expectEqual(@as(?usize, 2), detectConclusiveStyleOfText(ada, few_twos).width);
}

test "conclusive style reports only what the lines establish" {
    const context: Context = .{ .file_type = .{ .width = 2, .char = ' ' } };
    const spaced = detectConclusiveStyle(context, WrappingLines.init(repeat("root\n    nested\n", 4), 0));
    try std.testing.expectEqual(' ', spaced.char.?);
    try std.testing.expectEqual(4, spaced.width.?);

    const tabbed = detectConclusiveStyle(context, WrappingLines.init(repeat("root\n\tnested\n", 4), 0));
    try std.testing.expectEqual('\t', tabbed.char.?);
    try std.testing.expectEqual(@as(?usize, null), tabbed.width);

    // Neither a stray indented line nor a run of comment continuations shows
    // how the file indents.
    for ([_][]const u8{ "root\nroot\n    nested\n", "/*\n" ++ repeat(" * text\n", 12) ++ " */\nroot\n" }) |bytes| {
        const unknown = detectConclusiveStyle(context, WrappingLines.init(bytes, 0));
        try std.testing.expectEqual(@as(?u8, null), unknown.char);
        try std.testing.expectEqual(@as(?usize, null), unknown.width);
    }
}

test "slice start width comes from the slice, not the file" {
    const file = "class A {\n    method() {\n        body;\n    }\n}\n";
    const offset = std.mem.find(u8, file, "    method").?;
    const end = std.mem.find(u8, file, "\n}").? + 1;
    var indent: Indent = .{};
    detectInFile(.{ .file_type = .{ .width = 2, .char = ' ' } }, &indent, file, file[offset..end]);
    try std.testing.expectEqual(4, indent.start_width.?);
}

test "wrap seam between file end and file start is not counted as a shift" {
    const head = "    a\nr\n    a\nr\n    a\nr\n";
    const file = head ++ "x\ny\n";
    var indent: Indent = .{};
    detectInFile(.{ .file_type = .{ .width = 2, .char = ' ' } }, &indent, file, file[head.len..]);
    try std.testing.expectEqual(2, indent.width.?);
}

test "slice with strong evidence wins over a differently indented file" {
    const head = repeat("r\n  a\n", 8);
    const slice = repeat("r\n    a\n", 6);
    const file = head ++ slice;
    var indent: Indent = .{};
    detectInFile(.{ .file_type = .{ .width = 2, .char = ' ' } }, &indent, file, file[head.len..]);
    try std.testing.expectEqual(4, indent.width.?);
}

test "slice char falls back to surrounding file evidence" {
    const head = repeat("r\n\ta\n", 5);
    const file = head ++ "flat\n\tb\n";
    var indent: Indent = .{};
    detectInFile(.{ .file_type = .{ .width = 8, .char = ' ' } }, &indent, file, file[head.len..]);
    try std.testing.expectEqual('\t', indent.char.?);
    try std.testing.expectEqual(8, indent.width.?);
}

test "simple tab add and remove" {
    const added = try runMatch("one\n\ttwo\n", .{ .width = 4, .char = '\t', .start_width = 8 }, .{ .width = 4, .char = '\t', .start_width = 0 });
    defer std.testing.allocator.free(added);
    try std.testing.expectEqualStrings("\t\tone\n\t\t\ttwo\n", added);

    const removed = try runMatch("\t\tone\n\t\t\ttwo\n", .{ .width = 4, .char = '\t', .start_width = 0 }, .{ .width = 4, .char = '\t', .start_width = 8 });
    defer std.testing.allocator.free(removed);
    try std.testing.expectEqualStrings("one\n\ttwo\n", removed);
}

test "carriage returns survive reindenting" {
    const converted = try runMatch("one\r\n\r\n  two\r\n", .{ .width = 4, .char = ' ', .start_width = 2 }, .{ .width = 2, .char = ' ', .start_width = 0 });
    defer std.testing.allocator.free(converted);
    try std.testing.expectEqualStrings("  one\r\n\r\n      two\r\n", converted);

    const shifted = try runMatch("one\r\n\r\n", .{ .width = 2, .char = ' ', .start_width = 2 }, .{ .width = 2, .char = ' ', .start_width = 0 });
    defer std.testing.allocator.free(shifted);
    try std.testing.expectEqualStrings("  one\r\n\r\n", shifted);
}

test "match collects suspicious slice-relative line numbers" {
    const context: Context = .{ .file_type = .{ .width = 4, .char = ' ' } };
    var suspicious: std.ArrayList(usize) = .empty;
    defer suspicious.deinit(std.testing.allocator);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    try match(
        std.testing.allocator,
        context,
        &output,
        "a\n  b\n    c\n      d\n      e\n",
        .{ .width = 8, .char = ' ', .start_width = 0 },
        .{ .width = 2, .char = ' ', .start_width = 0 },
        &suspicious,
    );
    try std.testing.expectEqualSlices(usize, &.{ 4, 5 }, suspicious.items);

    suspicious.clearRetainingCapacity();
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(std.testing.allocator);
    try match(
        std.testing.allocator,
        context,
        &clean,
        "  call(\n    UNSAFE_BUFFERS(\n                           aligned);\n",
        .{ .width = 4, .char = ' ', .start_width = 4 },
        .{ .width = 2, .char = ' ', .start_width = 2 },
        &suspicious,
    );
    try std.testing.expectEqual(0, suspicious.items.len);
}

test "formatLineRanges compacts runs and applies the offset" {
    const mixed = try formatLineRanges(std.testing.allocator, &.{ 1, 3, 4, 5, 9 }, 0);
    defer std.testing.allocator.free(mixed);
    try std.testing.expectEqualStrings("1, 3-5, 9", mixed);

    const offset = try formatLineRanges(std.testing.allocator, &.{ 4, 5 }, 10);
    defer std.testing.allocator.free(offset);
    try std.testing.expectEqualStrings("14-15", offset);
}

test "formatLineRanges caps the number of reported ranges" {
    var line_numbers: [max_reported_line_ranges + 5]usize = undefined;
    for (&line_numbers, 0..) |*n, i| n.* = i * 2 + 1;
    const capped = try formatLineRanges(std.testing.allocator, &line_numbers, 0);
    defer std.testing.allocator.free(capped);
    try std.testing.expect(std.mem.startsWith(u8, capped, "1, 3, 5"));
    try std.testing.expect(std.mem.endsWith(u8, capped, ", and 5 more"));
}

test "whitespace-only lines keep adjusted whitespace" {
    const converted = try runMatch("  one\n   \n  two\n", .{ .width = 4, .char = ' ', .start_width = 4 }, .{ .width = 2, .char = ' ', .start_width = 2 });
    defer std.testing.allocator.free(converted);
    try std.testing.expectEqualStrings("    one\n     \n    two\n", converted);

    const removed = try runMatch("  one\n    \n", .{ .width = 2, .char = ' ', .start_width = 0 }, .{ .width = 2, .char = ' ', .start_width = 2 });
    defer std.testing.allocator.free(removed);
    try std.testing.expectEqualStrings("one\n  \n", removed);
}
