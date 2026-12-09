//! Tool execution context and installation. Owns `BaseContext`, `Context`,
//! `Definition`, and the SDK trampoline that binds agent, permissions, display
//! and output caps.

const std = @import("std");
const sdk = @import("blitz-sdk");
const exec = @import("exec");
const display = @import("display.zig");
const AgentId = @import("agent-id").AgentId;
const permissions = @import("permissions");
const agent_mod = @import("../agent.zig");
const registry_mod = @import("../agent_registry.zig");
const App = @import("../app.zig").App;

pub const Owner = struct {
    agent_id: AgentId,
    call_id: []const u8,
};

pub const BaseContext = struct {
    registry: *registry_mod.Registry,
    exec_pool: *exec.CmdPool,
    self_id: AgentId,
    cwd: []const u8,
    permissions: permissions.Handler = .{},
    app: *App,
    owner: ?Owner = null,
};

pub const Context = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    base: BaseContext,

    pub fn agent(self: Context) *agent_mod.Agent {
        return self.base.registry.get(self.base.self_id).?;
    }

    pub fn cancellation(self: Context) ?*sdk.CancellationToken {
        const current_agent = self.base.registry.get(self.base.self_id) orelse return null;
        const task = if (current_agent.task) |*value| value else return null;
        return &task.cancellation;
    }

    pub fn isCanceled(self: Context) bool {
        const token = self.cancellation() orelse return true;
        return token.isCancelled();
    }

    /// An `.answers` result owns its custom-message text; the caller frees
    /// it with `Answers.deinit`.
    pub fn requestPermission(self: Context, call: sdk.ToolCall, payload: permissions.Payload) permissions.State {
        if (self.base.permissions.request == null) return .denied;
        var request = permissions.Request{
            .agent_id = self.base.self_id,
            .call_id = call.id,
            .tool_name = call.name,
            .tool_input = call.input,
            .payload = payload,
        };
        self.base.permissions.send(&request);
        request.event.wait(self.io) catch return .denied;
        if (self.isCanceled()) {
            if (request.state == .answers) request.state.answers.deinit();
            return .denied;
        }
        return request.state;
    }

    pub fn app(self: Context) *App {
        return self.base.app;
    }

    pub fn owner(self: Context, call_id: []const u8) Owner {
        return self.base.owner orelse .{ .agent_id = self.base.self_id, .call_id = call_id };
    }
};

pub const ToolFn = *const fn (Context, sdk.ToolCall) sdk.ToolOutput;

pub const DefinitionMeta = struct {
    name: []const u8,
    description: []const u8 = "",
    parameters_schema: []const u8 = "{}",
    prompt_snippet: ?[]const u8 = null,
    prompt_guidelines: ?[]const u8 = null,
    requires_vision: bool = false,
    nested_tools: ?[]const []const u8 = null,
};

pub const Definition = struct {
    /// Pool key when it differs from `def.name`, so variants exposed under one
    /// name can coexist in the pool.
    id: ?[]const u8 = null,
    def: DefinitionMeta,
    func: ToolFn,

    pub fn key(self: Definition) []const u8 {
        return self.id orelse self.def.name;
    }
};

const Binding = struct {
    base: BaseContext,
    execute: ToolFn,
};

pub const InstallMode = enum { idle, live };

pub fn install(agent: *agent_mod.Agent, base: BaseContext, definitions: []const Definition, mode: InstallMode) !void {
    const alloc = agent.state_arena.allocator();
    const bindings = try alloc.alloc(Binding, definitions.len);
    const tools = try alloc.alloc(sdk.Tool, definitions.len);
    for (definitions, 0..) |definition, index| {
        bindings[index] = .{ .base = base, .execute = definition.func };
        tools[index] = .{
            .name = definition.def.name,
            .description = definition.def.description,
            .input_schema = definition.def.parameters_schema,
            .execute = trampoline,
            .execute_ctx = &bindings[index],
        };
    }
    switch (mode) {
        .idle => try agent.setTools(tools),
        .live => try agent.setToolsLive(tools),
    }
}

pub fn nestedTool(name: []const u8, func: ToolFn, base: BaseContext, alloc: std.mem.Allocator) !sdk.Tool {
    const binding = try alloc.create(Binding);
    binding.* = .{ .base = base, .execute = func };
    return .{ .name = name, .execute = trampoline, .execute_ctx = binding };
}

