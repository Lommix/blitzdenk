const std = @import("std");
const r = @import("../root.zig");
const App = r.app.App;
const blocks = @import("blocks.zig");
const scrollbar = @import("scrollbar.zig");

pub const body_rows_max: usize = 100;

const tab_spaces = "    ";

const body_padding: r.tui.Padding = .{ .left = 1, .right = 2 };

pub const Key = struct {
    kind: Kind,
    id: []const u8 = "",
    index: usize = 0,

    pub const Kind = enum { run, result, diff, handoff };

    pub const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            var hasher = std.hash.Wyhash.init(@backingInt(key.kind));
            hasher.update(std.mem.asBytes(&key.index));
            hasher.update(key.id);
            return hasher.final();
        }

        pub fn eql(_: Context, a: Key, b: Key) bool {
            return a.kind == b.kind and a.index == b.index and std.mem.eql(u8, a.id, b.id);
        }
    };

    fn openByDefault(self: Key, flags: r.app.AppFlags) bool {
        return self.kind == .diff and flags.show_diffs;
    }
};

pub const Fold = struct {
    key: Key,
    entry: usize,
    open: bool,
};

pub const Hit = struct {
    rect: r.tui.Rect,
    fold: Fold,
    target: Target,

    pub const Target = union(enum) {
        head,
        body: usize,
    };
};

const FoldState = struct {
    flipped: bool = false,
    scroll: usize = 0,
};

pub const Store = struct {
    states: std.HashMapUnmanaged(Key, FoldState, Key.Context, std.hash_map.default_max_load_percentage) = .empty,
    hits: std.ArrayList(Hit) = .empty,

    pub fn deinit(self: *Store, gpa: std.mem.Allocator) void {
        self.clearHits(gpa);
        self.hits.deinit(gpa);
    }

    pub fn reset(self: *Store, gpa: std.mem.Allocator) void {
        self.states = .empty;
        self.clearHits(gpa);
    }

    pub fn clearHits(self: *Store, gpa: std.mem.Allocator) void {
        for (self.hits.items) |hit| gpa.free(hit.fold.key.id);
        self.hits.clearRetainingCapacity();
    }

    pub fn recordHit(self: *Store, gpa: std.mem.Allocator, rect: r.tui.Rect, fold: Fold, target: Hit.Target) void {
        const id = gpa.dupe(u8, fold.key.id) catch return;
        var owned = fold;
        owned.key.id = id;
        self.hits.append(gpa, .{ .rect = rect, .fold = owned, .target = target }) catch gpa.free(id);
    }

    pub fn resolve(self: *const Store, key: Key, entry: usize, flags: r.app.AppFlags) Fold {
        const flipped = if (self.states.get(key)) |state| state.flipped else false;
        return .{ .key = key, .entry = entry, .open = key.openByDefault(flags) != flipped };
    }

    pub fn scroll(self: *const Store, key: Key) usize {
        return if (self.states.get(key)) |state| state.scroll else 0;
    }

    fn stateFor(self: *Store, session_alloc: std.mem.Allocator, key: Key) !*FoldState {
        if (self.states.getPtr(key)) |state| return state;
        var owned = key;
        owned.id = try session_alloc.dupe(u8, key.id);
        const slot = try self.states.getOrPutValue(session_alloc, owned, .{});
        return slot.value_ptr;
    }

    fn hitAt(self: *const Store, x: u16, y: u16, target: std.meta.Tag(Hit.Target)) ?Hit {
        for (self.hits.items) |hit| {
            if (hit.target == target and hit.rect.contains(x, y)) return hit;
        }
        return null;
    }
};

pub fn toggleAt(app: *App, x: u16, y: u16) bool {
    app.mu.lockUncancelable(app.io);
    defer app.mu.unlock(app.io);
    const hit = app.view.folds.hitAt(x, y, .head) orelse return false;
    toggle(app, hit.fold);
    return true;
}

pub fn toggle(app: *App, fold: Fold) void {
    const state = app.view.folds.stateFor(app.sessionAlloc(), fold.key) catch return;
    state.flipped = !state.flipped;
    if (!fold.open and app.view.auto_scroll) {
        app.view.auto_scroll = false;
        app.view.scroll_offset = 0;
    }
    if (fold.key.kind == .run) app.view.invalidateFrom(fold.entry) else app.view.invalidateEntry(fold.entry);
    app.dirty = true;
}

pub fn scrollAt(app: *App, x: u16, y: u16, delta: i32) bool {
    app.mu.lockUncancelable(app.io);
    defer app.mu.unlock(app.io);
    const hit = app.view.folds.hitAt(x, y, .body) orelse return false;
    const state = app.view.folds.stateFor(app.sessionAlloc(), hit.fold.key) catch return false;
    const current = @min(state.scroll, hit.target.body);
    const distance: usize = @abs(delta);
    const next = if (delta < 0) current -| distance else @min(current +| distance, hit.target.body);
    if (next == current) return false;
    state.scroll = next;
    app.dirty = true;
    return true;
}

