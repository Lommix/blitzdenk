//! Permission dialog rendering: the ask-session widget every prompt goes
//! through, and the inline message field with its measured row count.
const std = @import("std");
const r = @import("../root.zig");
const App = r.app.App;
const composer = @import("composer.zig");

const PERM_FIELD_PROMPT: []const u8 = "> ";

const PERM_FIELD_MAX_ROWS: u16 = 10;

fn permMessageDisplay(app: *App, arena: std.mem.Allocator) ?r.clipboard.Display {
    const pm = switch (app.input_mode) {
        .perm_message => |*pm| pm,
        else => return null,
    };
    return r.clipboard.toDisplay(arena, pm.field.slice(), pm.field.cursor) catch
        .{ .text = pm.field.slice(), .cursor = pm.field.cursor };
}

/// Text columns of the permission message field inside a dialog of
/// `inner_width`: row indent, the prompt.
pub fn permFieldTextWidth(inner_width: u16) u16 {
    return composer.inputTextWidth(inner_width -| 1, composer.promptCols(PERM_FIELD_PROMPT));
}

/// Wrapped rows of the open permission message field; null while no field
/// is open.
pub fn permFieldRows(app: *App, arena: std.mem.Allocator, inner_width: u16) ?u16 {
    const display = permMessageDisplay(app, arena) orelse return null;
    const counted = r.tui.input_layout.rowCount(arena, display.text, permFieldTextWidth(inner_width)) catch 1;
    return @intCast(std.math.clamp(counted, 1, PERM_FIELD_MAX_ROWS));
}

/// Draw the open permission message field into its dialog row.
fn renderPermField(app: *App, arena: std.mem.Allocator, area: r.tui.Rect, buf: *r.tui.Buffer) void {
    const display = permMessageDisplay(app, arena) orelse return;
    composer.renderFieldWidget(app, arena, display.text, display.cursor, area, .{
        .prompt = PERM_FIELD_PROMPT,
        .prompt_style = .{ .fg = app.theme.text },
        .text = composer.fieldTextStyle(app),
    }, buf);
    if (app.screenshot != null) {
        buf.setString(area.x +| area.width -| 6, area.y, "[IMG]", .{ .fg = app.theme.ok });
    }
}

pub fn renderPermissionContent(app: *App, arena: std.mem.Allocator, area: r.tui.Rect, buf: *r.tui.Buffer) void {
    const block: r.tui.Block = .{
        .style = .{ .fg = app.theme.warn },
        .borders = .{ .bottom = true, .left = true, .right = true },
    };

    block.render(area, buf);
    const inner = block.innerArea(area);
    if (inner.width == 0 or inner.height == 0) return;

    const session = app.promptSession() orelse return;
    const field_area = r.ask_session.render(session, .{
        .accent = if (app.promptIsApproval()) app.theme.warn else app.theme.info,
        .muted = app.theme.muted,
        .text = app.theme.text,
    }, inner, permFieldRows(app, arena, inner.width), buf, &app.view.prompt_hits) orelse return;
    renderPermField(app, arena, field_area, buf);
}

pub fn promptHeight(app: *App, area_width: u16, area_height: u16, field_rows: ?u16) u16 {
    const session = app.promptSession() orelse return 9;
    return r.ask_session.widgetHeight(session.questions, area_width, area_height, field_rows);
}