pub fn runWithOwner(tool: sdk.Tool, alloc: std.mem.Allocator, io: std.Io, call: sdk.ToolCall, owner: Owner) !sdk.ToolOutput {
    if (tool.execute != trampoline) {
        var output = try tool.run(alloc, io, call);
        output.content = display.capOutput(io, alloc, call.id, output.content);
        return output;
    }
    const binding: *const Binding = @ptrCast(@alignCast(tool.execute_ctx.?));
    var base = binding.base;
    base.owner = owner;
    return runBound(binding.execute, .{ .alloc = alloc, .io = io, .base = base }, call);
}

fn trampoline(ctx: ?*anyopaque, alloc: std.mem.Allocator, io: std.Io, call: sdk.ToolCall) anyerror!sdk.ToolOutput {
    const binding: *Binding = @ptrCast(@alignCast(ctx.?));
    return runBound(binding.execute, .{ .alloc = alloc, .io = io, .base = binding.base }, call);
}

fn runBound(execute: ToolFn, context: Context, call: sdk.ToolCall) sdk.ToolOutput {
    var output = execute(context, call);
    output.content = display.capOutput(context.io, context.alloc, call.id, output.content);
    return output;
}

test "SDK tool trampoline preserves call context and output" {
    const Fixture = struct {
        fn execute(context: Context, call: sdk.ToolCall) sdk.ToolOutput {
            std.testing.expectEqualStrings("call", call.id) catch unreachable;
            std.testing.expectEqualStrings("{}", call.input) catch unreachable;
            std.testing.expect(context.base.registry.get(context.base.self_id) != null) catch unreachable;
            if (context.base.owner) |owner| {
                std.testing.expectEqual(context.base.self_id, owner.agent_id) catch unreachable;
                std.testing.expectEqualStrings("outer", owner.call_id) catch unreachable;
            }
            return .{ .content = if (context.base.owner) |target| target.call_id else "done", .exit_loop = true };
        }

        fn foreign(ctx: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: sdk.ToolCall) anyerror!sdk.ToolOutput {
            const value: *const u8 = @ptrCast(ctx.?);
            try std.testing.expectEqual(@as(u8, 98), value.*);
            return .{ .content = "foreign" };
        }
    };

    var env = try std.process.Environ.createMap(std.testing.environ, std.testing.allocator);
    defer env.deinit();
    var exec_pool = exec.CmdPool.init(std.testing.allocator, std.testing.io, &env);
    defer exec_pool.deinit();
    var registry = registry_mod.Registry.init(std.testing.allocator, std.testing.io);
    defer registry.deinit();
    const id = registry.reserve(null).?;
    const agent = try registry.activate(id, .{
        .api_key = "key",
        .model = "model",
        .base_url = "https://example.com/v1",
        .params = .{ .openai = .{} },
    }, .{});
    try install(agent, .{
        .registry = &registry,
        .exec_pool = &exec_pool,
        .self_id = id,
        .cwd = "/tmp",
        .app = undefined,
    }, &.{.{ .def = .{ .name = "test" }, .func = Fixture.execute }}, .idle);
    const output = try agent.tools[0].run(std.testing.allocator, std.testing.io, .{ .id = "call", .name = "test", .input = "{}" });
    try std.testing.expectEqualStrings("done", output.content);
    try std.testing.expect(output.exit_loop);
    const owner = Owner{ .agent_id = id, .call_id = "outer" };
    const owned = try runWithOwner(agent.tools[0], std.testing.allocator, std.testing.io, .{ .id = "call", .name = "test", .input = "{}" }, owner);
    try std.testing.expectEqualStrings("outer", owned.content);
    const binding: *const Binding = @ptrCast(@alignCast(agent.tools[0].execute_ctx.?));
    try std.testing.expect(binding.base.owner == null);
    var foreign_context: u8 = 98;
    const foreign = try runWithOwner(.{ .name = "foreign", .execute = Fixture.foreign, .execute_ctx = &foreign_context }, std.testing.allocator, std.testing.io, .{ .id = "call", .name = "foreign", .input = "{}" }, owner);
    try std.testing.expectEqualStrings("foreign", foreign.content);
}
