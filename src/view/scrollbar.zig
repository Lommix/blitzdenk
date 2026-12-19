const std = @import("std");
const r = @import("../root.zig");

pub const Metrics = struct { nob_top: u16, nob_h: u16 };

pub fn nobHeight(max_offset: usize, viewport: u16) u16 {
    const v: usize = viewport;
    if (v == 0) return 0;
    const total = v +| max_offset;
    return @intCast(@min(v, @max(@as(usize, 1), v * v / total)));
}

pub fn metrics(max_offset: usize, viewport: u16, offset: usize) Metrics {
    const v: usize = viewport;
    if (v == 0 or max_offset == 0) return .{ .nob_top = 0, .nob_h = 0 };
    const nob_h: usize = nobHeight(max_offset, viewport);
    const span = v - nob_h;
    const off = @min(offset, max_offset);
    const nob_top = (max_offset - off) * span / max_offset;
    return .{ .nob_top = @intCast(nob_top), .nob_h = @intCast(nob_h) };
}

pub fn draw(theme: r.app.Theme, m: Metrics, skipped: usize, x: u16, y: u16, height: u16, buf: *r.tui.Buffer) void {
    const track_style: r.tui.Style = .{ .fg = theme.muted, .modifier = .{ .dim = true } };
    const nob_style: r.tui.Style = .{ .fg = theme.info, .modifier = .{ .bold = true } };
    for (0..height) |row| {
        const track_row = skipped + row;
        const on_nob = track_row >= m.nob_top and track_row < @as(usize, m.nob_top) + m.nob_h;
        buf.set(x, y + @as(u16, @intCast(row)), if (on_nob) .{ .char = '█', .style = nob_style } else .{ .char = '│', .style = track_style });
    }
}
