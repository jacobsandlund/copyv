//! Legacy support added 2026-12-04 for the v0 to v1 migration.
//! Through cba210df, copyv scaled continuation lines independently. d5908489
//! preserved their alignment and changed width detection. 078014dd extended
//! detection from the selected slice to the surrounding source file.
const std = @import("std");
const indent = @import("../indent.zig");
const Indent = indent.Indent;

const Format = enum { levels, aligned_slice, aligned_file };
const formats = [_]Format{ .levels, .aligned_slice, .aligned_file };

const Source = struct {
    file: []const u8,
    bytes: []const u8,
    overrides: Indent,
};

pub const FileStyles = struct {
    file_type: indent.FileTypeIndentDefault,
    candidates: [formats.len][2]Indent,

    pub fn init(unexpanded: anytype, populated: []const u8, file_type: indent.FileTypeIndentDefault) FileStyles {
        var result: FileStyles = .{ .file_type = file_type, .candidates = undefined };
        for (formats, &result.candidates) |format, *pair| {
            pair.* = .{
                detectStyle(format, unexpanded, .{}, file_type),
                detectStyle(format, indent.WrappingLines.init(populated, 0), .{}, file_type),
            };
        }
        return result;
    }

    pub fn matchesBody(
        self: *const FileStyles,
        source: Source,
        local: []const u8,
        tag: Indent,
        file_setting: indent.Setting,
    ) bool {
        if (tag.setting == .ours or tag.setting == .theirs) return false;
        const offset = source.bytes.ptr - source.file.ptr;
        const source_start = startWidth(source.bytes, self.file_type.width);
        for (formats, self.candidates) |format, pair| {
            const lines = if (format == .aligned_file)
                indent.WrappingLines.init(source.file, if (offset == source.file.len) 0 else offset)
            else
                indent.WrappingLines.init(source.bytes, 0);
            var from = detectStyle(format, lines, source.overrides, self.file_type);
            from.start_width = source_start;
            for (pair, 0..) |style, i| {
                if (i == 1 and style.char == pair[0].char and style.width == pair[0].width) continue;
                const to = Indent{
                    .char = tag.setting.char() orelse style.char,
                    .width = tag.setting.width() orelse style.width,
                    .start_width = indent.getIndentStart(tag.start_chars, file_setting.width() orelse style.width.?),
                };
                if (matches(format, source.bytes, local, from, to)) return true;
            }
        }
        return false;
    }
};

// All three formatters measured the first prefix within the selected range
// using the destination file type's tab width.
fn startWidth(source: []const u8, tab_width: usize) usize {
    var lines = std.mem.splitScalar(u8, source, '\n');
    for (0..1000) |_| {
        const line = lines.next() orelse break;
        if (std.mem.findNone(u8, line, " \t\r")) |depth| return indent.getIndentStart(line[0..depth], tab_width);
    }
    return 0;
}

fn detectStyle(format: Format, lines_input: anytype, overrides: Indent, file_type: indent.FileTypeIndentDefault) Indent {
    var lines = lines_input;
    var spaces: usize = 0;
    var tabs: usize = 0;
    var char = overrides.char;
    var width = overrides.width;
    var previous: ?usize = if (format == .aligned_file) null else 0;
    var after_comment = false;
    var increases: [16]usize = @splat(0);
    var decreases: [16]usize = @splat(0);
    if (format == .levels) increases[file_type.width] = 1;

    for (0..1000) |_| {
        const line = lines.next() orelse break;
        if (char == null and line.len > 0) {
            switch (line[0]) {
                ' ' => spaces += 1,
                '\t' => tabs += 1,
                else => {},
            }
            if (spaces == 10) char = ' ';
            if (tabs == 10) char = '\t';
        }
        if (format == .aligned_file and lines.discontinuity) previous = null;
        const depth = std.mem.findNone(u8, line, if (format == .levels) " \t" else " \t\r") orelse continue;
        if (width == null and previous != null and depth != previous.? and !after_comment) {
            const shift = @max(depth, previous.?) - @min(depth, previous.?);
            if (shift < increases.len) {
                if (depth > previous.?) increases[shift] += 1 else decreases[shift] += 1;
                if (increases[shift] >= 6) width = shift;
            }
        }
        if (char != null and (width != null or char == '\t')) break;
        previous = depth;
        const content = line[depth..];
        after_comment = content[0] == '*' or content[0] == '-' or std.mem.startsWith(u8, content, "/*");
    }
    const detected_char = char orelse if (spaces + tabs >= 4 and tabs != spaces)
        @as(u8, if (tabs > spaces) '\t' else ' ')
    else
        file_type.char;
    const detected_width = if (detected_char == '\t') overrides.width orelse file_type.width else width orelse blk: {
        const best = std.mem.findMax(usize, &increases);
        if (format != .levels and increases[best] < 3) break :blk file_type.width;
        if (std.mem.countScalar(usize, &increases, increases[best]) == 1) break :blk best;
        const down = std.mem.findMax(usize, &decreases);
        break :blk if (format == .levels or decreases[down] >= 3) down else file_type.width;
    };
    return .{
        .char = detected_char,
        .width = detected_width,
    };
}

