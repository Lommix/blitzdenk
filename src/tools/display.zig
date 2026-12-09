//! Tool output sizing and spill handling. Owns the display caps, tail
//! truncation, UTF-8 repair, line counting, and spill-file locators for
//! oversized results.

const std = @import("std");
const artifact = @import("../artifact.zig");

pub const MAX_DISPLAY_BYTES = 32 * 1024;
pub const MAX_DISPLAY_LINES = 2000;
pub const MAX_IMAGE_BYTES = 4 * 1024 * 1024;
pub const MAX_IMAGE_BASE64_BYTES = ((MAX_IMAGE_BYTES + 2) / 3) * 4;
pub const DISPLAY_CAP_TEXT = std.fmt.comptimePrint("{d} lines or {d}KB", .{ MAX_DISPLAY_LINES, @divTrunc(MAX_DISPLAY_BYTES, 1024) });
pub const CAP_MARKER = "[Truncated: result exceeds the display cap]";

pub fn isOversized(output: []const u8, max_bytes: usize, max_lines: usize) bool {
    return output.len > max_bytes or countLines(output) > max_lines;
}

pub fn writeSpillFile(io: std.Io, alloc: std.mem.Allocator, tag: []const u8, content: []const u8) ?[]const u8 {
    const basename = std.fmt.allocPrint(alloc, "blitz-spill-{s}.txt", .{tag}) catch return null;
    defer alloc.free(basename);
    return artifact.write(io, alloc, basename, content) catch null;
}

pub fn capOutput(io: std.Io, alloc: std.mem.Allocator, tag: []const u8, output: []const u8) []const u8 {
    return capValidUtf8(io, alloc, tag, output) catch output;
}

fn capValidUtf8(io: std.Io, alloc: std.mem.Allocator, tag: []const u8, output: []const u8) ![]const u8 {
    if (isOversized(output, MAX_DISPLAY_BYTES, MAX_DISPLAY_LINES)) return capOversized(io, alloc, tag, output);
    if (std.unicode.utf8ValidateSlice(output)) return output;
    const sanitized = try std.fmt.allocPrint(alloc, "{f}", .{std.unicode.fmtUtf8(output)});
    if (!isOversized(sanitized, MAX_DISPLAY_BYTES, MAX_DISPLAY_LINES)) return sanitized;
    defer alloc.free(sanitized);
    return capOversized(io, alloc, tag, sanitized);
}

fn capOversized(io: std.Io, alloc: std.mem.Allocator, tag: []const u8, output: []const u8) ![]const u8 {
    const spill = writeSpillFile(io, alloc, tag, output);
    defer if (spill) |path| alloc.free(path);
    const notice_reserve = 512 + if (spill) |path| path.len else 0;
    const cut = collectLinesBack(output, MAX_DISPLAY_BYTES -| notice_reserve, MAX_DISPLAY_LINES -| 2);

    const with_tail = try formatTruncated(alloc, output, output[cut.start..], cut, spill);
    if (!isOversized(with_tail, MAX_DISPLAY_BYTES, MAX_DISPLAY_LINES)) return with_tail;
    alloc.free(with_tail);

    const notice_only = try formatTruncated(alloc, output, "", cut, spill);
    if (!isOversized(notice_only, MAX_DISPLAY_BYTES, MAX_DISPLAY_LINES)) return notice_only;
    alloc.free(notice_only);

    return alloc.dupe(u8, CAP_MARKER);
}

fn formatTruncated(alloc: std.mem.Allocator, output: []const u8, tail: []const u8, cut: TailCut, spill_locator: ?[]const u8) ![]const u8 {
    const kb = @divTrunc(MAX_DISPLAY_BYTES, 1024);

    var result: std.Io.Writer.Allocating = .init(alloc);
    errdefer result.deinit();
    const w = &result.writer;
    if (tail.len > 0) try w.print("{f}\n\n", .{std.unicode.fmtUtf8(tail)});
    try w.print("[Truncated: kept tail {d} of {d} lines (", .{ countLines(tail), countLines(output) });
    if (cut.byte_bound and cut.line_bound) {
        try w.print("{d}-line and {d}KB caps", .{ MAX_DISPLAY_LINES, kb });
    } else if (cut.byte_bound) {
        try w.print("{d}KB cap", .{kb});
    } else {
        try w.print("{d}-line cap", .{MAX_DISPLAY_LINES});
    }
    try w.writeByte(')');
    if (spill_locator) |path| try w.print(". Full result saved at: {s} — call read with offset/limit to page through it.", .{path});
    try w.writeByte(']');
    return result.toOwnedSlice();
}

/// Collect trailing lines from the end of `output`: the last `max_lines`
/// lines (matching `countLines` semantics), byte-clamped to `max_bytes` from
/// the end, then advanced to a line boundary. `byte_bound` reports whether
/// the byte clamp actually cut the kept tail.
const TailCut = struct { start: usize, line_bound: bool, byte_bound: bool };

fn collectLinesBack(output: []const u8, max_bytes: usize, max_lines: usize) TailCut {
    const total = countLines(output);
    const line_bound = total > max_lines;
    var line_start: usize = 0;
    if (line_bound) {
        const target_line = total - max_lines; // 0-based index of first kept line
        var line_idx: usize = 0;
        var i: usize = 0;
        while (i < output.len and line_idx < target_line) : (i += 1) {
            if (output[i] == '\n') {
                line_idx += 1;
                line_start = i + 1;
            }
        }
    }
    if (output.len - line_start <= max_bytes)
        return .{ .start = line_start, .line_bound = line_bound, .byte_bound = false };
    const floor = output.len - max_bytes;
    var tail_start = utf8Floor(output, floor);
    if (tail_start == 0) tail_start = floor;
    if (output[tail_start - 1] != '\n') {
        if (std.mem.indexOfScalarPos(u8, output, tail_start, '\n')) |nl| tail_start = nl + 1;
    }
    if (tail_start < line_start) tail_start = line_start;
    return .{ .start = tail_start, .line_bound = line_bound, .byte_bound = true };
}

/// Walk end back so it never splits a multi-byte UTF-8 sequence.
fn utf8Floor(s: []const u8, end: usize) usize {
    var i = @min(end, s.len);
    if (i == s.len) return i;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

pub fn countLines(output: []const u8) usize {
    var lines: usize = 0;
    var pos: usize = 0;
    while (pos < output.len) {
        lines += 1;
        if (std.mem.indexOfScalar(u8, output[pos..], '\n')) |nl| {
            pos += nl + 1;
        } else {
            break;
        }
    }
    return lines;
}