pub const Body = union(enum) {
    result: []const u8,
    diff: r.app.TimelinePart.DiffEntry,
    markdown: []const u8,

    fn pushSummary(self: Body, arena: std.mem.Allocator, theme: r.app.Theme, line: *r.tui.Line) !void {
        const muted: r.tui.Style = .{ .fg = theme.muted };
        switch (self) {
            .result, .markdown => |text| {
                const count = r.tools.countLines(text);
                try line.pushSpanPrint(arena, "{d} {s}", .{ count, if (count == 1) "line" else "lines" }, muted);
            },
            .diff => |diff| {
                const bold: @FieldType(r.tui.Style, "modifier") = .{ .bold = true };
                var stat: r.tools.DiffStat = .{};
                for (diff.diff_lines) |diff_line| switch (diff_line.kind) {
                    .addition => stat.insertions += 1,
                    .deletion => stat.deletions += 1,
                    .context, .header => {},
                };
                if (stat.insertions > 0) try line.pushSpanPrint(arena, "+{d} ", .{stat.insertions}, .{ .fg = theme.diff_add, .modifier = bold });
                if (stat.deletions > 0) try line.pushSpanPrint(arena, "-{d} ", .{stat.deletions}, .{ .fg = theme.diff_remove, .modifier = bold });
                if (stat.total() == 0) try line.pushSpan(arena, .{ .content = "0 ", .style = muted });
                try line.pushSpan(arena, .{ .content = "lines", .style = muted });
            },
        }
    }

    fn paragraph(self: Body, arena: std.mem.Allocator, app: *App, inner_w: u16) !r.tui.Paragraph {
        const border_cols = 1;
        const text_w = inner_w -| border_cols -| body_padding.left -| body_padding.right;
        var p: r.tui.Paragraph = switch (self) {
            .diff => |diff| blocks.buildDiffParagraph(arena, app, diff),
            .result, .markdown => .{
                .border = .single,
                .sides = .left_only,
                .style = .{ .fg = app.theme.border, .bg = app.theme.diff_surface },
            },
        };
        p.padding = if (self == .diff) .{ .right = body_padding.right } else body_padding;
        switch (self) {
            .diff => {},
            .result => |text| try appendResultText(arena, &p, text, app.theme.text),
            .markdown => |text| try blocks.appendMarkdownText(&p, app.gpa, arena, text, text_w, app.theme),
        }
        return p;
    }
};

fn appendResultText(arena: std.mem.Allocator, p: *r.tui.Paragraph, text: []const u8, color: r.tui.Color) !void {
    const style: r.tui.Style = .{ .fg = color };
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\r\n"), '\n');
    while (it.next()) |raw| {
        const trimmed = std.mem.trimEnd(u8, raw, "\r");
        const spaced = if (std.mem.indexOfScalar(u8, trimmed, '\t') == null) trimmed else try std.mem.replaceOwned(u8, arena, trimmed, "\t", tab_spaces);
        var line = r.tui.Line{ .style = style };
        if (std.mem.indexOfScalar(u8, spaced, 0x1b) == null) {
            try line.pushText(arena, spaced, style);
        } else {
            const parsed = try r.tui.Text.fromAnsi(arena, spaced);
            for (parsed.lines.items) |styled| for (styled.spans.items) |span| {
                var resolved = span.style;
                if (resolved.fg == .reset) resolved.fg = color;
                try line.pushText(arena, span.content, resolved);
            };
        }
        try p.lines.append(arena, line);
    }
}

pub const Row = struct {
    fold: Fold,
    body: Body,
    rail: []const u8 = "",
    last: bool = true,
    label: []const u8 = "",
};

pub fn appendRow(arena: std.mem.Allocator, theme: r.app.Theme, p: *r.tui.Paragraph, row: Row) !void {
    const muted: r.tui.Style = .{ .fg = theme.muted };
    var line = r.tui.Line{};
    try line.pushSpan(arena, .{ .content = row.rail, .style = muted });
    try line.pushSpan(arena, .{ .content = if (row.last) " " ++ r.tui.icon.box_bl ++ " " else " " ++ r.tui.icon.box_t_right ++ " ", .style = muted });
    try line.pushSpan(arena, .{ .content = if (row.fold.open) "▾ " else "▸ ", .style = muted });
    try row.body.pushSummary(arena, theme, &line);
    if (row.label.len > 0) {
        try line.pushSpan(arena, .{ .content = " " });
        try line.pushSpan(arena, .{ .content = row.label, .style = muted });
    }
    try p.lines.append(arena, line);
}

pub fn appendFolded(
    arena: std.mem.Allocator,
    out: *std.ArrayList(blocks.RenderParagraphItem),
    total: *usize,
    app: *App,
    head: blocks.RenderParagraphItem,
    row: ?Row,
    inner_w: u16,
) !void {
    var item = head;
    if (row) |value| {
        item.fold = value.fold;
        if (value.fold.open) {
            var body = try value.body.paragraph(arena, app, inner_w);
            if (body.prewrap(arena, inner_w)) {
                try blocks.push(arena, out, total, .{ .p = body, .kind = .body, .fold = value.fold }, inner_w);
            }
            item.p.padding.bottom = 0;
        }
    }
    try blocks.push(arena, out, total, item, inner_w);
}

pub const Viewport = struct {
    scroll: usize,
    hidden: usize,

    pub fn of(store: *const Store, item: blocks.RenderParagraphItem) ?Viewport {
        if (item.kind != .body) return null;
        const fold = item.fold orelse return null;
        const hidden = item.p.lines.items.len -| item.h;
        return .{ .scroll = @min(store.scroll(fold.key), hidden), .hidden = hidden };
    }

    pub fn drawScrollbar(self: Viewport, theme: r.app.Theme, rows: usize, skipped: usize, visible: r.tui.Rect, buf: *r.tui.Buffer) void {
        if (self.hidden == 0 or visible.width == 0) return;
        const metrics = scrollbar.metrics(self.hidden, @intCast(rows), self.hidden - self.scroll);
        scrollbar.draw(theme, metrics, skipped, visible.x + visible.width - 1, visible.y, visible.height, buf);
    }
};