fn matches(format: Format, source: []const u8, local: []const u8, from: Indent, to: Indent) bool {
    // The old tie breaker could pick zero when there were no deindents.
    // There is no width conversion to reconstruct in that case.
    const from_width = from.width.?;
    const to_width = to.width.?;
    if (from_width == 0 or to_width == 0) return false;
    const from_start = from.start_width.?;
    const to_start = to.start_width.?;
    if (from.char == to.char and from_width == to_width and from_start == to_start)
        return std.mem.eql(u8, source, local);

    const to_tabs = to.char == '\t';
    const simple = from.char == to.char and (if (to_tabs)
        from_start % from_width == 0 and to_start % to_width == 0
    else
        from_width == to_width);
    var source_lines = std.mem.splitScalar(u8, source, '\n');
    var local_lines = std.mem.splitScalar(u8, local, '\n');
    var prev_source: ?usize = null;
    var prev_local: usize = 0;
    while (source_lines.next()) |line| {
        const actual = local_lines.next() orelse return false;
        const content = std.mem.trimStart(u8, line, " \t");
        const prefix = line[0 .. line.len - content.len];
        const depth = indent.getIndentStart(prefix, from_width);
        const emit_prefix = prefix.len > 0 or (line.len > 0 and from_start == 0);
        var output_depth: usize = undefined;
        if (simple and (to_tabs or std.mem.findScalar(u8, prefix, '\t') == null)) {
            const before = if (to_tabs) from_start / from_width else from_start;
            const after = if (to_tabs) to_start / to_width else to_start;
            const add = after -| before;
            const remove = @min(before -| after, prefix.len);
            const added = if (emit_prefix) add else 0;
            if (actual.len < added or !std.mem.allEqual(u8, actual[0..added], to.char.?) or
                !std.mem.eql(u8, actual[added..], line[remove..])) return false;
            const added_columns = if (to_tabs) add *| to_width else add;
            output_depth = depth - indent.getIndentStart(prefix[0..remove], from_width) +| added_columns;
        } else {
            const relative = depth -| from_start;
            const levels = relative / from_width;
            const remainder = relative % from_width;
            var tabs: usize = 0;
            if (format != .levels and remainder != 0 and prev_source != null) {
                output_depth = if (depth >= prev_source.?)
                    prev_local +| (depth - prev_source.?)
                else
                    prev_local -| (prev_source.? - depth);
                if (to_tabs) tabs = output_depth / to_width;
            } else {
                output_depth = to_start +| levels *| to_width +| remainder;
                if (to_tabs) tabs = to_start / to_width +| levels;
            }
            const spaces = if (emit_prefix) output_depth -| tabs *| to_width else 0;
            if (!matchesPrefix(actual, if (emit_prefix) tabs else 0, spaces, content)) return false;
        }
        if (content.len > 0) {
            prev_source = depth;
            prev_local = output_depth;
        }
    }
    return local_lines.next() == null;
}

fn matchesPrefix(actual: []const u8, tabs: usize, spaces: usize, content: []const u8) bool {
    return actual.len >= tabs and actual.len - tabs >= spaces and
        std.mem.allEqual(u8, actual[0..tabs], '\t') and
        std.mem.allEqual(u8, actual[tabs..][0..spaces], ' ') and
        std.mem.eql(u8, actual[tabs + spaces ..], content);
}
