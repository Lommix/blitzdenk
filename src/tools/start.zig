//! `start_mcp` tool: starts one configured MCP server by name and adds its
//! tools to the running session.

const std = @import("std");
const r = @import("root.zig");

pub const StartMcpTool = r.r.tools.Tool{
    .def = .{
        .name = "start_mcp",
        .description = "Start one configured MCP server by name and add its tools to this agent.",
        .prompt_snippet = "Start an MCP server",
        .parameters_schema =
        \\{"type":"object","properties":{"name":{"type":"string","description":"Configured MCP name"}},"required":["name"]}
        ,
    },
    .func = &startMcp,
};

const StartArgs = struct {
    name: []const u8,
};

fn startMcp(ctx: r.r.tools.ToolContext, call: r.r.sdk.ToolCall) r.r.sdk.ToolOutput {
    const args = r.parseArgs(StartArgs, ctx, call) orelse return r.errResult(call, "invalid JSON arguments");

    const app: *@import("../app.zig").App = @ptrCast(@alignCast(ctx.base.display.ctx.?));
    var buf: [128]u8 = undefined;
    var w = r.tui.AnsiWriter.init(&buf);
    w.styled(.{ .modifier = .{ .bold = true }, .fg = app.theme.text_hl }, "starting mcp ");
    w.styled(.{ .fg = app.theme.info, .modifier = .{ .bold = true } }, args.name);
    r.setToolStatus(ctx, call, w.finish()) catch {};

    app.lua_vm.vm_mu.lockUncancelable(ctx.io);
    defer app.lua_vm.vm_mu.unlock(ctx.io);
    const server = app.lua_vm.mcpName(args.name) orelse {
        const msg = std.fmt.allocPrint(ctx.alloc, "unknown MCP name: {s}", .{args.name}) catch "unknown MCP name";
        return r.errResult(call, msg);
    };
    app.cmd_queue.append(ctx.io, .{ .start_mcp = .{ .agent_id = ctx.base.self_id, .name = server } }) catch |err| {
        const msg = std.fmt.allocPrint(ctx.alloc, "failed to queue MCP reload: {s}", .{@errorName(err)}) catch "failed to queue MCP reload";
        return r.errResult(call, msg);
    };
    return r.okResult(call, "MCP start requested; tools will be available on the next turn");
}
