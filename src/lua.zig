//! The Lua surface: the `blitz` global table that generates meta.lua, bindings
//! for tools, hooks, commands, MCP and the canvas buffer, and the config and tool VMs.
const std = @import("std");
const builtin = @import("builtin");
const app = @import("app.zig");
const c = @import("c");
const Allocator = std.mem.Allocator;
const tui = @import("tui/root.zig");
const keys = @import("keys.zig");
const tl = @import("tools/root.zig");
const log = std.log.scoped(.lua);
const r = @import("root.zig");
const lua_state = @import("lua_state.zig");
const lua_ui = @import("lua_ui.zig");
const lua = @This();

fn hookLog(comptime level: std.log.Level, comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test) return;
    switch (level) {
        .err => log.err(fmt, args),
        .warn => log.warn(fmt, args),
        else => log.info(fmt, args),
    }
}

pub const REQ_STATUS_PENDING: c_int = 0;
pub const REQ_STATUS_APPROVED: c_int = 1;
pub const REQ_STATUS_DENIED: c_int = 2;
pub const REQ_STATUS_CHOICE: c_int = 3;
pub const REQ_STATUS_MESSAGE: c_int = 4;
pub const AWAIT_COMPLETE: c_int = 1;
pub const AWAIT_FAILED: c_int = 2;
pub const AWAIT_CANCELED: c_int = 3;
pub const AWAIT_INVALID: c_int = 4;
// ----------------------------

const LuaFnRef = struct {
    idx: c_int,
};

const LuaTableRef = struct {
    idx: c_int,
};

/// Comptime Helper to convert zig function to lua
pub fn LuaFnBind(
    comptime func: anytype,
    comptime name: []const u8,
) fn (?*c.lua_State) callconv(.c) c_int {
    const FnInfo = @typeInfo(@TypeOf(func)).@"fn";

    comptime var arg_types: [FnInfo.param_types.len]type = undefined;
    inline for (FnInfo.param_types, 0..) |p, i| arg_types[i] = p.?;
    const Args = @Tuple(&arg_types);

    return struct {
        fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
            const state = L orelse @panic("lua vm gone? What happened");

            var args: Args = undefined;
            var offset: c_int = 1;

            inline for (FnInfo.param_types, 0..) |p, i| {
                switch (p.?) {
                    *r.app.App => {
                        @field(args, std.fmt.comptimePrint("{}", .{i})) = requireAppFromRegistry(state, "failed to get app") orelse return 0;
                    },
                    *c.lua_State => {
                        @field(args, std.fmt.comptimePrint("{}", .{i})) = state;
                    },
                    else => |any| {
                        const vm = requireVm(state, "failed to get lua vm") orelse return 0;

                        switch (readAnyValueAlloc(any, state, name, @as(c_int, offset), vm.luaArena())) {
                            .ok => |val| {
                                @field(args, std.fmt.comptimePrint("{}", .{i})) = val;
                            },
                            .err => |msg| {
                                _ = c.luaL_error(state, "%s", msg.ptr);
                                return 0;
                            },
                        }

                        offset += 1;
                    },
                }
            }

            if (FnInfo.return_type) |ret_type| {
                const RetInfo = @typeInfo(ret_type);
                const ret: ret_type = @call(.auto, func, args);

                switch (RetInfo) {
                    .error_union => |eun| {
                        const value = ret catch |err| {
                            _ = c.luaL_error(state, "function '" ++ name ++ "' failed with '%s'", @errorName(err).ptr);
                            return 0;
                        };

                        const Info = @typeInfo(eun.payload);
                        switch (Info) {
                            .void => return 0,
                            .@"struct" => |str| {
                                if (str.is_tuple) {
                                    inline for (value) |s| {
                                        pushAny(state, s);
                                    }
                                    return value.len;
                                }

                                pushAny(state, value);
                                return 1;
                            },
                            else => {
                                pushAny(state, value);
                                return 1;
                            },
                        }
                    },
                    else => @compileError("must return error union"),
                }
            }
        }
    }.lua_fn;
}

pub const LuaType = union(enum) {
    raw: []const u8,
    raw_refs: struct {
        text: []const u8,
        refs: []const LuaType = &.{},
    },
    boolean,
    integer,
    number,
    string,
    table,
    table_def: struct {
        name: []const u8,
        fields: []const Field,
    },
    function: struct {
        args: []const Field = &.{},
        ret: ?*const LuaType = null,
        fn_ptr: c.lua_CFunction = null,
    },
    any,

    pub const Value = union(enum) {
        integer: c.lua_Integer,
        string: []const u8,
        strings: []const []const u8,
    };

    pub const Field = struct {
        name: []const u8,
        ty: LuaType,
        desc: ?[]const u8 = null,
        optional: bool = false,
        value: ?Value = null,
    };
};

const LuaInteger: LuaType = .integer;
const LuaTable: LuaType = .table;
const LuaBool: LuaType = .boolean;
const LuaNumber: LuaType = .number;
const LuaString: LuaType = .string;
const LuaAny: LuaType = .any;
const AgentIdOrNilDef = LuaType{ .raw = "integer|nil" };
const StringOrNilDef = LuaType{ .raw = "string|nil" };
const JsonEncodeRet = LuaType{ .raw = "string|nil, boolean" };
const JsonDecodeRet = LuaType{ .raw = "any, boolean" };
const Base64Ret = LuaType{ .raw = "string|nil, boolean" };

const StringListDef = LuaType{ .raw = "string[]" };
const AgentTypeListDef = LuaType{ .raw = "integer[]" };
/// Tool names or toolsets, nested lists are flattened.
const ToolNamesDef = LuaType{ .raw = "(string|string[])[]" };
const CapabilityRuleListDef = LuaType{ .raw_refs = .{ .text = "BlitzCapabilityRule[]", .refs = &.{CapabilityRuleDef} } };
const CapabilityRuleDef = LuaType{ .table_def = .{ .name = "BlitzCapabilityRule", .fields = &.{
    .{ .name = "binary", .ty = LuaType.string, .desc = "binary resolved on PATH" },
    .{ .name = "rule", .ty = LuaType.string, .desc = "prompt line added when the binary exists" },
} } };
const ToolResultDef = LuaType{ .table_def = .{ .name = "BlitzToolResult", .fields = &.{
    .{ .name = "msg", .ty = LuaType.string, .optional = true, .desc = "Tool result text. Above 32KB or 2000 lines the tail is kept and the full text spills to a file with a locator." },
    .{ .name = "img", .ty = LuaType.table, .optional = true, .desc = "{ media_type = string, data = string }; data is base64, decoded size capped at 4MB" },
    .{ .name = "exit_loop", .ty = LuaType.boolean, .optional = true },
} } };
const AgentIdDef: LuaType = .integer;
const CtxDef = LuaType{ .table_def = .{ .name = "BlitzCtx", .fields = &.{
    .{ .name = "cwd", .ty = LuaType.string, .desc = "Working directory for tool file operations." },
    .{ .name = "agent_id", .ty = AgentIdDef },
    .{ .name = "state", .ty = LuaType.table },
    .{ .name = "tools", .ty = LuaType{ .raw = "string[]|nil" }, .optional = true, .desc = "Exposed names of the granted tools that resolved for this call, in grant order, first wins on a shared name. Nil when the tool has no grant list." },
    .{ .name = "set_status", .ty = LuaType{ .raw = "fun(self: BlitzCtx, msg: string)" }, .desc = "Set the tool status text. May contain ANSI SGR escape codes for styling, and newlines for multiple lines." },
    .{ .name = "set_child_id", .ty = LuaType{ .raw = "fun(self: BlitzCtx, agent_id: integer)" } },
    .{ .name = "approve", .ty = LuaType{ .raw = "fun(self: BlitzCtx, description: string): integer, string|nil" } },
    .{ .name = "ask", .ty = LuaType{ .raw_refs = .{ .text = "fun(self: BlitzCtx, request: BlitzAskRequest): integer, BlitzAskPick[][]|nil", .refs = &.{ AskRequestDef, AskAnswersOrNilDef } } }, .desc = std.fmt.comptimePrint("Ask the user up to {d} independent multiple-choice questions in one request. Returns REQ_STATUS_CHOICE and one pick list per question, or REQ_STATUS_DENIED and nil when canceled. Each pick carries text and a 1-based index; a custom message pick has no index.", .{r.permissions.MAX_QUESTIONS}) },
    .{ .name = "call", .ty = LuaType{ .raw = "fun(self: BlitzCtx, name: string, args: table): string, { media_type: string, data: string }?" }, .desc = "Run one tool of this agent. Returns the tool result text and, when the tool produced an image (for example read on a png), a second value { media_type, data } with base64 data. Pass that table as `img` in the tool return to show it to the model. When it exceeds 32KB or 2000 lines, the tail is kept, the full text spills to a file, and the locator is appended. Returns the nested error text on failure. A tool without a grant list cannot call itself; one with a grant list can only call granted tools." },
    .{ .name = "batch", .ty = LuaType{ .raw = "fun(self: BlitzCtx, requests: table): string[], table<integer, { media_type: string, data: string }>" }, .desc = "Run an array of { name, args } requests in parallel, at most 8 concurrent. Returns one tail-capped result text per request, in input order, and a second table mapping request index to its image { media_type, data } for requests that produced one. A failed item does not abort the batch." },
} } };
const CallDef = LuaType{ .table_def = .{ .name = "BlitzCall", .fields = &.{
    .{ .name = "id", .ty = LuaType.string },
    .{ .name = "name", .ty = LuaType.string },
    .{ .name = "arguments", .ty = LuaType.table },
} } };
const ToolArgDef = LuaType{ .table_def = .{ .name = "BlitzArgDef", .fields = &.{
    .{ .name = "type", .ty = LuaType.string },
    .{ .name = "description", .ty = LuaType.string },
    .{ .name = "required", .ty = LuaType.boolean, .optional = true },
} } };
const TokenUsageDef = LuaType{ .table_def = .{ .name = "BlitzTokenUsage", .fields = &.{
    .{ .name = "input", .ty = LuaType.integer },
    .{ .name = "output", .ty = LuaType.integer },
    .{ .name = "cache", .ty = LuaType.integer },
    .{ .name = "cache_creation", .ty = LuaType.integer },
    .{ .name = "cost", .ty = LuaType.number, .desc = "total lifetime cost in USD" },
} } };
const AgentRowDef = LuaType{ .table_def = .{ .name = "BlitzAgentRow", .fields = &.{
    .{ .name = "agent_id", .ty = AgentIdDef, .desc = "packed agent id" },
    .{ .name = "name", .ty = LuaType.string, .desc = "agent type name" },
    .{ .name = "task", .ty = LuaType.string, .desc = "task description set at spawn time" },
    .{ .name = "state", .ty = LuaType.string, .desc = "running|thinking|writing|calling|processing|retrying|compacting|waiting|idle|complete|canceled|failed" },
    .{ .name = "ctx", .ty = LuaType.integer, .desc = "context fill in percent" },
    .{ .name = "context_tokens", .ty = LuaType.integer, .desc = "tokens used in the context window" },
    .{ .name = "context_limit", .ty = LuaType.integer, .desc = "context window size in tokens" },
    .{ .name = "model", .ty = LuaType.string, .desc = "model id the agent runs on" },
    .{ .name = "main", .ty = LuaType.boolean, .desc = "true when this is the main agent" },
    .{ .name = "background", .ty = LuaType.boolean, .desc = "true when the agent runs detached from the timeline" },
    .{ .name = "parent", .ty = AgentIdOrNilDef, .desc = "parent agent id, nil on roots" },
    .{ .name = "depth", .ty = LuaType.integer, .desc = "agent depth (0 = main)" },
    .{ .name = "tps", .ty = LuaType.number, .desc = "output tokens per second, live while a run streams" },
    .{ .name = "queued", .ty = LuaType.integer, .desc = "messages waiting in the agent queue" },
    .{ .name = "last_active", .ty = LuaType.integer, .desc = "unix epoch milliseconds of the last provider request, 0 if none" },
} } };
const AgentRowListDef = LuaType{ .raw_refs = .{ .text = "BlitzAgentRow[]", .refs = &.{AgentRowDef} } };

const HistoryRowDef = LuaType{ .table_def = .{ .name = "BlitzHistoryRow", .fields = &.{
    .{ .name = "role", .ty = LuaType.string, .desc = "system, developer, user, agent or tool" },
    .{ .name = "text", .ty = LuaType.string, .desc = "flattened parts; tool calls render as 'tool_call <name> <input>', tool results as 'tool_result <name>: <output>', reasoning parts are skipped" },
} } };
const HistoryRowListDef = LuaType{ .raw_refs = .{ .text = "BlitzHistoryRow[]", .refs = &.{HistoryRowDef} } };

const HistoryBinder = struct {
    const Row = struct { role: []const u8, text: []const u8 };

    fn roleLabel(role: r.sdk.Role) []const u8 {
        return switch (role) {
            .system => "system",
            .developer => "developer",
            .user => "user",
            .assistant => "agent",
            .tool => "tool",
        };
    }

    fn renderMessage(alloc: std.mem.Allocator, message: r.sdk.Message) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (message.parts()) |part| switch (part) {
            .text => |text| try appendChunk(alloc, &out, text),
            .tool_call => |call| try appendChunk(alloc, &out, try std.fmt.allocPrint(alloc, "tool_call {s} {s}", .{ call.name, call.input })),
            .tool_result => |result| try appendChunk(alloc, &out, try std.fmt.allocPrint(alloc, "tool_result {s}: {s}", .{ result.name, result.output })),
            .image => try appendChunk(alloc, &out, "[image]"),
            .file => |file| try appendChunk(alloc, &out, try std.fmt.allocPrint(alloc, "[file {s}]", .{file.filename})),
            else => {},
        };
        return out.toOwnedSlice(alloc);
    }

    fn appendChunk(alloc: std.mem.Allocator, out: *std.ArrayList(u8), chunk: []const u8) !void {
        if (out.items.len > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, chunk);
    }

    fn rows(L: *c.lua_State, a: *r.app.App, agent_id: r.AgentId, since_checkpoint: bool) ![]Row {
        const vm = fromState(L) orelse return error.NoLuaVm;
        const alloc = vm.luaArena();
        const agent = a.registry.get(agent_id) orelse return error.AgentNotFound;
        const history = agent.history();
        const start: usize = if (since_checkpoint) @min(agent.turn_checkpoint, history.len) else 0;
        const list = try alloc.alloc(Row, history.len - start);
        for (history[start..], list) |message, *row|
            row.* = .{ .role = roleLabel(message.role), .text = try renderMessage(alloc, message) };
        return list;
    }
};
const AgentTypeRowDef = LuaType{ .table_def = .{ .name = "BlitzAgentTypeRow", .fields = &.{
    .{ .name = "agent_type", .ty = LuaType.integer, .desc = "type handle for blitz.agent.spawn" },
    .{ .name = "name", .ty = LuaType.string, .desc = "value the agent tool takes as agent_type" },
    .{ .name = "description", .ty = LuaType.string },
    .{ .name = "in_agent_tool", .ty = LuaType.boolean, .desc = "false keeps the type out of the agent tool list" },
} } };
const AgentTypeRowListDef = LuaType{ .raw_refs = .{ .text = "BlitzAgentTypeRow[]", .refs = &.{AgentTypeRowDef} } };
const ThinkingDef = LuaType{ .table_def = .{ .name = "BlitzThinking", .fields = &.{
    .{ .name = "type", .ty = LuaType.string },
    .{ .name = "budget_tokens", .ty = LuaType.integer, .optional = true },
} } };
const ModelCostDef = LuaType{ .table_def = .{ .name = "BlitzModelCost", .fields = &.{
    .{ .name = "input", .ty = LuaType.number, .desc = "price per 1M input tokens" },
    .{ .name = "output", .ty = LuaType.number, .desc = "price per 1M output tokens" },
    .{ .name = "cache", .ty = LuaType.number, .desc = "price per 1M cache-read tokens" },
} } };
const ModelDef = LuaType{ .table_def = .{ .name = "BlitzModelDef", .fields = &.{
    .{ .name = "name", .ty = LuaType.string, .desc = "the API model id" },
    .{ .name = "provider", .ty = LuaType.integer, .desc = "provider handle from add_provider" },
    .{ .name = "vision", .ty = LuaType.boolean, .optional = true, .desc = "model supports images" },
    .{ .name = "replay_reasoning", .ty = LuaType.boolean, .optional = true, .desc = "replay reasoning text as reasoning_content (deepseek/glm style); defaults true, set false to opt out" },
    .{ .name = "reasoning", .ty = LuaType.boolean, .optional = true, .desc = "model accepts the agent reasoning effort; defaults true, set false to opt out" },
    .{ .name = "temperature", .ty = LuaType.number, .optional = true },
    .{ .name = "max_tokens", .ty = LuaType.integer, .optional = true },
    .{ .name = "max_completion_tokens", .ty = LuaType.integer, .optional = true },
    .{ .name = "max_output_tokens", .ty = LuaType.integer, .optional = true },
    .{ .name = "top_p", .ty = LuaType.number, .optional = true },
    .{ .name = "top_k", .ty = LuaType.integer, .optional = true },
    .{ .name = "frequency_penalty", .ty = LuaType.number, .optional = true },
    .{ .name = "presence_penalty", .ty = LuaType.number, .optional = true },
    .{ .name = "enable_thinking", .ty = LuaType.boolean, .optional = true },
    .{ .name = "thinking", .ty = ThinkingDef, .optional = true },
    .{ .name = "prompt_caching", .ty = LuaType.boolean, .optional = true, .desc = "anthropic only: send cache_control breakpoints; defaults true, set false to opt out" },
    .{ .name = "cost", .ty = ModelCostDef, .optional = true, .desc = "price per 1M tokens; absent = free" },
} } };
const ProviderDef = LuaType{ .table_def = .{ .name = "BlitzProviderDef", .fields = &.{
    .{ .name = "type", .ty = LuaType.string, .desc = "'openai' | 'response' | 'anthropic'" },
    .{ .name = "url", .ty = LuaType.string, .desc = "the endpoint url" },
    .{ .name = "key_envar", .ty = LuaType.string, .optional = true, .desc = "the ENVAR holding the api key (not the key itself!)" },
    .{ .name = "key", .ty = LuaType.string, .optional = true, .desc = "stored api key; the envar wins when both are set" },
    .{ .name = "session_key_header", .ty = LuaType.string, .optional = true, .desc = "header name for the session cache key; empty = disabled" },
    .{ .name = "rate_limit", .ty = LuaType.integer, .optional = true, .desc = "requests per minute; 0 = unlimited" },
} } };

const theme_colors = .{
    .{"bg"},
    .{"overlay_dark"},
    .{"overlay"},
    .{"border"},
    .{"muted"},
    .{"text"},
    .{"text_hl"},
    .{"ok"},
    .{"info"},
    .{"warn"},
    .{"err"},
    .{"on_err"},
    .{"diff_surface"},
    .{"diff_add"},
    .{"diff_remove"},
    .{"role_user"},
    .{"role_agent"},
    .{"role_system"},
};

const theme_color_fields = blk: {
    var fields: [theme_colors.len]LuaType.Field = undefined;
    for (theme_colors, 0..) |binding, i| {
        fields[i] = .{ .name = binding[0], .ty = LuaType.string, .optional = true };
    }
    break :blk fields;
};

const ThemeDef = LuaType{ .table_def = .{ .name = "BlitzTheme", .fields = &theme_color_fields } };

const ThemeArg = struct {
    colors: [theme_colors.len]?[]const u8 = @splat(null),
};

fn applyTheme(a: *r.app.App, theme: ThemeArg) !void {
    const C = r.tui.Color;
    const t = &a.theme;
    inline for (theme_colors, 0..) |binding, i| {
        if (theme.colors[i]) |v| @field(t, binding[0]) = try C.parseStrHex(v);
    }
    a.dirty = true;
}

const ToolInfoDef = LuaType{ .table_def = .{ .name = "BlitzToolInfo", .fields = &.{
    .{ .name = "id", .ty = LuaType.string, .desc = "pool id of the tool" },
    .{ .name = "name", .ty = LuaType.string, .desc = "name the model sees" },
    .{ .name = "description", .ty = LuaType.string },
    .{ .name = "schema", .ty = LuaType.string, .desc = "JSON schema of the tool arguments" },
} } };
const ToolInfoListDef = LuaType{ .raw_refs = .{ .text = "BlitzToolInfo[]", .refs = &.{ToolInfoDef} } };
const ToolArgsDef = LuaType{ .raw_refs = .{ .text = "table<string, BlitzArgDef>", .refs = &.{ToolArgDef} } };
const ToolDef = LuaType{ .table_def = .{ .name = "ToolDef", .fields = &.{
    .{ .name = "name", .ty = LuaType.string },
    .{ .name = "description", .ty = LuaType.string, .desc = std.fmt.comptimePrint("At most {d} bytes. Include the arguments of any granted `tools` here; blitz.tool_info returns them.", .{MAX_TOOL_DESCRIPTION}) },
    .{ .name = "schema", .ty = LuaType.string, .optional = true },
    .{ .name = "args", .ty = ToolArgsDef, .optional = true },
    .{ .name = "snippet", .ty = LuaType.string, .optional = true },
    .{ .name = "guidelines", .ty = LuaType.string, .optional = true },
    .{ .name = "requires_vision", .ty = LuaType.boolean, .optional = true, .desc = "only offer the tool to agents whose model has vision" },
    .{ .name = "tools", .ty = ToolNamesDef, .optional = true, .desc = "Sealed grant list of tool ids and toolsets. The tool can run these through ctx:call and ctx:batch without the agent holding them, and nothing else. Absent keeps the default: ctx:call and ctx:batch run the tools of the calling agent." },
    .{ .name = "func", .ty = LuaType{ .raw_refs = .{
        .text = "fun(ctx: BlitzCtx, call: BlitzCall): BlitzToolResult",
        .refs = &.{ CtxDef, CallDef, ToolResultDef },
    } } },
} } };
const SkillFilterDef = LuaType{ .table_def = .{ .name = "BlitzSkillFilter", .fields = &.{
    .{ .name = "only", .ty = StringListDef, .optional = true, .desc = "skill names this agent may load; empty means all" },
    .{ .name = "except", .ty = StringListDef, .optional = true, .desc = "skill names this agent may not load; wins over only" },
} } };
const AgentDef = LuaType{ .table_def = .{ .name = "BlitzAgentDef", .fields = &.{
    .{ .name = "name", .ty = LuaType.string },
    .{ .name = "description", .ty = LuaType.string },
    .{ .name = "prompt", .ty = LuaType.string },
    .{ .name = "tools", .ty = ToolNamesDef, .desc = "tool names and toolsets" },
    .{ .name = "model", .ty = LuaType.integer, .optional = true, .desc = "model handle from add_model" },
    .{ .name = "effort", .ty = LuaType.string, .optional = true },
    .{ .name = "in_agent_tool", .ty = LuaType.boolean, .optional = true },
    .{ .name = "skills", .ty = LuaType{ .raw_refs = .{ .text = "boolean|BlitzSkillFilter", .refs = &.{SkillFilterDef} } }, .optional = true, .desc = "false disables all skills for this agent; a table restricts the catalogue and skill reads" },
} } };
const SkillFilterArg = struct {
    enabled: bool = true,
    only: []const []const u8 = &.{},
    except: []const []const u8 = &.{},
};
const SkillNameList = struct {
    items: []const []const u8 = &.{},
};
/// Tool name, or a list of names and nested lists (toolsets), flattened.
const ToolNameList = struct {
    items: []const []const u8 = &.{},
};
const MAX_TOOLSET_DEPTH = 8;
const MAX_TOOL_DESCRIPTION = 16 * 1024;

fn collectToolNames(state: *c.lua_State, idx: c_int, alloc: Allocator, out: *std.ArrayList([]const u8), depth: u8) ?[]const u8 {
    switch (c.lua_type(state, idx)) {
        c.LUA_TSTRING => {
            var len: usize = 0;
            const ptr = c.lua_tolstring(state, idx, &len) orelse return "tool name: failed string conversion";
            const name = alloc.dupe(u8, ptr[0..len]) catch return "oom";
            out.append(alloc, name) catch return "oom";
            return null;
        },
        c.LUA_TTABLE => {
            if (depth >= MAX_TOOLSET_DEPTH) return "toolsets nested too deep";
            const abs = c.lua_absindex(state, idx);
            for (0..c.lua_rawlen(state, abs)) |i| {
                _ = c.lua_rawgeti(state, abs, @intCast(i + 1));
                defer c.lua_pop(state, 1);
                if (collectToolNames(state, -1, alloc, out, depth + 1)) |msg| return msg;
            }
            return null;
        },
        else => return "tools must be tool names or lists of tool names",
    }
}
const AppFlagsDef = LuaType{ .table_def = .{ .name = "BlitzAppFlags", .fields = &.{
    .{ .name = "show_thinking", .ty = LuaType.boolean, .optional = true },
    .{ .name = "show_diffs", .ty = LuaType.boolean, .optional = true },
    .{ .name = "inline_images", .ty = LuaType.boolean, .optional = true },
    .{ .name = "notify_on_reload", .ty = LuaType.boolean, .optional = true },
    .{ .name = "debug_log", .ty = LuaType.boolean, .optional = true },
    .{ .name = "approval_mode", .ty = LuaType.string, .optional = true, .desc = "strict|default" },
} } };
const FlagsStrings = struct {
    show_thinking: ?bool = null,
    show_diffs: ?bool = null,
    inline_images: ?bool = null,
    notify_on_reload: ?bool = null,
    debug_log: ?bool = null,
    approval_mode: ?[]const u8 = null,
};
const McpServerDef = LuaType{ .table_def = .{ .name = "BlitzMcpServerDef", .fields = &.{
    .{ .name = "name", .ty = LuaType.string },
    .{ .name = "command", .ty = LuaType.string, .optional = true, .desc = "stdio server executable; omit when url is set" },
    .{ .name = "url", .ty = LuaType.string, .optional = true, .desc = "remote server url (streamable http); omit when command is set" },
    .{ .name = "args", .ty = StringListDef, .optional = true },
    .{ .name = "key", .ty = LuaType.string, .optional = true, .desc = "bearer token sent as Authorization header; ignored when key_envar resolves" },
    .{ .name = "key_envar", .ty = LuaType.string, .optional = true, .desc = "env var holding the bearer token; preferred over key" },
    .{ .name = "timeout", .ty = LuaType.number, .optional = true, .desc = "request timeout in seconds for url servers, 0 disables; default 300" },
    .{ .name = "tools_prefix", .ty = LuaType.string, .optional = true },
    .{ .name = "oauth", .ty = LuaType.boolean, .optional = true, .desc = "url servers only: authorize with OAuth through `/mcp connect <name>`; key and key_envar take precedence" },
    .{ .name = "client_id", .ty = LuaType.string, .optional = true, .desc = "pre-registered OAuth client id; skips dynamic client registration" },
    .{ .name = "client_secret", .ty = LuaType.string, .optional = true, .desc = "OAuth client secret for a pre-registered confidential client" },
    .{ .name = "scopes", .ty = StringListDef, .optional = true, .desc = "OAuth scopes to request; default from the server challenge or metadata" },
    .{ .name = "redirect_port", .ty = LuaType.integer, .optional = true, .desc = "loopback OAuth callback port; default 47823, ephemeral when busy" },
} } };
const SpawnAgentArgsDef = LuaType{ .table_def = .{ .name = "BlitzSpawnArgs", .fields = &.{
    .{ .name = "parent_id", .ty = AgentIdDef, .optional = true },
    .{ .name = "prompt", .ty = LuaType.string },
    .{ .name = "agent_type", .ty = LuaType.integer, .optional = true },
    .{ .name = "cwd", .ty = LuaType.string, .optional = true, .desc = "working directory of the spawned agent; a relative path resolves against the parent agent cwd" },
    .{ .name = "background", .ty = LuaType.boolean, .optional = true, .desc = "run detached from the timeline: the agent never becomes the main agent and streams nothing into it; its final answer is queued to the parent as a system reminder, spilling to a file when oversized. Use with on_complete to build silent subagents" },
    .{ .name = "task", .ty = LuaType.string, .optional = true, .desc = "short task description shown in agent listings" },
    .{ .name = "clean", .ty = LuaType.boolean, .optional = true, .desc = "bare agent: no system-reminder injections and no AGENTS.md context, so the blitz.hooks.inject hook never runs for it" },
    .{ .name = "on_complete", .ty = LuaType{ .raw = "fun(agent_id: integer, status: integer)" }, .optional = true, .desc = "runs once on the main thread when the spawned agent completes after its children; status is AWAIT_COMPLETE, AWAIT_FAILED or AWAIT_CANCELED. Closing or replacing the agent first fires AWAIT_CANCELED. Read the answer with blitz.agent.result(agent_id). Main vm only, never call blitz.agent.await inside" },
} } };
const AskQuestionDef = LuaType{ .table_def = .{ .name = "BlitzAskQuestion", .fields = &.{
    .{ .name = "header", .ty = LuaType.string, .desc = "very short label shown as a chip" },
    .{ .name = "question", .ty = LuaType.string, .desc = "the question shown above the options" },
    .{ .name = "options", .ty = StringListDef, .desc = "1-8 option labels" },
    .{ .name = "multi_select", .ty = LuaType.boolean, .optional = true, .desc = "let the user toggle several options; needs at least two options and has no custom-message row; default false" },
    .{ .name = "allow_message", .ty = LuaType.boolean, .optional = true, .desc = "single-select only: show the trailing custom-message row; default true" },
} } };
const AskQuestionListDef = LuaType{ .raw_refs = .{ .text = "BlitzAskQuestion[]", .refs = &.{AskQuestionDef} } };
const AskRequestDef = LuaType{ .table_def = .{ .name = "BlitzAskRequest", .fields = &.{
    .{ .name = "questions", .ty = AskQuestionListDef, .desc = "1-8 independent questions, answered in one widget" },
} } };
const AskPickDef = LuaType{ .table_def = .{ .name = "BlitzAskPick", .fields = &.{
    .{ .name = "text", .ty = LuaType.string, .desc = "picked option text, or the custom message" },
    .{ .name = "index", .ty = LuaType.integer, .optional = true, .desc = "1-based option index; nil on a custom message" },
} } };
const AskAnswerListDef = LuaType{ .raw_refs = .{ .text = "BlitzAskPick[]", .refs = &.{AskPickDef} } };
const AskAnswersDef = LuaType{ .raw_refs = .{ .text = "BlitzAskPick[][]", .refs = &.{ AskAnswerListDef, AskPickDef } } };
const AskAnswersOrNilDef = LuaType{ .raw_refs = .{ .text = "BlitzAskPick[][]|nil", .refs = &.{ AskAnswerListDef, AskPickDef } } };
const ShellOptsDef = LuaType{ .table_def = .{ .name = "BlitzShellOpts", .fields = &.{
    .{ .name = "cmd", .ty = LuaType.string, .desc = "the shell command to run" },
    .{ .name = "timeout", .ty = LuaType.number, .optional = true, .desc = "kill the command after this many seconds" },
} } };
pub const Blitz = LuaType{
    .table_def = .{
        .name = "Blitz",
        .fields = &.{
            .{ .name = "mcp", .ty = BlitzMcp },
            .{ .name = "json", .ty = BlitzJson },
            .{ .name = "base64", .ty = BlitzBase64 },
            .{ .name = "cmd", .ty = BlitzCmd },
            .{ .name = "agent", .ty = BlitzAgent },
            .{ .name = "cmp", .ty = BlitzCmp },
            .{ .name = "input", .ty = BlitzInput },
            .{ .name = "ui", .ty = lua_ui.BlitzUi },
            .{ .name = "tools", .ty = BlitzToolDef },
            .{ .name = "toolsets", .ty = BlitzToolsetDef },
            .{ .name = "hooks", .ty = BlitzHooks },
            .{ .name = "permissions", .ty = BlitzPermissions },
            .{ .name = "AGENT_GENERAL", .ty = LuaType.integer, .value = .{ .integer = 0 } },
            .{ .name = "REQ_STATUS_PENDING", .ty = LuaType.integer, .value = .{ .integer = lua.REQ_STATUS_PENDING } },
            .{ .name = "REQ_STATUS_APPROVED", .ty = LuaType.integer, .value = .{ .integer = lua.REQ_STATUS_APPROVED } },
            .{ .name = "REQ_STATUS_DENIED", .ty = LuaType.integer, .value = .{ .integer = lua.REQ_STATUS_DENIED } },
            .{ .name = "REQ_STATUS_CHOICE", .ty = LuaType.integer, .value = .{ .integer = lua.REQ_STATUS_CHOICE } },
            .{ .name = "REQ_STATUS_MESSAGE", .ty = LuaType.integer, .value = .{ .integer = lua.REQ_STATUS_MESSAGE } },
            .{ .name = "AWAIT_COMPLETE", .ty = LuaType.integer, .value = .{ .integer = lua.AWAIT_COMPLETE } },
            .{ .name = "AWAIT_FAILED", .ty = LuaType.integer, .value = .{ .integer = lua.AWAIT_FAILED } },
            .{ .name = "AWAIT_CANCELED", .ty = LuaType.integer, .value = .{ .integer = lua.AWAIT_CANCELED } },
            .{ .name = "AWAIT_INVALID", .ty = LuaType.integer, .value = .{ .integer = lua.AWAIT_INVALID } },
            .{
                .name = "register_tool",
                .desc = "Register a tool.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{.{ .name = "def", .ty = ToolDef }},
                        .ret = &LuaString,
                        .fn_ptr = LuaFnBind((struct {
                            fn luafn(a: *r.app.App, state: *c.lua_State, def: LuaTableRef) ![]const u8 {
                                _ = a;
                                const vm = fromState(state) orelse return error.NoLuaVm;

                                var entry: LuaToolEntry = .{};

                                entry.name_len = getStringField(state, def.idx, "name", &entry.name) orelse return error.InvalidToolName;
                                entry.description = try readToolDescription(state, def.idx, vm.luaArena());
                                if (getStringField(state, def.idx, "snippet", &entry.snippet)) |len| {
                                    entry.snippet_len = len;
                                }
                                if (getStringField(state, def.idx, "guidelines", &entry.guidelines)) |len| {
                                    entry.guidelines_len = len;
                                }
                                entry.requires_vision = switch (readAnyFieldAlloc(?bool, state, "requires_vision", def.idx, null)) {
                                    .ok => |value| value orelse false,
                                    .err => false,
                                };
                                entry.nested_tools = try readToolGrants(state, def.idx, vm.luaArena(), entry.nameSlice());

                                if (getStringField(state, def.idx, "schema", &entry.schema)) |len| {
                                    entry.schema_len = len;
                                } else {
                                    _ = c.lua_getfield(state, def.idx, "args");
                                    defer c.lua_pop(state, 1);
                                    const args_type = c.lua_type(state, -1);
                                    if (args_type == c.LUA_TTABLE) {
                                        const json = try argsTableToJsonSchema(state, -1, &entry.schema);
                                        entry.schema_len = json.len;
                                    } else if (args_type == c.LUA_TNIL) {
                                        const schema = "{\"type\":\"object\",\"properties\":{}}";
                                        @memcpy(entry.schema[0..schema.len], schema);
                                        entry.schema_len = schema.len;
                                    } else return error.InvalidToolArgs;
                                }

                                entry.L = state;
                                _ = c.lua_getfield(state, def.idx, "func");
                                if (c.lua_type(state, -1) != c.LUA_TFUNCTION) return error.InvalidToolFunc;
                                entry.func_ref = c.luaL_ref(state, c.LUA_REGISTRYINDEX);

                                c.lua_newtable(state);
                                entry.state_ref = c.luaL_ref(state, c.LUA_REGISTRYINDEX);

                                if (findEntry(vm, entry.nameSlice())) |existing| {
                                    c.luaL_unref(state, c.LUA_REGISTRYINDEX, existing.func_ref);
                                    c.luaL_unref(state, c.LUA_REGISTRYINDEX, existing.state_ref);
                                    if (!vm.is_tool_vm) log.warn("tool '{s}' registered again; the later registration wins", .{entry.nameSlice()});
                                    existing.* = entry;
                                    return existing.nameSlice();
                                }
                                if (vm.tool_entries.items.len >= MAX_LUA_TOOLS) {
                                    c.luaL_unref(state, c.LUA_REGISTRYINDEX, entry.func_ref);
                                    c.luaL_unref(state, c.LUA_REGISTRYINDEX, entry.state_ref);
                                    return error.TooManyTools;
                                }
                                vm.tool_entries.appendAssumeCapacity(entry);
                                return vm.tool_entries.items[vm.tool_entries.items.len - 1].nameSlice();
                            }
                        }).luafn, "register_tool"),
                    },
                },
            },
            .{
                .name = "add_tool",
                .desc = "Add a tool or a toolset from the tool pool to an agent type's tool set.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{ .{ .name = "agent_type", .ty = LuaType.integer }, .{ .name = "tool", .ty = LuaType{ .raw = "string|string[]" } } },
                        .fn_ptr = LuaFnBind((struct {
                            fn lua_fn(state: *c.lua_State, a: *r.app.App, agent_type_id: u32, tool: ToolNameList) !void {
                                if (try isToolVm(state)) return;
                                try a.cmd_queue.append(a.io, .{ .add_tool = .{
                                    .agent_type = try r.ContextFactory.AgentType.fromLuaInt(agent_type_id),
                                    .tool_names = tool.items,
                                } });
                            }
                        }).lua_fn, "add_tool"),
                    },
                },
            },
            .{
                .name = "tool_info",
                .desc = "Id, name, description and argument schema of tools from the tool pool, given as ids, exposed names or toolsets. Unknown tools and tools that hold grants are skipped, and a shared exposed name keeps the first. MCP tools are not loaded while the config runs. Returns an empty list inside tool VMs.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{.{ .name = "tools", .ty = LuaType{ .raw = "string|string[]" } }},
                        .ret = &ToolInfoListDef,
                        .fn_ptr = LuaFnBind((struct {
                            fn lua_fn(state: *c.lua_State, a: *r.app.App, tools: ToolNameList) ![]const ToolInfoRow {
                                const vm = fromState(state) orelse return error.NoLuaVm;
                                if (vm.is_tool_vm) return &.{};
                                const alloc = vm.luaArena();
                                var rows: std.ArrayList(ToolInfoRow) = .empty;
                                next: for (tools.items) |name| {
                                    const row: ToolInfoRow = if (a.context_factory.resolveLoaded(name)) |tool| blk: {
                                        if (tool.def.nested_tools != null) continue;
                                        break :blk .{ .id = tool.key(), .name = tool.def.name, .description = tool.def.description, .schema = tool.def.parameters_schema };
                                    } else if (findEntry(vm, name)) |entry| blk: {
                                        if (entry.nested_tools != null) continue;
                                        break :blk .{ .id = entry.nameSlice(), .name = entry.nameSlice(), .description = entry.descSlice(), .schema = entry.schemaSlice() };
                                    } else continue;
                                    for (rows.items) |taken| {
                                        if (std.mem.eql(u8, taken.name, row.name)) continue :next;
                                    }
                                    try rows.append(alloc, row);
                                }
                                return rows.items;
                            }
                        }).lua_fn, "tool_info"),
                    },
                },
            },
            .{ .name = "get_main_agent", .desc = "Return the main agent, if a session is running.", .ty = LuaType{ .function = .{ .ret = &AgentIdOrNilDef, .fn_ptr = LuaFnBind((struct {
                fn lua_fn(a: *r.app.App) !?r.AgentId {
                    return a.main_agent_id;
                }
            }).lua_fn, "get_main_agent") } } },
            .{ .name = "get_session_id", .desc = "Return the id of the recorded session, or nil until its journal holds a first record.", .ty = LuaType{ .function = .{ .ret = &StringOrNilDef, .fn_ptr = LuaFnBind((struct {
                fn lua_fn(a: *r.app.App) !?[r.session_store.ID_LEN]u8 {
                    const store = a.session_store orelse return null;
                    var id: [r.session_store.ID_LEN]u8 = undefined;
                    _ = store.currentId(&id) orelse return null;
                    return id;
                }
            }).lua_fn, "get_session_id") } } },
            .{
                .name = "export_transcript",
                .desc = "Write a recorded session of this project as a JSON transcript to path, like `blitz eval`. Takes a session id or a unique prefix; a relative path resolves against the launch directory. The journal flushes at checkpoints, so the running step of a live session can be missing.",
                .ty = LuaType{ .function = .{
                    .args = &.{ .{ .name = "session_id", .ty = LuaType.string }, .{ .name = "path", .ty = LuaType.string } },
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(a: *r.app.App, session_id: []const u8, path: []const u8) !void {
                            const store = a.session_store orelse return error.SessionNotFound;
                            var arena = std.heap.ArenaAllocator.init(a.gpa);
                            defer arena.deinit();
                            const loaded = try r.transcript.loadSession(arena.allocator(), a.io, store.base, session_id);
                            if (loaded.problem != null) return error.CorruptJournal;
                            const file = try std.Io.Dir.cwd().createFile(a.io, path, .{});
                            defer file.close(a.io);
                            var buffer: [8192]u8 = undefined;
                            var out = file.writerStreaming(a.io, &buffer);
                            try r.transcript.writeJson(arena.allocator(), &loaded, &out.interface);
                            try out.interface.writeByte('\n');
                            try out.interface.flush();
                        }
                    }).lua_fn, "export_transcript"),
                } },
            },
            .{ .name = "list_agents", .desc = "Snapshot every occupied agent slot, running and finished, as a list of BlitzAgentRow.", .ty = LuaType{ .function = .{
                .ret = &AgentRowListDef,
                .fn_ptr = LuaFnBind((struct {
                    const AgentRow = struct {
                        agent_id: r.AgentId,
                        name: []const u8,
                        task: []const u8,
                        state: []const u8,
                        ctx: u8,
                        context_tokens: u64,
                        context_limit: u64,
                        model: []const u8,
                        main: bool,
                        background: bool,
                        parent: ?r.AgentId,
                        depth: u16,
                        tps: f32,
                        queued: u32,
                        last_active: i64,
                    };

                    /// NOTE: solves the problem, revisit later
                    threadlocal var rows: [r.agent_registry.max_agents]AgentRow = undefined;

                    fn lua_fn(a: *r.app.App) ![]AgentRow {
                        var count: usize = 0;
                        for (&a.registry.slots, 0..) |*slot, index| {
                            const slot_state = slot.state.load(.acquire);
                            if (slot_state == .free or slot_state == .reserved) continue;
                            const agent = if (slot.agent) |*ag| ag else continue;
                            const id = r.AgentId{ .index = @intCast(index), .generation = slot.generation };
                            const parent: ?r.AgentId = if (agent.parent) |p| r.AgentId.unpack(p) else null;
                            rows[count] = .{
                                .agent_id = id,
                                .name = agent.name,
                                .task = agent.task_description,
                                .state = agentStateLabel(slot_state, agent),
                                .ctx = agent.contextPercent(),
                                .context_tokens = agent.contextSnapshot().tokens,
                                .context_limit = agent.context_limit,
                                .model = agent.model.languageModel().modelId(),
                                .main = if (a.main_agent_id) |main| main.pack() == id.pack() else false,
                                .background = agent.background,
                                .parent = parent,
                                .depth = agent.depth,
                                .tps = agent.tokens_per_second,
                                .queued = @intCast(agent.queued_messages.items.len),
                                .last_active = @intCast(@divTrunc(agent.last_active_ns.fetchAdd(0, .monotonic), std.time.ns_per_ms)),
                            };
                            count += 1;
                        }
                        return rows[0..count];
                    }
                }).lua_fn, "list_agents"),
            } } },
            .{ .name = "list_agent_types", .desc = "Snapshot every configured agent type as a list of BlitzAgentTypeRow, in slot order. Safe in tool vms while the config loads; agent types only change on reload.", .ty = LuaType{ .function = .{
                .ret = &AgentTypeRowListDef,
                .fn_ptr = LuaFnBind((struct {
                    const Row = struct {
                        agent_type: u32,
                        name: []const u8,
                        description: []const u8,
                        in_agent_tool: bool,
                    };

                    threadlocal var rows: [64]Row = undefined;

                    fn lua_fn(a: *r.app.App) ![]Row {
                        var count: usize = 0;
                        var i: u32 = 0;
                        const total = a.context_factory.agentSlotCount();
                        while (i < total) : (i += 1) {
                            const def = a.context_factory.agentTypeAt(i) orelse continue;
                            rows[count] = .{
                                .agent_type = i,
                                .name = def.name,
                                .description = def.description,
                                .in_agent_tool = def.in_agent_tool,
                            };
                            count += 1;
                        }
                        return rows[0..count];
                    }
                }).lua_fn, "list_agent_types"),
            } } },
            .{ .name = "get_agent_type", .desc = "Return the handle of a configured agent type by name, or nil when no type has that name.", .ty = LuaType{ .function = .{
                .args = &.{.{ .name = "name", .ty = LuaType.string }},
                .ret = &AgentIdOrNilDef,
                .fn_ptr = LuaFnBind((struct {
                    fn lua_fn(a: *r.app.App, name: []const u8) !?u32 {
                        const agent_type = a.context_factory.findAgentType(name) orelse return null;
                        return @intCast(@backingInt(agent_type));
                    }
                }).lua_fn, "get_agent_type"),
            } } },
            .{ .name = "has_tool", .desc = "Return true when the tool is in the effective tool set of an agent type. Counts listed tools and tools added to every agent.", .ty = LuaType{ .function = .{
                .args = &.{ .{ .name = "agent_type", .ty = LuaType.integer }, .{ .name = "tool", .ty = LuaType.string } },
                .ret = &LuaBool,
                .fn_ptr = LuaFnBind((struct {
                    fn lua_fn(a: *r.app.App, agent_type_id: u32, tool: []const u8) !bool {
                        const agent_type = try r.ContextFactory.AgentType.fromLuaInt(agent_type_id);
                        return a.context_factory.agentHasTool(agent_type, tool);
                    }
                }).lua_fn, "has_tool"),
            } } },
            .{
                .name = "exit_loop",
                .desc = "Exit the agent loop with a message.",
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "content", .ty = LuaType.string, .optional = true }},
                    .ret = &ToolResultDef,
                    .fn_ptr = LuaFnBind((struct {
                        const Ret = struct { exit_loop: bool, msg: []const u8 };
                        fn lua_fn(content: ?[]const u8) !Ret {
                            return .{ .exit_loop = true, .msg = content orelse "" };
                        }
                    }).lua_fn, "exit_loop"),
                } },
            },
            .{
                .name = "add_provider",
                .desc = "Register a provider.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{.{ .name = "def", .ty = ProviderDef }},
                        .ret = &LuaInteger,
                        .fn_ptr = LuaFnBind((struct {
                            const Arg = struct {
                                type: []const u8,
                                url: []const u8,
                                key_envar: ?[]const u8 = null,
                                key: ?[]const u8 = null,
                                session_key_header: ?[]const u8 = null,
                                rate_limit: ?u32 = null,
                            };

                            fn lua_fn(state: *c.lua_State, a: *r.app.App, args: Arg) !r.config.ProviderHandle {
                                if (try isToolVm(state)) return @fromBackingInt(@intCast(0));
                                const slot = a.config.reserveProvider(args.url, args.key_envar orelse "", args.key orelse "") orelse return error.MaxProviderReached;
                                slot.rate_limit = args.rate_limit orelse 0;
                                if (args.session_key_header) |header| if (!slot.setSessionKeyHeader(header)) return error.SessionHeaderTooLong;

                                const ptype: r.models.Kind = blk: {
                                    if (std.mem.eql(u8, args.type, "openai")) break :blk .openai;
                                    if (std.mem.eql(u8, args.type, "response")) break :blk .response;
                                    if (std.mem.eql(u8, args.type, "anthropic")) break :blk .anthropic;
                                    return error.UnknownProviderType;
                                };
                                slot.kind = ptype;

                                return a.config.commitProvider();
                            }
                        }).lua_fn, "add_provider"),
                    },
                },
            },
            .{
                .name = "add_model",
                .desc = "Register a model with provider, vision capability and cost.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{.{ .name = "def", .ty = ModelDef }},
                        .ret = &LuaInteger,
                        .fn_ptr = LuaFnBind((struct {
                            const Arg = struct {
                                name: []const u8,
                                provider: u32,
                                vision: ?bool = null,
                                replay_reasoning: ?bool = null,
                                reasoning: ?bool = null,
                                temperature: ?f32 = null,
                                max_tokens: ?u32 = null,
                                max_completion_tokens: ?u32 = null,
                                max_output_tokens: ?u32 = null,
                                top_p: ?f32 = null,
                                top_k: ?u32 = null,
                                frequency_penalty: ?f32 = null,
                                presence_penalty: ?f32 = null,
                                enable_thinking: ?bool = null,
                                thinking: ?r.models.Thinking = null,
                                prompt_caching: ?bool = null,
                                cost: ?r.config.ModelCost = null,
                            };

                            fn lua_fn(state: *c.lua_State, a: *r.app.App, args: Arg) !r.config.ModelHandle {
                                if (try isToolVm(state)) return @fromBackingInt(@intCast(0));
                                const handle: r.config.ProviderHandle = @fromBackingInt(@intCast(args.provider));
                                const provider = a.config.getProvider(handle) orelse return error.UnknownProvider;
                                const params: r.models.ModelParams = switch (provider.kind) {
                                    .openai => .{ .openai = .{
                                        .temperature = args.temperature,
                                        .max_tokens = args.max_tokens orelse args.max_output_tokens,
                                        .max_completion_tokens = args.max_completion_tokens,
                                        .enable_thinking = args.enable_thinking,
                                        .thinking = args.thinking,
                                        .top_p = args.top_p,
                                        .top_k = args.top_k,
                                        .frequency_penalty = args.frequency_penalty,
                                        .presence_penalty = args.presence_penalty,
                                    } },
                                    .response => .{ .response = .{
                                        .temperature = args.temperature,
                                        .max_output_tokens = args.max_output_tokens orelse args.max_tokens,
                                        .top_p = args.top_p,
                                    } },
                                    .anthropic => .{ .anthropic = .{
                                        .max_tokens = args.max_tokens orelse 16_384,
                                        .prompt_caching = args.prompt_caching orelse true,
                                        .thinking = args.thinking,
                                        .temperature = args.temperature,
                                        .top_p = args.top_p,
                                        .top_k = args.top_k,
                                    } },
                                };
                                return a.config.addModel(.{
                                    .name = args.name,
                                    .provider = handle,
                                    .vision = args.vision orelse false,
                                    .replay_reasoning = args.replay_reasoning orelse true,
                                    .reasoning = args.reasoning orelse true,
                                    .params = params,
                                    .cost = args.cost,
                                });
                            }
                        }).lua_fn, "add_model"),
                    },
                },
            },
            .{
                .name = "add_agent",
                .desc = "Register a complete agent configuration and return its agent type handle. In a tool or listener vm the call cannot register: it resolves the name against the live registry and returns the existing handle, or 0 when the name is unknown.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{.{ .name = "def", .ty = AgentDef }},
                        .ret = &LuaInteger,
                        .fn_ptr = LuaFnBind((struct {
                            const Args = struct {
                                name: []const u8,
                                description: []const u8,
                                prompt: []const u8,
                                tools: ToolNameList,
                                model: ?u32 = null,
                                effort: ?[]const u8,
                                in_agent_tool: ?bool,
                                skills: SkillFilterArg = .{},
                            };

                            fn lua_fn(state: *c.lua_State, a: *r.app.App, def: Args) !u32 {
                                if (try isToolVm(state)) {
                                    if (a.context_factory.findAgentType(def.name)) |agent_type| return @backingInt(agent_type);
                                    return 0;
                                }
                                const effort = if (def.effort) |eff|
                                    r.config.parseReasoningEffort(eff) orelse return error.UnknownEffortType
                                else
                                    .medium;

                                const agent_type = try a.context_factory.addAgent(&a.config, .{
                                    .name = def.name,
                                    .description = def.description,
                                    .prompt = def.prompt,
                                    .in_agent_tool = def.in_agent_tool orelse true,
                                    .skills = .{
                                        .enabled = def.skills.enabled,
                                        .only = def.skills.only,
                                        .except = def.skills.except,
                                    },
                                    .model = if (def.model) |handle| .{
                                        .model = @fromBackingInt(@intCast(handle)),
                                        .effort = effort,
                                    } else null,
                                }, def.tools.items);

                                return @backingInt(agent_type);
                            }
                        }).lua_fn, "add_agent"),
                    },
                },
            },
            .{
                .name = "set_agent_model",
                .desc = "Set the model config for a specific agent.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{
                            .{ .name = "agent_type", .ty = LuaType.integer },
                            .{ .name = "model", .ty = LuaType.integer, .desc = "model handle from add_model" },
                            .{ .name = "force", .ty = LuaType.boolean, .optional = true, .desc = "also swap the model on live agents of this type" },
                        },
                        .fn_ptr = LuaFnBind((struct {
                            fn lua_fn(state: *c.lua_State, a: *r.app.App, agent_type_id: u32, model: u32, force: ?bool) !void {
                                if (try isToolVm(state)) return;
                                const agent_type = try r.ContextFactory.AgentType.fromLuaInt(agent_type_id);
                                try a.context_factory.setAgentModel(&a.config, agent_type, @fromBackingInt(@intCast(model)), force orelse false);
                                try a.refreshLiveAgentTools();
                                if (force orelse false) try a.refreshLiveAgentModels(agent_type);
                            }
                        }).lua_fn, "set_agent_model"),
                    },
                },
            },
            .{
                .name = "set_agent_effort",
                .desc = "Set the reasoning effort for an agent type without touching its model.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{
                            .{ .name = "agent_type", .ty = LuaType.integer },
                            .{ .name = "effort", .ty = LuaType.string, .desc = "none|low|medium|high|xhigh|max" },
                            .{ .name = "force", .ty = LuaType.boolean, .optional = true, .desc = "also swap the effort on live agents of this type" },
                        },
                        .fn_ptr = LuaFnBind((struct {
                            fn lua_fn(state: *c.lua_State, a: *r.app.App, agent_type_id: u32, effort: []const u8, force: ?bool) !void {
                                if (try isToolVm(state)) return;
                                const agent_type = try r.ContextFactory.AgentType.fromLuaInt(agent_type_id);
                                const eff = r.config.parseReasoningEffort(effort) orelse return error.UnknownEffort;
                                try a.context_factory.setAgentEffort(agent_type, eff, force orelse false);
                                try a.refreshLiveAgentTools();
                                if (force orelse false) try a.refreshLiveAgentModels(agent_type);
                            }
                        }).lua_fn, "set_agent_effort"),
                    },
                },
            },
            .{
                .name = "get_model_name",
                .desc = "Return the model name bound to an agent type.",
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "agent_type", .ty = LuaType.integer }},
                    .ret = &LuaString,
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(a: *r.app.App, agent_type_id: u32) ![]const u8 {
                            const agent_type = try r.ContextFactory.AgentType.fromLuaInt(agent_type_id);
                            return a.context_factory.agentModelName(&a.config, agent_type) orelse return error.NoModel;
                        }
                    }).lua_fn, "get_model_name"),
                } },
            },
            .{
                .name = "get_agent_effort",
                .desc = "Return the reasoning effort string bound to an agent type.",
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "agent_type", .ty = LuaType.integer }},
                    .ret = &LuaString,
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(a: *r.app.App, agent_type_id: u32) ![]const u8 {
                            const agent_type = try r.ContextFactory.AgentType.fromLuaInt(agent_type_id);
                            return @tagName(a.context_factory.agentEffort(agent_type) orelse return error.NoModel);
                        }
                    }).lua_fn, "get_agent_effort"),
                } },
            },
            .{
                .name = "token_usage",
                .desc = "Return token usage currently shown by the statusbar.",
                .ty = LuaType{
                    .function = .{
                        .ret = &TokenUsageDef,
                        .fn_ptr = LuaFnBind((struct {
                            const Ret = struct {
                                input: u64,
                                output: u64,
                                cache: u64,
                                cache_creation: u64,
                                cost: f64,
                            };

                            fn lua_fn(a: *r.app.App, _: *c.lua_State) !Ret {
                                var arena = std.heap.ArenaAllocator.init(a.gpa);
                                defer arena.deinit();
                                const entries = try a.registry.usageByModel(arena.allocator());
                                var cost: f64 = 0;
                                for (entries) |e| cost += a.context_factory.modelCost(&a.config, e.model, e.usage);
                                const useage = a.registry.usage();
                                return .{
                                    .input = useage.input_tokens,
                                    .output = useage.output_tokens,
                                    .cache = useage.cache_read_tokens,
                                    .cache_creation = useage.cache_write_tokens,
                                    .cost = cost,
                                };
                            }
                        }).lua_fn, "token_usage"),
                    },
                },
            },
            .{
                .name = "context_percent",
                .desc = "Return main-agent context fill percentage currently shown by the statusbar.",
                .ty = LuaType{ .function = .{
                    .ret = &LuaNumber,
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(a: *r.app.App) !f32 {
                            return a.contextPercent();
                        }
                    }).lua_fn, "context_percent"),
                } },
            },
            .{
                .name = "set_compact_edge",
                .desc = "Set the default context edge, in tokens, used for statusbar percentage and auto-compaction.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{.{ .name = "tokens", .ty = LuaType.integer }},
                        .fn_ptr = LuaFnBind((struct {
                            fn lua_fn(state: *c.lua_State, a: *r.app.App, limit: u32) !void {
                                if (try isToolVm(state)) return;
                                a.default_context_limit = limit;
                                for (&a.registry.slots) |*slot| {
                                    const slot_state = slot.state.load(.acquire);
                                    if (slot_state == .free or slot_state == .reserved) continue;
                                    if (slot.agent) |*agent| agent.context_limit = limit;
                                }
                            }
                        }).lua_fn, "set_compact_edge"),
                    },
                },
            },
            .{
                .name = "set_read_image_max",
                .desc = "Set the maximum width and height, in pixels, for images returned by the read tool. Larger images are scaled down. 0 disables the limit for that axis. Default 2048x2048.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{
                            .{ .name = "width", .ty = LuaType.integer },
                            .{ .name = "height", .ty = LuaType.integer },
                        },
                        .fn_ptr = LuaFnBind((struct {
                            fn lua_fn(state: *c.lua_State, a: *r.app.App, width: u32, height: u32) !void {
                                if (try isToolVm(state)) return;
                                a.setReadImageMax(width, height);
                            }
                        }).lua_fn, "set_read_image_max"),
                    },
                },
            },
            .{
                .name = "bind",
                .desc =
                \\Bind a vim-style key combo to a Lua callback.
                \\Examples: "<C-c>", "<M-S-a>", "<Esc>", "<Up>", "<F1>", "a"
                \\
                ,
                .ty = LuaType{
                    .function = .{
                        .args = &.{
                            .{ .name = "key", .ty = LuaType.string },
                            .{ .name = "func", .ty = LuaType{ .function = .{} } },
                            .{ .name = "description", .ty = LuaType.string, .optional = true, .desc = "shown next to the keybind in the dashboard" },
                        },
                        .fn_ptr = LuaFnBind((struct {
                            fn lua_fn(a: *r.app.App, state: *c.lua_State, key: []const u8, func: LuaFnRef, description: ?[]const u8) !void {
                                if (try isToolVm(state)) return;
                                const parsed = keys.parseKeyString(key) orelse return error.InvalidKeyCombo;
                                const vm = a.lua_vm;
                                const desc_len = if (description) |d| d.len else 0;
                                if (desc_len > 128) return error.BindDescriptionTooLong;
                                var entry = LuaBindEntry{
                                    .key = parsed,
                                    .description_len = desc_len,
                                    .func_ref = func.idx,
                                };
                                if (description) |d| @memcpy(entry.description[0..d.len], d);
                                for (vm.bind_entries.items) |*existing| {
                                    if (!existing.key.eql(parsed)) continue;
                                    c.luaL_unref(state, c.LUA_REGISTRYINDEX, existing.func_ref);
                                    log.warn("key '{s}' bound again; the later binding wins", .{key});
                                    existing.* = entry;
                                    return;
                                }
                                if (vm.bind_entries.items.len >= MAX_LUA_BINDS) return error.TooManyBinds;
                                vm.bind_entries.appendAssumeCapacity(entry);
                            }
                        }).lua_fn, "bind"),
                    },
                },
            },
            .{
                .name = "add_command",
                .desc =
                \\Bind a slash command to a Lua callback. The leading "/" is added automatically.
                \\The callback always receives one string: the remaining input after the
                \\command name, empty when none. Always declare the parameter.
                \\Example: blitz.add_command("help", function(rem) end)
                \\
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{
                        .{ .name = "command", .ty = LuaType.string },
                        .{ .name = "func", .ty = LuaType{ .function = .{
                            .args = &.{.{ .name = "rem", .ty = LuaType.string }},
                        } } },
                        .{ .name = "description", .ty = LuaType.string, .optional = true, .desc = "shown next to the command in the completion popup" },
                    },
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(a: *r.app.App, state: *c.lua_State, name: []const u8, func: LuaFnRef, description: ?[]const u8) !void {
                            if (try isToolVm(state)) return;
                            const vm = a.lua_vm;
                            if (name.len == 0) return error.InvalidCommandName;
                            const stripped = if (name[0] == '/') name[1..] else name;
                            if (stripped.len == 0) return error.InvalidCommandName;
                            if (std.mem.indexOfScalar(u8, stripped, ' ') != null) return error.InvalidCommandName;
                            if (stripped.len + 1 > 128) return error.CommandNameTooLong;
                            const desc_len = if (description) |d| d.len else 0;
                            if (desc_len > 128) return error.CommandDescriptionTooLong;

                            var buf: [128]u8 = undefined;
                            buf[0] = '/';
                            @memcpy(buf[1 .. stripped.len + 1], stripped);
                            const cmd_name = buf[0 .. stripped.len + 1];

                            var entry = LuaCommandEntry{
                                .name_len = cmd_name.len,
                                .description_len = desc_len,
                                .func_ref = func.idx,
                            };
                            @memcpy(entry.name[0..cmd_name.len], cmd_name);
                            if (description) |d| @memcpy(entry.description[0..d.len], d);
                            for (vm.command_entries.items) |*existing| {
                                if (!std.mem.eql(u8, existing.nameSlice(), cmd_name)) continue;
                                c.luaL_unref(state, c.LUA_REGISTRYINDEX, existing.func_ref);
                                log.warn("command '{s}' registered again; the later registration wins", .{cmd_name});
                                existing.* = entry;
                                return;
                            }
                            if (vm.command_entries.items.len >= MAX_LUA_COMMANDS) return error.TooManyCommands;
                            vm.command_entries.appendAssumeCapacity(entry);
                        }
                    }).lua_fn, "add_command"),
                } },
            },
            .{
                .name = "set_agent_tools",
                .desc =
                \\Override the tool set for a given agent type. Replaces defaults entirely.
                \\Names must match built-in tool names or names of tools registered via blitz.register_tool.
                \\Nested lists are toolsets and get flattened.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{ .{ .name = "agent_type", .ty = LuaType.integer }, .{ .name = "tool_names", .ty = ToolNamesDef } },
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(state: *c.lua_State, a: *r.app.App, agent_type: r.ContextFactory.AgentType, tool_names: ToolNameList) !void {
                            if (try isToolVm(state)) return;
                            try a.context_factory.setAgentTools(agent_type, tool_names.items);
                        }
                    }).lua_fn, "set_agent_tools"),
                } },
            },
            .{
                .name = "set_agent_subagents",
                .desc =
                \\Set the agent types an agent type can spawn with the agent tool. Replaces the previous list.
                \\Takes agent type handles from blitz.add_agent or blitz.AGENT_GENERAL. An agent type without
                \\subagents does not get the subagent tools, even when its tool set lists them.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{ .{ .name = "agent_type", .ty = LuaType.integer }, .{ .name = "subagents", .ty = AgentTypeListDef } },
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(state: *c.lua_State, a: *r.app.App, agent_type: r.ContextFactory.AgentType, subagents: []const r.ContextFactory.AgentType) !void {
                            if (try isToolVm(state)) return;
                            try a.context_factory.setAgentSubagents(agent_type, subagents);
                        }
                    }).lua_fn, "set_agent_subagents"),
                } },
            },
            .{
                .name = "set_agent_skills",
                .desc =
                \\Restrict which skills an agent type can see and load. Pass false to
                \\disable skills, or a table with optional only and except lists.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{
                        .{ .name = "agent_type", .ty = LuaType.integer },
                        .{ .name = "filter", .ty = LuaType{ .raw_refs = .{ .text = "boolean|BlitzSkillFilter", .refs = &.{SkillFilterDef} } } },
                    },
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(state: *c.lua_State, a: *r.app.App, agent_type: r.ContextFactory.AgentType, filter: SkillFilterArg) !void {
                            if (try isToolVm(state)) return;
                            try a.context_factory.setAgentSkills(agent_type, .{
                                .enabled = filter.enabled,
                                .only = filter.only,
                                .except = filter.except,
                            });
                        }
                    }).lua_fn, "set_agent_skills"),
                } },
            },
            .{
                .name = "set_agent_mcp",
                .desc =
                \\Give an agent type the tools of an MCP server. Every agent of that type gets them.
                \\Call once per server. Agents of other types can still start it with the start_mcp tool,
                \\which loads it for the calling agent only.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{
                        .{ .name = "agent_type", .ty = LuaType.integer },
                        .{ .name = "mcp", .ty = LuaType.integer, .desc = "MCP handle from blitz.mcp.add" },
                    },
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(state: *c.lua_State, a: *r.app.App, agent_type: r.ContextFactory.AgentType, mcp_id: u32) !void {
                            if (try isToolVm(state)) return;
                            _ = a.context_factory.agentTypeAt(@backingInt(agent_type)) orelse return error.UnknownAgent;
                            const vm = a.lua_vm;
                            if (mcp_id == 0 or mcp_id > vm.mcp_entries.items.len) return error.InvalidMcpId;
                            const entry = &vm.mcp_entries.items[mcp_id - 1];
                            if (entry.agent_types.contains(agent_type)) return;
                            entry.agent_types.insert(agent_type);
                            try a.cmd_queue.append(a.io, .reload_mcp);
                        }
                    }).lua_fn, "set_agent_mcp"),
                } },
            },
            .{
                .name = "set_capabilities",
                .desc =
                \\Register environment capability rules. Each rule names a binary; when it
                \\resolves through the exec pool, the rule line lands in the injected
                \\env_capabilities catalogue of agents that own the bash tool. Binaries
                \\resolve once before prompting.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "rules", .ty = CapabilityRuleListDef }},
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(state: *c.lua_State, a: *r.app.App, rules: []r.ContextFactory.CapabilityRule) !void {
                            if (try isToolVm(state)) return;
                            try a.context_factory.setCapabilityRules(rules);
                        }
                    }).lua_fn, "set_capabilities"),
                } },
            },
            .{
                .name = "set_prompt",
                .desc = "Override the system prompt for a given agent type.",
                .ty = LuaType{ .function = .{
                    .args = &.{ .{ .name = "agent_type", .ty = LuaType.integer }, .{ .name = "prompt", .ty = LuaType.string } },
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(state: *c.lua_State, a: *r.app.App, agent_type: r.ContextFactory.AgentType, prompt: []const u8) !void {
                            if (try isToolVm(state)) return;
                            try a.context_factory.setAgentPrompt(agent_type, prompt);
                        }
                    }).lua_fn, "set_prompt"),
                } },
            },
            .{
                .name = "get_flags",
                .desc = "Return the current app flags.",
                .ty = LuaType{ .function = .{
                    .ret = &AppFlagsDef,
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(a: *r.app.App) !FlagsStrings {
                            a.mu.lockUncancelable(a.io);
                            defer a.mu.unlock(a.io);
                            return .{
                                .show_thinking = a.flags.show_thinking,
                                .show_diffs = a.flags.show_diffs,
                                .inline_images = a.flags.inline_images,
                                .notify_on_reload = a.flags.notify_on_reload,
                                .debug_log = a.flags.debug_log,
                                .approval_mode = @tagName(a.flags.approval_mode),
                            };
                        }
                    }).lua_fn, "get_flags"),
                } },
            },
            .{
                .name = "set_flags",
                .desc = "Set the app flags from a table. Fields you omit are left unchanged.",
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "flags", .ty = AppFlagsDef }},
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(a: *r.app.App, flags: FlagsStrings) !void {
                            a.mu.lockUncancelable(a.io);
                            defer a.mu.unlock(a.io);
                            if (flags.show_thinking) |v| a.flags.show_thinking = v;
                            if (flags.show_diffs) |v| a.flags.show_diffs = v;
                            if (flags.inline_images) |v| a.flags.inline_images = v;
                            if (flags.notify_on_reload) |v| a.flags.notify_on_reload = v;
                            if (flags.debug_log) |v| a.flags.debug_log = v;
                            if (flags.approval_mode) |str|
                                a.flags.approval_mode = r.permissions.parseApprovalMode(str) orelse return error.UnknownApprovalMode;
                            a.dirty = true;
                        }
                    }).lua_fn, "set_flags"),
                } },
            },
            .{
                .name = "get_theme",
                .desc = "Return the current theme as a table of hex color strings.",
                .ty = LuaType{ .function = .{
                    .ret = &ThemeDef,
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(a: *r.app.App) !app.Theme {
                            a.mu.lockUncancelable(a.io);
                            defer a.mu.unlock(a.io);
                            return a.theme;
                        }
                    }).lua_fn, "get_theme"),
                } },
            },
            .{
                .name = "set_theme",
                .desc = "Set the theme from a table of hex color strings or \"transparent\". Missing fields keep their current value.",
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "theme", .ty = ThemeDef }},
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(a: *r.app.App, theme: ThemeArg) !void {
                            a.mu.lockUncancelable(a.io);
                            defer a.mu.unlock(a.io);
                            try applyTheme(a, theme);
                        }
                    }).lua_fn, "set_theme"),
                } },
            },
            .{
                .name = "log",
                .desc = "Write a debug log line.",
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "msg", .ty = LuaType.string }},
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(msg: []const u8) !void {
                            std.log.scoped(.lua).info("{s}", .{msg});
                        }
                    }).lua_fn, "log"),
                } },
            },
            .{
                .name = "shell",
                .desc = "Execute a shell command. Returns output, ok.",
                .ty = LuaType{ .function = .{
                    .args = &.{
                        .{ .name = "opts", .ty = ShellOptsDef },
                    },
                    .ret = &LuaAny,
                    .fn_ptr = (struct {
                        const CAP_TEXT = std.fmt.comptimePrint("{d}MB", .{r.exec.MAX_OUTPUT / (1024 * 1024)});
                        const STDOUT_TRUNCATED_MARKER = std.fmt.comptimePrint("[stdout truncated: kept the last {s}]", .{CAP_TEXT});
                        const STDERR_TRUNCATED_MARKER = std.fmt.comptimePrint("[stderr truncated: kept the last {s}]", .{CAP_TEXT});

                        fn appendTruncationMarker(alloc: Allocator, buf: *std.ArrayList(u8), marker: []const u8) !void {
                            if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '\n') try buf.append(alloc, '\n');
                            try buf.appendSlice(alloc, marker);
                        }

                        fn truncatedOutput(alloc: Allocator, raw: []const u8, marker: []const u8) ![]u8 {
                            var buf: std.ArrayList(u8) = .empty;
                            errdefer buf.deinit(alloc);
                            try buf.appendSlice(alloc, raw);
                            try appendTruncationMarker(alloc, &buf, marker);
                            return buf.toOwnedSlice(alloc);
                        }

                        fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                            const state = L.?;
                            const a = requireAppFromRegistry(state, "shell: app not initialized") orelse return 0;
                            _ = c.luaL_checktype(state, 1, c.LUA_TTABLE);

                            var timeout_ms: ?i64 = null;
                            if (c.lua_getfield(state, 1, "timeout") != c.LUA_TNIL) {
                                const t = c.lua_tonumberx(state, -1, null);
                                if (!std.math.isFinite(t) or t <= 0)
                                    return c.luaL_error(state, "shell: opts.timeout must be a positive number");
                                timeout_ms = @max(1, @as(i64, @intFromFloat(@min(t, 2_147_483.0) * 1000)));
                            }
                            c.lua_pop(state, 1);

                            _ = c.lua_getfield(state, 1, "cmd");
                            const cmd = readAnyValue([]const u8, state, -1) orelse {
                                _ = c.luaL_error(state, "shell: opts.cmd must be a string");
                                return 0;
                            };
                            const cwd: ?[]const u8 = if (a.cwd.len > 0) a.cwd else null;

                            const opts: @TypeOf(a.exec_pool.*).RunOpts = .{
                                .cwd = cwd,
                                .argv = &.{ "/bin/sh", "-c", cmd },
                            };
                            const result = (if (timeout_ms) |ms|
                                a.exec_pool.runAndWaitTimeout(opts, ms)
                            else
                                a.exec_pool.runAndWait(opts)) catch {
                                _ = c.lua_pushliteral(state, "failed to execute command");
                                c.lua_pushboolean(state, 0);
                                return 2;
                            };
                            defer a.exec_pool.alloc.free(result.stdout);
                            defer a.exec_pool.alloc.free(result.stderr);

                            const success = result.ty == .success;
                            const use_stderr = !success and result.stderr.len > 0;
                            const raw = if (use_stderr) result.stderr else result.stdout;
                            const truncation_marker: ?[]const u8 = if (use_stderr)
                                (if (result.stderr_truncated) STDERR_TRUNCATED_MARKER else null)
                            else
                                (if (result.stdout_truncated) STDOUT_TRUNCATED_MARKER else null);
                            var marked: ?[]u8 = null;
                            defer if (marked) |buf| {
                                a.exec_pool.alloc.free(buf);
                            };
                            if (truncation_marker) |marker|
                                marked = truncatedOutput(a.exec_pool.alloc, raw, marker) catch null;
                            const output = marked orelse raw;
                            _ = c.lua_pushlstring(state, output.ptr, output.len);
                            c.lua_pushboolean(state, @intFromBool(success));
                            return 2;
                        }
                    }).lua_fn,
                } },
            },
            .{
                .name = "write_tempfile",
                .desc = "Write content to a named file in the active session temp directory and return its path.",
                .ty = LuaType{ .function = .{
                    .args = &.{
                        .{ .name = "name", .ty = LuaType.string },
                        .{ .name = "content", .ty = LuaType.string },
                    },
                    .ret = &LuaString,
                    .fn_ptr = (struct {
                        fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                            const state = L.?;
                            const a = requireAppFromRegistry(state, "write_tempfile: app not initialized") orelse return 0;
                            const name = readAnyArg([]const u8, state, "write_tempfile", 1) orelse return 0;
                            const content = readAnyArg([]const u8, state, "write_tempfile", 2) orelse return 0;
                            const path = r.artifact.write(a.io, a.gpa, name, content) catch |err| {
                                _ = c.luaL_error(state, "write_tempfile failed with '%s'", @errorName(err).ptr);
                                return 0;
                            };
                            defer a.gpa.free(path);
                            _ = c.lua_pushlstring(state, path.ptr, path.len);
                            return 1;
                        }
                    }).lua_fn,
                } },
            },
            .{
                .name = "push_notification",
                .desc = "Push a new popup notification with a lifetime of 8s to the top right corner.",
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "message", .ty = LuaType.string }},
                    .fn_ptr = LuaFnBind((struct {
                        fn lua_fn(_: *c.lua_State, a: *r.app.App, message: []const u8) !void {
                            try a.cmd_queue.append(a.io, .{ .push_notification = message });
                        }
                    }).lua_fn, "push_notification"),
                } },
            },
            .{ .name = "state", .ty = BlitzState },
            .{
                .name = "plugin",
                .desc = "Declare a plugin, like Neovim's `vim.pack.add`: install and pin it and put its `lua/` dir on the module path. Runs no plugin code. Use it with `require(name)`, which raises with the reason when the plugin is not available.",
                .ty = LuaType{ .function = .{
                    .args = &.{ .{ .name = "name", .ty = LuaString }, .{ .name = "spec", .ty = PluginSpecDef } },
                    .fn_ptr = luaPluginDeclare,
                } },
            },
            .{ .name = "plugins", .ty = BlitzPlugins },
            .{ .name = "status_bar_render", .ty = LuaType{ .raw = "fun(): string|nil" }, .desc = "Override the status bar text. Return a string to display, or nil to keep the default." },
        },
    },
};
pub const BlitzToolDef = LuaType{
    .table_def = .{
        .name = "BlitzToolDef",
        .fields = &.{
            .{ .name = "BASH", .desc = "execute bash scripts", .ty = LuaType.string, .value = .{ .string = tl.bash.BashTool.def.name } },
            .{ .name = "KILL_JOB", .desc = "stop a background bash job", .ty = LuaType.string, .value = .{ .string = tl.bash.KillJobTool.def.name } },
            .{ .name = "READ_JOB", .desc = "read background bash job output", .ty = LuaType.string, .value = .{ .string = tl.bash.ReadJobTool.def.name } },
            .{ .name = "WRITE_JOB", .desc = "send keystrokes to a background bash job", .ty = LuaType.string, .value = .{ .string = tl.bash.WriteJobTool.def.name } },
            .{ .name = "READ", .desc = "reading text files and images", .ty = LuaType.string, .value = .{ .string = tl.read.ReadTool.def.name } },
            .{ .name = "WRITE", .desc = "write new files", .ty = LuaType.string, .value = .{ .string = tl.write.WriteTool.def.name } },
            .{ .name = "EDIT", .desc = "default string replace edit", .ty = LuaType.string, .value = .{ .string = tl.edit.EditTool.def.name } },
            .{ .name = "PATCH", .desc = "patch DSL tool. Replaces edit and write. GPT loves it", .ty = LuaType.string, .value = .{ .string = tl.patch.PatchTool.def.name } },
            .{ .name = "ASK", .desc = "multiple choice questions for the user", .ty = LuaType.string, .value = .{ .string = tl.ask.AskTool.def.name } },
            .{ .name = "START_MCP", .desc = "load a registered mcp tools into session", .ty = LuaType.string, .value = .{ .string = tl.start.StartMcpTool.def.name } },
            .{ .name = "GREP", .desc = "search file contents with rg", .ty = LuaType.string, .value = .{ .string = tl.readonly.GrepTool.def.name } },
            .{ .name = "FIND", .desc = "find files by name with fd", .ty = LuaType.string, .value = .{ .string = tl.readonly.FindTool.def.name } },
            .{ .name = "LS", .desc = "list a directory", .ty = LuaType.string, .value = .{ .string = tl.readonly.LsTool.def.name } },
            .{ .name = "AGENT", .desc = "launch a background sub agent", .ty = LuaType.string, .value = .{ .string = tl.subagents.AgentTool.def.name } },
            .{ .name = "MESSAGE_AGENT", .desc = "send a message to another agent", .ty = LuaType.string, .value = .{ .string = tl.subagents.MessageAgentTool.def.name } },
            .{ .name = "CANCEL_AGENT", .desc = "abort a sub agent", .ty = LuaType.string, .value = .{ .string = tl.subagents.CancelAgentTool.def.name } },
            .{ .name = "IDLE", .desc = "end the turn until a sub agent reports", .ty = LuaType.string, .value = .{ .string = tl.subagents.IdleTool.def.name } },
        },
    },
};

pub const BlitzToolsetDef = LuaType{
    .table_def = .{
        .name = "BlitzToolsetDef",
        .fields = &.{
            .{ .name = "BASH_BACKGROUND", .desc = "bash with run_in_background, plus read_job, write_job and kill_job", .ty = StringListDef, .value = .{ .strings = &tl.bash.SET_BASH_BACKGROUND } },
            .{ .name = "READONLY", .desc = "read only search: grep, find and ls", .ty = StringListDef, .value = .{ .strings = &tl.readonly.SET_READONLY } },
            .{ .name = "SUBAGENTS", .desc = "launch, message and cancel background sub agents, and idle until one reports", .ty = StringListDef, .value = .{ .strings = &tl.subagents.SET_SUBAGENTS } },
        },
    },
};

const BlitzAgentEvent = LuaType{ .table_def = .{
    .name = "BlitzAgentEvent",
    .fields = &.{
        .{ .name = "id", .desc = "packed AgentId of the agent", .ty = LuaType.integer },
    },
} };

const BlitzAgentStartedEvent = LuaType{ .table_def = .{
    .name = "BlitzAgentStartedEvent",
    .fields = &.{
        .{ .name = "id", .desc = "packed AgentId of the agent", .ty = LuaType.integer },
        .{ .name = "fresh", .desc = "true on the first run after spawn, false when a queued message or agent result woke the agent", .ty = LuaType.boolean },
    },
} };

const BlitzAgentCreatedEvent = LuaType{ .table_def = .{
    .name = "BlitzAgentCreatedEvent",
    .fields = &.{
        .{ .name = "id", .desc = "packed AgentId of the new agent", .ty = LuaType.integer },
        .{ .name = "name", .desc = "agent type name", .ty = LuaType.string },
        .{ .name = "depth", .desc = "nesting depth below the main agent", .ty = LuaType.integer },
    },
} };

const BlitzAgentFailedEvent = LuaType{ .table_def = .{
    .name = "BlitzAgentFailedEvent",
    .fields = &.{
        .{ .name = "id", .desc = "packed AgentId of the failed agent", .ty = LuaType.integer },
        .{ .name = "err", .desc = "error name", .ty = LuaType.string },
    },
} };

const BlitzUserMessageEvent = LuaType{ .table_def = .{
    .name = "BlitzUserMessageEvent",
    .fields = &.{
        .{ .name = "text", .desc = "prompt text as typed", .ty = LuaType.string },
    },
} };

fn EventFn(comptime tag: r.events.AppEventTag, comptime payload: ?LuaType) LuaType {
    const Bind = struct {
        fn t(state: *c.lua_State, a: *r.app.App, func: LuaFnRef) !void {
            const vm = fromState(state) orelse return error.NoLuaVm;
            vm.hook_entries.append(vm.luaArena(), .{ .tag = tag, .func_ref = func.idx }) catch {
                c.luaL_unref(state, c.LUA_REGISTRYINDEX, func.idx);
                return;
            };
            if (vm.is_tool_vm) return;
            a.event_bus.addTag(a.io, tag);
        }
    };
    const ev_args: []const LuaType.Field = if (payload) |p|
        &.{.{ .name = "ev", .ty = p }}
    else
        &.{};
    return .{ .function = .{
        .args = &.{.{ .name = "func", .ty = LuaType{ .function = .{ .args = ev_args } } }},
        .fn_ptr = LuaFnBind(Bind.t, @tagName(tag)),
    } };
}

const ListenerVmDesc =
    \\The listener runs in a sandbox Lua VM on a background thread. Cannot mutate lua state. Use `blitz.state.set/get`
;

pub const BlitzHooks = LuaType{
    .table_def = .{
        .name = "BlitzHooks",
        .fields = &.{
            .{ .name = "session_reset", .desc = "Register a listener for after the active session is reset. Takes no payload. " ++ ListenerVmDesc, .ty = EventFn(.session_reset, null) },
            .{ .name = "agent_created", .desc = "Register a listener for after an agent slot is activated. " ++ ListenerVmDesc, .ty = EventFn(.agent_created, BlitzAgentCreatedEvent) },
            .{ .name = "agent_started", .desc = "Register a listener for when an agent starts running; fires on spawn and on every wake-up. " ++ ListenerVmDesc, .ty = EventFn(.agent_started, BlitzAgentStartedEvent) },
            .{ .name = "agent_complete", .desc = "Register a listener for when an agent completes. " ++ ListenerVmDesc, .ty = EventFn(.agent_complete, BlitzAgentEvent) },
            .{ .name = "agent_failed", .desc = "Register a listener for when an agent run fails. " ++ ListenerVmDesc, .ty = EventFn(.agent_failed, BlitzAgentFailedEvent) },
            .{ .name = "agent_cancelled", .desc = "Register a listener for when an agent is cancelled. " ++ ListenerVmDesc, .ty = EventFn(.agent_cancelled, BlitzAgentEvent) },
            .{ .name = "compaction_started", .desc = "Register a listener for when chat compaction starts. " ++ ListenerVmDesc, .ty = EventFn(.compaction_started, BlitzAgentEvent) },
            .{ .name = "compaction_complete", .desc = "Register a listener for when chat compaction completes. " ++ ListenerVmDesc, .ty = EventFn(.compaction_complete, BlitzAgentEvent) },
            .{ .name = "user_message_sent", .desc = "Register a listener for after the user sends a message. " ++ ListenerVmDesc, .ty = EventFn(.user_message_sent, BlitzUserMessageEvent) },
            .{ .name = "mcp_tools_reloaded", .desc = "Register a listener for after MCP tools are reloaded. Takes no payload. " ++ ListenerVmDesc, .ty = EventFn(.mcp_tools_reloaded, null) },
            .{ .name = "permission_requested", .desc =
            \\Register a listener for every tool approval, before the
            \\approval-mode check: a listener can deny what default mode would
            \\auto-approve. The event carries the ticket; fetch details with
            \\blitz.permissions.get and decide with blitz.permissions.resolve.
            \\blitz.get_flags().approval_mode reads the current mode inside a
            \\listener. Mode auto-approval and the TUI wait until every
            \\listener finished; unresolved tickets then fall back to the
            \\mode check and the TUI.
            ++ ListenerVmDesc, .ty = EventFn(.permission_requested, BlitzPermissionRequestEvent) },
            .{
                .name = "tick",
                .desc =
                \\Register a callback that runs on every TUI loop iteration:
                \\at least every 16 ms while idle, more often during input.
                \\It is not a fixed rate; throttle on your own clock. Each
                \\call adds a callback; all run in registration order in the
                \\main Lua VM on the main thread. An iteration is skipped
                \\while another thread holds the main VM. A callback that
                \\errors is unregistered. Keep it short and call
                \\blitz.ui.redraw() when a canvas changes. A reload clears
                \\every callback. Never call blitz.agent.await inside it.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "func", .ty = LuaType{ .function = .{ .args = &.{} } } }},
                    .fn_ptr = LuaFnBind((struct {
                        fn t(state: *c.lua_State, a: *r.app.App, func: LuaFnRef) !void {
                            _ = a;
                            if (try isToolVm(state)) return;
                            const vm = fromState(state) orelse return error.NoLuaVm;
                            vm.tick_hooks.append(vm.luaArena(), func.idx) catch {
                                c.luaL_unref(state, c.LUA_REGISTRYINDEX, func.idx);
                                return error.OutOfMemory;
                            };
                        }
                    }).t, "tick"),
                } },
            },
            .{
                .name = "state_changed",
                .desc =
                \\Register a callback that runs when the main agent's state
                \\changes. It receives the new state, the same label as
                \\BlitzAgentRow.state, or "" when there is no main agent.
                \\Changes are sampled once per loop iteration, so states
                \\shorter than that are coalesced. Each call adds a callback;
                \\all run in registration order in the main Lua VM on the
                \\main thread. A callback that errors is unregistered. A
                \\reload clears every callback and reports the current state
                \\again. Never call blitz.agent.await inside it.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "func", .ty = LuaType{ .function = .{
                        .args = &.{.{ .name = "state", .ty = LuaType.string }},
                    } } }},
                    .fn_ptr = LuaFnBind((struct {
                        fn t(state: *c.lua_State, a: *r.app.App, func: LuaFnRef) !void {
                            _ = a;
                            if (try isToolVm(state)) return;
                            const vm = fromState(state) orelse return error.NoLuaVm;
                            vm.state_hooks.append(vm.luaArena(), func.idx) catch {
                                c.luaL_unref(state, c.LUA_REGISTRYINDEX, func.idx);
                                return error.OutOfMemory;
                            };
                        }
                    }).t, "state_changed"),
                } },
            },
            .{
                .name = "inject",
                .desc =
                \\Install one system-reminder injection listener. Takes one
                \\BlitzInjectHook table. func runs for every agent step before
                \\the reminder is built, in the main Lua VM on the calling
                \\thread. Return a string to append it to the agent's
                \\<system-reminder> block, nil for nothing. main_only limits
                \\func to the main agent. digest suppresses the text while it
                \\matches the last text this listener returned. Listeners run
                \\in registration order. Never call blitz.agent.await inside
                \\the hook. Clean agents get no reminder at all, so the hook
                \\never runs for them.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "hook", .ty = InjectHookDef }},
                    .fn_ptr = LuaFnBind((struct {
                        fn t(state: *c.lua_State, a: *r.app.App, hook: InjectHookArgs) !void {
                            if (try isToolVm(state)) return;
                            const vm = fromState(state) orelse return error.NoLuaVm;
                            vm.inject_hooks.append(vm.luaArena(), .{
                                .func_ref = hook.func.idx,
                                .hook = .{
                                    .main_only = hook.main_only orelse false,
                                    .digest = hook.digest orelse false,
                                },
                            }) catch {
                                c.luaL_unref(state, c.LUA_REGISTRYINDEX, hook.func.idx);
                                return error.OutOfMemory;
                            };
                            a.lua_inject_hooks_enabled.store(true, .release);
                        }
                    }).t, "inject"),
                } },
            },
            .{
                .name = "prompt",
                .desc =
                \\Install the typed-input hook. Runs on every Enter press with
                \\text, in the main Lua VM on the main thread, before command
                \\and skill dispatch. Return a string to replace the input, nil
                \\to send it unchanged. Last registration wins. Never call
                \\blitz.agent.await inside the hook.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "hook", .ty = LuaType{ .function = .{
                        .args = &.{.{ .name = "text", .ty = LuaType.string }},
                        .ret = &LuaString,
                    } } }},
                    .fn_ptr = LuaFnBind((struct {
                        fn t(state: *c.lua_State, a: *r.app.App, hook: LuaFnRef) !void {
                            _ = a;
                            if (try isToolVm(state)) return;
                            const vm = fromState(state) orelse return error.NoLuaVm;
                            if (vm.prompt_hook != c.LUA_NOREF) c.luaL_unref(state, c.LUA_REGISTRYINDEX, vm.prompt_hook);
                            vm.prompt_hook = hook.idx;
                        }
                    }).t, "prompt"),
                } },
            },
            .{
                .name = "approve",
                .desc =
                \\Install the permission hook. Runs on every tool approval request
                \\before the approval-mode check, in the main Lua VM on the main
                \\thread. Return a BlitzPermissionDecision table, or nil for the
                \\normal flow. Last registration wins. Never call
                \\blitz.agent.await inside the hook.
                ,
                .ty = LuaType{ .function = .{
                    .args = &.{.{ .name = "hook", .ty = LuaType{ .function = .{
                        .args = &.{.{ .name = "payload", .ty = PermissionPayloadDef }},
                        .ret = &PermissionDecisionDef,
                    } } }},
                    .fn_ptr = LuaFnBind((struct {
                        fn t(state: *c.lua_State, a: *r.app.App, hook: LuaFnRef) !void {
                            _ = a;
                            if (try isToolVm(state)) return;
                            const vm = fromState(state) orelse return error.NoLuaVm;
                            vm.permission_hook = hook.idx;
                        }
                    }).t, "approve"),
                } },
            },
            .{
                .name = "clear",
                .desc = "Remove the approve, inject, prompt, tick, and state_changed hooks.",
                .ty = LuaType{ .function = .{
                    .args = &.{},
                    .fn_ptr = LuaFnBind((struct {
                        fn t(state: *c.lua_State, a: *r.app.App) !void {
                            _ = a;
                            if (try isToolVm(state)) return;
                            const vm = fromState(state) orelse return error.NoLuaVm;
                            vm.permission_hook = c.LUA_NOREF;
                            for (vm.inject_hooks.items) |*entry| c.luaL_unref(state, c.LUA_REGISTRYINDEX, entry.func_ref);
                            vm.inject_hooks.clearRetainingCapacity();
                            vm.inject_hooks_generation += 1;
                            vm.prompt_hook = c.LUA_NOREF;
                            for (vm.tick_hooks.items) |func_ref| c.luaL_unref(state, c.LUA_REGISTRYINDEX, func_ref);
                            vm.tick_hooks.clearRetainingCapacity();
                            for (vm.state_hooks.items) |func_ref| c.luaL_unref(state, c.LUA_REGISTRYINDEX, func_ref);
                            vm.state_hooks.clearRetainingCapacity();
                        }
                    }).t, "clear"),
                } },
            },
        },
    },
};

const PermissionDecisionDef = LuaType{ .table_def = .{ .name = "BlitzPermissionDecision", .fields = &.{
    .{ .name = "approved", .ty = LuaType.boolean, .desc = "false denies, true approves; on ask without answers this picks the recommended options" },
    .{ .name = "msg", .ty = LuaType.string, .optional = true, .desc = "deny reason, reaches the model as tool error" },
    .{ .name = "answers", .ty = AskAnswersDef, .optional = true, .desc = "ask payloads only: one pick list per question; a pick carries a 1-based index or text as a custom message. A missing question entry falls back to its recommendation" },
} } };

const permission_payload_fields = [_]LuaType.Field{
    .{ .name = "agent_id", .ty = LuaType.integer, .desc = "packed AgentId of the requesting agent" },
    .{ .name = "call_id", .ty = LuaType.string, .optional = true },
    .{ .name = "kind", .ty = LuaType.string, .desc = "call|diff|ask" },
    .{ .name = "tool", .ty = LuaType.string, .desc = "tool name" },
    .{ .name = "tool_input", .ty = LuaType.string, .desc = "raw JSON arguments of the tool call" },
    .{ .name = "agent_name", .ty = LuaType.string, .desc = "requesting agent type name" },
    .{ .name = "agent_description", .ty = LuaType.string, .desc = "requesting agent type description" },
    .{ .name = "agent_task", .ty = LuaType.string, .desc = "task set at spawn, empty on a prompted main agent" },
    .{ .name = "agent_cwd", .ty = LuaType.string, .desc = "requesting agent working directory" },
    .{ .name = "description", .ty = LuaType.string, .optional = true, .desc = "kind == call" },
    .{ .name = "path", .ty = LuaType.string, .optional = true, .desc = "kind == diff" },
    .{ .name = "questions", .ty = AskQuestionListDef, .optional = true, .desc = "kind == ask" },
};
const PermissionPayloadDef = LuaType{ .table_def = .{ .name = "BlitzPermissionPayload", .fields = &permission_payload_fields } };
const permission_snapshot_fields = blk: {
    var fields: [permission_payload_fields.len + 1]LuaType.Field = undefined;
    fields[0] = .{ .name = "ticket", .ty = LuaType.integer, .desc = "hand to blitz.permissions.resolve" };
    for (permission_payload_fields, 0..) |field, i| fields[i + 1] = field;
    break :blk fields;
};
const PermissionSnapshotDef = LuaType{ .table_def = .{ .name = "BlitzPermissionSnapshot", .fields = &permission_snapshot_fields } };
const PermissionSnapshotListDef = LuaType{ .raw_refs = .{ .text = "BlitzPermissionSnapshot[]", .refs = &.{PermissionSnapshotDef} } };
const PermissionSnapshotNilDef = LuaType{ .raw_refs = .{ .text = "BlitzPermissionSnapshot|nil", .refs = &.{PermissionSnapshotDef} } };
const BlitzPermissionRequestEvent = LuaType{ .table_def = .{ .name = "BlitzPermissionRequestEvent", .fields = &.{
    .{ .name = "ticket", .desc = "hand to blitz.permissions.resolve, or blitz.permissions.get for the full BlitzPermissionSnapshot", .ty = LuaType.integer },
} } };

const InjectHookDef = LuaType{ .table_def = .{ .name = "BlitzInjectHook", .fields = &.{
    .{ .name = "main_only", .ty = LuaType.boolean, .optional = true, .desc = "run only for the main agent, default false" },
    .{ .name = "func", .desc = "callback invoked on each agent step, returns the text to append", .ty = LuaType{ .function = .{
        .args = &.{
            .{ .name = "agent_id", .ty = LuaType.integer },
            .{ .name = "agent_type_id", .ty = LuaType.integer, .desc = "agent type handle" },
        },
        .ret = &LuaString,
    } } },
    .{ .name = "digest", .ty = LuaType.boolean, .optional = true, .desc = "inject only when the returned text changes, default false" },
} } };

const InjectHookArgs = struct {
    main_only: ?bool = null,
    func: LuaFnRef,
    digest: ?bool = null,
};

const PermSnapshot = struct {
    ticket: u64,
    agent_id: r.AgentId,
    call_id: ?[]const u8,
    tool: []const u8,
    tool_input: []const u8,
    agent: r.permissions.AgentInfo,
    payload: r.permissions.Payload,
};

fn dupeAgentInfo(arena: std.mem.Allocator, info: r.permissions.AgentInfo) !r.permissions.AgentInfo {
    return .{
        .name = try arena.dupe(u8, info.name),
        .description = try arena.dupe(u8, info.description),
        .task = try arena.dupe(u8, info.task),
        .cwd = try arena.dupe(u8, info.cwd),
    };
}

fn dupePermPayload(arena: std.mem.Allocator, payload: r.permissions.Payload) !r.permissions.Payload {
    return switch (payload) {
        .call => |p| .{ .call = .{ .description = try arena.dupe(u8, p.description) } },
        .diff => |p| .{ .diff = .{
            .path = try arena.dupe(u8, p.path),
            .before = if (p.before) |b| try arena.dupe(u8, b) else null,
            .after = try arena.dupe(u8, p.after),
        } },
        .ask => |p| .{ .ask = .{ .questions = try r.permissions.dupQuestions(arena, p.questions) } },
    };
}

fn copyPermSnapshot(arena: std.mem.Allocator, req: *r.permissions.Request) !PermSnapshot {
    return .{
        .ticket = req.ticket,
        .agent_id = req.agent_id,
        .call_id = if (req.call_id) |id| try arena.dupe(u8, id) else null,
        .tool = try arena.dupe(u8, req.tool_name),
        .tool_input = try arena.dupe(u8, req.tool_input),
        .agent = try dupeAgentInfo(arena, req.agent),
        .payload = try dupePermPayload(arena, req.payload),
    };
}

fn findPendingTicket(a: *r.app.App, ticket: u64) ?*r.permissions.Request {
    for (a.pending_permissions.items) |req| {
        if (req.ticket == ticket) return req;
    }
    return null;
}

const BlitzPermissions = LuaType{ .table_def = .{
    .name = "BlitzPermissions",
    .fields = &.{
        .{
            .name = "list_pending",
            .desc = "Snapshot every parked approval request as a list of BlitzPermissionSnapshot.",
            .ty = LuaType{ .function = .{
                .args = &.{},
                .ret = &PermissionSnapshotListDef,
                .fn_ptr = (struct {
                    fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                        const state = L.?;
                        const a = requireAppFromRegistry(state, "blitz.permissions.list_pending: app not initialized") orelse return 0;
                        const vm = requireVm(state, "blitz.permissions.list_pending: no active lua vm") orelse return 0;
                        const arena = vm.luaArena();

                        const g = a.permission_queue.lock(a.io);
                        const snaps = arena.alloc(PermSnapshot, a.pending_permissions.items.len) catch {
                            g.unlock();
                            _ = c.luaL_error(state, "blitz.permissions.list_pending: out of memory");
                            return 0;
                        };
                        for (a.pending_permissions.items, 0..) |req, i| {
                            snaps[i] = copyPermSnapshot(arena, req) catch {
                                g.unlock();
                                _ = c.luaL_error(state, "blitz.permissions.list_pending: out of memory");
                                return 0;
                            };
                        }
                        g.unlock();

                        c.lua_createtable(state, @intCast(snaps.len), 0);
                        for (snaps, 0..) |snap, i| {
                            pushPermissionTable(state, snap.ticket, snap.agent_id, snap.call_id, snap.tool, snap.tool_input, snap.agent, snap.payload);
                            c.lua_rawseti(state, -2, @intCast(i + 1));
                        }
                        return 1;
                    }
                }).lua_fn,
            } },
        },
        .{
            .name = "get",
            .desc = "Snapshot one parked approval request by ticket as a BlitzPermissionSnapshot, or nil when the ticket is unknown or already resolved.",
            .ty = LuaType{ .function = .{
                .args = &.{.{ .name = "ticket", .ty = LuaType.integer }},
                .ret = &PermissionSnapshotNilDef,
                .fn_ptr = (struct {
                    fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                        const state = L.?;
                        const a = requireAppFromRegistry(state, "blitz.permissions.get: app not initialized") orelse return 0;
                        const vm = requireVm(state, "blitz.permissions.get: no active lua vm") orelse return 0;
                        const raw_ticket = c.lua_tointegerx(state, 1, null);

                        var snap: ?PermSnapshot = null;
                        if (raw_ticket >= 1) {
                            const g = a.permission_queue.lock(a.io);
                            if (findPendingTicket(a, @intCast(raw_ticket))) |req| {
                                snap = copyPermSnapshot(vm.luaArena(), req) catch null;
                            }
                            g.unlock();
                        }
                        if (snap) |found| {
                            pushPermissionTable(state, found.ticket, found.agent_id, found.call_id, found.tool, found.tool_input, found.agent, found.payload);
                        } else {
                            c.lua_pushnil(state);
                        }
                        return 1;
                    }
                }).lua_fn,
            } },
        },
        .{
            .name = "resolve",
            .desc = "Decide a parked approval request: true when the ticket resolved, false when unknown or already gone. Takes the same BlitzPermissionDecision table as the approve hook. Requests of dead agents deny regardless.",
            .ty = LuaType{ .function = .{
                .args = &.{
                    .{ .name = "ticket", .ty = LuaType.integer },
                    .{ .name = "decision", .ty = PermissionDecisionDef },
                },
                .ret = &LuaBool,
                .fn_ptr = (struct {
                    fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                        const state = L.?;
                        const a = requireAppFromRegistry(state, "blitz.permissions.resolve: app not initialized") orelse return 0;
                        const vm = requireVm(state, "blitz.permissions.resolve: no active lua vm") orelse return 0;
                        if (c.lua_gettop(state) < 2 or c.lua_type(state, 2) != c.LUA_TTABLE) {
                            _ = c.luaL_error(state, "blitz.permissions.resolve: decision table required");
                            return 0;
                        }
                        const raw_ticket = c.lua_tointegerx(state, 1, null);
                        if (raw_ticket < 1) {
                            c.lua_pushboolean(state, 0);
                            return 1;
                        }

                        var snap: ?PermSnapshot = null;
                        {
                            const g = a.permission_queue.lock(a.io);
                            if (findPendingTicket(a, @intCast(raw_ticket))) |req| {
                                snap = copyPermSnapshot(vm.luaArena(), req) catch {
                                    g.unlock();
                                    _ = c.luaL_error(state, "blitz.permissions.resolve: out of memory");
                                    return 0;
                                };
                            }
                            g.unlock();
                        }
                        if (snap == null) {
                            c.lua_pushboolean(state, 0);
                            return 1;
                        }

                        const decision = LuaVm.permissionDecisionFromLua(state, snap.?.payload) orelse {
                            _ = c.luaL_error(state, "blitz.permissions.resolve: decision table lacks a boolean approved field");
                            return 0;
                        };

                        var resolved = false;
                        var applied = false;
                        const g = a.permission_queue.lock(a.io);
                        if (findPendingTicket(a, @intCast(raw_ticket))) |req| {
                            resolved = true;
                            applied = a.registry.state(req.agent_id) == .active;
                            req.state = if (applied) decision else .denied;
                            for (a.pending_permissions.items, 0..) |pending, index| {
                                if (pending == req) {
                                    _ = a.pending_permissions.orderedRemove(index);
                                    break;
                                }
                            }
                            req.event.set(a.io);
                        }
                        g.unlock();
                        if (!applied and decision == .answers) decision.answers.deinit();

                        c.lua_pushboolean(state, @intFromBool(resolved));
                        return 1;
                    }
                }).lua_fn,
            } },
        },
    },
} };

const BlitzMcp = LuaType{
    .table_def = .{
        .name = "BlitzMcp",
        .fields = &.{
            .{
                .name = "add",
                .desc = "Register an MCP server, stdio command or remote url, and return its handle. It loads once an agent type gets it through blitz.set_agent_mcp or an agent starts it with the start_mcp tool.",
                .ty = LuaType{
                    .function = .{
                        .args = &.{.{ .name = "def", .ty = McpServerDef }},
                        .ret = &LuaInteger,
                        .fn_ptr = LuaFnBind((struct {
                            const Args = struct {
                                name: []const u8,
                                command: ?[]const u8,
                                url: ?[]const u8,
                                args: ?[][]const u8,
                                key: ?[]const u8,
                                key_envar: ?[]const u8,
                                timeout: ?f64,
                                tools_prefix: []const u8,
                                oauth: ?bool,
                                client_id: ?[]const u8,
                                client_secret: ?[]const u8,
                                scopes: ?[][]const u8,
                                redirect_port: ?u32,
                            };

                            fn lua_fn(state: *c.lua_State, a: *r.app.App, args: Args) !u32 {
                                if (try isToolVm(state)) return 0;
                                const command = args.command orelse "";
                                const url = if (args.url) |u| (if (u.len == 0) @as(?[]const u8, null) else u) else null;
                                if ((url != null) == (command.len != 0)) return error.InvalidMcpServerDef;
                                const port = args.redirect_port orelse r.oauth.DEFAULT_REDIRECT_PORT;
                                if (port == 0 or port > std.math.maxInt(u16)) return error.InvalidMcpServerDef;
                                try a.lua_vm.mcp_entries.appendBounded(LuaMcpServerEntry{
                                    .name = args.name,
                                    .command = command,
                                    .url = url,
                                    .args = args.args orelse &.{},
                                    .key = args.key,
                                    .key_envar = args.key_envar,
                                    .timeout_s = if (args.timeout) |t| std.math.lossyCast(u64, t) else @import("mcp.zig").DEFAULT_TIMEOUT_S,
                                    .tools_prefix = args.tools_prefix,
                                    .oauth = args.oauth orelse false,
                                    .client_id = args.client_id,
                                    .client_secret = args.client_secret,
                                    .scopes = args.scopes orelse &.{},
                                    .redirect_port = @intCast(port),
                                });

                                return @intCast(a.lua_vm.mcp_entries.items.len);
                            }
                        }).lua_fn, "add"),
                    },
                },
            },
        },
    },
};

const BlitzJson = LuaType{ .table_def = .{ .name = "BlitzJson", .fields = &.{
    .{
        .name = "encode",
        .desc =
        \\Encode a Lua value as JSON.
        \\Supports nil, booleans, numbers, strings, and tables.
        ,
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "obj", .ty = LuaType.any }},
            .fn_ptr = (struct {
                fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                    const state = L.?;
                    const vm = fromState(state) orelse return pushNilBool(state, false);
                    var arena = std.heap.ArenaAllocator.init(vm.parent);
                    defer arena.deinit();
                    const json = luaToJsonAlloc(arena.allocator(), state, 1) catch return pushNilBool(state, false);
                    _ = c.lua_pushlstring(state, json.ptr, json.len);
                    c.lua_pushboolean(state, 1);
                    return 2;
                }
            }).lua_fn,
            .ret = &JsonEncodeRet,
        } },
    },
    .{ .name = "decode", .desc =
    \\Decode a JSON string into Lua values.
    \\JSON arrays become 1-indexed Lua tables; objects become Lua tables; JSON null becomes nil.
    , .ty = LuaType{ .function = .{
        .args = &.{.{ .name = "json", .ty = LuaType.string }},
        .ret = &JsonDecodeRet,
        .fn_ptr = (struct {
            fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                const state = L.?;
                const vm = fromState(state) orelse return pushNilBool(state, false);
                if (c.lua_type(state, 1) != c.LUA_TSTRING) return pushNilBool(state, false);
                var len: usize = 0;
                const ptr = c.lua_tolstring(state, 1, &len) orelse return pushNilBool(state, false);
                var arena = std.heap.ArenaAllocator.init(vm.parent);
                defer arena.deinit();
                pushJsonValue(arena.allocator(), state, ptr[0..len]) catch return pushNilBool(state, false);
                c.lua_pushboolean(state, 1);
                return 2;
            }
        }).lua_fn,
    } } },
} } };

const BlitzBase64 = LuaType{ .table_def = .{ .name = "BlitzBase64", .fields = &.{
    .{ .name = "encode", .desc = "Encode a binary-safe Lua string as standard padded Base64.", .ty = LuaType{ .function = .{
        .args = &.{.{ .name = "data", .ty = LuaType.string }},
        .ret = &Base64Ret,
        .fn_ptr = (struct {
            fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                const state = L.?;
                const vm = fromState(state) orelse return pushNilBool(state, false);
                if (c.lua_type(state, 1) != c.LUA_TSTRING) return pushNilBool(state, false);
                var len: usize = 0;
                const ptr = c.lua_tolstring(state, 1, &len) orelse return pushNilBool(state, false);
                var arena = std.heap.ArenaAllocator.init(vm.parent);
                defer arena.deinit();
                const dest = arena.allocator().alloc(u8, std.base64.standard.Encoder.calcSize(len)) catch return pushNilBool(state, false);
                const encoded = std.base64.standard.Encoder.encode(dest, ptr[0..len]);
                _ = c.lua_pushlstring(state, encoded.ptr, encoded.len);
                c.lua_pushboolean(state, 1);
                return 2;
            }
        }).lua_fn,
    } } },
    .{ .name = "decode", .desc = "Decode standard padded Base64 into a binary-safe Lua string.", .ty = LuaType{ .function = .{
        .args = &.{.{ .name = "base64", .ty = LuaType.string }},
        .ret = &Base64Ret,
        .fn_ptr = (struct {
            fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                const state = L.?;
                const vm = fromState(state) orelse return pushNilBool(state, false);
                if (c.lua_type(state, 1) != c.LUA_TSTRING) return pushNilBool(state, false);
                var len: usize = 0;
                const ptr = c.lua_tolstring(state, 1, &len) orelse return pushNilBool(state, false);
                const source = ptr[0..len];
                const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(source) catch return pushNilBool(state, false);
                var arena = std.heap.ArenaAllocator.init(vm.parent);
                defer arena.deinit();
                const decoded = arena.allocator().alloc(u8, decoded_len) catch return pushNilBool(state, false);
                std.base64.standard.Decoder.decode(decoded, source) catch return pushNilBool(state, false);
                _ = c.lua_pushlstring(state, decoded.ptr, decoded.len);
                c.lua_pushboolean(state, 1);
                return 2;
            }
        }).lua_fn,
    } } },
} } };

const BlitzState = LuaType{ .table_def = .{ .name = "BlitzState", .fields = &.{
    .{
        .name = "set",
        .desc =
        \\Set a value in the shared state. Pass nil to delete the key.
        \\Returns true on success, or nil,false on a non-string key or unsupported value type.
        \\Tables must have a contiguous 1..n array part and string-only keys.
        ,
        .ty = LuaType{ .function = .{
            .args = &.{ .{ .name = "key", .ty = LuaType.string }, .{ .name = "value", .ty = LuaType.any } },
            .fn_ptr = &luaStateSet,
        } },
    },
    .{
        .name = "get",
        .desc =
        \\Get a value from the shared state. Returns nil if the key is missing,
        \\or nil,false on a non-string key.
        ,
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "key", .ty = LuaType.string }},
            .fn_ptr = &luaStateGet,
        } },
    },
} } };

const BlitzCmp = LuaType{ .table_def = .{ .name = "BlitzCmp", .fields = &.{
    .{
        .name = "next",
        .desc = "Select the next completion row, like <Tab>. No-op when the popup is closed.",
        .ty = LuaType{ .function = .{
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(a: *r.app.App) !void {
                    try a.cmd_queue.append(a.io, .completion_next);
                }
            }).lua_fn, "cmp.next"),
        } },
    },
    .{
        .name = "prev",
        .desc = "Select the previous completion row, like <C-p>. No-op when the popup is closed.",
        .ty = LuaType{ .function = .{
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(a: *r.app.App) !void {
                    try a.cmd_queue.append(a.io, .completion_prev);
                }
            }).lua_fn, "cmp.prev"),
        } },
    },
    .{
        .name = "accept",
        .desc = "Insert the selected completion, like <C-y>. No-op when the popup is closed.",
        .ty = LuaType{ .function = .{
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(a: *r.app.App) !void {
                    try a.cmd_queue.append(a.io, .completion_accept);
                }
            }).lua_fn, "cmp.accept"),
        } },
    },
} } };

fn luaInputGet(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L orelse return 0;
    const a = requireAppFromRegistry(state, "input.get: app not initialized") orelse return 0;
    const vm = requireVm(state, "input.get: no active lua vm") orelse return 0;
    if (vm.is_tool_vm) {
        _ = c.luaL_error(state, "input.get: not available in tool vms");
        return 0;
    }
    if (vm.main_thread_id != 0 and std.Thread.getCurrentId() != vm.main_thread_id) {
        _ = c.luaL_error(state, "input.get: only available on the main thread");
        return 0;
    }
    _ = c.lua_pushlstring(state, a.input.slice().ptr, a.input.slice().len);
    return 1;
}

const BlitzInput = LuaType{ .table_def = .{ .name = "BlitzInput", .fields = &.{
    .{
        .name = "get",
        .desc =
        \\Return the raw text of the input box. Reads the live buffer, so it
        \\runs on the main thread only: config, commands, keybinds, and the
        \\prompt hook. Tool and listener VMs and off-thread hooks such as
        \\inject error. A pasted image shows as its embedded URL.
        ,
        .ty = LuaType{ .function = .{
            .args = &.{},
            .ret = &LuaString,
            .fn_ptr = &luaInputGet,
        } },
    },
    .{
        .name = "set",
        .desc =
        \\Replace the input box text. The cursor moves to the end and the
        \\completion popup re-syncs. The change is queued and lands on the next
        \\main-loop pass. Safe from config, commands, tools, and listeners.
        ,
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "text", .ty = LuaType.string }},
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(a: *r.app.App, text: []const u8) !void {
                    try a.cmd_queue.append(a.io, .{ .input_set = text });
                }
            }).lua_fn, "input.set"),
        } },
    },
    .{
        .name = "append",
        .desc =
        \\Insert text at the cursor, like typed input. Follows the focused
        \\field: prompt, permission message, or wizard text.
        \\The change is queued and lands on the next main-loop pass. Safe
        \\from config, commands, tools, and listeners.
        ,
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "text", .ty = LuaType.string }},
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(a: *r.app.App, text: []const u8) !void {
                    try a.cmd_queue.append(a.io, .{ .input_append = text });
                }
            }).lua_fn, "input.append"),
        } },
    },
    .{
        .name = "history_prev",
        .desc =
        \\Recall the previous prompt from history into the input box, like
        \\<S-Up>. No-op at the oldest entry, while an agent runs, or outside
        \\text input.
        ,
        .ty = LuaType{ .function = .{
            .args = &.{},
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(a: *r.app.App) !void {
                    try a.cmd_queue.append(a.io, .history_prev);
                }
            }).lua_fn, "input.history_prev"),
        } },
    },
    .{
        .name = "history_next",
        .desc =
        \\Move one entry forward in prompt history, like <S-Down>. Past the
        \\newest entry the box clears. No-op while an agent runs or outside
        \\text input.
        ,
        .ty = LuaType{ .function = .{
            .args = &.{},
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(a: *r.app.App) !void {
                    try a.cmd_queue.append(a.io, .history_next);
                }
            }).lua_fn, "input.history_next"),
        } },
    },
} } };

fn luaStateSet(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L orelse return 0;
    const a = getAppFromRegistry(state) orelse return pushNilBool(state, false);
    if (c.lua_type(state, 1) != c.LUA_TSTRING) return pushNilBool(state, false);
    var klen: usize = 0;
    const key = c.lua_tolstring(state, 1, &klen) orelse return pushNilBool(state, false);
    const key_slice = key[0..klen];
    if (c.lua_type(state, 2) == c.LUA_TNIL) {
        a.lua_state.set(a.io, a.gpa, key_slice, null) catch return pushNilBool(state, false);
        c.lua_pushboolean(state, 1);
        return 1;
    }
    const value = stateValueFromLua(a.gpa, state, 2, 1) catch return pushNilBool(state, false);
    a.lua_state.set(a.io, a.gpa, key_slice, value) catch {
        lua_state.freeValue(a.gpa, value);
        return pushNilBool(state, false);
    };
    c.lua_pushboolean(state, 1);
    return 1;
}

fn luaStateGet(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L orelse return 0;
    const a = getAppFromRegistry(state) orelse return pushNilBool(state, false);
    if (c.lua_type(state, 1) != c.LUA_TSTRING) return pushNilBool(state, false);
    var klen: usize = 0;
    const key = c.lua_tolstring(state, 1, &klen) orelse return pushNilBool(state, false);
    const value = a.lua_state.get(a.gpa, a.io, key[0..klen]) catch return pushNilBool(state, false);
    if (value) |v| {
        defer lua_state.freeValue(a.gpa, v);
        pushStateValue(state, v);
        return 1;
    }
    c.lua_pushnil(state);
    return 1;
}

fn stateValueFromLua(alloc: Allocator, L: *c.lua_State, idx: c_int, depth: u32) anyerror!lua_state.Value {
    return switch (c.lua_type(L, idx)) {
        c.LUA_TBOOLEAN => .{ .boolean = c.lua_toboolean(L, idx) != 0 },
        c.LUA_TNUMBER => if (c.lua_isinteger(L, idx) != 0)
            .{ .integer = @intCast(c.lua_tointegerx(L, idx, null)) }
        else
            .{ .number = c.lua_tonumberx(L, idx, null) },
        c.LUA_TSTRING => blk: {
            var len: usize = 0;
            const s = c.lua_tolstring(L, idx, &len) orelse return error.UnsupportedValue;
            break :blk .{ .string = try alloc.dupe(u8, s[0..len]) };
        },
        c.LUA_TTABLE => .{ .table = try stateTableFromLua(alloc, L, idx, depth) },
        else => error.UnsupportedValue,
    };
}

fn stateTableFromLua(alloc: Allocator, L: *c.lua_State, idx: c_int, depth: u32) anyerror!lua_state.Table {
    if (depth > MAX_STATE_DEPTH) return error.UnsupportedValue;
    if (c.lua_checkstack(L, 4) == 0) return error.UnsupportedValue;
    const abs = c.lua_absindex(L, idx);
    var out: lua_state.Table = .{};
    errdefer lua_state.freeValue(alloc, .{ .table = out });

    const n: i64 = @intCast(c.lua_rawlen(L, abs));
    try out.array.ensureTotalCapacity(alloc, @intCast(n));
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        _ = c.lua_rawgeti(L, abs, i);
        defer c.lua_pop(L, 1);
        out.array.appendAssumeCapacity(try stateValueFromLua(alloc, L, -1, depth + 1));
    }

    c.lua_pushnil(L);
    while (c.lua_next(L, abs) != 0) {
        defer c.lua_pop(L, 1);
        if (c.lua_type(L, -2) == c.LUA_TNUMBER) {
            if (c.lua_isinteger(L, -2) == 0) return error.UnsupportedValue;
            const k = c.lua_tointegerx(L, -2, null);
            if (k >= 1 and k <= n) continue;
            return error.UnsupportedValue;
        }
        if (c.lua_type(L, -2) != c.LUA_TSTRING) return error.UnsupportedValue;
        var klen: usize = 0;
        const k = c.lua_tolstring(L, -2, &klen) orelse return error.UnsupportedValue;
        try lua_state.mapPut(alloc, &out.map, k[0..klen], try stateValueFromLua(alloc, L, -1, depth + 1));
    }
    return out;
}

fn pushStateValue(L: *c.lua_State, value: lua_state.Value) void {
    switch (value) {
        .boolean => |b| c.lua_pushboolean(L, @intFromBool(b)),
        .integer => |i| c.lua_pushinteger(L, @intCast(i)),
        .number => |n| c.lua_pushnumber(L, n),
        .string => |s| _ = c.lua_pushlstring(L, s.ptr, s.len),
        .table => |t| {
            c.lua_createtable(L, @intCast(t.array.items.len), @intCast(t.map.count()));
            for (t.array.items, 0..) |item, i| {
                pushStateValue(L, item);
                c.lua_rawseti(L, -2, @intCast(i + 1));
            }
            var it = t.map.iterator();
            while (it.next()) |entry| {
                _ = c.lua_pushlstring(L, entry.key_ptr.ptr, entry.key_ptr.len);
                pushStateValue(L, entry.value_ptr.*);
                c.lua_rawset(L, -3);
            }
        },
    }
}

const BlitzCmd = LuaType{ .table_def = .{ .name = "BlitzCmd", .fields = &.{
    .{
        .name = "reset_session",
        .desc = "Reset the active session.",
        .ty = LuaType{
            .function = .{
                .args = &.{
                    .{ .name = "reset_usage", .ty = LuaType.boolean, .optional = true, .desc = "also zero the session token usage" },
                },
                .fn_ptr = LuaFnBind((struct {
                    fn lua_fn(_: *c.lua_State, a: *r.app.App, reset_usage: ?bool) !void {
                        try a.cmd_queue.append(a.io, .{ .reset_session = reset_usage orelse false });
                    }
                }).lua_fn, "cmd.reset_session"),
            },
        },
    },
    .{
        .name = "cd",
        .desc = "Change the working directory.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "path", .ty = LuaType.string }},
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, path: []const u8) !void {
                    try a.cmd_queue.append(a.io, .{ .cd = path });
                }
            }).lua_fn, "cmd.cd"),
        } },
    },
    .{
        .name = "cancel",
        .desc = "Cancel all in-flight agent work and drop streaming preview.",
        .ty = LuaType{ .function = .{
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App) !void {
                    try a.cmd_queue.append(a.io, .cancel);
                }
            }).lua_fn, "cmd.cancel"),
        } },
    },
    .{
        .name = "retry",
        .desc = "Retry the main agent's last turn.",
        .ty = LuaType{ .function = .{
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App) !void {
                    try a.cmd_queue.append(a.io, .retry);
                }
            }).lua_fn, "cmd.retry"),
        } },
    },
    .{
        .name = "compact",
        .desc = "Compact the main agent now when idle, or before its next turn while running.",
        .ty = LuaType{ .function = .{
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App) !void {
                    try a.cmd_queue.append(a.io, .compact);
                }
            }).lua_fn, "cmd.compact"),
        } },
    },
    .{
        .name = "message_timeline",
        .desc = "Push an entry into the timeline.",
        .ty = LuaType{ .function = .{
            .args = &.{ .{ .name = "role", .ty = LuaType.string }, .{ .name = "text", .ty = LuaType.string } },
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, role_str: []const u8, text: []const u8) !void {
                    const role: r.app.TimelineRole = if (std.mem.eql(u8, role_str, "system"))
                        .system
                    else if (std.mem.eql(u8, role_str, "user"))
                        .user
                    else if (std.mem.eql(u8, role_str, "agent"))
                        .agent
                    else
                        return error.InvalidRole;

                    var parts = try a.sessionAlloc().alloc(r.app.TimelinePart, 1);
                    parts[0] = .{ .message = text };
                    try a.cmd_queue.append(a.io, .{ .push_timeline_entry = .{
                        .role = role,
                        .parts = parts,
                    } });
                }
            }).lua_fn, "cmd.message_timeline"),
        } },
    },
    .{
        .name = "prompt",
        .desc = "Send a user message to the main agent (queued if running, restarted if idle), or start a general agent if none exists.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "text", .ty = LuaType.string }},
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, text: []const u8) !void {
                    const parts = [_]r.sdk.Part{.{ .text = text }};
                    const entry = try r.app.TimelineEntry.userMessageSimple(a.sessionAlloc(), .user, text);
                    if (a.main_agent_id) |id| {
                        try a.cmd_queue.append(a.io, .{ .queue_agent_message = .{
                            .agent_id = id,
                            .parts = &parts,
                            .timeline_entry = entry,
                        } });
                    } else {
                        const id = a.registry.reserve(null) orelse return;
                        a.cmd_queue.append(a.io, .{ .spawn_agent = .{
                            .agent_id = id,
                            .agent_type = @backingInt(r.ContextFactory.AgentType.general),
                            .prompt = &parts,
                            .timeline_entry = entry,
                            .cwd = a.cwd,
                        } }) catch {
                            a.registry.releaseReservation(id);
                            return;
                        };
                    }
                }
            }).lua_fn, "cmd.prompt"),
        } },
    },
    .{
        .name = "select",
        .desc = std.fmt.comptimePrint("Open the ask widget with up to {d} questions and return at once. The callback runs with one answer list per question when every question is resolved, and with nil when canceled. Each answer entry is a pick table with text and a 1-based index; a custom-message pick has no index. Single-select questions keep the custom-message row, multi_select questions toggle several options instead.", .{r.permissions.MAX_QUESTIONS}),
        .ty = LuaType{ .function = .{
            .args = &.{
                .{ .name = "request", .ty = AskRequestDef },
                .{ .name = "func", .ty = LuaType{ .raw_refs = .{ .text = "fun(answers: BlitzAskPick[][]|nil)", .refs = &.{ AskAnswerListDef, AskPickDef } } } },
            },
            .fn_ptr = (struct {
                fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                    const state = L.?;
                    const a = requireAppFromRegistry(state, "cmd.select: app not initialized") orelse return 0;
                    const vm = requireVm(state, "cmd.select: no active lua vm") orelse return 0;
                    if (vm.is_tool_vm) {
                        _ = c.luaL_error(state, "cmd.select: not available in tool vms");
                        return 0;
                    }
                    const questions = readAskRequest(state, "cmd.select", 1, vm.luaArena()) orelse return 0;

                    c.lua_pushvalue(state, 2);
                    const func_ref = c.luaL_ref(state, c.LUA_REGISTRYINDEX);

                    const sel = r.selection.Selection.create(a.gpa, questions, func_ref) catch {
                        c.luaL_unref(state, c.LUA_REGISTRYINDEX, func_ref);
                        _ = c.luaL_error(state, "cmd.select: out of memory");
                        return 0;
                    };

                    const g = a.selection_queue.lock(a.io);
                    g.ptr.append(a.gpa, sel) catch {
                        g.unlock();
                        sel.destroy();
                        c.luaL_unref(state, c.LUA_REGISTRYINDEX, func_ref);
                        _ = c.luaL_error(state, "cmd.select: queue append failed");
                        return 0;
                    };
                    g.unlock();
                    a.dirty = true;
                    return 0;
                }
            }).lua_fn,
        } },
    },
    .{
        .name = "attach_screenshot",
        .desc = "Attach a screenshot/image to the current input.",
        .ty = LuaType{ .function = .{
            .args = &.{ .{ .name = "data", .ty = LuaType.string }, .{ .name = "media_type", .ty = LuaType.string, .optional = true } },
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(state: *c.lua_State, a: *r.app.App, data: []const u8, media_type: ?[]const u8) !void {
                    if (try isToolVm(state)) return;
                    try a.cmd_queue.append(a.io, .{ .attach_screenshot = .{
                        .media_type = media_type orelse "image/png",
                        .data = data,
                    } });
                }
            }).lua_fn, "cmd.attach_screenshot"),
        } },
    },
} } };

fn enqueueAgentTermination(a: *r.app.App, agent_id: r.AgentId, command: r.cmd.Command) ![]const u8 {
    if (a.registry.get(agent_id) == null) return "Not Found";
    try a.cmd_queue.append(a.io, command);
    return "Success";
}

const BlitzAgent = LuaType{ .table_def = .{ .name = "BlitzAgent", .fields = &.{
    .{
        .name = "spawn",
        .desc = "Reserve a free slot and enqueue a spawn into it. Args take background to detach the agent from the timeline and on_complete, a one-shot main-thread callback for the end of the spawned run.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "args", .ty = SpawnAgentArgsDef }},
            .fn_ptr = (struct {
                fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                    const state = L.?;
                    const a = requireAppFromRegistry(state, "agent.spawn: app not initialized") orelse return 0;
                    const vm = requireVm(state, "agent.spawn: no active lua vm") orelse return 0;

                    const SpawnArgs = struct {
                        parent_id: ?r.AgentId = null,
                        prompt: []const u8,
                        agent_type: ?u32 = null,
                        cwd: ?[]const u8 = null,
                        background: ?bool = null,
                        task: ?[]const u8 = null,
                        clean: ?bool = null,
                        on_complete: ?LuaFnRef = null,
                    };

                    if (c.lua_type(state, 1) == c.LUA_TTABLE) {
                        _ = c.lua_getfield(state, 1, "on_complete");
                        const oc_type = c.lua_type(state, -1);
                        c.lua_pop(state, 1);
                        if (oc_type == c.LUA_TFUNCTION and vm.is_tool_vm) {
                            _ = c.luaL_error(state, "agent.spawn: on_complete needs the main vm, use blitz.hooks.agent_complete in listeners");
                            return 0;
                        }
                        if (oc_type != c.LUA_TNIL and oc_type != c.LUA_TFUNCTION) {
                            _ = c.luaL_error(state, "agent.spawn: on_complete must be a function");
                            return 0;
                        }
                    }

                    const spawn = switch (readAnyValueAlloc(SpawnArgs, state, "agent.spawn", 1, vm.luaArena())) {
                        .ok => |v| v,
                        .err => |msg| {
                            _ = c.luaL_error(state, "%s", msg.ptr);
                            return 0;
                        },
                    };

                    var resolved_cwd: []const u8 = "";
                    if (spawn.cwd) |raw_cwd| {
                        if (raw_cwd.len > 0) {
                            const base = if (spawn.parent_id) |pid|
                                if (a.registry.get(pid)) |parent| parent.cwd else a.cwd
                            else
                                a.cwd;
                            resolved_cwd = std.fs.path.resolve(vm.luaArena(), &.{ base, raw_cwd }) catch {
                                unrefSpawnCb(state, spawn.on_complete);
                                _ = c.luaL_error(state, "agent.spawn: invalid cwd");
                                return 0;
                            };
                        }
                    }

                    var args: r.cmd.Command.SpawnArgs = .{
                        .agent_id = .{ .index = 0, .generation = 0 },
                        .parent_id = spawn.parent_id,
                        .prompt = &.{},
                        .cwd = resolved_cwd,
                        .background = spawn.background orelse false,
                        .task = spawn.task orelse "",
                        .clean = spawn.clean orelse false,
                    };
                    if (spawn.agent_type) |t| {
                        if (t > std.math.maxInt(u8)) {
                            unrefSpawnCb(state, spawn.on_complete);
                            _ = c.luaL_error(state, "agent.spawn: agent_type out of range");
                            return 0;
                        }
                        args.agent_type = @intCast(t);
                    }
                    const parts = [_]r.sdk.Part{.{ .text = spawn.prompt }};
                    args.prompt = &parts;

                    const id = a.registry.reserve(spawn.parent_id) orelse {
                        unrefSpawnCb(state, spawn.on_complete);
                        c.lua_pushnil(state);
                        return 1;
                    };
                    args.agent_id = id;

                    a.cmd_queue.append(a.io, .{ .spawn_agent = args }) catch {
                        a.registry.releaseReservation(id);
                        unrefSpawnCb(state, spawn.on_complete);
                        c.lua_pushnil(state);
                        return 1;
                    };
                    if (vm.owner) |owner| a.addToolChild(owner.agent_id, owner.call_id, id) catch {};
                    if (spawn.on_complete) |cb| {
                        vm.spawn_callbacks.put(vm.parent, id.pack(), cb.idx) catch {
                            c.luaL_unref(state, c.LUA_REGISTRYINDEX, cb.idx);
                        };
                    }
                    pushAny(state, id);
                    return 1;
                }
            }).lua_fn,
            .ret = &AgentIdOrNilDef,
        } },
    },
    .{
        .name = "message",
        .desc = "Queue a user message for the given agent.",
        .ty = LuaType{ .function = .{
            .args = &.{ .{ .name = "agent_id", .ty = AgentIdDef }, .{ .name = "text", .ty = LuaType.string } },
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, agent_id: r.AgentId, text: []const u8) !void {
                    const parts = [_]r.sdk.Part{.{ .text = text }};
                    try a.cmd_queue.append(a.io, .{ .queue_agent_message = .{
                        .agent_id = agent_id,
                        .parts = &parts,
                    } });
                }
            }).lua_fn, "agent.message"),
        } },
    },
    .{
        .name = "await",
        .desc = "Block until the referenced agent reaches a terminal state.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &LuaInteger,
            .fn_ptr = (struct {
                fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                    const state = L.?;
                    const a = requireAppFromRegistry(state, "agent.await: app not initialized") orelse return 0;
                    const vm = requireVm(state, "agent.await: no active lua vm") orelse return 0;
                    const id = readAgentIdArg(state, "agent.await", 1);
                    const io = a.io;
                    if (a.registry.state(id) == null) {
                        c.lua_pushinteger(state, AWAIT_INVALID);
                        return 1;
                    }
                    const slot = &a.registry.slots[id.index];

                    switch (slot.state.load(.acquire)) {
                        .complete => {
                            c.lua_pushinteger(state, AWAIT_COMPLETE);
                            return 1;
                        },
                        .failed => {
                            c.lua_pushinteger(state, AWAIT_FAILED);
                            return 1;
                        },
                        .free => {
                            c.lua_pushinteger(state, AWAIT_INVALID);
                            return 1;
                        },
                        .reserved, .active => {},
                    }

                    if (vm.main_thread_id != 0) {
                        _ = c.luaL_error(state, "agent.await: not available in the main vm");
                        return 0;
                    }
                    vm.vm_mu.unlock(io);
                    slot.event.wait(io) catch {
                        vm.vm_mu.lockUncancelable(io);
                        c.lua_pushinteger(state, AWAIT_CANCELED);
                        return 1;
                    };
                    vm.vm_mu.lockUncancelable(io);

                    if (a.registry.state(id) == null) {
                        c.lua_pushinteger(state, AWAIT_CANCELED);
                        return 1;
                    }
                    const slot_now = &a.registry.slots[id.index];
                    const code: c_int = switch (slot_now.state.load(.acquire)) {
                        .complete => AWAIT_COMPLETE,
                        .failed => AWAIT_FAILED,
                        else => AWAIT_CANCELED,
                    };
                    c.lua_pushinteger(state, code);
                    return 1;
                }
            }).lua_fn,
        } },
    },
    .{
        .name = "result",
        .desc = "Return the awaited agent's last assistant text.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &StringOrNilDef,
            .fn_ptr = (struct {
                fn lua_fn(L: ?*c.lua_State) callconv(.c) c_int {
                    const state = L.?;
                    const a = requireAppFromRegistry(state, "agent.result: app not initialized") orelse return 0;
                    const id = readAgentIdArg(state, "agent.result", 1);
                    const agent = a.registry.get(id) orelse {
                        _ = c.luaL_error(state, "agent.result: agent not found");
                        return 0;
                    };
                    if (agent.history().len == 0) {
                        _ = c.luaL_error(state, "agent.result: agent has no timeline entries");
                        return 0;
                    }

                    const last_msg = &agent.history()[agent.history().len -| 1];
                    var total: usize = 0;
                    for (last_msg.parts()) |p| switch (p) {
                        .text => |t| total += t.len,
                        else => {},
                    };
                    if (total == 0) {
                        _ = c.lua_pushlstring(state, "", 0);
                        return 1;
                    }

                    var b: c.luaL_Buffer = undefined;
                    c.luaL_buffinit(state, &b);
                    for (last_msg.parts()) |p| switch (p) {
                        .text => |t| c.luaL_addlstring(&b, t.ptr, t.len),
                        else => {},
                    };
                    c.luaL_pushresult(&b);
                    return 1;
                }
            }).lua_fn,
        } },
    },
    .{
        .name = "history",
        .desc = "Return the full message history of an agent as a list of BlitzHistoryRow.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &HistoryRowListDef,
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(L: *c.lua_State, a: *r.app.App, agent_id: r.AgentId) ![]HistoryBinder.Row {
                    return HistoryBinder.rows(L, a, agent_id, false);
                }
            }).lua_fn, "agent.history"),
        } },
    },
    .{
        .name = "history_since_checkpoint",
        .desc = "Return the agent history from the user prompt that started the current turn, as a list of BlitzHistoryRow. The checkpoint resets when the agent resets or its history is replaced: session load, rewind or compaction. A canceled run keeps the checkpoint: the next prompt after a cancel extends the same turn.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &HistoryRowListDef,
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(L: *c.lua_State, a: *r.app.App, agent_id: r.AgentId) ![]HistoryBinder.Row {
                    return HistoryBinder.rows(L, a, agent_id, true);
                }
            }).lua_fn, "agent.history_since_checkpoint"),
        } },
    },
    .{
        .name = "cancel",
        .desc = "Cancel the given agent. Returns 'Success' or 'Not Found'.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &LuaString,
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, agent_id: r.AgentId) ![]const u8 {
                    return enqueueAgentTermination(a, agent_id, .{ .cancel_agent = agent_id });
                }
            }).lua_fn, "agent.cancel"),
        } },
    },
    .{
        .name = "close",
        .desc = "Cancel a finished or running agent and free its slot. History stays rendered. Returns 'Success' or 'Not Found'.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &LuaString,
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, agent_id: r.AgentId) ![]const u8 {
                    return enqueueAgentTermination(a, agent_id, .{ .close_agent = agent_id });
                }
            }).lua_fn, "agent.close"),
        } },
    },
    .{
        .name = "get_model",
        .desc = "Return the model id the live agent currently runs on. Stays truthful while the agent type definition changes mid run.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &LuaString,
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, agent_id: r.AgentId) ![]const u8 {
                    const agent = a.registry.get(agent_id) orelse return error.AgentNotFound;
                    return agent.model.languageModel().modelId();
                }
            }).lua_fn, "agent.get_model"),
        } },
    },
    .{
        .name = "get_effort",
        .desc = "Return the reasoning effort of the live agent as a tag string. Stays truthful while the agent type definition changes mid run.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &LuaString,
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, agent_id: r.AgentId) ![]const u8 {
                    const agent = a.registry.get(agent_id) orelse return error.AgentNotFound;
                    return @tagName(agent.reasoning_effort);
                }
            }).lua_fn, "agent.get_effort"),
        } },
    },
    .{
        .name = "set_task_description",
        .desc = "Replace the task description of a live agent, also mid run. The text shows in agent listings and permission payloads. A main agent starts with an empty task; a listener can set it after evaluating blitz.agent.get_prompt.",
        .ty = LuaType{ .function = .{
            .args = &.{ .{ .name = "agent_id", .ty = AgentIdDef }, .{ .name = "description", .ty = LuaType.string } },
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, agent_id: r.AgentId, description: []const u8) !void {
                    if (a.registry.get(agent_id) == null) return error.AgentNotFound;
                    try a.cmd_queue.append(a.io, .{ .set_agent_task = .{ .agent_id = agent_id, .task = description } });
                }
            }).lua_fn, "agent.set_task_description"),
        } },
    },
    .{
        .name = "get_task_description",
        .desc = "Return the current task description of the agent. Empty when nothing was set.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &LuaString,
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, agent_id: r.AgentId) ![]const u8 {
                    const agent = a.registry.get(agent_id) orelse return error.AgentNotFound;
                    return agent.task_description;
                }
            }).lua_fn, "agent.get_task_description"),
        } },
    },
    .{
        .name = "get_prompt",
        .desc = "Return the user prompt that started the agent's current turn. Set before agent_started fires; a retry or a cancel continuation keeps the prompt of the turn.",
        .ty = LuaType{ .function = .{
            .args = &.{.{ .name = "agent_id", .ty = AgentIdDef }},
            .ret = &LuaString,
            .fn_ptr = LuaFnBind((struct {
                fn lua_fn(_: *c.lua_State, a: *r.app.App, agent_id: r.AgentId) ![]const u8 {
                    const agent = a.registry.get(agent_id) orelse return error.AgentNotFound;
                    return agent.turn_prompt orelse "";
                }
            }).lua_fn, "agent.get_prompt"),
        } },
    },
} } };

// ── Lua Tool Registry (per-VM, reached via registry lookup) ─────────

const LuaToolEntry = struct {
    name: [128]u8 = undefined,
    name_len: usize = 0,
    description: []const u8 = "",
    snippet: [256]u8 = undefined,
    snippet_len: usize = 0,
    guidelines: [512]u8 = undefined,
    guidelines_len: usize = 0,
    schema: [2048]u8 = undefined,
    schema_len: usize = 0,
    requires_vision: bool = false,
    nested_tools: ?[]const []const u8 = null,
    func_ref: c_int = c.LUA_NOREF,
    state_ref: c_int = c.LUA_NOREF,
    L: ?*c.lua_State = null,

    fn nameSlice(self: *const LuaToolEntry) []const u8 {
        return self.name[0..self.name_len];
    }
    fn descSlice(self: *const LuaToolEntry) []const u8 {
        return self.description;
    }
    fn snippetSlice(self: *const LuaToolEntry) []const u8 {
        return self.snippet[0..self.snippet_len];
    }
    fn guidelinesSlice(self: *const LuaToolEntry) []const u8 {
        return self.guidelines[0..self.guidelines_len];
    }
    fn schemaSlice(self: *const LuaToolEntry) []const u8 {
        return self.schema[0..self.schema_len];
    }
};

const LuaBindEntry = struct {
    key: tui.Key = .{ .code = .{ .char = 0 } },
    description: [128]u8 = undefined,
    description_len: usize = 0,
    func_ref: c_int = c.LUA_NOREF,

    fn descriptionSlice(self: *const LuaBindEntry) []const u8 {
        return self.description[0..self.description_len];
    }
};

const LuaHookEntry = struct {
    tag: r.events.AppEventTag,
    func_ref: c_int = c.LUA_NOREF,
};

const LuaInjectEntry = struct {
    func_ref: c_int,
    hook: r.inject.LuaInjectHook = .{},
};

const LuaCommandEntry = struct {
    name: [128]u8 = undefined,
    name_len: usize = 0,
    description: [128]u8 = undefined,
    description_len: usize = 0,
    func_ref: c_int = c.LUA_NOREF,

    fn nameSlice(self: *const LuaCommandEntry) []const u8 {
        return self.name[0..self.name_len];
    }

    fn descriptionSlice(self: *const LuaCommandEntry) ?[]const u8 {
        if (self.description_len == 0) return null;
        return self.description[0..self.description_len];
    }
};

fn fieldName(comptime field: []const u8) [*:0]const u8 {
    return (field ++ "\x00").ptr;
}

fn pushAny(L: *c.lua_State, value: anytype) void {
    const T = @TypeOf(value);
    const Info = @typeInfo(T);
    switch (Info) {
        .optional => {
            if (value) |inner| {
                pushAny(L, inner);
            } else {
                c.lua_pushnil(L);
            }
        },
        .bool => c.lua_pushboolean(L, @intFromBool(value)),
        .comptime_int, .int => c.lua_pushinteger(L, @intCast(value)),
        .comptime_float, .float => c.lua_pushnumber(L, @floatCast(value)),
        .@"enum" => c.lua_pushinteger(L, @backingInt(value)),
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8) {
                _ = c.lua_pushlstring(L, value.ptr, value.len);
            } else if (ptr.size == .slice) {
                c.lua_createtable(L, @intCast(value.len), 0);
                for (value, 0..) |item, i| {
                    pushAny(L, item);
                    c.lua_rawseti(L, -2, @intCast(i + 1));
                }
            } else {
                @compileError("pushAny: unsupported pointer type " ++ @typeName(T));
            }
        },
        .array => |arr| {
            if (arr.child == u8) {
                _ = c.lua_pushlstring(L, &value, value.len);
            } else {
                c.lua_createtable(L, @intCast(value.len), 0);
                for (value, 0..) |item, i| {
                    pushAny(L, item);
                    c.lua_rawseti(L, -2, @intCast(i + 1));
                }
            }
        },
        .@"union" => {
            if (T != tui.Color) @compileError("pushAny: unsupported union type " ++ @typeName(T));
            const hex = value.toHexStr();
            _ = c.lua_pushlstring(L, &hex, hex.len);
        },
        .@"struct" => |str| {
            if (T == r.AgentId) {
                c.lua_pushinteger(L, @intCast(id_pack: {
                    const Backing = str.backing_integer.?;
                    break :id_pack @as(Backing, @bitCast(value));
                }));
                return;
            }
            c.lua_createtable(L, 0, @intCast(str.field_names.len));
            inline for (str.field_names) |field_name| {
                pushAny(L, @field(value, field_name));
                c.lua_setfield(L, -2, fieldName(field_name));
            }
        },
        .void => {},
        else => @compileError("pushAny: unsupported type " ++ @typeName(T)),
    }
}

fn setFieldPushed(L: *c.lua_State, table_idx: c_int, comptime field: []const u8) void {
    c.lua_setfield(L, table_idx, fieldName(field));
}

fn setFieldAny(L: *c.lua_State, table_idx: c_int, comptime field: []const u8, value: anytype) void {
    pushAny(L, value);
    setFieldPushed(L, table_idx, field);
}

fn setCFunctionField(
    L: *c.lua_State,
    table_idx: c_int,
    comptime field: []const u8,
    func: c.lua_CFunction,
) void {
    c.lua_pushcfunction(L, func);
    setFieldPushed(L, table_idx, field);
}

fn pushLuaValue(L: *c.lua_State, comptime value: LuaType.Value) void {
    switch (value) {
        .integer => |n| c.lua_pushinteger(L, n),
        .string => |s| _ = c.lua_pushlstring(L, s.ptr, s.len),
        .strings => |list| {
            c.lua_createtable(L, @intCast(list.len), 0);
            inline for (list, 1..) |s, i| {
                _ = c.lua_pushlstring(L, s.ptr, s.len);
                c.lua_rawseti(L, -2, i);
            }
        },
    }
}

fn pushLuaType(L: *c.lua_State, comptime ty: LuaType) void {
    const def = switch (ty) {
        .table_def => |def| def,
        else => @compileError("Lua API root must be a table_def"),
    };

    c.lua_createtable(L, 0, @intCast(def.fields.len));
    inline for (def.fields) |field| {
        if (field.value) |value| {
            pushLuaValue(L, value);
            setFieldPushed(L, -2, field.name);
        } else switch (field.ty) {
            .table_def => {
                pushLuaType(L, field.ty);
                setFieldPushed(L, -2, field.name);
            },
            .function => |f| {
                if (f.fn_ptr) |fn_ptr| {
                    setCFunctionField(L, -2, field.name, fn_ptr);
                }
            },
            else => {},
        }
    }
}

fn setLuaTypeGlobal(L: *c.lua_State, comptime name: []const u8, comptime ty: LuaType) void {
    pushLuaType(L, ty);
    c.lua_setglobal(L, fieldName(name));
}

fn setClosureField(
    L: *c.lua_State,
    table_idx: c_int,
    comptime field: []const u8,
    userdata: *anyopaque,
    func: c.lua_CFunction,
) void {
    c.lua_pushlightuserdata(L, userdata);
    c.lua_pushcclosure(L, func, 1);
    setFieldPushed(L, table_idx, field);
}

fn pushNilBool(L: *c.lua_State, ok: bool) c_int {
    c.lua_pushnil(L);
    c.lua_pushboolean(L, @intFromBool(ok));
    return 2;
}

fn pushStatusNil(L: *c.lua_State, status: c_int) c_int {
    c.lua_pushinteger(L, status);
    c.lua_pushnil(L);
    return 2;
}

fn readAnyValue(comptime T: type, state: *c.lua_State, idx: c_int) ?T {
    const res = readAnyValueAlloc(T, state, "unknown", idx, null);
    switch (res) {
        .ok => |t| return t,
        .err => return null,
    }
}

fn ReadResult(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: []const u8,

        /// to many curly brackets?
        pub fn Err(err: []const u8) @This() {
            return .{ .err = err };
        }

        /// to many curly brackets?
        pub fn Ok(v: T) @This() {
            return .{ .ok = v };
        }
    };
}

fn readAnyValueAlloc(
    comptime T: type,
    state: *c.lua_State,
    comptime name: []const u8,
    idx: c_int,
    allocator: ?Allocator,
) ReadResult(T) {
    if (T == LuaFnRef) {
        if (c.lua_type(state, idx) != c.LUA_TFUNCTION) return .Err(name ++ " is not a function");
        c.lua_pushvalue(state, idx);
        return .Ok(.{ .idx = c.luaL_ref(state, c.LUA_REGISTRYINDEX) });
    }

    if (T == LuaTableRef) {
        if (c.lua_type(state, idx) != c.LUA_TTABLE) return .Err(name ++ " is not a table");
        return .Ok(.{ .idx = c.lua_absindex(state, idx) });
    }

    if (T == SkillFilterArg) {
        const kind = c.lua_type(state, idx);
        if (kind == c.LUA_TNIL) return .Ok(.{});
        if (kind == c.LUA_TBOOLEAN) return .Ok(.{ .enabled = c.lua_toboolean(state, idx) != 0 });
        if (kind != c.LUA_TTABLE) return .Err(name ++ " must be a boolean or a table");

        const abs = c.lua_absindex(state, idx);
        c.lua_pushnil(state);
        while (c.lua_next(state, abs) != 0) {
            c.lua_pop(state, 1);
            var len: usize = 0;
            const known = c.lua_type(state, -1) == c.LUA_TSTRING and blk: {
                const key = c.lua_tolstring(state, -1, &len)[0..len];
                break :blk std.mem.eql(u8, key, "only") or std.mem.eql(u8, key, "except");
            };
            if (!known) {
                c.lua_pop(state, 1);
                return .Err(name ++ " table accepts only the keys `only` and `except`");
            }
        }

        const Raw = struct {
            only: SkillNameList = .{},
            except: SkillNameList = .{},
        };
        const raw = switch (readAnyValueAlloc(Raw, state, name, idx, allocator)) {
            .ok => |value| value,
            .err => |msg| return .Err(msg),
        };
        return .Ok(.{
            .only = raw.only.items,
            .except = raw.except.items,
        });
    }

    if (T == ThemeArg) {
        if (c.lua_type(state, idx) != c.LUA_TTABLE) return .Err(name ++ " is not a table");
        var out: ThemeArg = .{};
        inline for (theme_colors, 0..) |binding, i| {
            switch (readAnyFieldAlloc(?[]const u8, state, binding[0], idx, allocator)) {
                .ok => |v| out.colors[i] = v,
                .err => |msg| return .Err(msg),
            }
        }
        return .Ok(out);
    }

    if (T == ToolNameList) {
        const alloc = allocator orelse return .Err(name ++ " require allocator");
        var out: std.ArrayList([]const u8) = .empty;
        if (collectToolNames(state, idx, alloc, &out, 0)) |msg| return .Err(msg);
        return .Ok(.{ .items = out.items });
    }

    if (T == SkillNameList) {
        const kind = c.lua_type(state, idx);
        if (kind == c.LUA_TNIL) return .Ok(.{});
        if (kind != c.LUA_TTABLE) return .Err(name ++ " must be a list of strings");

        const items = switch (readAnyValueAlloc([]const []const u8, state, name, idx, allocator)) {
            .ok => |value| value,
            .err => |msg| return .Err(msg),
        };
        return .Ok(.{ .items = items });
    }

    switch (@typeInfo(T)) {
        .pointer => |ptr| {
            if (ptr.size != .slice) @compileError("readAnyValue: unsupported pointer type " ++ @typeName(T));
            if (ptr.child == u8) {
                if (c.lua_type(state, idx) != c.LUA_TSTRING) return .Err(name ++ " is not a string");
                var len: usize = 0;
                const sptr = c.lua_tolstring(state, idx, &len) orelse return .Err(name ++ ": failed string conversion");
                if (allocator) |alloc| return .Ok(alloc.dupe(u8, sptr[0..len]) catch return .Err("oom"));
                return .Ok(sptr[0..len]);
            }
            if (c.lua_type(state, idx) != c.LUA_TTABLE) return .Err(name ++ " must be table for allocation");
            const alloc = allocator orelse return .Err(name ++ " require allocator");
            const abs = c.lua_absindex(state, idx);
            const len = c.lua_rawlen(state, abs);
            const result = alloc.alloc(ptr.child, len) catch return .Err("oom");
            var n: usize = 0;
            for (0..len) |i| {
                _ = c.lua_rawgeti(state, abs, @intCast(i + 1));
                defer c.lua_pop(state, 1);
                if (c.lua_type(state, -1) == c.LUA_TNIL) continue;

                const res = readAnyValueAlloc(ptr.child, state, @typeName(ptr.child), -1, allocator);
                switch (res) {
                    .ok => |v| {
                        result[n] = v;
                        n += 1;
                    },
                    .err => |msg| return .Err(msg),
                }
            }
            return .Ok(result[0..n]);
        },
        .int, .comptime_int => {
            if (c.lua_type(state, idx) != c.LUA_TNUMBER) return .Err(name ++ " not a number");
            const n = c.lua_tointegerx(state, idx, null);
            if (T != comptime_int) {
                if (@typeInfo(T).int.signedness == .unsigned and n < 0) return .Err(name ++ " is unsigned");
                if (n < std.math.minInt(T) or n > std.math.maxInt(T)) return .Err(name ++ " integer overflow");
            }
            return .Ok(@as(T, @intCast(n)));
        },
        .float, .comptime_float => {
            if (c.lua_type(state, idx) != c.LUA_TNUMBER) return .Err(name ++ " not a float");
            return .Ok(@as(T, @floatCast(c.lua_tonumberx(state, idx, null))));
        },
        .bool => {
            if (c.lua_type(state, idx) != c.LUA_TBOOLEAN) return .Err(name ++ " not a bool");
            return .Ok(c.lua_toboolean(state, idx) != 0);
        },
        .@"enum" => {
            if (c.lua_type(state, idx) != c.LUA_TNUMBER) return .Err(name ++ " not a number");
            const n = c.lua_tointegerx(state, idx, null);
            const info = @typeInfo(T).@"enum";
            if (n < 0 or n > std.math.maxInt(info.tag_type)) return .Err(name ++ " overflow");
            if (info.mode == .exhaustive and n >= info.field_names.len) return .Err(name ++ " invalid enum value");
            return .Ok(@fromBackingInt(@intCast(@as(info.tag_type, @intCast(n)))));
        },
        .array => |arr| {
            if (c.lua_type(state, idx) != c.LUA_TTABLE) return .Err(name ++ " not a table");
            const abs = c.lua_absindex(state, idx);
            if (c.lua_rawlen(state, abs) != arr.len) return .Err(name ++ " array length mismatch");
            var result: T = undefined;
            for (&result, 0..) |*item, i| {
                _ = c.lua_rawgeti(state, abs, @intCast(i + 1));
                defer c.lua_pop(state, 1);

                const res = readAnyValueAlloc(arr.child, state, @typeName(arr.child), -1, allocator);
                switch (res) {
                    .ok => |val| item.* = val,
                    .err => |msg| return .Err(msg),
                }
            }
            return .Ok(result);
        },
        .@"struct" => |str| {
            if (T == r.AgentId) {
                if (c.lua_type(state, idx) != c.LUA_TNUMBER) return .Err(name ++ " not a number");
                const Backing = str.backing_integer.?;
                const n = c.lua_tointegerx(state, idx, null);
                if (n < std.math.minInt(Backing) or n > std.math.maxInt(Backing)) return .Err(name ++ " integer overflow");
                return .Ok(@as(T, @bitCast(@as(Backing, @intCast(n)))));
            }
            if (c.lua_type(state, idx) != c.LUA_TTABLE) return .Err(name ++ " is not a table");
            var result: T = undefined;
            inline for (str.field_names, str.field_types) |field_name, FieldType| {
                const res = readAnyFieldAlloc(FieldType, state, field_name, idx, allocator);
                switch (res) {
                    .ok => |val| @field(result, field_name) = val,
                    .err => |msg| return .Err(msg),
                }
            }
            return .Ok(result);
        },
        .optional => |opt| {
            const res = readAnyValueAlloc(opt.child, state, name, idx, allocator);
            switch (res) {
                .ok => |val| return .Ok(val),
                .err => return .Ok(null),
            }
        },
        else => @compileError("readAnyValue: unsupported type " ++ @typeName(T)),
    }
}

fn readAnyFieldAlloc(comptime T: type, state: *c.lua_State, comptime field: []const u8, table_idx: c_int, allocator: ?Allocator) ReadResult(T) {
    const abs = c.lua_absindex(state, table_idx);
    _ = c.lua_getfield(state, abs, fieldName(field));
    defer c.lua_pop(state, 1);
    return readAnyValueAlloc(T, state, field, -1, allocator);
}

fn getStringField(state: *c.lua_State, table_idx: c_int, field: [*:0]const u8, dest: []u8) ?usize {
    _ = c.lua_getfield(state, table_idx, field);
    defer c.lua_pop(state, 1);
    if (c.lua_type(state, -1) != c.LUA_TSTRING) return null;
    var len: usize = 0;
    const ptr = c.lua_tolstring(state, -1, &len);
    if (len > dest.len) return null;
    @memcpy(dest[0..len], ptr[0..len]);
    return len;
}

fn readToolDescription(state: *c.lua_State, table_idx: c_int, alloc: Allocator) ![]const u8 {
    _ = c.lua_getfield(state, table_idx, "description");
    defer c.lua_pop(state, 1);
    if (c.lua_type(state, -1) != c.LUA_TSTRING) return error.InvalidToolDescription;
    var len: usize = 0;
    const ptr = c.lua_tolstring(state, -1, &len) orelse return error.InvalidToolDescription;
    if (len > MAX_TOOL_DESCRIPTION) return error.ToolDescriptionTooLong;
    return try alloc.dupe(u8, ptr[0..len]);
}

fn readToolGrants(state: *c.lua_State, table_idx: c_int, alloc: Allocator, own_name: []const u8) !?[]const []const u8 {
    _ = c.lua_getfield(state, table_idx, "tools");
    defer c.lua_pop(state, 1);
    if (c.lua_type(state, -1) == c.LUA_TNIL) return null;

    var collected: std.ArrayList([]const u8) = .empty;
    if (collectToolNames(state, -1, alloc, &collected, 0) != null) return error.InvalidToolGrants;

    var grants: std.ArrayList([]const u8) = .empty;
    next: for (collected.items) |name| {
        if (name.len == 0) return error.EmptyToolGrant;
        if (name.len > r.ContextFactory.MAX_TOOL_NAME_LEN) return error.ToolGrantNameTooLong;
        if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidToolGrantName;
        if (std.mem.eql(u8, name, own_name)) return error.SelfToolGrant;
        for (grants.items) |taken| {
            if (std.mem.eql(u8, taken, name)) continue :next;
        }
        try grants.append(alloc, name);
    }
    if (grants.items.len > r.ContextFactory.MAX_AGENT_TOOLS) return error.TooManyToolGrants;
    return grants.items;
}

fn findEntry(vm: *LuaVm, name: []const u8) ?*LuaToolEntry {
    for (vm.tool_entries.items) |*entry| {
        if (std.mem.eql(u8, entry.nameSlice(), name)) return entry;
    }
    return null;
}

fn findHookEntries(vm: *LuaVm, tag: r.events.AppEventTag) []const LuaHookEntry {
    var count: usize = 0;
    for (vm.hook_entries.items) |entry| {
        if (entry.tag == tag) count += 1;
    }
    const matched = vm.luaArena().alloc(LuaHookEntry, count) catch return &.{};
    var i: usize = 0;
    for (vm.hook_entries.items) |entry| {
        if (entry.tag != tag) continue;
        matched[i] = entry;
        i += 1;
    }
    return matched;
}

fn pushEventPayload(L: *c.lua_State, event: r.events.AppEvent) c_int {
    switch (event) {
        .session_reset, .mcp_tools_reloaded => return 0,
        .agent_created => |payload| pushAny(L, payload),
        .agent_failed => |payload| pushAny(L, payload),
        .user_message_sent => |text| pushAny(L, .{ .text = text }),
        .agent_started => |payload| pushAny(L, .{ .id = payload.id, .fresh = payload.fresh }),
        .agent_complete, .agent_cancelled, .compaction_started, .compaction_complete => |id| pushAny(L, .{ .id = id }),
        .permission_requested => |ticket| pushAny(L, .{ .ticket = ticket }),
    }
    return 1;
}

// ── ToolContext bridge (passed as light userdata during tool calls) ──

const ToolInfoRow = struct {
    id: []const u8,
    name: []const u8,
    description: []const u8,
    schema: []const u8,
};

const GrantedTool = struct {
    id: []const u8,
    name: []const u8,
    func: r.tools.context.ToolFn,
};

const CtxBridge = struct {
    cwd: []const u8,
    tool_ctx: ToolContext,
    tool_call: ToolCall,
    nested_count: usize = 0,
    granted: ?[]const GrantedTool = null,
};

// ── LuaVm ───────────────────────────────────────────────────────────

var app_registry_key: u8 = 0;

var owner_registry_key: u8 = 0;

pub fn fromState(L: *c.lua_State) ?*LuaVm {
    _ = c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, @ptrCast(&owner_registry_key));
    defer c.lua_pop(L, 1);
    if (c.lua_type(L, -1) != c.LUA_TLIGHTUSERDATA) return null;
    const ptr = c.lua_touserdata(L, -1) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn agentStateLabel(slot_state: r.agent_registry.SlotState, agent: *const r.agent.Agent) []const u8 {
    return switch (slot_state) {
        .complete => "complete",
        .failed => "failed",
        .active => switch (agent.status) {
            .compacting => "compacting",
            .retrying => "retrying",
            .complete => if (agent.isBusy()) "complete" else "waiting",
            .failed => "failed",
            .canceled => "canceled",
            .idle => "idle",
            .running => switch (agent.activity) {
                .idle => "running",
                .processing => "processing",
                .thinking => "thinking",
                .writing => "writing",
                .calling => "calling",
                .retrying => "retrying",
            },
        },
        .free, .reserved => "",
    };
}

fn mainAgentStateLabel(a: *const r.app.App) []const u8 {
    const id = a.main_agent_id orelse return "";
    const slot_state = a.registry.state(id) orelse return "";
    const agent = a.registry.get(id) orelse return "";
    return agentStateLabel(slot_state, agent);
}

fn isToolVm(state: *c.lua_State) !bool {
    const vm = fromState(state) orelse return error.NoLuaVm;
    return vm.is_tool_vm;
}

fn luaArenaAlloc(ud: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque {
    const arena_state: *std.heap.ArenaAllocator = @ptrCast(@alignCast(ud orelse return null));
    const arena = arena_state.allocator();
    const alignment: std.mem.Alignment = .of(std.c.max_align_t);

    if (nsize == 0) return null;

    const new_ptr = arena.rawAlloc(nsize, alignment, @returnAddress()) orelse return null;
    if (ptr) |old_ptr| {
        const old_mem = @as([*]u8, @ptrCast(old_ptr))[0..osize];
        const copy_len = @min(osize, nsize);
        @memcpy(new_ptr[0..copy_len], old_mem[0..copy_len]);
    }
    return @ptrCast(new_ptr);
}

fn luaGpaAlloc(ud: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque {
    const vm: *LuaVm = @ptrCast(@alignCast(ud orelse return null));
    return luaAllocWith(&vm.parent, ptr, osize, nsize);
}

fn luaAllocWith(alloc: *const Allocator, ptr: ?*anyopaque, osize: usize, nsize: usize) ?*anyopaque {
    const alignment: std.mem.Alignment = .of(std.c.max_align_t);

    if (nsize == 0) {
        if (ptr) |p| alloc.rawFree(@as([*]u8, @ptrCast(p))[0..osize], alignment, @returnAddress());
        return null;
    }

    if (ptr) |old_ptr| {
        const old = @as([*]u8, @ptrCast(old_ptr))[0..osize];
        if (alloc.rawResize(old, alignment, nsize, @returnAddress())) return old_ptr;
        const new_ptr = alloc.rawAlloc(nsize, alignment, @returnAddress()) orelse return null;
        const copy_len = @min(osize, nsize);
        @memcpy(new_ptr[0..copy_len], old[0..copy_len]);
        alloc.rawFree(old, alignment, @returnAddress());
        return @ptrCast(new_ptr);
    }

    return @ptrCast(alloc.rawAlloc(nsize, alignment, @returnAddress()) orelse return null);
}

const MAX_LUA_TOOLS = 256;
const LUA_ERROR_SHOW_MS: i64 = 8_000;
pub const LUA_ERROR_FADE_NS: i128 = 2 * std.time.ns_per_s;
const MAX_LUA_BINDS = 256;
const MAX_LUA_COMMANDS = 256;
const MAX_LUA_MCP_SERVERS = 16;
const STDOUT_BUF_CAP = 1024 * 1024 * 16;
const CANCELLATION_HOOK_INTERVAL = 10000;
const MAX_STATE_DEPTH: u32 = 64;

pub const LuaMcpServerEntry = struct {
    name: []const u8,
    command: []const u8 = "",
    url: ?[]const u8 = null,
    args: [][]const u8 = &.{},
    key: ?[]const u8 = null,
    key_envar: ?[]const u8 = null,
    timeout_s: u64 = @import("mcp.zig").DEFAULT_TIMEOUT_S,
    tools_prefix: []const u8,
    oauth: bool = false,
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    scopes: [][]const u8 = &.{},
    redirect_port: u16 = r.oauth.DEFAULT_REDIRECT_PORT,
    agent_types: r.ContextFactory.AgentType.Set = .empty,
};

pub const LuaErrorSource = enum { config, action };

pub const LuaVm = struct {
    L: *c.lua_State,
    app: ?*app.App = null,
    is_tool_vm: bool = false,
    owner: ?r.tools.context.Owner = null,
    main_thread_id: std.Thread.Id = 0,
    cancel_token: ?*r.sdk.CancellationToken = null,
    parent: Allocator,
    arena_state: std.heap.ArenaAllocator,
    tool_entries: std.ArrayList(LuaToolEntry) = .empty,
    hook_entries: std.ArrayList(LuaHookEntry) = .empty,
    bind_entries: std.ArrayList(LuaBindEntry) = .empty,
    command_entries: std.ArrayList(LuaCommandEntry) = .empty,
    mcp_entries: std.ArrayList(LuaMcpServerEntry) = .empty,
    stdout_buf: std.ArrayList(u8) = .empty,
    last_error: [512]u8 = undefined,
    last_error_len: usize = 0,
    last_error_until_ns: i128 = 0,
    /// Serializes lua_pcall across worker threads. Lua VMs are not
    /// thread-safe; native tools run in parallel, Lua tools serialize here.
    vm_mu: std.Io.Mutex = .init,
    /// blitz.hooks.approve() slot. One handler, last registration wins.
    permission_hook: c_int = c.LUA_NOREF,
    inject_hooks: std.ArrayList(LuaInjectEntry) = .empty,
    inject_hooks_generation: u64 = 0,
    prompt_hook: c_int = c.LUA_NOREF,
    tick_hooks: std.ArrayList(c_int) = .empty,
    state_hooks: std.ArrayList(c_int) = .empty,
    reported_main_state: []const u8 = "",
    /// Declarations of this VM load, in order. Arena-backed.
    plugin_records: std.ArrayList(PluginRecord) = .empty,
    plugin_scope: PluginScope = .global,
    /// Packed agent id to registry ref of agent.spawn on_complete callbacks.
    /// Main vm only, touched under vm_mu.
    spawn_callbacks: std.AutoHashMapUnmanaged(u32, c_int) = .empty,

    pub fn init(parent: Allocator) !*LuaVm {
        return create(parent, false);
    }

    pub fn initTool(parent: Allocator) !*LuaVm {
        return create(parent, true);
    }

    fn create(parent: Allocator, is_tool_vm: bool) !*LuaVm {
        const self = try parent.create(LuaVm);
        errdefer parent.destroy(self);
        self.* = .{
            .L = undefined,
            .is_tool_vm = is_tool_vm,
            .main_thread_id = if (is_tool_vm) 0 else std.Thread.getCurrentId(),
            .parent = parent,
            .arena_state = std.heap.ArenaAllocator.init(parent),
        };
        errdefer self.arena_state.deinit();
        try self.prepareArenaLists();
        try self.initLuaState();
        return self;
    }

    fn luaArena(self: *LuaVm) Allocator {
        return self.arena_state.allocator();
    }

    fn prepareArenaLists(self: *LuaVm) !void {
        const arena = self.luaArena();
        try self.tool_entries.ensureTotalCapacity(arena, MAX_LUA_TOOLS);
        if (self.is_tool_vm) return;
        try self.bind_entries.ensureTotalCapacity(arena, MAX_LUA_BINDS);
        try self.command_entries.ensureTotalCapacity(arena, MAX_LUA_COMMANDS);
        try self.mcp_entries.ensureTotalCapacity(arena, MAX_LUA_MCP_SERVERS);
        try self.stdout_buf.ensureTotalCapacity(arena, STDOUT_BUF_CAP);
    }

    fn initLuaState(self: *LuaVm) !void {
        const allocf: c.lua_Alloc = if (self.is_tool_vm) &luaArenaAlloc else &luaGpaAlloc;
        const ud: *anyopaque = if (self.is_tool_vm) @ptrCast(&self.arena_state) else @ptrCast(self);
        self.L = c.lua_newstate(allocf, ud) orelse return error.LuaInitFailed;
        c.luaL_openlibs(self.L);
        c.lua_pushcfunction(self.L, &luaPrintToBuffer);
        c.lua_setglobal(self.L, "print");
        registerBlitzLib(self.L);
        lua_ui.registerNodeMeta(self.L);
        installPluginSearcher(self.L);
    }

    pub fn setApp(self: *LuaVm, a: *app.App) void {
        self.app = a;
        c.lua_pushlightuserdata(self.L, @ptrCast(a));
        c.lua_rawsetp(self.L, c.LUA_REGISTRYINDEX, @ptrCast(&app_registry_key));
        self.installOwner();
    }

    pub fn installOwner(self: *LuaVm) void {
        c.lua_pushlightuserdata(self.L, @ptrCast(self));
        c.lua_rawsetp(self.L, c.LUA_REGISTRYINDEX, @ptrCast(&owner_registry_key));
    }

    pub fn deinit(self: *LuaVm) void {
        c.lua_close(self.L);
        self.spawn_callbacks.deinit(self.parent);
        self.arena_state.deinit();
        self.parent.destroy(self);
    }

    pub fn load(self: *LuaVm, path: []const u8) !void {
        // Null-terminate for C
        var buf: [4096]u8 = undefined;
        if (path.len >= buf.len) return error.PathTooLong;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;

        const status = c.luaL_loadfilex(self.L, &buf, null);
        if (status != 0) {
            self.popError(.config);
            return error.LuaLoadFailed;
        }
        const call_status = c.lua_pcallk(self.L, 0, c.LUA_MULTRET, 0, 0, null);
        if (call_status != 0) {
            self.popError(.config);
            return error.LuaLoadFailed;
        }
    }

    /// Collect mode: replace `blitz` with an inert stub that keeps only
    /// `plugin` and `plugins`, so config that feeds plugin stubs into the API
    /// still runs to the last declaration.
    pub fn stubBlitzApi(self: *LuaVm) void {
        const L = self.L;
        _ = c.lua_getglobal(L, "blitz");
        pushPluginStub(L);
        inline for (.{ "plugin", "plugins" }) |field| {
            _ = c.lua_getfield(L, -2, field);
            c.lua_setfield(L, -2, field);
        }
        c.lua_setglobal(L, "blitz");
        c.lua_pop(L, 1);
    }

    pub fn exec(self: *LuaVm, code: []const u8) !void {
        const status = c.luaL_loadbufferx(self.L, code.ptr, code.len, null, null);
        if (status != 0) {
            self.popError(.config);
            return error.LuaExecFailed;
        }
        const call_status = c.lua_pcallk(self.L, 0, c.LUA_MULTRET, 0, 0, null);
        if (call_status != 0) {
            self.popError(.config);
            return error.LuaExecFailed;
        }
    }

    pub fn reset(self: *LuaVm) !void {
        for (self.tool_entries.items) |*entry| {
            c.luaL_unref(self.L, c.LUA_REGISTRYINDEX, entry.func_ref);
            c.luaL_unref(self.L, c.LUA_REGISTRYINDEX, entry.state_ref);
        }
        for (self.bind_entries.items) |*entry| {
            c.luaL_unref(self.L, c.LUA_REGISTRYINDEX, entry.func_ref);
        }
        for (self.command_entries.items) |*entry| {
            c.luaL_unref(self.L, c.LUA_REGISTRYINDEX, entry.func_ref);
        }
        c.lua_close(self.L);
        _ = self.arena_state.reset(.free_all);
        self.tool_entries = .empty;
        self.hook_entries = .empty;
        self.bind_entries = .empty;
        self.command_entries = .empty;
        self.mcp_entries = .empty;
        self.plugin_records = .empty;
        self.inject_hooks = .empty;
        self.inject_hooks_generation += 1;
        self.tick_hooks = .empty;
        self.state_hooks = .empty;
        self.reported_main_state = "";
        self.spawn_callbacks.clearRetainingCapacity();
        self.stdout_buf = .empty;
        self.prepareArenaLists() catch return error.LuaInitFailed;
        self.permission_hook = c.LUA_NOREF;
        self.prompt_hook = c.LUA_NOREF;
        if (self.app) |a| {
            a.config.reset();
            a.default_context_limit = app.CONTEXT_LIMIT;
            a.resetReadImageMax();
        }
        try self.initLuaState();
        if (self.app) |a| self.setApp(a);
    }

    fn popError(self: *LuaVm, source: LuaErrorSource) void {
        if (c.lua_gettop(self.L) > 0) {
            var len: usize = 0;
            const ptr = c.lua_tolstring(self.L, -1, &len);
            if (ptr) |p| {
                const capped = @min(len, self.last_error.len);
                @memcpy(self.last_error[0..capped], p[0..capped]);
                self.last_error_len = capped;
            } else {
                self.last_error_len = 0;
            }
            c.lua_pop(self.L, 1);
        } else {
            self.last_error_len = 0;
        }
        self.last_error_until_ns = switch (source) {
            .config => std.math.maxInt(i128),
            .action => self.nowAwakeNs() + LUA_ERROR_SHOW_MS * std.time.ns_per_ms,
        };
    }

    fn nowAwakeNs(self: *LuaVm) i128 {
        const a = self.app orelse return 0;
        return std.Io.Clock.Timestamp.now(a.io, .awake).raw.nanoseconds;
    }

    pub fn getLastError(self: *const LuaVm) []const u8 {
        return self.last_error[0..self.last_error_len];
    }

    pub fn errorAlive(self: *const LuaVm, now_ns: i128) bool {
        return self.last_error_len != 0 and now_ns < self.last_error_until_ns;
    }

    pub fn errorNeedsFrame(self: *const LuaVm, now_ns: i128) bool {
        return self.errorAlive(now_ns) and self.last_error_until_ns -| now_ns <= LUA_ERROR_FADE_NS;
    }

    pub fn clearLastError(self: *LuaVm) void {
        self.last_error_len = 0;
        self.last_error_until_ns = 0;
    }

    /// Build Tool array from registered Lua tools. Caller owns slice.
    pub fn getRegisteredTools(self: *LuaVm, alloc: Allocator) ![]Tool {
        if (self.tool_entries.items.len == 0) return &.{};
        const tools = try alloc.alloc(Tool, self.tool_entries.items.len);
        for (self.tool_entries.items, 0..) |*entry, i| {
            tools[i] = .{
                .def = .{
                    .name = entry.nameSlice(),
                    .description = entry.descSlice(),
                    .parameters_schema = entry.schemaSlice(),
                    .prompt_snippet = if (entry.snippet_len > 0) entry.snippetSlice() else null,
                    .prompt_guidelines = if (entry.guidelines_len > 0) entry.guidelinesSlice() else null,
                    .requires_vision = entry.requires_vision,
                    .nested_tools = entry.nested_tools,
                },
                .func = &luaToolTrampoline,
            };
        }
        return tools;
    }

    pub const LuaBind = struct {
        key: tui.Key,
        description: []const u8 = "",
        lua_fn: c_int,
    };

    pub fn getRegisteredKeybinds(self: *LuaVm, alloc: Allocator) ![]LuaBind {
        if (self.bind_entries.items.len == 0) return &.{};
        const out = try alloc.alloc(LuaBind, self.bind_entries.items.len);
        for (self.bind_entries.items, 0..) |entry, i| {
            out[i] = .{
                .key = entry.key,
                .description = try alloc.dupe(u8, entry.descriptionSlice()),
                .lua_fn = entry.func_ref,
            };
        }
        return out;
    }

    pub fn getLoadableMcpServers(self: *LuaVm, alloc: Allocator, started: []const []const u8) ![]@import("mcp.zig").ServerConfig {
        var out: std.ArrayList(@import("mcp.zig").ServerConfig) = .empty;
        for (self.mcp_entries.items) |*entry| {
            if (entry.agent_types.count() == 0 and !containsName(started, entry.name)) continue;
            try out.append(alloc, mcpToConfig(entry));
        }
        return out.items;
    }

    fn containsName(names: []const []const u8, name: []const u8) bool {
        for (names) |candidate| {
            if (std.mem.eql(u8, candidate, name)) return true;
        }
        return false;
    }

    fn mcpToConfig(entry: *LuaMcpServerEntry) @import("mcp.zig").ServerConfig {
        return .{
            .name = entry.name,
            .command = entry.command,
            .url = entry.url,
            .args = entry.args,
            .key = entry.key,
            .key_envar = entry.key_envar,
            .timeout_s = entry.timeout_s,
            .tools_prefix = entry.tools_prefix,
            .oauth = entry.oauth,
            .client_id = entry.client_id,
            .client_secret = entry.client_secret,
            .scopes = entry.scopes,
            .redirect_port = entry.redirect_port,
            .agent_types = entry.agent_types,
        };
    }

    pub fn mcpConfig(self: *LuaVm, name: []const u8) ?@import("mcp.zig").ServerConfig {
        return mcpToConfig(self.findMcp(name) orelse return null);
    }

    pub fn mcpName(self: *LuaVm, name: []const u8) ?[]const u8 {
        const entry = self.findMcp(name) orelse return null;
        return entry.name;
    }

    pub fn publishAvailableSystems(self: *LuaVm, factory: *r.ContextFactory) !void {
        var mcp_names: [MAX_LUA_MCP_SERVERS][]const u8 = undefined;

        for (self.mcp_entries.items, 0..) |*entry, i| mcp_names[i] = entry.name;

        try factory.setAvailableSystems(mcp_names[0..self.mcp_entries.items.len]);
    }

    fn findMcp(self: *LuaVm, name: []const u8) ?*LuaMcpServerEntry {
        for (self.mcp_entries.items) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    /// Invoke a previously bound lua callback by its registry ref.
    pub fn invokeBind(self: *LuaVm, func_ref: c_int) void {
        _ = c.lua_rawgeti(self.L, c.LUA_REGISTRYINDEX, func_ref);
        if (c.lua_type(self.L, -1) != c.LUA_TFUNCTION) {
            c.lua_pop(self.L, 1);
            return;
        }
        const status = c.lua_pcallk(self.L, 0, 0, 0, 0, null);
        if (status != 0) self.popError(.action);
    }

    /// Invoke a registered lua command. `input` may be the full typed command
    /// ("/name args") or only the command name; returns false when unhandled.
    pub fn invokeCommand(self: *LuaVm, input: []const u8) bool {
        if (input.len == 0) return false;

        const split_at = std.mem.indexOfScalar(u8, input, ' ') orelse input.len;
        const name = input[0..split_at];
        const args = if (split_at < input.len) input[split_at + 1 ..] else "";

        for (self.command_entries.items) |*entry| {
            if (!std.mem.eql(u8, entry.nameSlice(), name)) continue;

            _ = c.lua_rawgeti(self.L, c.LUA_REGISTRYINDEX, entry.func_ref);
            if (c.lua_type(self.L, -1) != c.LUA_TFUNCTION) {
                c.lua_pop(self.L, 1);
                return true;
            }

            _ = c.lua_pushlstring(self.L, args.ptr, args.len);
            const status = c.lua_pcallk(self.L, 1, 0, 0, 0, null);
            if (status != 0) self.popError(.action);
            return true;
        }

        return false;
    }

    pub fn invokeEventHooks(self: *LuaVm, event: r.events.AppEvent) void {
        const tag = std.meta.activeTag(event);
        const entries = findHookEntries(self, tag);
        if (entries.len == 0) {
            hookLog(.warn, "no {s} listener registered after config load", .{@tagName(tag)});
            return;
        }

        const L = self.L;
        const top = c.lua_gettop(L);
        defer c.lua_settop(L, top);

        for (entries) |entry| {
            _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, entry.func_ref);
            if (c.lua_type(L, -1) != c.LUA_TFUNCTION) {
                c.lua_pop(L, 1);
                continue;
            }
            const nargs = pushEventPayload(L, event);

            const status = c.lua_pcallk(L, nargs, 0, 0, 0, null);
            if (status != 0) {
                var err_len: usize = 0;
                const err_ptr = c.lua_tolstring(L, -1, &err_len);
                hookLog(
                    .err,
                    "{s} listener failed: {s}",
                    .{ @tagName(tag), if (err_ptr) |p| p[0..err_len] else "unknown error" },
                );
                c.lua_pop(L, 1);
            }
        }
    }

    pub fn invokeTickHooks(self: *LuaVm) void {
        const a = self.app orelse return;
        if (self.tick_hooks.items.len == 0) return;
        if (!self.vm_mu.tryLock()) return;
        defer self.vm_mu.unlock(a.io);
        self.runLoopHooks(a, &self.tick_hooks, "tick", null);
    }

    pub fn invokeUiClicks(self: *LuaVm) void {
        const a = self.app orelse return;
        if (!a.scene.clicks_pending.load(.acquire)) return;
        if (!self.vm_mu.tryLock()) return;
        defer self.vm_mu.unlock(a.io);
        while (a.scene.popClickRef()) |func_ref| {
            self.invokeBind(func_ref);
            a.dirty = true;
        }
    }

    pub fn invokeStateHooks(self: *LuaVm) void {
        const a = self.app orelse return;
        const main_state = mainAgentStateLabel(a);
        if (std.mem.eql(u8, main_state, self.reported_main_state)) return;
        if (!self.vm_mu.tryLock()) return;
        defer self.vm_mu.unlock(a.io);
        self.reported_main_state = main_state;
        self.runLoopHooks(a, &self.state_hooks, "state_changed", main_state);
    }

    fn runLoopHooks(self: *LuaVm, a: *app.App, hooks: *std.ArrayList(c_int), comptime hook_name: []const u8, main_state: ?[]const u8) void {
        const L = self.L;
        const top = c.lua_gettop(L);
        defer c.lua_settop(L, top);

        var index: usize = 0;
        while (index < hooks.items.len) {
            const func_ref = hooks.items[index];
            _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, func_ref);
            if (main_state) |label| _ = c.lua_pushlstring(L, label.ptr, label.len);
            const status = c.lua_pcallk(L, if (main_state != null) 1 else 0, 0, 0, 0, null);
            if (status == 0) {
                index += 1;
                continue;
            }
            self.popError(.action);
            a.dirty = true;
            hookLog(.err, hook_name ++ " hook unregistered after error: {s}", .{self.getLastError()});
            if (index < hooks.items.len and hooks.items[index] == func_ref) {
                c.luaL_unref(L, c.LUA_REGISTRYINDEX, func_ref);
                _ = hooks.orderedRemove(index);
            }
        }
    }

    pub fn appendCommandCompletions(
        self: *LuaVm,
        prefix: []const u8,
        out: []?r.view.completion.CommandCompletion,
        count: *usize,
    ) void {
        for (self.command_entries.items) |*entry| {
            if (count.* >= out.len) return;

            const name = entry.nameSlice();
            if (!std.ascii.startsWithIgnoreCase(name, prefix)) continue;
            {
                var dup = false;
                for (out[0..count.*]) |item| {
                    const value = item orelse continue;
                    if (std.mem.eql(u8, value.text, name)) {
                        dup = true;
                        break;
                    }
                }
                if (dup) continue;
            }

            out[count.*] = .{ .text = name, .description = entry.descriptionSlice() };
            count.* += 1;
        }
    }

    /// Read config fields from the blitz global table after script execution.
    pub fn readConfigFields(self: *LuaVm) void {
        const a = self.app orelse return;
        const L = self.L;

        a.lua_status_bar_enabled = false;
        a.lua_status_bar_cache_len = 0;

        _ = c.lua_getglobal(L, "blitz");
        if (c.lua_type(L, -1) != c.LUA_TTABLE) {
            c.lua_pop(L, 1);
            return;
        }

        // blitz.status_bar_render = function() return "..." end
        _ = c.lua_getfield(L, -1, "status_bar_render");
        a.lua_status_bar_enabled = c.lua_type(L, -1) == c.LUA_TFUNCTION;
        c.lua_pop(L, 1);

        _ = c.lua_getfield(L, -1, "theme");
        if (c.lua_type(L, -1) == c.LUA_TTABLE) {
            switch (readAnyValueAlloc(ThemeArg, L, "blitz.theme", -1, self.luaArena())) {
                .ok => |theme| {
                    a.mu.lockUncancelable(a.io);
                    defer a.mu.unlock(a.io);
                    applyTheme(a, theme) catch |err| {
                        log.err("invalid blitz.theme: {s}", .{@errorName(err)});
                    };
                },
                .err => |msg| log.err("invalid blitz.theme: {s}", .{msg}),
            }
        }
        c.lua_pop(L, 1);

        c.lua_pop(L, 1); // pop blitz table
    }

    /// Call blitz.status_bar_render() and copy its returned string into `dest`.
    /// Caller must hold vm_mu. Returns null when the hook is missing, errors,
    pub fn renderStatusBar(self: *LuaVm, dest: []u8) ?[]const u8 {
        const L = self.L;
        const top = c.lua_gettop(L);
        defer c.lua_settop(L, top);

        _ = c.lua_getglobal(L, "blitz");
        if (c.lua_type(L, -1) != c.LUA_TTABLE) return null;

        _ = c.lua_getfield(L, -1, "status_bar_render");
        if (c.lua_type(L, -1) != c.LUA_TFUNCTION) return null;

        // Drop the blitz table and leave only the callback for pcall.
        c.lua_rotate(L, -2, -1);
        c.lua_pop(L, 1);

        const status = c.lua_pcallk(L, 0, 1, 0, 0, null);
        if (status != 0) {
            self.popError(.action);
            return null;
        }

        if (c.lua_type(L, -1) != c.LUA_TSTRING) return null;
        var len: usize = 0;
        const ptr = c.lua_tolstring(L, -1, &len) orelse return null;
        const capped = @min(len, dest.len);
        @memcpy(dest[0..capped], ptr[0..capped]);
        return dest[0..capped];
    }

    /// Call blitz.hooks.approve hook for `perm`. Caller must hold vm_mu.
    fn runPermissionHook(self: *LuaVm, perm: *r.permissions.Request) ?r.permissions.State {
        const L = self.L;
        const top = c.lua_gettop(L);
        defer c.lua_settop(L, top);

        if (self.permission_hook == c.LUA_NOREF) return null;
        _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, self.permission_hook);
        if (c.lua_type(L, -1) != c.LUA_TFUNCTION) return null;

        pushPermissionTable(L, null, perm.agent_id, perm.call_id, perm.tool_name, perm.tool_input, perm.agent, perm.payload);

        const status = c.lua_pcallk(L, 1, 1, 0, 0, null);
        if (status != 0) {
            self.popError(.action);
            const detail = errorBody(self.getLastError());
            hookLog(.err, "permission hook error: {s}", .{self.getLastError()});
            const msg = std.fmt.allocPrint(std.heap.page_allocator, "permission hook error: {s}", .{detail}) catch
                return .{ .message = "permission hook error" };
            return .{ .message = msg };
        }

        if (c.lua_type(L, -1) == c.LUA_TNIL) return null;
        return permissionDecisionFromLua(L, perm.payload) orelse .{ .message = "permission hook returned an unusable value" };
    }

    /// Convert a BlitzPermissionDecision table on top of the stack. Ask
    /// answers own their custom-message text.
    fn permissionDecisionFromLua(L: *c.lua_State, payload: r.permissions.Payload) ?r.permissions.State {
        if (c.lua_type(L, -1) != c.LUA_TTABLE) return null;

        _ = c.lua_getfield(L, -1, "approved");
        if (c.lua_type(L, -1) != c.LUA_TBOOLEAN) {
            c.lua_pop(L, 1);
            return null;
        }
        const approved = c.lua_toboolean(L, -1) != 0;
        c.lua_pop(L, 1);

        if (payload == .ask) {
            if (!approved) return .denied;
            const answers = askAnswersFromLua(L, payload.ask.questions) orelse return .denied;
            return .{ .answers = answers };
        }

        if (approved) return .approved;

        _ = c.lua_getfield(L, -1, "msg");
        defer c.lua_pop(L, 1);
        if (c.lua_type(L, -1) != c.LUA_TSTRING) return .denied;
        var len: usize = 0;
        const ptr = c.lua_tolstring(L, -1, &len) orelse return .denied;
        const reason = std.heap.page_allocator.dupe(u8, ptr[0..len]) catch return .denied;
        return .{ .message = reason };
    }

    /// Invoke the permission hook for `perm`. Deny reasons are page-allocated
    /// process-lifetime strings; nothing frees them, denials are rare.
    /// Call on the main thread.
    pub fn permissionHookDecision(self: *LuaVm, perm: *r.permissions.Request) ?r.permissions.State {
        const a = self.app orelse return null;
        self.vm_mu.lockUncancelable(a.io);
        defer self.vm_mu.unlock(a.io);
        return self.runPermissionHook(perm);
    }

    /// Run a cmd.select callback with one pick list per question, or nil on
    /// cancel. Consumes the registry ref; the caller keeps `answers`.
    pub fn invokeSelection(
        self: *LuaVm,
        io: std.Io,
        func_ref: c_int,
        questions: []const r.permissions.Question,
        answers: ?r.permissions.Answers,
    ) void {
        self.vm_mu.lockUncancelable(io);
        defer self.vm_mu.unlock(io);

        const L = self.L;
        const top = c.lua_gettop(L);
        defer c.lua_settop(L, top);

        _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, func_ref);
        if (c.lua_type(L, -1) != c.LUA_TFUNCTION) {
            c.lua_pop(L, 1);
            c.luaL_unref(L, c.LUA_REGISTRYINDEX, func_ref);
            return;
        }
        if (answers) |*lists| {
            pushAnswers(L, questions, lists.slice());
        } else {
            c.lua_pushnil(L);
        }
        const status = c.lua_pcallk(L, 1, 0, 0, 0, null);
        if (status != 0) self.popError(.action);
        c.luaL_unref(L, c.LUA_REGISTRYINDEX, func_ref);
    }

    /// Run and consume the agent.spawn on_complete callback of `packed_id`.
    /// Main thread only: the main loop after a run ended, or agent teardown.
    pub fn invokeSpawnCallback(self: *LuaVm, io: std.Io, packed_id: u32, status: c_int) void {
        self.vm_mu.lockUncancelable(io);
        defer self.vm_mu.unlock(io);

        const func_ref = self.spawn_callbacks.get(packed_id) orelse return;
        _ = self.spawn_callbacks.remove(packed_id);

        const L = self.L;
        const top = c.lua_gettop(L);
        defer c.lua_settop(L, top);

        _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, func_ref);
        if (c.lua_type(L, -1) != c.LUA_TFUNCTION) {
            c.lua_pop(L, 1);
            c.luaL_unref(L, c.LUA_REGISTRYINDEX, func_ref);
            return;
        }
        pushAny(L, r.AgentId.unpack(packed_id));
        c.lua_pushinteger(L, status);
        const call_status = c.lua_pcallk(L, 2, 0, 0, 0, null);
        if (call_status != 0) self.popError(.action);
        c.luaL_unref(L, c.LUA_REGISTRYINDEX, func_ref);
    }

    pub fn dropSpawnCallback(self: *LuaVm, io: std.Io, packed_id: u32) void {
        self.vm_mu.lockUncancelable(io);
        defer self.vm_mu.unlock(io);
        if (self.spawn_callbacks.fetchRemove(packed_id)) |kv| {
            c.luaL_unref(self.L, c.LUA_REGISTRYINDEX, kv.value);
        }
    }

    /// Call blitz.hooks.prompt hook on typed input. Caller must hold vm_mu.
    /// Returns a replacement string duped into `alloc`, or null to keep the
    /// input unchanged.
    pub fn runPromptHook(self: *LuaVm, alloc: Allocator, text: []const u8) ?[]const u8 {
        if (self.prompt_hook == c.LUA_NOREF) return null;
        const L = self.L;
        const top = c.lua_gettop(L);
        defer c.lua_settop(L, top);

        _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, self.prompt_hook);
        if (c.lua_type(L, -1) != c.LUA_TFUNCTION) return null;
        _ = c.lua_pushlstring(L, text.ptr, text.len);

        const status = c.lua_pcallk(L, 1, 1, 0, 0, null);
        if (status != 0) {
            self.popError(.action);
            hookLog(.err, "prompt hook error: {s}", .{self.getLastError()});
            return null;
        }
        if (c.lua_type(L, -1) != c.LUA_TSTRING) return null;
        var len: usize = 0;
        const ptr = c.lua_tolstring(L, -1, &len) orelse return null;
        return alloc.dupe(u8, ptr[0..len]) catch null;
    }

    pub fn emitInjectHooks(self: *LuaVm, w: *std.Io.Writer, agent_id: r.AgentId, agent_type: u8, cancel_token: ?*r.sdk.CancellationToken, digests: *r.inject.LuaHookDigests, alloc: std.mem.Allocator) void {
        const a = self.app orelse return;
        if (!a.lua_inject_hooks_enabled.load(.acquire)) return;
        self.vm_mu.lockUncancelable(a.io);
        defer self.vm_mu.unlock(a.io);
        if (self.inject_hooks.items.len == 0) return;

        if (digests.hooks_generation != self.inject_hooks_generation) {
            digests.map.clearRetainingCapacity();
            digests.hooks_generation = self.inject_hooks_generation;
        }

        if (cancel_token) |token| {
            self.cancel_token = token;
            c.lua_sethook(self.L, &luaCancellationHook, c.LUA_MASKCOUNT, CANCELLATION_HOOK_INTERVAL);
            defer {
                c.lua_sethook(self.L, null, 0, 0);
                self.cancel_token = null;
            }
        }

        const L = self.L;
        const top = c.lua_gettop(L);
        defer c.lua_settop(L, top);

        for (self.inject_hooks.items, 0..) |*entry, i| {
            if (!entry.hook.allows(a.main_agent_id, agent_id)) continue;

            _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, entry.func_ref);
            if (c.lua_type(L, -1) != c.LUA_TFUNCTION) {
                c.lua_pop(L, 1);
                continue;
            }
            pushAny(L, agent_id);
            pushAny(L, agent_type);
            const status = c.lua_pcallk(L, 2, 1, 0, 0, null);
            if (status != 0) {
                self.popError(.action);
                continue;
            }
            if (c.lua_type(L, -1) != c.LUA_TSTRING) continue;
            var len: usize = 0;
            const ptr = c.lua_tolstring(L, -1, &len) orelse continue;

            const digest = if (entry.hook.digest) std.hash.Wyhash.hash(0, ptr[0..len]) else null;
            if (digest) |value| {
                if (digests.map.get(i) == value) continue;
            }

            w.writeAll(ptr[0..len]) catch return;
            if (digest) |value| digests.map.put(alloc, i, value) catch {};
        }
    }
};

// ── blitz.* Lua library ─────────────────────────────────────────────

// ── Lua canvas: buffer handed to ui.canvas draw callbacks ──────────

const LuaDrawCtx = struct {
    buf: *tui.Buffer,
    rect: tui.Rect,
    theme: *const app.Theme,
};

fn getUpvaluePtr(L: *c.lua_State) ?*anyopaque {
    return c.lua_touserdata(L, c.lua_upvalueindex(1));
}

fn getDrawCtx(L: *c.lua_State) ?*LuaDrawCtx {
    const ptr = getUpvaluePtr(L) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn canvasArgInt(L: *c.lua_State, idx: c_int) ?c.lua_Integer {
    if (c.lua_type(L, idx) != c.LUA_TNUMBER) return null;
    return c.lua_tointegerx(L, idx, null);
}

fn canvasArgString(L: *c.lua_State, idx: c_int) ?[]const u8 {
    if (c.lua_type(L, idx) != c.LUA_TSTRING) return null;
    var len: usize = 0;
    const ptr = c.lua_tolstring(L, idx, &len) orelse return null;
    return ptr[0..len];
}

pub fn parseCanvasColor(theme: *const app.Theme, str: []const u8) tui.Color {
    if (str.len == 0) return .reset;
    if (str[0] == '#') return tui.Color.parseStrHex(str) catch .reset;
    inline for (theme_colors) |binding| {
        if (std.mem.eql(u8, str, binding[0])) return @field(theme.*, binding[0]);
    }
    return tui.Color.parseStrHex(str) catch .reset;
}

fn bufSetFromLua(state: *c.lua_State, color: ?[]const u8) c_int {
    const draw = getDrawCtx(state) orelse return 0;
    const x = canvasArgInt(state, 1) orelse return 0;
    const y = canvasArgInt(state, 2) orelse return 0;
    const text = canvasArgString(state, 3) orelse return 0;
    if (x < 0 or y < 0 or x >= draw.rect.width or y >= draw.rect.height) return 0;
    const ux: u16 = @intCast(x);
    const uy: u16 = @intCast(y);
    const fg: tui.Color = if (color) |str| parseCanvasColor(draw.theme, str) else draw.theme.text;
    draw.buf.setStringMax(
        draw.rect.x +| ux,
        draw.rect.y +| uy,
        text,
        .{ .fg = fg },
        draw.rect.width -| ux,
    );
    return 0;
}

fn luaBufSet(L: ?*c.lua_State) callconv(.c) c_int {
    return bufSetFromLua(L.?, null);
}

fn luaBufSetColor(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const color = canvasArgString(state, 4) orelse return 0;
    return bufSetFromLua(state, color);
}

const CanvasRegion = struct { x: u16, y: u16, w: u16, h: u16 };

fn canvasClampedRegion(draw: *const LuaDrawCtx, x: c.lua_Integer, y: c.lua_Integer, w: c.lua_Integer, h: c.lua_Integer) ?CanvasRegion {
    if (x < 0 or y < 0 or w <= 0 or h <= 0) return null;
    if (x >= draw.rect.width or y >= draw.rect.height) return null;
    const end_x = @min(x +| w, @as(c.lua_Integer, draw.rect.width));
    const end_y = @min(y +| h, @as(c.lua_Integer, draw.rect.height));
    return .{
        .x = draw.rect.x +| @as(u16, @intCast(x)),
        .y = draw.rect.y +| @as(u16, @intCast(y)),
        .w = @intCast(end_x -| x),
        .h = @intCast(end_y -| y),
    };
}

fn luaBufFill(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const draw = getDrawCtx(state) orelse return 0;
    const x = canvasArgInt(state, 1) orelse return 0;
    const y = canvasArgInt(state, 2) orelse return 0;
    const w = canvasArgInt(state, 3) orelse return 0;
    const h = canvasArgInt(state, 4) orelse return 0;
    const color = canvasArgString(state, 5) orelse return 0;
    const region = canvasClampedRegion(draw, x, y, w, h) orelse return 0;
    const cell = tui.Cell{ .style = .{ .bg = parseCanvasColor(draw.theme, color) } };
    var row: u16 = 0;
    while (row < region.h) : (row += 1) {
        var col: u16 = 0;
        while (col < region.w) : (col += 1) {
            draw.buf.set(region.x +| col, region.y +| row, cell);
        }
    }
    return 0;
}

fn luaBufRect(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const draw = getDrawCtx(state) orelse return 0;
    const x = canvasArgInt(state, 1) orelse return 0;
    const y = canvasArgInt(state, 2) orelse return 0;
    const w = canvasArgInt(state, 3) orelse return 0;
    const h = canvasArgInt(state, 4) orelse return 0;
    const color = canvasArgString(state, 5) orelse return 0;
    const region = canvasClampedRegion(draw, x, y, w, h) orelse return 0;
    const cell = tui.Cell{ .style = .{ .bg = parseCanvasColor(draw.theme, color) } };
    const last_col = region.x +| region.w -| 1;
    const last_row = region.y +| region.h -| 1;
    var col: u16 = 0;
    while (col < region.w) : (col += 1) {
        draw.buf.set(region.x +| col, region.y, cell);
        draw.buf.set(region.x +| col, last_row, cell);
    }
    var row: u16 = 0;
    while (row < region.h) : (row += 1) {
        draw.buf.set(region.x, region.y +| row, cell);
        draw.buf.set(last_col, region.y +| row, cell);
    }
    return 0;
}

fn luaBufBox(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const draw = getDrawCtx(state) orelse return 0;
    const x = canvasArgInt(state, 1) orelse return 0;
    const y = canvasArgInt(state, 2) orelse return 0;
    const w = canvasArgInt(state, 3) orelse return 0;
    const h = canvasArgInt(state, 4) orelse return 0;
    const color = canvasArgString(state, 5) orelse return 0;
    const region = canvasClampedRegion(draw, x, y, w, h) orelse return 0;
    const fg = parseCanvasColor(draw.theme, color);
    const edge = tui.Cell{ .style = .{ .fg = fg } };
    const hcell = tui.Cell{ .char = 0x2500, .style = .{ .fg = fg } };
    const vcell = tui.Cell{ .char = 0x2502, .style = .{ .fg = fg } };
    const corner_tl = tui.Cell{ .char = 0x250C, .style = .{ .fg = fg } };
    const corner_tr = tui.Cell{ .char = 0x2510, .style = .{ .fg = fg } };
    const corner_bl = tui.Cell{ .char = 0x2514, .style = .{ .fg = fg } };
    const corner_br = tui.Cell{ .char = 0x2518, .style = .{ .fg = fg } };
    const last_col = region.x +| region.w -| 1;
    const last_row = region.y +| region.h -| 1;
    var col: u16 = 0;
    while (col < region.w) : (col += 1) {
        const left = region.x +| col;
        draw.buf.set(left, region.y, if (col == 0) corner_tl else if (col + 1 == region.w) corner_tr else hcell);
        if (region.h > 1) draw.buf.set(left, last_row, if (col == 0) corner_bl else if (col + 1 == region.w) corner_br else hcell);
    }
    if (region.h > 2) {
        var row: u16 = 1;
        while (row + 1 < region.h) : (row += 1) {
            draw.buf.set(region.x, region.y +| row, if (region.w > 1) vcell else edge);
            if (region.w > 1) draw.buf.set(last_col, region.y +| row, vcell);
        }
    }
    return 0;
}

fn pushCanvasBufTable(L: *c.lua_State, draw: *LuaDrawCtx) void {
    c.lua_newtable(L);
    setFieldAny(L, -2, "width", @as(c.lua_Integer, draw.rect.width));
    setFieldAny(L, -2, "height", @as(c.lua_Integer, draw.rect.height));
    inline for (.{
        .{ "set", &luaBufSet },
        .{ "set_color", &luaBufSetColor },
        .{ "fill", &luaBufFill },
        .{ "rect", &luaBufRect },
        .{ "box", &luaBufBox },
    }) |binding| {
        setClosureField(L, -2, binding[0], @ptrCast(draw), binding[1]);
    }
}

pub fn invokeCanvasDraw(
    vm: *LuaVm,
    func_ref: c_int,
    rect: tui.Rect,
    buf: *tui.Buffer,
    theme: *const app.Theme,
    frame: usize,
) bool {
    if (rect.width == 0 or rect.height == 0) return true;
    const L = vm.L;
    const top = c.lua_gettop(L);
    defer c.lua_settop(L, top);

    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, func_ref);
    if (c.lua_type(L, -1) != c.LUA_TFUNCTION) return true;

    var draw = LuaDrawCtx{ .buf = buf, .rect = rect, .theme = theme };
    pushCanvasBufTable(L, &draw);
    c.lua_pushinteger(L, @intCast(frame));

    if (c.lua_pcallk(L, 2, 0, 0, 0, null) == 0) return true;
    vm.popError(.action);
    return false;
}

// ── Plugins ────────────────────────────────────────────────────────────

/// Which config file is running, for project restrictions and relative paths.
pub const PluginScope = enum { global, project };

const PluginRecord = struct {
    name: []const u8,
    dir: []const u8,
    /// The namespaced searcher resolves this plugin's `lua/<name>/` modules.
    searchable: bool,
    /// Collect mode: `require` of this plugin yields an inert stub.
    stub: bool = false,
    /// Load error, surfaced by `require(name)`.
    err: ?[]const u8 = null,
    handle_ref: c_int = c.LUA_NOREF,
};

const PluginSpecDef = LuaType{ .table_def = .{ .name = "BlitzPluginSpec", .fields = &.{
    .{ .name = "url", .ty = LuaString, .optional = true, .desc = "Full git URL. Exclusive with path. Global config only." },
    .{ .name = "path", .ty = LuaString, .optional = true, .desc = "Local plugin directory. `~` expands; a relative path resolves from the declaring blitz.lua." },
    .{ .name = "ref", .ty = LuaString, .optional = true, .desc = "Branch, tag, or full commit SHA. A branch or no ref floats; a tag or commit pins." },
    .{ .name = "lazy", .ty = LuaBool, .optional = true, .desc = "Reserved and ignored." },
} } };

const PluginHandleDef = LuaType{ .table_def = .{ .name = "BlitzPluginHandle", .fields = &.{
    .{ .name = "name", .ty = LuaString },
    .{ .name = "dir", .ty = LuaString, .desc = "Canonical plugin root." },
    .{ .name = "source", .ty = StringOrNilDef, .desc = "Git URL; nil for a path plugin." },
    .{ .name = "ref", .ty = StringOrNilDef },
    .{ .name = "commit", .ty = StringOrNilDef, .desc = "Resolved commit of a loaded git plugin." },
    .{ .name = "path", .ty = StringOrNilDef, .desc = "Local path of a path plugin." },
    .{ .name = "available", .ty = LuaBool, .desc = "Installed and on the module path; `require(name)` resolves." },
    .{ .name = "error", .ty = StringOrNilDef },
} } };

const PluginHandleNilDef = LuaType{ .raw_refs = .{ .text = "BlitzPluginHandle|nil", .refs = &.{PluginHandleDef} } };
const PluginHandleListDef = LuaType{ .raw_refs = .{ .text = "BlitzPluginHandle[]", .refs = &.{PluginHandleDef} } };

const BlitzPlugins = LuaType{ .table_def = .{ .name = "BlitzPlugins", .fields = &.{
    .{ .name = "list", .desc = "Plugin handles in declaration order, including failed and disabled ones.", .ty = LuaType{ .function = .{ .ret = &PluginHandleListDef, .fn_ptr = luaPluginsList } } },
    .{ .name = "get", .desc = "Plugin handle by name, case-insensitive.", .ty = LuaType{ .function = .{ .args = &.{.{ .name = "name", .ty = LuaString }}, .ret = &PluginHandleNilDef, .fn_ptr = luaPluginsGet } } },
} } };

fn pluginFail(state: *c.lua_State, comptime fmt: []const u8, args: anytype) c_int {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, "blitz.plugin: " ++ fmt, args, 0) catch "blitz.plugin: invalid declaration";
    return c.luaL_error(state, "%s", msg.ptr);
}

fn luaSlice(state: *c.lua_State, idx: c_int) []const u8 {
    var len: usize = 0;
    const ptr = c.lua_tolstring(state, idx, &len) orelse return "";
    return ptr[0..len];
}

const PluginSpec = struct {
    url: ?[]const u8 = null,
    path: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    lazy: bool = false,
};

const PLUGIN_SPEC_IDX: c_int = 2;

/// Reads and type-checks the spec at stack index 2. Raises on bad fields.
fn readPluginSpec(state: *c.lua_State, arena: Allocator) ?PluginSpec {
    var spec: PluginSpec = .{};
    c.lua_pushnil(state);
    while (c.lua_next(state, PLUGIN_SPEC_IDX) != 0) {
        defer c.lua_pop(state, 1);
        if (c.lua_type(state, -2) != c.LUA_TSTRING) {
            _ = pluginFail(state, "spec keys must be strings", .{});
            return null;
        }
        const key = luaSlice(state, -2);
        if (std.mem.eql(u8, key, "lazy")) {
            if (c.lua_type(state, -1) != c.LUA_TBOOLEAN) {
                _ = pluginFail(state, "lazy must be a boolean", .{});
                return null;
            }
            spec.lazy = c.lua_toboolean(state, -1) != 0;
            continue;
        }
        const slot: *?[]const u8 = if (std.mem.eql(u8, key, "url"))
            &spec.url
        else if (std.mem.eql(u8, key, "path"))
            &spec.path
        else if (std.mem.eql(u8, key, "ref"))
            &spec.ref
        else {
            _ = pluginFail(state, "unknown field '{s}'", .{key});
            return null;
        };
        if (c.lua_type(state, -1) != c.LUA_TSTRING) {
            _ = pluginFail(state, "{s} must be a string", .{key});
            return null;
        }
        const value = luaSlice(state, -1);
        if (value.len == 0) {
            _ = pluginFail(state, "{s} must not be empty", .{key});
            return null;
        }
        slot.* = arena.dupe(u8, value) catch {
            _ = pluginFail(state, "out of memory", .{});
            return null;
        };
    }
    return spec;
}

/// Expands `~` and resolves a relative path from the declaring config's dir.
/// Lexical only, so sandbox VMs derive the same name without touching disk.
fn resolvePluginPath(a: *app.App, vm: *const LuaVm, arena: Allocator, raw: []const u8) ![]const u8 {
    var expanded = raw;
    if (raw[0] == '~' and (raw.len == 1 or raw[1] == '/')) {
        const home = a.plugins.home orelse return error.NoHomeFound;
        expanded = try std.fmt.allocPrint(arena, "{s}{s}", .{ home, raw[1..] });
    }
    const base = switch (vm.plugin_scope) {
        .global => a.lua_config_dir orelse try std.Io.Dir.cwd().realPathFileAlloc(a.io, ".", arena),
        .project => try std.Io.Dir.cwd().realPathFileAlloc(a.io, ".", arena),
    };
    return std.fs.path.resolve(arena, &.{ base, expanded });
}

const PluginOutcome = struct {
    dir: []const u8,
    commit: ?[]const u8 = null,
    /// Installed and on the module path.
    available: bool = false,
    err: ?[]const u8 = null,
};

/// Mode dispatch. Main VM: install and check out per the phase policy.
/// Sandbox: follow the main VM snapshot only. Collect: record the decl.
fn decidePlugin(vm: *LuaVm, a: *app.App, name: []const u8, spec: PluginSpec, path: ?[]const u8, out: *PluginOutcome) void {
    const arena = vm.luaArena();
    if (a.plugins.disabled) {
        out.err = "plugins disabled";
        return;
    }
    if (vm.is_tool_vm) {
        const snap = a.plugins.find(name) orelse {
            out.err = "not loaded in main VM";
            return;
        };
        out.dir = arena.dupe(u8, snap.dir) catch return;
        out.commit = if (snap.commit) |commit| arena.dupe(u8, commit) catch null else null;
        if (snap.loaded) {
            out.available = true;
        } else {
            out.err = if (snap.err) |e| arena.dupe(u8, e) catch "not loaded in main VM" else "not loaded in main VM";
        }
        return;
    }
    if (a.plugins.collect) {
        a.plugins.collectDecl(.{ .name = name, .url = spec.url, .path = path, .ref = spec.ref });
        return;
    }
    if (spec.url) |url| {
        switch (a.plugins.loadGit(a.exec_pool, name, url, spec.ref)) {
            .ok => |ok| {
                out.dir = arena.dupe(u8, ok.dir) catch return;
                out.commit = arena.dupe(u8, ok.commit) catch null;
                out.available = true;
            },
            .err => |e| out.err = arena.dupe(u8, e) catch "plugin load failed",
        }
        return;
    }
    const dir = std.Io.Dir.cwd().realPathFileAlloc(a.io, path.?, arena) catch {
        out.err = std.fmt.allocPrint(arena, "path plugin directory not found: {s}", .{path.?}) catch "path plugin directory not found";
        return;
    };
    out.dir = dir;
    const entry = r.plugin.entryPath(arena, dir, name) catch return;
    if (!r.plugin.fileExists(a.io, entry)) {
        out.err = std.fmt.allocPrint(arena, "no lua/{s}/init.lua in {s}", .{ name, dir }) catch "plugin module not found";
        return;
    }
    out.available = true;
}

/// `package.loaded[name] = <value at idx>`, or nil when idx is 0.
fn setPackageLoaded(state: *c.lua_State, name: [:0]const u8, idx: c_int) void {
    _ = c.lua_getglobal(state, "package");
    _ = c.lua_getfield(state, -1, "loaded");
    if (idx == 0) c.lua_pushnil(state) else c.lua_pushvalue(state, idx);
    c.lua_setfield(state, -2, name.ptr);
    c.lua_pop(state, 2);
}

fn reportPluginError(vm: *LuaVm, a: *app.App, name: []const u8, msg: []const u8) void {
    hookLog(.err, "plugin {s}: {s}", .{ name, msg });
    if (vm.is_tool_vm) return;
    a.notifications.append(a.gpa, a.nowMillis(), "plugin {s}: {s}", .{ name, msg }) catch {};
}

const PluginHandle = struct {
    name: []const u8,
    dir: []const u8,
    source: ?[]const u8,
    ref: ?[]const u8,
    commit: ?[]const u8,
    path: ?[]const u8,
    available: bool,
    err: ?[]const u8,
};

fn setOptStringField(state: *c.lua_State, table: c_int, comptime field: [:0]const u8, value: ?[]const u8) void {
    const v = value orelse return;
    _ = c.lua_pushlstring(state, v.ptr, v.len);
    c.lua_setfield(state, table, field);
}

/// Pushes a read-only proxy over the handle data.
fn pushPluginHandle(state: *c.lua_State, h: PluginHandle) void {
    c.lua_createtable(state, 0, 9);
    const data = c.lua_gettop(state);
    setOptStringField(state, data, "name", h.name);
    setOptStringField(state, data, "dir", h.dir);
    setOptStringField(state, data, "source", h.source);
    setOptStringField(state, data, "ref", h.ref);
    setOptStringField(state, data, "commit", h.commit);
    setOptStringField(state, data, "path", h.path);
    setOptStringField(state, data, "error", h.err);
    c.lua_pushboolean(state, @intFromBool(h.available));
    c.lua_setfield(state, data, "available");

    c.lua_createtable(state, 0, 0);
    c.lua_createtable(state, 0, 4);
    c.lua_pushvalue(state, data);
    c.lua_setfield(state, -2, "__index");
    c.lua_pushcfunction(state, &luaReadOnlyNewIndex);
    c.lua_setfield(state, -2, "__newindex");
    c.lua_pushvalue(state, data);
    c.lua_pushcclosure(state, &luaHandlePairs, 1);
    c.lua_setfield(state, -2, "__pairs");
    _ = c.lua_pushstring(state, "locked");
    c.lua_setfield(state, -2, "__metatable");
    _ = c.lua_setmetatable(state, -2);
    c.lua_rotate(state, data, -1);
    c.lua_settop(state, -2);
}

fn luaReadOnlyNewIndex(L: ?*c.lua_State) callconv(.c) c_int {
    return c.luaL_error(L.?, "plugin handles are read-only; edit the declaration and reload");
}

fn luaHandlePairs(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    _ = c.lua_getglobal(state, "next");
    c.lua_pushvalue(state, c.lua_upvalueindex(1));
    c.lua_pushnil(state);
    return 3;
}

fn luaPluginDeclare(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L orelse return 0;
    const vm = requireVm(state, "blitz.plugin: no lua vm") orelse return 0;
    const a = requireAppFromRegistry(state, "blitz.plugin: no app") orelse return 0;
    var name_len: usize = 0;
    const name_ptr = c.luaL_checklstring(state, 1, &name_len);
    c.luaL_checktype(state, PLUGIN_SPEC_IDX, c.LUA_TTABLE);
    c.lua_settop(state, PLUGIN_SPEC_IDX);
    const arena = vm.luaArena();
    const name = arena.dupe(u8, name_ptr[0..name_len]) catch return pluginFail(state, "out of memory", .{});
    if (!r.plugin.isValidName(name)) return pluginFail(state, "invalid name '{s}'; use letters, digits, '_' and '-'", .{name});
    const spec = readPluginSpec(state, arena) orelse return 0;

    if ((spec.url == null) == (spec.path == null)) return pluginFail(state, "set exactly one of url or path", .{});
    if (spec.url) |url| {
        if (vm.plugin_scope == .project) return pluginFail(state, "git plugins are not allowed in the project blitz.lua; declare a path plugin", .{});
        if (!r.plugin.isFullGitUrl(url)) return pluginFail(state, "url '{s}' is not a full git URL", .{url});
    } else if (spec.ref != null) return pluginFail(state, "ref requires url", .{});

    const path: ?[]const u8 = if (spec.path) |p|
        resolvePluginPath(a, vm, arena, p) catch |err| return pluginFail(state, "cannot resolve path '{s}': {s}", .{ p, @errorName(err) })
    else
        null;

    for (vm.plugin_records.items) |rec| {
        if (r.plugin.eqlName(rec.name, name)) return pluginFail(state, "duplicate plugin name '{s}'", .{name});
    }
    if (spec.lazy and !vm.is_tool_vm) std.log.scoped(.plugin).warn("plugin {s}: lazy is reserved and ignored", .{name});

    var out: PluginOutcome = .{ .dir = path orelse (a.plugins.gitDir(arena, name) orelse "") };
    decidePlugin(vm, a, name, spec, path, &out);

    const rec_index = vm.plugin_records.items.len;
    const collect = !vm.is_tool_vm and a.plugins.collect;
    vm.plugin_records.append(arena, .{
        .name = name,
        .dir = out.dir,
        .searchable = out.available,
        .stub = collect,
        .err = out.err,
    }) catch return pluginFail(state, "out of memory", .{});
    if (out.err) |msg| {
        if (!vm.is_tool_vm and !a.plugins.disabled) reportPluginError(vm, a, name, msg);
    }
    const commit = if (out.available) out.commit else null;
    if (!vm.is_tool_vm) a.plugins.record(.{
        .name = name,
        .dir = out.dir,
        .commit = commit,
        .loaded = out.available,
        .err = out.err,
        .path_plugin = path != null,
    });

    pushPluginHandle(state, .{
        .name = name,
        .dir = out.dir,
        .source = spec.url,
        .ref = spec.ref,
        .commit = commit,
        .path = path,
        .available = out.available,
        .err = out.err,
    });
    vm.plugin_records.items[rec_index].handle_ref = c.luaL_ref(state, c.LUA_REGISTRYINDEX);

    // Collect mode never runs plugin code, so a broken plugin cannot block its
    // own update. `require(name)` yields a stub and the config keeps going.
    if (collect) {
        const name_z = arena.dupeSentinel(u8, name, 0) catch return pluginFail(state, "out of memory", .{});
        pushPluginStub(state);
        setPackageLoaded(state, name_z, c.lua_gettop(state));
    }
    return 0;
}

/// Inert stand-in for a plugin module in collect mode. Field access, calls,
/// and arithmetic yield another stub. Integer keys are nil, so `ipairs` and
/// tool lists built from stubs come out empty.
fn pushPluginStub(state: *c.lua_State) void {
    c.lua_createtable(state, 0, 0);
    c.lua_createtable(state, 0, 10);
    c.lua_pushcfunction(state, &luaPluginStubIndex);
    c.lua_setfield(state, -2, "__index");
    inline for (.{ "__call", "__concat", "__add", "__sub", "__mul", "__div", "__mod", "__unm" }) |event| {
        c.lua_pushcfunction(state, &luaPluginStubNew);
        c.lua_setfield(state, -2, event);
    }
    c.lua_pushcfunction(state, &luaPluginStubString);
    c.lua_setfield(state, -2, "__tostring");
    _ = c.lua_setmetatable(state, -2);
}

fn luaPluginStubIndex(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    if (c.lua_type(state, 2) == c.LUA_TNUMBER) {
        c.lua_pushnil(state);
    } else pushPluginStub(state);
    return 1;
}

fn luaPluginStubNew(L: ?*c.lua_State) callconv(.c) c_int {
    pushPluginStub(L.?);
    return 1;
}

fn luaPluginStubString(L: ?*c.lua_State) callconv(.c) c_int {
    _ = c.lua_pushstring(L.?, "<plugin stub>");
    return 1;
}

fn luaPluginStubLoader(L: ?*c.lua_State) callconv(.c) c_int {
    pushPluginStub(L.?);
    return 1;
}

fn luaPluginsList(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L orelse return 0;
    const vm = requireVm(state, "blitz.plugins.list: no lua vm") orelse return 0;
    c.lua_createtable(state, @intCast(vm.plugin_records.items.len), 0);
    for (vm.plugin_records.items, 1..) |rec, i| {
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, rec.handle_ref);
        c.lua_rawseti(state, -2, @intCast(i));
    }
    return 1;
}

fn luaPluginsGet(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L orelse return 0;
    const vm = requireVm(state, "blitz.plugins.get: no lua vm") orelse return 0;
    var len: usize = 0;
    const ptr = c.luaL_checklstring(state, 1, &len);
    const name = ptr[0..len];
    for (vm.plugin_records.items) |rec| {
        if (!r.plugin.eqlName(rec.name, name)) continue;
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, rec.handle_ref);
        return 1;
    }
    c.lua_pushnil(state);
    return 1;
}

/// `<dir>/lua/<head>/init.lua` or `<dir>/lua/<head>/<a>/<b>.lua` for `head.a.b`.
fn pluginModulePath(buf: []u8, dir: []const u8, head: []const u8, rest: ?[]const u8) ?[:0]const u8 {
    var w = std.Io.Writer.fixed(buf);
    w.print("{s}/lua/{s}", .{ dir, head }) catch return null;
    if (rest) |tail| {
        var it = std.mem.splitScalar(u8, tail, '.');
        while (it.next()) |seg| {
            if (seg.len == 0 or std.mem.indexOfScalar(u8, seg, '/') != null) return null;
            w.print("/{s}", .{seg}) catch return null;
        }
        w.writeAll(".lua") catch return null;
    } else {
        w.writeAll("/init.lua") catch return null;
    }
    w.writeByte(0) catch return null;
    const out = w.buffered();
    return out[0 .. out.len - 1 :0];
}

/// package.searchers entry, after the config path searcher. `require("x")`
/// and `require("x.y")` resolve under `lua/x/` of loaded plugins, in
/// declaration order. The dir name, not the plugin name, is the namespace,
/// so a plugin renamed with `name` still finds its own modules.
fn luaPluginSearcher(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L orelse return 0;
    var len: usize = 0;
    const ptr = c.luaL_checklstring(state, 1, &len);
    const modname = ptr[0..len];
    const vm = fromState(state) orelse {
        _ = c.lua_pushstring(state, "\n\tno plugin searcher state");
        return 1;
    };
    const dot = std.mem.indexOfScalar(u8, modname, '.');
    const head = if (dot) |d| modname[0..d] else modname;
    if (!r.plugin.isValidName(head)) {
        _ = c.lua_pushfstring(state, "\n\tno plugin module '%s'", ptr);
        return 1;
    }
    // Collect mode runs no plugin code and an uninstalled repo's module names
    // are unknown, so every module the config dir cannot resolve is a stub.
    for (vm.plugin_records.items) |rec| {
        if (rec.stub) {
            c.lua_pushcfunction(state, &luaPluginStubLoader);
            _ = c.lua_pushstring(state, "<plugin stub>");
            return 2;
        }
        if (std.mem.eql(u8, rec.name, head)) {
            if (!rec.searchable) {
                var msg_buf: [1024]u8 = undefined;
                const msg = std.fmt.bufPrint(&msg_buf, "\n\tplugin '{s}' is not available: {s}", .{ rec.name, rec.err orelse "unknown error" }) catch "\n\tplugin is not available";
                _ = c.lua_pushlstring(state, msg.ptr, msg.len);
                return 1;
            }
        }
        if (!rec.searchable) continue;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = pluginModulePath(&buf, rec.dir, head, if (dot) |d| modname[d + 1 ..] else null) orelse break;
        const status = c.luaL_loadfilex(state, path.ptr, null);
        if (status == c.LUA_ERRFILE) {
            c.lua_pop(state, 1);
            continue;
        }
        if (status != 0) {
            return c.luaL_error(state, "error loading module '%s' from file '%s':\n\t%s", ptr, path.ptr, c.lua_tolstring(state, -1, null));
        }
        _ = c.lua_pushlstring(state, path.ptr, path.len);
        return 2;
    }
    _ = c.lua_pushfstring(state, "\n\tno plugin module '%s'", ptr);
    return 1;
}

fn installPluginSearcher(L: *c.lua_State) void {
    _ = c.lua_getglobal(L, "package");
    _ = c.lua_getfield(L, -1, "searchers");
    var i = c.luaL_len(L, -1);
    while (i >= 3) : (i -= 1) {
        _ = c.lua_rawgeti(L, -1, i);
        c.lua_rawseti(L, -2, i + 1);
    }
    c.lua_pushcfunction(L, &luaPluginSearcher);
    c.lua_rawseti(L, -2, 3);
    c.lua_pop(L, 2);
}

fn registerBlitzLib(L: *c.lua_State) void {
    setLuaTypeGlobal(L, "blitz", Blitz);
}

fn luaPrintToBuffer(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const vm = fromState(state) orelse return 0;
    const top = c.lua_gettop(state);
    var i: c_int = 1;
    while (i <= top) : (i += 1) {
        if (i > 1) if (!appendPrint(vm, " ")) return 0;
        var len: usize = 0;
        const s = c.lua_tolstring(state, i, &len);
        if (s) |ptr| {
            if (!appendPrint(vm, ptr[0..len])) return 0;
        }
    }
    if (!appendPrint(vm, "\n")) return 0;
    return 0;
}

fn appendPrint(vm: *LuaVm, s: []const u8) bool {
    if (s.len > STDOUT_BUF_CAP -| vm.stdout_buf.items.len) return false;
    vm.stdout_buf.appendSlice(vm.luaArena(), s) catch return false;
    return true;
}

pub fn getAppFromRegistry(L: *c.lua_State) ?*app.App {
    _ = c.lua_rawgetp(L, c.LUA_REGISTRYINDEX, @ptrCast(&app_registry_key));
    defer c.lua_pop(L, 1);
    if (c.lua_type(L, -1) != c.LUA_TLIGHTUSERDATA) return null;
    const ptr = c.lua_touserdata(L, -1) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn requireAppFromRegistry(L: *c.lua_State, message: [:0]const u8) ?*app.App {
    return getAppFromRegistry(L) orelse {
        _ = c.luaL_error(L, "%s", message.ptr);
        return null;
    };
}

fn requireVm(L: *c.lua_State, message: [:0]const u8) ?*LuaVm {
    return fromState(L) orelse {
        _ = c.luaL_error(L, "%s", message.ptr);
        return null;
    };
}

/// blitz.bind(vim_key_combo_string, lua func)
/// blitz.add_command("command", lua func)
fn readAnyArg(
    comptime T: type,
    state: *c.lua_State,
    comptime name: []const u8,
    idx: c_int,
) ?T {
    return readAnyValue(T, state, idx) orelse {
        const expected = switch (@typeInfo(T)) {
            .pointer => "string",
            .int, .comptime_int, .float, .comptime_float => "number",
            .bool => "boolean",
            .@"enum" => "number (enum)",
            .@"struct" => "table",
            else => @compileError("readAnyArg: unsupported type " ++ @typeName(T)),
        };
        _ = c.luaL_error(state, name ++ ": arg %d must be a " ++ expected, @as(c_int, idx));
        return null;
    };
}

// ── Trampoline: Zig ToolFn → Lua function call ─────────────────────

// Import provider types used in tool interface
const ToolContext = r.tools.ToolContext;
const ToolCall = r.sdk.ToolCall;
const ToolResult = r.sdk.ToolOutput;
const Tool = r.tools.Tool;

fn failedResult(call: ToolCall, msg: []const u8) ToolResult {
    _ = call;
    return .{ .content = msg, .is_error = true };
}

fn errorBody(msg: []const u8) []const u8 {
    const separator = std.mem.indexOf(u8, msg, ": ") orelse return msg;
    var cursor = separator;
    while (cursor > 0 and std.ascii.isDigit(msg[cursor - 1])) cursor -= 1;
    if (cursor > 0 and msg[cursor - 1] == '-') cursor -= 1;
    if (cursor == 0 or cursor == separator or msg[cursor - 1] != ':') return msg;
    return msg[separator + 2 ..];
}

fn capLuaToolError(ctx: ToolContext, call: ToolCall, msg: []const u8) ToolResult {
    const sanitized = r.util.sanitizeUtf8(ctx.alloc, msg) catch return failedResult(call, "lua tool error");
    const capped = r.tools.capOutput(ctx.io, ctx.alloc, call.id, sanitized);
    if (capped.ptr != sanitized.ptr) ctx.alloc.free(sanitized);
    return failedResult(call, capped);
}

fn loadToolConfig(vm: *LuaVm, a: *r.app.App) !void {
    if (a.lua_config_dir) |dir| {
        const inject = try std.fmt.allocPrint(vm.luaArena(), "package.path = \"{s}/?.lua;\" .. package.path", .{dir});
        try vm.exec(inject);
    }
    if (a.lua_config_abs) |abs| {
        vm.plugin_scope = .global;
        try vm.load(abs);
    }
    if (a.localLuaIsGlobal()) return;
    if (std.Io.Dir.cwd().statFile(a.io, "blitz.lua", .{})) |_| {
        vm.plugin_scope = .project;
        try vm.load("blitz.lua");
    } else |_| {}
}

fn luaCancellationHook(L: ?*c.lua_State, ar: [*c]c.lua_Debug) callconv(.c) void {
    _ = ar;
    const state = L orelse return;
    const vm = fromState(state) orelse return;
    if (vm.cancel_token) |token| {
        if (token.isCancelled()) {
            _ = c.luaL_error(state, "canceled");
        }
    }
}

/// Run every listener of one event in a fresh sandboxed Lua VM, mirroring
/// the lua tool trampoline: reload the config, call each listener of the
/// event tag in registration order. The event bus owns the calling
/// thread; `await_agent` inside a listener unlocks the sandbox VM mutex
/// while it waits on the agent slot event.
pub fn runEventHook(app_ptr: *r.app.App, event: r.events.AppEvent) void {
    var vm = LuaVm.initTool(app_ptr.gpa) catch {
        hookLog(.err, "hook lua vm init failed", .{});
        return;
    };
    vm.setApp(app_ptr);
    defer vm.deinit();

    vm.cancel_token = &app_ptr.event_bus.hook_cancel;
    c.lua_sethook(vm.L, &luaCancellationHook, c.LUA_MASKCOUNT, CANCELLATION_HOOK_INTERVAL);
    defer {
        c.lua_sethook(vm.L, null, 0, 0);
        vm.cancel_token = null;
    }

    vm.vm_mu.lockUncancelable(app_ptr.io);
    defer vm.vm_mu.unlock(app_ptr.io);

    app_ptr.lua_vm.vm_mu.lockUncancelable(app_ptr.io);
    loadToolConfig(vm, app_ptr) catch {
        app_ptr.lua_vm.vm_mu.unlock(app_ptr.io);
        hookLog(.err, "hook config load failed: {s}", .{vm.getLastError()});
        return;
    };
    app_ptr.lua_vm.vm_mu.unlock(app_ptr.io);

    vm.invokeEventHooks(event);
}

fn luaToolTrampoline(ctx: ToolContext, call: ToolCall) ToolResult {
    const app_ptr: *r.app.App = @ptrCast(@alignCast(ctx.base.app orelse return failedResult(call, "lua tool has no app")));

    var vm = LuaVm.initTool(app_ptr.gpa) catch |err| return failedResult(call, @errorName(err));
    vm.setApp(app_ptr);
    defer vm.deinit();

    vm.cancel_token = ctx.cancellation();
    c.lua_sethook(vm.L, &luaCancellationHook, c.LUA_MASKCOUNT, CANCELLATION_HOOK_INTERVAL);
    defer {
        c.lua_sethook(vm.L, null, 0, 0);
        vm.cancel_token = null;
    }

    // Reading shared app config/factory state must be serialized against
    // hot-reload, which mutates it under lua_vm.vm_mu. The sandbox vm_mu is
    // held for the whole call so a top-level blitz.agent.await in the
    // config unlocks a locked mutex. Release main before the pcall so the
    // tool body itself still runs in parallel.
    vm.vm_mu.lockUncancelable(ctx.io);
    defer vm.vm_mu.unlock(ctx.io);

    var app_lock_released = false;
    app_ptr.lua_vm.vm_mu.lockUncancelable(ctx.io);
    defer if (!app_lock_released) app_ptr.lua_vm.vm_mu.unlock(ctx.io);

    loadToolConfig(vm, app_ptr) catch {
        const msg = vm.getLastError();
        hookLog(.err, "tool config load failed: {s}", .{msg});
        return capLuaToolError(ctx, call, if (msg.len > 0) errorBody(msg) else "failed to load lua tool config");
    };

    const entry = findEntry(vm, call.name) orelse return failedResult(call, "tool not found");
    const L = entry.L orelse return failedResult(call, "tool has no lua state");

    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, entry.func_ref);
    if (c.lua_type(L, -1) != c.LUA_TFUNCTION) {
        c.lua_pop(L, 1);
        return failedResult(call, "tool func is not a function");
    }

    var bridge = CtxBridge{
        .cwd = ctx.base.cwd,
        .tool_ctx = ctx,
        .tool_call = call,
    };
    if (entry.nested_tools) |grants| {
        bridge.granted = snapshotGrants(vm.luaArena(), app_ptr.context_factory, grants, ctxVision(&bridge)) catch return failedResult(call, "oom");
    }
    vm.owner = ctx.owner(call.id);
    pushCtxTable(L, &bridge, entry.state_ref);
    pushCallTable(vm.luaArena(), L, call);

    app_lock_released = true;
    app_ptr.lua_vm.vm_mu.unlock(ctx.io);

    const status = c.lua_pcallk(L, 2, 1, 0, 0, null);

    if (status != 0) {
        var err_len: usize = 0;
        const err_ptr = c.lua_tolstring(L, -1, &err_len);
        const err_view = if (err_ptr != null) err_ptr[0..err_len] else "lua error";
        hookLog(.err, "tool {s} error: {s}", .{ call.name, err_view });
        const failed = capLuaToolError(ctx, call, errorBody(err_view));
        c.lua_pop(L, 1);
        return failed;
    }

    const stdout = vm.stdout_buf.items;
    if (stdout.len > 0) {
        if (c.lua_type(L, -1) == c.LUA_TTABLE) {
            _ = c.lua_getfield(L, -1, "msg");
            if (c.lua_type(L, -1) != c.LUA_TSTRING) {
                c.lua_pop(L, 1);
                _ = c.lua_pushlstring(L, "", 0);
            }
            _ = c.lua_pushlstring(L, "\n<stdout>\n", 10);
            _ = c.lua_pushlstring(L, stdout.ptr, stdout.len);
            _ = c.lua_pushlstring(L, "\n</stdout>", 10);
            _ = c.lua_concat(L, 4);
            c.lua_setfield(L, -2, "msg");
        }
        vm.stdout_buf.clearRetainingCapacity();
    }

    const ret = interpretReturns(L, ctx, call);
    c.lua_pop(L, 1);
    return ret;
}

fn snapshotGrants(arena: Allocator, factory: *const r.ContextFactory, grants: []const []const u8, vision: bool) ![]const GrantedTool {
    const tools = try factory.resolveGrants(arena, grants, vision);
    const granted = try arena.alloc(GrantedTool, tools.len);
    for (tools, granted) |tool, *slot| {
        slot.* = .{
            .id = try arena.dupe(u8, tool.key()),
            .name = try arena.dupe(u8, tool.def.name),
            .func = tool.func,
        };
    }
    return granted;
}

fn interpretReturns(L: *c.lua_State, ctx: ToolContext, call: ToolCall) ToolResult {
    // Single return at top (-1): expect {msg = string|nil, img = table|nil, exit_loop = bool|nil}.
    if (c.lua_type(L, -1) != c.LUA_TTABLE) return failedResult(call, "lua tool did not return a table");

    _ = c.lua_getfield(L, -1, "exit_loop");
    const exit_loop = c.lua_type(L, -1) == c.LUA_TBOOLEAN and c.lua_toboolean(L, -1) != 0;
    c.lua_pop(L, 1);

    _ = c.lua_getfield(L, -1, "msg");
    var len: usize = 0;
    const content_ptr = c.lua_tolstring(L, -1, &len);
    const content_view = if (content_ptr != null) content_ptr[0..len] else "";
    // Dupe out of Lua memory before pop frees the string.
    // Lua strings are byte strings; sanitize so invalid UTF-8 from user tools never enters history.
    const sanitized = r.util.sanitizeUtf8(ctx.alloc, content_view) catch {
        c.lua_pop(L, 1);
        return failedResult(call, "oom");
    };
    const content = r.tools.capOutput(ctx.io, ctx.alloc, call.id, sanitized);
    if (content.ptr != sanitized.ptr) ctx.alloc.free(sanitized);
    c.lua_pop(L, 1);

    _ = c.lua_getfield(L, -1, "img");
    var image: ?r.sdk.ToolImage = null;
    if (c.lua_type(L, -1) == c.LUA_TTABLE) {
        _ = c.lua_getfield(L, -1, "media_type");
        var mt_len: usize = 0;
        const mt_ptr = c.lua_tolstring(L, -1, &mt_len);
        const media_type: []const u8 = if (mt_ptr) |p|
            r.util.sanitizeUtf8(ctx.alloc, p[0..mt_len]) catch "image/png"
        else
            "image/png";
        c.lua_pop(L, 1);

        _ = c.lua_getfield(L, -1, "data");
        var d_len: usize = 0;
        const d_ptr = c.lua_tolstring(L, -1, &d_len);
        if (d_len > r.tools.MAX_IMAGE_BASE64_BYTES) {
            c.lua_pop(L, 2);
            ctx.alloc.free(content);
            return failedResult(call, "lua tool image data exceeds the 4MB image limit");
        }
        const data: ?[]const u8 = if (d_ptr) |p| r.util.sanitizeUtf8(ctx.alloc, p[0..d_len]) catch null else null;
        c.lua_pop(L, 1);

        if (data) |bytes| {
            if (bytes.len > 0) image = .{
                .media_type = media_type,
                .url = std.fmt.allocPrint(ctx.alloc, "data:{s};base64,{s}", .{ media_type, bytes }) catch "",
            };
        }
    }
    c.lua_pop(L, 1);

    return .{
        .content = content,
        .image = image,
        .exit_loop = exit_loop,
    };
}

// ── Push ctx table with methods ─────────────────────────────────────

fn pushCtxTable(L: *c.lua_State, bridge: *CtxBridge, state_ref: c_int) void {
    c.lua_newtable(L);

    setFieldAny(L, -2, "cwd", bridge.cwd);
    setFieldAny(L, -2, "vision", ctxVision(bridge));

    setFieldAny(L, -2, "agent_id", bridge.tool_ctx.base.self_id);

    if (bridge.granted) |granted| {
        c.lua_createtable(L, @intCast(granted.len), 0);
        for (granted, 0..) |tool, i| {
            _ = c.lua_pushlstring(L, tool.name.ptr, tool.name.len);
            c.lua_rawseti(L, -2, @intCast(i + 1));
        }
        setFieldPushed(L, -2, "tools");
    }

    _ = c.lua_rawgeti(L, c.LUA_REGISTRYINDEX, state_ref);
    setFieldPushed(L, -2, "state");

    inline for (.{
        .{ "set_status", &luaSetStatus },
        .{ "ask", &luaAsk },
        .{ "approve", &luaApprove },
        .{ "set_child_id", &luaSetChildId },
        .{ "call", &luaCtxCall },
        .{ "batch", &luaCtxBatch },
    }) |binding| {
        setClosureField(L, -2, binding[0], @ptrCast(bridge), binding[1]);
    }
}

fn ctxVision(bridge: *CtxBridge) bool {
    const base = &bridge.tool_ctx.base;
    const agent = base.registry.get(base.self_id) orelse return false;
    return agent.flags.vision;
}

fn pushCallTable(alloc: Allocator, L: *c.lua_State, call: ToolCall) void {
    c.lua_newtable(L);

    setFieldAny(L, -2, "id", call.id);
    setFieldAny(L, -2, "name", call.name);

    // Parse arguments JSON into Lua table
    if (call.input.len > 0) {
        pushJsonValue(alloc, L, call.input) catch {
            // Fallback: raw string if JSON parse fails
            _ = c.lua_pushlstring(L, call.input.ptr, call.input.len);
        };
    } else {
        c.lua_newtable(L); // empty table for empty arguments
    }
    setFieldPushed(L, -2, "arguments");
}

// ── ctx method C callbacks ──────────────────────────────────────────

fn getBridge(L: *c.lua_State) ?*CtxBridge {
    const ptr = c.lua_touserdata(L, c.lua_upvalueindex(1));
    if (ptr == null) return null;
    return @ptrCast(@alignCast(ptr));
}

fn luaSetStatus(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const bridge = getBridge(state) orelse return 0;

    if (c.lua_type(state, 2) != c.LUA_TSTRING) return 0;

    var len: usize = 0;
    const ptr = c.lua_tolstring(state, 2, &len);
    if (ptr == null) return 0;

    r.tools.setToolStatusPrint(bridge.tool_ctx, bridge.tool_call, "{s}", .{ptr[0..len]});
    return 0;
}

fn luaSetChildId(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const bridge = getBridge(state) orelse return 0;
    const id = readAgentIdArg(state, "ctx.set_child_id", 2);
    r.tools.addToolChild(bridge.tool_ctx, bridge.tool_call, id);
    return 0;
}

const NESTED_TOOL_PARALLEL: usize = 8;

const NestedToolRun = struct {
    tool: r.sdk.Tool,
    owner: r.tools.context.Owner,
    call: ToolCall,
};

fn prepareNestedRun(bridge: *CtxBridge, state: *c.lua_State, name: []const u8, args_idx: c_int) !?NestedToolRun {
    const vm = fromState(state) orelse return error.NoLuaVm;
    const arena = vm.luaArena();

    var tool: r.sdk.Tool = undefined;
    if (bridge.granted) |granted| {
        const match = for (granted) |entry| {
            if (std.mem.eql(u8, entry.id, name) or std.mem.eql(u8, entry.name, name)) break entry;
        } else {
            _ = c.luaL_error(state, "tool '%s' is not granted to this tool", (try arena.dupeSentinel(u8, name, 0)).ptr);
            return null;
        };
        tool = try r.tools.context.nestedTool(match.name, match.func, bridge.tool_ctx.base, arena);
    } else {
        if (std.mem.eql(u8, name, bridge.tool_call.name)) {
            _ = c.luaL_error(state, "a tool cannot call itself");
            return null;
        }
        tool = for (bridge.tool_ctx.agent().tools) |candidate| {
            if (std.mem.eql(u8, candidate.name, name) and candidate.execute != null) break candidate;
        } else {
            _ = c.luaL_error(state, "unknown tool");
            return null;
        };
    }

    bridge.nested_count += 1;
    const owner: r.tools.context.Owner = vm.owner orelse .{
        .agent_id = bridge.tool_ctx.base.self_id,
        .call_id = bridge.tool_call.id,
    };
    return .{
        .tool = tool,
        .owner = owner,
        .call = .{
            .id = try std.fmt.allocPrint(arena, "{s}/{d}", .{ bridge.tool_call.id, bridge.nested_count }),
            .name = try arena.dupe(u8, tool.name),
            .input = luaToJsonAlloc(arena, state, args_idx) catch {
                _ = c.luaL_error(state, "nested tool args must be JSON-serializable");
                return null;
            },
        },
    };
}

const NestedResult = struct {
    content: []const u8,
    image: ?r.sdk.ToolImage = null,
};

fn runNestedTool(run: NestedToolRun, alloc: Allocator, io: std.Io) anyerror!NestedResult {
    const output = r.tools.context.runWithOwner(run.tool, alloc, io, run.call, run.owner) catch |err| {
        if (err == error.Canceled) return err;
        return .{ .content = std.fmt.allocPrint(alloc, "error: nested tool failed: {s}", .{@errorName(err)}) catch return err };
    };
    return .{ .content = output.content, .image = output.image };
}

fn pushNestedImage(state: *c.lua_State, image: ?r.sdk.ToolImage) void {
    const img = image orelse {
        c.lua_pushnil(state);
        return;
    };
    const marker = ";base64,";
    const marker_at = std.mem.indexOf(u8, img.url, marker) orelse {
        c.lua_pushnil(state);
        return;
    };
    const data = img.url[marker_at + marker.len ..];
    c.lua_createtable(state, 0, 2);
    setFieldAny(state, -2, "media_type", img.media_type);
    setFieldAny(state, -2, "data", data);
}

fn luaCtxCall(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const bridge = getBridge(state) orelse return 0;
    if (c.lua_type(state, 2) != c.LUA_TSTRING) {
        _ = c.luaL_error(state, "ctx.call: tool name must be a string");
        return 0;
    }
    if (c.lua_type(state, 3) != c.LUA_TTABLE) {
        _ = c.luaL_error(state, "ctx.call: args must be a table");
        return 0;
    }
    var name_len: usize = 0;
    const name_ptr = c.lua_tolstring(state, 2, &name_len);
    const run = prepareNestedRun(bridge, state, name_ptr[0..name_len], 3) catch {
        _ = c.luaL_error(state, "ctx.call: out of memory");
        return 0;
    } orelse return 0;
    const output = runNestedTool(run, bridge.tool_ctx.alloc, bridge.tool_ctx.io) catch |err| {
        _ = c.luaL_error(state, "ctx.call: %s", @errorName(err).ptr);
        return 0;
    };
    _ = c.lua_pushlstring(state, output.content.ptr, output.content.len);
    pushNestedImage(state, output.image);
    return 2;
}

fn luaCtxBatch(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const bridge = getBridge(state) orelse return 0;
    if (c.lua_type(state, 2) != c.LUA_TTABLE) {
        _ = c.luaL_error(state, "ctx.batch: requests must be a table");
        return 0;
    }
    const vm = requireVm(state, "ctx.batch: no lua vm") orelse return 0;
    const arena = vm.luaArena();
    const tool_ctx = bridge.tool_ctx;
    const count = c.lua_rawlen(state, 2);
    const runs = arena.alloc(NestedToolRun, count) catch {
        _ = c.luaL_error(state, "ctx.batch: out of memory");
        return 0;
    };

    for (1..count + 1) |i| {
        _ = c.lua_rawgeti(state, 2, @intCast(i));
        if (c.lua_type(state, -1) != c.LUA_TTABLE) {
            _ = c.luaL_error(state, "ctx.batch: request must be a table");
            return 0;
        }
        if (c.lua_getfield(state, -1, "name") != c.LUA_TSTRING) {
            _ = c.luaL_error(state, "ctx.batch: request name must be a string");
            return 0;
        }
        if (c.lua_getfield(state, -2, "args") != c.LUA_TTABLE) {
            _ = c.luaL_error(state, "ctx.batch: request args must be a table");
            return 0;
        }
        var name_len: usize = 0;
        const name_ptr = c.lua_tolstring(state, -2, &name_len);
        runs[i - 1] = prepareNestedRun(bridge, state, name_ptr[0..name_len], -1) catch {
            _ = c.luaL_error(state, "ctx.batch: out of memory");
            return 0;
        } orelse return 0;
        c.lua_pop(state, 3);
    }

    const futures = arena.alloc(std.Io.Future(anyerror!NestedResult), count) catch {
        _ = c.luaL_error(state, "ctx.batch: out of memory");
        return 0;
    };
    const results = arena.alloc(NestedResult, count) catch {
        _ = c.luaL_error(state, "ctx.batch: out of memory");
        return 0;
    };
    const parallel = @min(count, NESTED_TOOL_PARALLEL);
    var spawned: usize = 0;
    var awaited: usize = 0;
    while (awaited < count) {
        while (spawned < count and spawned - awaited < parallel) : (spawned += 1) {
            futures[spawned] = std.Io.async(tool_ctx.io, runNestedTool, .{ runs[spawned], tool_ctx.alloc, tool_ctx.io });
        }
        results[awaited] = futures[awaited].await(tool_ctx.io) catch |err| {
            for (futures[awaited..spawned]) |*future| {
                if (future.cancel(tool_ctx.io)) |_| {} else |_| {}
            }
            _ = c.luaL_error(state, "ctx.batch: %s", @errorName(err).ptr);
            return 0;
        };
        awaited += 1;
    }

    c.lua_createtable(state, @intCast(count), 0);
    for (results, 0..) |output, i| {
        _ = c.lua_pushlstring(state, output.content.ptr, output.content.len);
        c.lua_rawseti(state, -2, @intCast(i + 1));
    }
    c.lua_createtable(state, 0, 0);
    for (results, 0..) |output, i| {
        if (output.image == null) continue;
        pushNestedImage(state, output.image);
        c.lua_rawseti(state, -2, @intCast(i + 1));
    }
    return 2;
}

/// Block on the perm event, then push (status_int, payload?) onto the Lua
/// stack. payload is the deny reason for .message, or nil otherwise.
/// Returns 2 (status, payload).
fn awaitPermAndPush(state: *c.lua_State, io: std.Io, req: *r.permissions.Request) c_int {
    req.event.wait(io) catch {
        return pushStatusNil(state, REQ_STATUS_DENIED);
    };

    switch (req.state) {
        .pending, .denied, .answers => return pushStatusNil(state, REQ_STATUS_DENIED),
        .approved => return pushStatusNil(state, REQ_STATUS_APPROVED),
        .message => |m| {
            c.lua_pushinteger(state, REQ_STATUS_MESSAGE);
            _ = c.lua_pushlstring(state, m.ptr, m.len);
        },
    }
    return 2;
}

fn luaAsk(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const bridge = getBridge(state) orelse {
        return pushStatusNil(state, REQ_STATUS_DENIED);
    };

    const questions = readAskRequest(state, "ctx.ask", 2, bridge.tool_ctx.alloc) orelse return 0;

    var perm = r.permissions.Request{
        .agent_id = bridge.tool_ctx.base.self_id,
        .call_id = bridge.tool_call.id,
        .tool_name = bridge.tool_call.name,
        .tool_input = bridge.tool_call.input,
        .payload = .{ .ask = .{ .questions = questions } },
    };

    bridge.tool_ctx.base.permissions.send(&perm);
    perm.event.wait(bridge.tool_ctx.io) catch {
        return pushStatusNil(state, REQ_STATUS_DENIED);
    };
    switch (perm.state) {
        .answers => |answers| {
            defer answers.deinit();
            c.lua_pushinteger(state, REQ_STATUS_CHOICE);
            pushAnswers(state, questions, answers.slice());
        },
        else => return pushStatusNil(state, REQ_STATUS_DENIED),
    }
    return 2;
}

fn luaApprove(L: ?*c.lua_State) callconv(.c) c_int {
    const state = L.?;
    const bridge = getBridge(state) orelse {
        return pushStatusNil(state, REQ_STATUS_DENIED);
    };

    if (c.lua_type(state, 2) != c.LUA_TSTRING) {
        return pushStatusNil(state, REQ_STATUS_DENIED);
    }

    const description = readAnyValue([]const u8, state, 2).?;

    var req = r.permissions.Request{
        .agent_id = bridge.tool_ctx.base.self_id,
        .call_id = bridge.tool_call.id,
        .tool_name = bridge.tool_call.name,
        .tool_input = bridge.tool_call.input,
        .payload = .{ .call = .{
            .description = description,
        } },
    };

    bridge.tool_ctx.base.permissions.send(&req);
    return awaitPermAndPush(state, bridge.tool_ctx.io, &req);
}

/// Lua shape of one ask question: options are plain label strings.
const LuaAskQuestion = struct {
    header: []const u8,
    question: []const u8,
    options: []const []const u8,
    multi_select: ?bool,
    allow_message: ?bool,
};

/// Read and validate the BlitzAskRequest at `idx`. Raises a Lua error
/// prefixed with `name` on a bad shape or a failed rule.
fn readAskRequest(state: *c.lua_State, comptime name: []const u8, idx: c_int, alloc: Allocator) ?[]const r.permissions.Question {
    if (c.lua_type(state, idx) != c.LUA_TTABLE) {
        _ = c.luaL_error(state, name ++ ": request table required");
        return null;
    }
    const req = switch (readAnyValueAlloc(struct { questions: []const LuaAskQuestion }, state, name, idx, alloc)) {
        .ok => |value| value,
        .err => |msg| {
            _ = c.luaL_error(state, name ++ ": %s", msg.ptr);
            return null;
        },
    };
    const questions = alloc.alloc(r.permissions.Question, req.questions.len) catch {
        _ = c.luaL_error(state, name ++ ": out of memory");
        return null;
    };
    for (req.questions, questions) |src, *dst| {
        const options = alloc.alloc(r.permissions.Option, src.options.len) catch {
            _ = c.luaL_error(state, name ++ ": out of memory");
            return null;
        };
        for (src.options, options) |label, *opt| opt.* = .{ .label = label };
        dst.* = .{
            .header = src.header,
            .question = src.question,
            .options = options,
            .multi_select = src.multi_select orelse false,
            .allow_message = src.allow_message orelse true,
        };
    }
    if (r.ask_session.validate(questions)) |violation| {
        const rule = r.ask_session.formatViolation(alloc, violation) catch "out of memory";
        _ = c.luaL_error(state, name ++ ": %s", rule.ptr);
        return null;
    }
    return questions;
}

/// Parse the `answers` field of an ask decision table on top of the stack.
/// A missing question entry takes its recommendation; an answer that does
/// not fit its question rejects the batch.
fn askAnswersFromLua(L: *c.lua_State, questions: []const r.permissions.Question) ?r.permissions.Answers {
    var answers = r.permissions.recommendedAnswers(questions);
    _ = c.lua_getfield(L, -1, "answers");
    defer c.lua_pop(L, 1);
    if (c.lua_type(L, -1) != c.LUA_TTABLE) return answers;
    for (questions, 0..) |q, qi| {
        _ = c.lua_rawgeti(L, -1, @intCast(qi + 1));
        defer c.lua_pop(L, 1);
        if (c.lua_type(L, -1) != c.LUA_TTABLE) continue;
        answers.items[qi] = askAnswerFromLua(L, q) orelse {
            answers.deinit();
            return null;
        };
    }
    return answers;
}

/// Parse one pick list on top of the stack. A pick with a 1-based `index`
/// selects that option; a pick with only `text` is the custom message.
fn askAnswerFromLua(L: *c.lua_State, q: r.permissions.Question) ?r.permissions.Answer {
    var answer: r.permissions.Answer = .{};
    var text: ?[]const u8 = null;
    for (0..c.lua_rawlen(L, -1)) |pi| {
        _ = c.lua_rawgeti(L, -1, @intCast(pi + 1));
        defer c.lua_pop(L, 1);
        if (c.lua_type(L, -1) != c.LUA_TTABLE) return null;
        _ = c.lua_getfield(L, -1, "index");
        const index = readAnyValue(i64, L, -1);
        c.lua_pop(L, 1);
        if (index) |one_based| {
            if (one_based < 1 or one_based > q.options.len) return null;
            answer.mask |= r.permissions.optionBit(@intCast(one_based - 1));
            continue;
        }
        if (text != null) return null;
        _ = c.lua_getfield(L, -1, "text");
        text = readAnyValue([]const u8, L, -1);
        c.lua_pop(L, 1);
        if (text == null) return null;
    }
    if (text) |t| answer.message = r.permissions.message_allocator.dupe(u8, t) catch return null;
    if (!q.accepts(answer)) {
        answer.deinit();
        return null;
    }
    return answer;
}

/// Push one pick list per question: `BlitzAskPick[][]` on the stack.
fn pushAnswers(L: *c.lua_State, questions: []const r.permissions.Question, answers: []const r.permissions.Answer) void {
    c.lua_createtable(L, @intCast(answers.len), 0);
    for (questions, answers, 0..) |q, answer, qi| {
        c.lua_createtable(L, @popCount(answer.mask), 0);
        if (answer.message.len > 0) {
            c.lua_createtable(L, 0, 1);
            setFieldAny(L, -2, "text", answer.message);
            c.lua_rawseti(L, -2, 1);
        }
        var n: c.lua_Integer = 0;
        for (q.options, 0..) |opt, i| {
            if (answer.mask & r.permissions.optionBit(i) == 0) continue;
            n += 1;
            c.lua_createtable(L, 0, 2);
            setFieldAny(L, -2, "text", opt.label);
            setFieldAny(L, -2, "index", @as(c.lua_Integer, @intCast(i + 1)));
            c.lua_rawseti(L, -2, n);
        }
        c.lua_rawseti(L, -2, @intCast(qi + 1));
    }
}

/// Push AgentId as the packed integer.
fn unrefSpawnCb(state: *c.lua_State, cb: ?LuaFnRef) void {
    if (cb) |ref| c.luaL_unref(state, c.LUA_REGISTRYINDEX, ref.idx);
}

/// Push a permission table. `ticket` is only set for parked snapshot lookups;
/// hook payloads omit it and their strings point into session-arena memory that
/// stays valid for the duration of the hook call.
fn pushPermissionTable(
    L: *c.lua_State,
    ticket: ?u64,
    agent_id: r.AgentId,
    call_id: ?[]const u8,
    tool_name: []const u8,
    tool_input: []const u8,
    agent: r.permissions.AgentInfo,
    payload: r.permissions.Payload,
) void {
    const field_hint: c_int = if (ticket == null) 16 else 17;
    c.lua_createtable(L, 0, field_hint);
    if (ticket) |value| setFieldAny(L, -2, "ticket", value);
    setPermissionFields(L, agent_id, call_id, tool_name, tool_input, agent, payload);
}

fn setPermissionFields(
    L: *c.lua_State,
    agent_id: r.AgentId,
    call_id: ?[]const u8,
    tool_name: []const u8,
    tool_input: []const u8,
    agent: r.permissions.AgentInfo,
    payload: r.permissions.Payload,
) void {
    setFieldAny(L, -2, "agent_id", agent_id);
    setFieldAny(L, -2, "call_id", call_id);
    setFieldAny(L, -2, "tool", tool_name);
    setFieldAny(L, -2, "tool_input", tool_input);
    setFieldAny(L, -2, "kind", @tagName(payload));
    setFieldAny(L, -2, "agent_name", agent.name);
    setFieldAny(L, -2, "agent_description", agent.description);
    setFieldAny(L, -2, "agent_task", agent.task);
    setFieldAny(L, -2, "agent_cwd", agent.cwd);

    switch (payload) {
        .call => |call| setFieldAny(L, -2, "description", call.description),
        .diff => |diff| setFieldAny(L, -2, "path", diff.path),
        .ask => |ask| {
            c.lua_createtable(L, @intCast(ask.questions.len), 0);
            for (ask.questions, 0..) |q, i| {
                c.lua_createtable(L, 0, 5);
                setFieldAny(L, -2, "header", q.header);
                setFieldAny(L, -2, "question", q.question);
                c.lua_createtable(L, @intCast(q.options.len), 0);
                for (q.options, 0..) |opt, j| {
                    _ = c.lua_pushlstring(L, opt.label.ptr, opt.label.len);
                    c.lua_rawseti(L, -2, @intCast(j + 1));
                }
                setFieldPushed(L, -2, "options");
                setFieldAny(L, -2, "multi_select", q.multi_select);
                setFieldAny(L, -2, "allow_message", q.allow_message);
                c.lua_rawseti(L, -2, @intCast(i + 1));
            }
            setFieldPushed(L, -2, "questions");
        },
    }
}

/// Read AgentId from integer at `idx`. Reports a Lua error on shape mismatch.
/// TODO: crash!
fn readAgentIdArg(state: *c.lua_State, comptime fname: []const u8, idx: c_int) r.AgentId {
    if (c.lua_type(state, idx) != c.LUA_TNUMBER) {
        _ = c.luaL_error(state, fname ++ ": agent_id must be an integer");
        return .{ .index = 0, .generation = 0 };
    }

    const packed_value = c.lua_tointegerx(state, idx, null);
    if (packed_value < 0 or packed_value > std.math.maxInt(u32)) {
        _ = c.luaL_error(state, fname ++ ": agent_id out of range");
        return .{ .index = 0, .generation = 0 };
    }

    return r.AgentId.unpack(@intCast(packed_value));
}

// ── JSON ↔ Lua conversion ──────────────────────────────────────────

fn luaToJsonAlloc(alloc: Allocator, L: *c.lua_State, idx: c_int) ![]u8 {
    var w = std.Io.Writer.Allocating.init(alloc);
    errdefer w.deinit();
    try luaToJsonWriter(L, idx, &w.writer, 0);
    try w.writer.flush();
    return try w.toOwnedSlice();
}

fn luaToJsonWriter(L: *c.lua_State, idx: c_int, writer: *std.Io.Writer, depth: usize) !void {
    if (depth > 32) return error.NestingTooDeep;
    const abs_idx = if (idx < 0) c.lua_gettop(L) + idx + 1 else idx;
    switch (c.lua_type(L, abs_idx)) {
        c.LUA_TSTRING => {
            var len: usize = 0;
            const ptr = c.lua_tolstring(L, abs_idx, &len);
            try std.json.Stringify.encodeJsonString(ptr[0..len], .{}, writer);
        },
        c.LUA_TNUMBER => {
            if (c.lua_isinteger(L, abs_idx) != 0) {
                const n = c.lua_tointegerx(L, abs_idx, null);
                try writer.print("{d}", .{n});
            } else {
                const n = c.lua_tonumberx(L, abs_idx, null);
                try writer.print("{d}", .{n});
            }
        },
        c.LUA_TBOOLEAN => {
            const v = c.lua_toboolean(L, abs_idx);
            try writer.writeAll(if (v != 0) "true" else "false");
        },
        c.LUA_TNIL => {
            try writer.writeAll("null");
        },
        c.LUA_TTABLE => {
            // Detect array vs object: check if all keys are consecutive integers 1..n
            const is_array = blk: {
                var count: c_longlong = 0;
                c.lua_pushnil(L);
                while (c.lua_next(L, abs_idx) != 0) {
                    c.lua_pop(L, 1); // pop value, keep key
                    if (c.lua_type(L, -1) != c.LUA_TNUMBER or c.lua_isinteger(L, -1) == 0) {
                        c.lua_pop(L, 1); // pop key
                        break :blk false;
                    }
                    count += 1;
                }
                // Check length matches count
                const tbl_len = c.lua_rawlen(L, abs_idx);
                break :blk (count > 0 and tbl_len == @as(usize, @intCast(count)));
            };

            if (is_array) {
                try writer.writeByte('[');
                const len = c.lua_rawlen(L, abs_idx);
                for (1..len + 1) |i| {
                    if (i > 1) try writer.writeByte(',');
                    _ = c.lua_rawgeti(L, abs_idx, @intCast(i));
                    try luaToJsonWriter(L, -1, writer, depth + 1);
                    c.lua_pop(L, 1);
                }
                try writer.writeByte(']');
            } else {
                try writer.writeByte('{');
                var first = true;
                c.lua_pushnil(L);
                while (c.lua_next(L, abs_idx) != 0) {
                    // key at -2, value at -1
                    if (c.lua_type(L, -2) != c.LUA_TSTRING) {
                        c.lua_pop(L, 2);
                        return error.NonStringKey;
                    }
                    if (!first) try writer.writeByte(',');
                    first = false;
                    var klen: usize = 0;
                    const kptr = c.lua_tolstring(L, -2, &klen);
                    try std.json.Stringify.encodeJsonString(kptr[0..klen], .{}, writer);
                    try writer.writeByte(':');
                    try luaToJsonWriter(L, -1, writer, depth + 1);
                    c.lua_pop(L, 1); // pop value, keep key
                }
                try writer.writeByte('}');
            }
        },
        else => {
            try writer.writeAll("null");
        },
    }
}

/// Convert a Lua `args` table into a JSON schema string.
/// Input: `{ url = { type = "string", description = "...", required = true }, ... }`
/// Output: `{"type":"object","properties":{...},"required":[...]}`
fn argsTableToJsonSchema(L: *c.lua_State, args_idx: c_int, buf: []u8) ![]const u8 {
    var stream = std.Io.Writer.fixed(buf);
    const w = &stream;
    const abs = if (args_idx < 0) c.lua_gettop(L) + args_idx + 1 else args_idx;

    try w.writeAll("{\"type\":\"object\",\"properties\":{");

    var required_names: [64]struct { buf: [128]u8 = undefined, len: usize = 0 } = @splat(.{});
    var required_count: usize = 0;
    var first = true;

    c.lua_pushnil(L);
    while (c.lua_next(L, abs) != 0) {
        // key at -2 (arg name), value at -1 (arg def table)
        if (c.lua_type(L, -2) != c.LUA_TSTRING) {
            c.lua_pop(L, 1);
            continue;
        }
        var klen: usize = 0;
        const kptr = c.lua_tolstring(L, -2, &klen);

        if (!first) try w.writeByte(',');
        first = false;

        try std.json.Stringify.encodeJsonString(kptr[0..klen], .{}, w);
        try w.writeByte(':');

        if (c.lua_type(L, -1) == c.LUA_TTABLE) {
            try w.writeByte('{');
            var inner_first = true;

            // "type"
            _ = c.lua_getfield(L, -1, "type");
            if (c.lua_type(L, -1) == c.LUA_TSTRING) {
                var tlen: usize = 0;
                const tptr = c.lua_tolstring(L, -1, &tlen);
                try w.writeAll("\"type\":");
                try std.json.Stringify.encodeJsonString(tptr[0..tlen], .{}, w);
                inner_first = false;
            }
            c.lua_pop(L, 1);

            // "description"
            _ = c.lua_getfield(L, -1, "description");
            if (c.lua_type(L, -1) == c.LUA_TSTRING) {
                var dlen: usize = 0;
                const dptr = c.lua_tolstring(L, -1, &dlen);
                if (!inner_first) try w.writeByte(',');
                try w.writeAll("\"description\":");
                try std.json.Stringify.encodeJsonString(dptr[0..dlen], .{}, w);
            }
            c.lua_pop(L, 1);

            // "required" → collect for top-level array
            _ = c.lua_getfield(L, -1, "required");
            if (c.lua_toboolean(L, -1) != 0 and required_count < required_names.len) {
                @memcpy(required_names[required_count].buf[0..klen], kptr[0..klen]);
                required_names[required_count].len = klen;
                required_count += 1;
            }
            c.lua_pop(L, 1);

            try w.writeByte('}');
        } else {
            try w.writeAll("{}");
        }

        c.lua_pop(L, 1); // pop value, keep key
    }

    try w.writeAll("}");

    if (required_count > 0) {
        try w.writeAll(",\"required\":[");
        for (0..required_count) |i| {
            if (i > 0) try w.writeByte(',');
            try std.json.Stringify.encodeJsonString(required_names[i].buf[0..required_names[i].len], .{}, w);
        }
        try w.writeByte(']');
    }

    try w.writeByte('}');
    return buf[0..stream.end];
}

/// Parse JSON string using the Lua arena and push corresponding Lua value.
fn pushJsonValue(alloc: Allocator, L: *c.lua_State, json: []const u8) !void {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{});
    pushJsonValueRecursive(L, parsed);
}

fn pushJsonValueRecursive(L: *c.lua_State, val: std.json.Value) void {
    switch (val) {
        .null => c.lua_pushnil(L),
        .bool => |b| c.lua_pushboolean(L, @intFromBool(b)),
        .integer => |n| c.lua_pushinteger(L, @intCast(n)),
        .float => |n| c.lua_pushnumber(L, @floatCast(n)),
        .string => |s| _ = c.lua_pushlstring(L, s.ptr, s.len),
        .array => |arr| {
            c.lua_createtable(L, @intCast(arr.items.len), 0);
            for (arr.items, 1..) |item, i| {
                pushJsonValueRecursive(L, item);
                c.lua_rawseti(L, -2, @intCast(i));
            }
        },
        .object => |obj| {
            c.lua_createtable(L, 0, @intCast(obj.count()));
            var it = obj.iterator();
            while (it.next()) |kv| {
                _ = c.lua_pushlstring(L, kv.key_ptr.*.ptr, kv.key_ptr.*.len);
                pushJsonValueRecursive(L, kv.value_ptr.*);
                c.lua_settable(L, -3);
            }
        },
        .number_string => |s| _ = c.lua_pushlstring(L, s.ptr, s.len),
    }
}

test "tool VMs resolve their owner and isolate globals" {
    var vm1 = try LuaVm.initTool(std.testing.allocator);
    defer vm1.deinit();
    vm1.installOwner();

    var vm2 = try LuaVm.initTool(std.testing.allocator);
    defer vm2.deinit();
    vm2.installOwner();

    try std.testing.expect(fromState(vm1.L) == vm1);
    try std.testing.expect(fromState(vm2.L) == vm2);
    try std.testing.expectEqual(true, try isToolVm(vm1.L));
    try std.testing.expectEqual(true, try isToolVm(vm2.L));

    c.lua_pushinteger(vm1.L, 42);
    c.lua_setglobal(vm1.L, "tool_shared_global");

    _ = c.lua_getglobal(vm2.L, "tool_shared_global");
    try std.testing.expectEqual(c.LUA_TNIL, c.lua_type(vm2.L, -1));
    c.lua_pop(vm2.L, 1);
}

fn readGlobalString(vm: *LuaVm, name: [*:0]const u8) ![]const u8 {
    _ = c.lua_getglobal(vm.L, name);
    defer c.lua_pop(vm.L, 1);
    var len: usize = 0;
    const ptr = c.lua_tolstring(vm.L, -1, &len) orelse return error.NotAString;
    return try std.testing.allocator.dupe(u8, ptr[0..len]);
}

test "spawn on_complete callback runs once with agent id and status" {
    var app_state: r.app.App = undefined;
    app_state.io = std.testing.io;
    app_state.gpa = std.testing.allocator;
    var registry = r.agent_registry.Registry.init(std.testing.allocator, std.testing.io);
    defer registry.deinit();
    app_state.registry = &registry;
    app_state.cmd_queue = try r.cmd.CommandQueue.init(std.testing.allocator);
    defer app_state.cmd_queue.deinit();

    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    app_state.lua_vm = vm;
    vm.setApp(&app_state);

    vm.exec(
        \\cb_id = 0
        \\cb_status = 0
        \\spawned = blitz.agent.spawn({
        \\    prompt = "work",
        \\    on_complete = function(id, status)
        \\        cb_id = id
        \\        cb_status = status
        \\    end,
        \\})
    ) catch |e| {
        if (!@import("builtin").is_test) return e;
        std.debug.print("lua error: {s}\n", .{vm.getLastError()});
        return e;
    };
    _ = c.lua_getglobal(vm.L, "spawned");
    const packed_id: u32 = @intCast(c.lua_tointegerx(vm.L, -1, null));
    c.lua_pop(vm.L, 1);
    try std.testing.expectEqual(@as(usize, 1), vm.spawn_callbacks.count());
    try std.testing.expect(vm.spawn_callbacks.get(packed_id) != null);

    try std.testing.expectError(error.LuaExecFailed, vm.exec(
        \\blitz.agent.spawn({ prompt = "work", on_complete = "not a function" })
    ));

    vm.invokeSpawnCallback(std.testing.io, packed_id, AWAIT_COMPLETE);
    _ = c.lua_getglobal(vm.L, "cb_id");
    try std.testing.expectEqual(packed_id, @as(u32, @intCast(c.lua_tointegerx(vm.L, -1, null))));
    c.lua_pop(vm.L, 1);
    _ = c.lua_getglobal(vm.L, "cb_status");
    try std.testing.expectEqual(AWAIT_COMPLETE, c.lua_tointegerx(vm.L, -1, null));
    c.lua_pop(vm.L, 1);
    try std.testing.expectEqual(@as(usize, 0), vm.spawn_callbacks.count());

    vm.invokeSpawnCallback(std.testing.io, packed_id, AWAIT_FAILED);
    _ = c.lua_getglobal(vm.L, "cb_status");
    try std.testing.expectEqual(AWAIT_COMPLETE, c.lua_tointegerx(vm.L, -1, null));
    c.lua_pop(vm.L, 1);

    try vm.exec(
        \\quiet = blitz.agent.spawn({ prompt = "quiet", background = true })
    );
    _ = c.lua_getglobal(vm.L, "quiet");
    const quiet_id: u32 = @intCast(c.lua_tointegerx(vm.L, -1, null));
    c.lua_pop(vm.L, 1);
    const queued = app_state.cmd_queue._data.items[1].spawn_agent;
    try std.testing.expectEqual(quiet_id, queued.agent_id.pack());
    try std.testing.expect(queued.background);
    try std.testing.expect(queued.parent_id == null);
    try std.testing.expect(!queued.clean);

    try vm.exec(
        \\pure = blitz.agent.spawn({ prompt = "pure", clean = true })
    );
    const queued_clean = app_state.cmd_queue._data.items[2].spawn_agent;
    try std.testing.expect(queued_clean.clean);
}

test "hook listeners run sandboxed by registration order" {
    var app_state = permissionTestApp();
    app_state.event_bus = .{};
    defer app_state.event_bus.clear(std.testing.io);

    const vm = try LuaVm.initTool(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);

    try vm.exec(
        \\hook_log = ""
        \\blitz.hooks.agent_failed(function(ev)
        \\    hook_log = hook_log .. ev.err .. ":" .. ev.id
        \\end)
        \\blitz.hooks.agent_failed(function(ev)
        \\    hook_log = hook_log .. "|"
        \\end)
        \\blitz.hooks.session_reset(function()
        \\    hook_log = hook_log .. "R"
        \\end)
    );

    try std.testing.expectEqual(@as(usize, 3), vm.hook_entries.items.len);
    try std.testing.expectEqual(r.events.AppEventTag.agent_failed, vm.hook_entries.items[1].tag);

    const failed_id = r.AgentId{ .index = 2, .generation = 7 };
    vm.invokeEventHooks(.{ .agent_failed = .{ .id = failed_id, .err = "ProviderError" } });
    vm.invokeEventHooks(.session_reset);

    const log_text = try readGlobalString(vm, "hook_log");
    defer std.testing.allocator.free(log_text);
    var expected_buf: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buf, "ProviderError:{d}|R", .{failed_id.pack()});
    try std.testing.expectEqualStrings(expected, log_text);

    const main_vm = try LuaVm.init(std.testing.allocator);
    defer main_vm.deinit();
    main_vm.setApp(&app_state);
    try main_vm.exec(
        \\blitz.hooks.agent_failed(function() end)
        \\blitz.hooks.agent_complete(function() end)
    );
    try std.testing.expect(app_state.event_bus.active.contains(.agent_failed));
    try std.testing.expect(app_state.event_bus.active.contains(.agent_complete));
    try std.testing.expect(!app_state.event_bus.active.contains(.session_reset));
}

test "add_agent in a tool vm returns the registered handle by name" {
    var app_state = permissionTestApp();
    const factory = try r.ContextFactory.init(std.testing.allocator, std.testing.io, "/tmp", "/tmp");
    defer factory.deinit();
    app_state.context_factory = factory;

    const main_vm = try LuaVm.init(std.testing.allocator);
    defer main_vm.deinit();
    main_vm.setApp(&app_state);
    try main_vm.exec(
        \\handle = blitz.add_agent({
        \\    name = "compressor",
        \\    description = "d",
        \\    prompt = "p",
        \\    tools = { "read" },
        \\})
    );
    _ = c.lua_getglobal(main_vm.L, "handle");
    const handle = c.lua_tointegerx(main_vm.L, -1, null);
    c.lua_pop(main_vm.L, 1);

    const tool_vm = try LuaVm.initTool(std.testing.allocator);
    defer tool_vm.deinit();
    tool_vm.setApp(&app_state);
    const code = try std.fmt.allocPrint(std.testing.allocator,
        \\local function reg(name)
        \\    return blitz.add_agent({{ name = name, description = "d", prompt = "p", tools = {{ "read" }} }})
        \\end
        \\assert(reg("compressor") == {d}, "sandbox handle mismatch")
        \\assert(reg("nope") == 0)
    , .{handle});
    defer std.testing.allocator.free(code);
    try tool_vm.exec(code);
}

test "toolsets flatten into agent tool lists and keep one tool per exposed name" {
    var app_state = permissionTestApp();
    const factory = try r.ContextFactory.init(std.testing.allocator, std.testing.io, "/tmp", "/tmp");
    defer factory.deinit();
    app_state.context_factory = factory;

    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);
    try vm.exec(
        \\blitz.set_agent_tools(blitz.AGENT_GENERAL, {
        \\    { blitz.toolsets.BASH_BACKGROUND },
        \\    blitz.tools.READ,
        \\    blitz.tools.BASH,
        \\})
    );

    var set: r.ContextFactory.ToolSet = .{};
    try factory.build_toolset(.general, &set);
    const tools = set.slice();
    try std.testing.expectEqual(@as(usize, 5), tools.len);
    try std.testing.expectEqualStrings("bash", tools[0].def.name);
    try std.testing.expect(tools[0].func == tl.bash.BashBgTool.func);
    try std.testing.expectEqualStrings("read_job", tools[1].def.name);
    try std.testing.expectEqualStrings("kill_job", tools[2].def.name);
    try std.testing.expectEqualStrings("write_job", tools[3].def.name);
    try std.testing.expectEqualStrings("read", tools[4].def.name);

    var prompt_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer prompt_arena.deinit();
    const prompt = try factory.build_system_prompt(prompt_arena.allocator(), .general, false);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, prompt, "- bash: "));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, prompt, tl.bash.BashTool.def.prompt_guidelines.?));

    try vm.exec(
        \\assert(blitz.has_tool(blitz.AGENT_GENERAL, "bash_bg"))
        \\assert(blitz.has_tool(blitz.AGENT_GENERAL, "bash"))
        \\assert(not pcall(blitz.set_agent_tools, blitz.AGENT_GENERAL, { 1 }))
    );
}

test "skill filters combine lua config and skill metadata" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const files = [_]struct { []const u8, []const u8 }{
        .{ "research.md", "---\nname: research\ndescription: r\n---\nbody\n" },
        .{ "deploy.md", "---\nname: deploy\ndescription: d\n---\nbody\n" },
        .{ "lua.md", "---\nname: lua\ndescription: l\nmetadata:\n  blitzdenk.main-agent-only: \"true\" # main\n---\nbody\n" },
        .{ "review.md", "---\nname: review\ndescription: v\nmetadata: { blitzdenk.deny-agents: [\"researcher\", other] }\n---\nbody\n" },
    };
    for (files) |f| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = f[0], .data = f[1] });

    var app_state = permissionTestApp();
    const factory = try r.ContextFactory.init(std.testing.allocator, std.testing.io, "/tmp", "/tmp");
    defer factory.deinit();
    app_state.context_factory = factory;
    factory.skills.scan(std.testing.allocator, std.testing.io, tmp.dir, "", &.{});

    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);
    try vm.exec(
        \\blitz.add_agent({ name = "researcher", description = "d", prompt = "p", tools = {},
        \\    skills = { only = { "Research", "deploy" }, except = { "deploy" } } })
        \\blitz.set_agent_skills(blitz.AGENT_GENERAL, false)
        \\assert(not pcall(blitz.add_agent, { name = "a", description = "d", prompt = "p", tools = {}, skills = { "research" } }))
        \\assert(not pcall(blitz.add_agent, { name = "b", description = "d", prompt = "p", tools = {}, skills = { onyl = { "research" } } }))
        \\assert(not pcall(blitz.set_agent_skills, blitz.AGENT_GENERAL, "research"))
    );
    try std.testing.expect(factory.findAgentType("a") == null);
    try std.testing.expect(factory.findAgentType("b") == null);

    const skills = r.skills;
    const reg = &factory.skills;
    const general = factory.agentTypeAt(0).?;
    const researcher = factory.agentTypeAt(@backingInt(factory.findAgentType("researcher").?)).?;
    const research = reg.find("research").?;
    const deploy = reg.find("deploy").?;
    const lua_skill = reg.find("lua").?;
    const review = reg.find("review").?;

    try std.testing.expect(!skills.visibleTo(research, "general", true, general.skills));
    try std.testing.expect(skills.visibleTo(research, "researcher", false, researcher.skills));
    try std.testing.expect(!skills.visibleTo(deploy, "researcher", false, researcher.skills));
    try std.testing.expect(!skills.visibleTo(lua_skill, "researcher", true, researcher.skills));
    try std.testing.expect(!skills.visibleTo(lua_skill, "x", false, .{}));
    try std.testing.expect(skills.visibleTo(lua_skill, "x", true, .{}));
    try std.testing.expect(!skills.visibleTo(review, "researcher", true, .{}));
    try std.testing.expect(!skills.visibleTo(review, "other", true, .{}));
    try std.testing.expect(skills.visibleTo(review, "general", true, .{}));
}

test "state values round-trip through the Lua stack" {
    const L = c.luaL_newstate() orelse return error.LuaInitFailed;
    defer c.lua_close(L);

    c.lua_createtable(L, 3, 2);
    c.lua_pushinteger(L, 1);
    c.lua_rawseti(L, -2, 1);
    c.lua_pushinteger(L, 2);
    c.lua_rawseti(L, -2, 2);
    c.lua_pushnumber(L, 3.5);
    c.lua_rawseti(L, -2, 3);
    c.lua_pushboolean(L, 1);
    c.lua_setfield(L, -2, "flag");
    _ = c.lua_pushliteral(L, "hi");
    c.lua_setfield(L, -2, "name");

    const value = try stateValueFromLua(std.testing.allocator, L, -1, 1);
    defer lua_state.freeValue(std.testing.allocator, value);

    try std.testing.expectEqual(@as(usize, 3), value.table.array.items.len);
    try std.testing.expectEqual(@as(i64, 1), value.table.array.items[0].integer);
    try std.testing.expectEqual(@as(i64, 2), value.table.array.items[1].integer);
    try std.testing.expectEqual(@as(f64, 3.5), value.table.array.items[2].number);
    try std.testing.expect(value.table.map.get("flag").?.boolean);
    try std.testing.expectEqualStrings("hi", value.table.map.get("name").?.string);

    c.lua_pop(L, 1);
    pushStateValue(L, value);
    const round = try stateValueFromLua(std.testing.allocator, L, -1, 1);
    defer lua_state.freeValue(std.testing.allocator, round);
    try std.testing.expectEqual(@as(i64, 1), round.table.array.items[0].integer);
    try std.testing.expectEqual(@as(f64, 3.5), round.table.array.items[2].number);
    try std.testing.expectEqualStrings("hi", round.table.map.get("name").?.string);
}

fn permissionTestApp() r.app.App {
    var app_state: r.app.App = undefined;
    app_state.io = std.testing.io;
    app_state.gpa = std.testing.allocator;
    app_state.config = .{};
    app_state.main_agent_id = null;
    return app_state;
}

test "get_session_id and export_transcript round-trip the live journal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store: r.session_store.Store = .{ .io = std.testing.io, .gpa = std.testing.allocator, .base = .{ .handle = tmp.dir.handle } };
    defer store.deinit();
    try store.create("/project");
    var app_state = permissionTestApp();
    app_state.session_store = &store;
    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);

    try vm.exec("before = blitz.get_session_id() == nil");
    _ = c.lua_getglobal(vm.L, "before");
    try std.testing.expect(c.lua_toboolean(vm.L, -1) != 0);
    c.lua_pop(vm.L, 1);

    try store.enqueue(.{ .kind = .agent, .agentID = 1, .name = "main", .type_idx = 0, .depth = 0, .cwd = "/project", .background = false, .clean = false, .task_description = "" });
    try store.publish(1, .append, &.{r.sdk.UserMessage("hello")});
    try store.flush();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out_path = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/out.json", .{tmp.sub_path});
    try vm.exec(try std.fmt.allocPrint(arena.allocator(),
        \\sid = blitz.get_session_id()
        \\blitz.export_transcript(sid:sub(1, 10), "{s}")
    , .{out_path}));
    const sid = try readGlobalString(vm, "sid");
    defer std.testing.allocator.free(sid);
    try std.testing.expectEqual(r.session_store.ID_LEN, sid.len);

    const document = try tmp.dir.readFileAlloc(std.testing.io, "out.json", arena.allocator(), .limited(1 << 20));
    try std.testing.expect(std.mem.endsWith(u8, document, "\n"));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), document, .{});
    try std.testing.expectEqualStrings(sid, parsed.object.get("session").?.object.get("id").?.string);
    const message = parsed.object.get("agents").?.array.items[0].object.get("messages").?.array.items[0];
    try std.testing.expectEqualStrings("hello", message.object.get("parts").?.array.items[0].object.get("text").?.string);

    try std.testing.expectError(error.LuaExecFailed, vm.exec("blitz.export_transcript('nope', 'x.json')"));
}

test "permission hook approve deny and nil fallback" {
    var app_state = permissionTestApp();
    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);

    try vm.exec(
        \\blitz.hooks.approve(function(p)
        \\  if p.kind == "diff" then return { approved = true } end
        \\  if p.tool == "bash" then return { approved = false, msg = "no shell for you" } end
        \\  return nil
        \\end)
    );

    var diff_req = r.permissions.Request{
        .agent_id = .{ .index = 1, .generation = 2 },
        .call_id = "call_9",
        .tool_name = "write",
        .payload = .{ .diff = .{ .path = "a.txt", .before = null, .after = "x" } },
    };
    try std.testing.expectEqual(r.permissions.State.approved, vm.permissionHookDecision(&diff_req).?);

    var call_req = r.permissions.Request{
        .agent_id = .{ .index = 1, .generation = 2 },
        .tool_name = "bash",
        .payload = .{ .call = .{ .description = "run" } },
    };
    const denied = vm.permissionHookDecision(&call_req).?;
    try std.testing.expectEqualStrings("no shell for you", denied.message);

    var other_req = r.permissions.Request{
        .agent_id = .{ .index = 1, .generation = 2 },
        .tool_name = "grep",
        .payload = .{ .call = .{ .description = "search" } },
    };
    try std.testing.expect(vm.permissionHookDecision(&other_req) == null);
}

test "permission hook answers ask batches per question" {
    var app_state = permissionTestApp();
    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);

    try vm.exec(
        \\blitz.hooks.approve(function(p)
        \\  if p.kind ~= "ask" then return nil end
        \\  assert(p.questions[1].options[1] == "OAuth (recommended)")
        \\  if p.tool == "recommend" then return { approved = true } end
        \\  if p.tool == "pick" then return { approved = true, answers = { { { index = 2 } }, nil } } end
        \\  if p.tool == "message" then return { approved = true, answers = { { { text = "custom" } } } } end
        \\  if p.tool == "deny" then return { approved = false } end
        \\  if p.tool == "empty" then return { approved = true, answers = { { {} } } } end
        \\  if p.tool == "two" then return { approved = true, answers = { { { index = 1 }, { index = 2 } } } } end
        \\  if p.tool == "multi_text" then return { approved = true, answers = { nil, { { text = "x" } } } } end
        \\end)
    );

    const questions = [_]r.permissions.Question{
        .{ .header = "Auth", .question = "Which method?", .options = &.{ .{ .label = "OAuth (recommended)" }, .{ .label = "API key" } } },
        .{
            .header = "Regions",
            .question = "Which regions?",
            .options = &.{ .{ .label = "eu (recommended)" }, .{ .label = "us (recommended)" }, .{ .label = "apac" } },
            .multi_select = true,
        },
    };
    const decide = struct {
        fn run(v: *LuaVm, tool: []const u8, qs: []const r.permissions.Question) r.permissions.State {
            var req = r.permissions.Request{
                .agent_id = .{ .index = 0, .generation = 0 },
                .tool_name = tool,
                .payload = .{ .ask = .{ .questions = qs } },
            };
            return v.permissionHookDecision(&req).?;
        }
    }.run;

    const recommended = decide(vm, "recommend", &questions).answers;
    try std.testing.expectEqual(@as(u8, 2), recommended.len);
    try std.testing.expectEqual(@as(u8, 0b01), recommended.items[0].mask);
    try std.testing.expectEqual(@as(u8, 0b011), recommended.items[1].mask);

    // The nil entry falls back to the recommendation of question two.
    const explicit = decide(vm, "pick", &questions).answers;
    try std.testing.expectEqual(@as(u8, 0b10), explicit.items[0].mask);
    try std.testing.expectEqual(@as(u8, 0b011), explicit.items[1].mask);

    const message = decide(vm, "message", &questions).answers;
    defer message.deinit();
    try std.testing.expectEqualStrings("custom", message.items[0].message);

    try std.testing.expectEqual(r.permissions.State.denied, decide(vm, "deny", &questions));
    // Answers that do not fit their question deny the whole batch.
    try std.testing.expectEqual(r.permissions.State.denied, decide(vm, "empty", &questions));
    try std.testing.expectEqual(r.permissions.State.denied, decide(vm, "two", &questions));
    try std.testing.expectEqual(r.permissions.State.denied, decide(vm, "multi_text", &questions));
}

fn selectionTestApp() r.app.App {
    var app_state = permissionTestApp();
    app_state.selection_queue = .{ .value = .empty };
    app_state.dirty = false;
    return app_state;
}

fn popSelection(app_state: *r.app.App) ?*r.selection.Selection {
    const g = app_state.selection_queue.lock(app_state.io);
    defer g.unlock();
    return g.ptr.pop();
}

test "cmd.select takes string options and reports picks to the callback" {
    var app_state = selectionTestApp();
    defer app_state.selection_queue.value.deinit(std.testing.allocator);
    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);

    try vm.exec(
        \\blitz.cmd.select({ questions = {
        \\  { header = "Effort", question = "Which?", options = { "low", "high" }, allow_message = false },
        \\  { header = "Regions", question = "Where?", options = { "eu", "us", "apac" }, multi_select = true },
        \\} }, function(answers)
        \\  local a, b = answers[1], answers[2]
        \\  picked = a[1].text .. "/" .. a[1].index .. "/" .. b[1].text .. "," .. b[2].text
        \\end)
    );
    const sel = popSelection(&app_state).?;
    const s = &sel.session;
    try std.testing.expectEqualStrings("high", s.questions[0].options[1].label);
    try std.testing.expect(!s.questions[0].allow_message);
    try std.testing.expect(s.questions[1].multi_select);

    // No message row on the closed question: the cursor stops on "high".
    s.moveCursor(5);
    try std.testing.expectEqual(r.ask_session.Outcome.advance, s.enter());
    _ = s.enter();
    s.moveCursor(2);
    _ = s.enter();
    s.moveCursor(1);
    try std.testing.expectEqual(r.ask_session.Outcome.submitted, s.enter());

    vm.invokeSelection(std.testing.io, sel.func_ref, s.questions, s.takeAnswers());
    sel.destroy();
    try vm.exec("assert(picked == 'high/2/eu,apac', picked)");
}

test "cmd.select names the failing rule" {
    var app_state = selectionTestApp();
    defer app_state.selection_queue.value.deinit(std.testing.allocator);
    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);

    try std.testing.expectError(error.LuaExecFailed, vm.exec(
        \\blitz.cmd.select({ questions = { { header = "h", question = "q?", options = {} } } }, function() end)
    ));
    try std.testing.expect(std.mem.indexOf(u8, vm.getLastError(), "cmd.select: question 1: each question needs at least one option") != null);

    try std.testing.expectError(error.LuaExecFailed, vm.exec(
        \\blitz.cmd.select({ questions = { { question = "q?", options = { "a" } } } }, function() end)
    ));
    try std.testing.expect(std.mem.indexOf(u8, vm.getLastError(), "cmd.select: header is not a string") != null);
    try std.testing.expect(popSelection(&app_state) == null);
}

test "permission hook error fails closed" {
    var app_state = permissionTestApp();
    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);

    try vm.exec("blitz.hooks.approve(function(p) error('boom') end)");

    var req = r.permissions.Request{
        .agent_id = .{ .index = 0, .generation = 0 },
        .tool_name = "bash",
        .payload = .{ .call = .{ .description = "run" } },
    };
    const decision = vm.permissionHookDecision(&req).?;
    try std.testing.expect(decision == .message);
    try std.testing.expect(std.mem.indexOf(u8, decision.message, "boom") != null);
}

test "inject hooks survive a lua reload without stale arena storage" {
    var app_state = permissionTestApp();
    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);
    app_state.lua_inject_hooks_enabled.store(true, .release);

    try vm.exec("blitz.hooks.inject({ func = function() return 'stale' end })");
    try std.testing.expectEqual(@as(usize, 1), vm.inject_hooks.items.len);

    try vm.reset();
    try std.testing.expectEqual(@as(usize, 0), vm.inject_hooks.capacity);

    try vm.exec("blitz.hooks.inject({ func = function() return 'fresh' end })");

    const id = r.AgentId{ .index = 0, .generation = 0 };
    var w = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer w.deinit();
    var digests: r.inject.LuaHookDigests = .{};
    defer digests.map.deinit(std.testing.allocator);
    vm.emitInjectHooks(&w.writer, id, 0, null, &digests, std.testing.allocator);
    try std.testing.expectEqualStrings("fresh", w.writer.buffered());
}

test "config require resolves modules from a canonical directory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config_path_probe.lua", .data = "return 42" });
    try tmp.dir.writeFile(io, .{ .sub_path = "blitz.lua", .data = "assert(require('config_path_probe') == 42)" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    const path = try std.fs.path.join(alloc, &.{ dir, "blitz.lua" });
    defer alloc.free(path);
    var a: r.app.App = undefined;
    a.io = io;
    a.cwd = dir;
    a.lua_config_dir = dir;
    a.lua_config_abs = path;
    const vm = try LuaVm.init(alloc);
    defer vm.deinit();
    try loadToolConfig(vm, &a);
}

fn pluginTestApp(io: std.Io, config_dir: []const u8, config_abs: []const u8) r.app.App {
    var app_state = permissionTestApp();
    app_state.plugins = .init(std.testing.allocator, io);
    app_state.notifications = .{};
    app_state.cwd = config_dir;
    app_state.lua_config_dir = config_dir;
    app_state.lua_config_abs = config_abs;
    return app_state;
}

test "plugins declare only; require loads them and sandbox VMs follow the main snapshot" {
    std.testing.log_level = .err;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cfg");
    try tmp.dir.createDirPath(io, "plug/lua/plug");
    try tmp.dir.createDirPath(io, "broken/lua/broken");
    try tmp.dir.createDirPath(io, "nomodule");
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg/blitz.lua", .data =
        \\RETURNS = select("#", blitz.plugin("plug", { path = "../plug" }))
        \\BEFORE = LOADS
        \\blitz.plugin("broken", { path = "../broken" })
        \\blitz.plugin("missing", { path = "../missing" })
        \\blitz.plugin("nomodule", { path = "../nomodule" })
        \\OK, PLUG = pcall(require, "plug")
        \\if OK then PLUG.setup({ prefix = "p" }) end
        \\B_OK, B_ERR = pcall(require, "broken")
        \\M_OK, M_ERR = pcall(require, "missing")
        \\X_OK, X_ERR = pcall(require, "nomodule")
        \\H = blitz.plugins.get("plug")
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "plug/lua/plug/init.lua", .data =
        \\LOADS = (LOADS or 0) + 1
        \\local M = { util = require("plug.util"), tools = {} }
        \\function M.setup(opts)
        \\  M.tools.main = blitz.register_tool({ name = opts.prefix .. "_tool", description = "d", func = function() return { msg = "x" } end })
        \\end
        \\return M
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "plug/lua/plug/util.lua", .data = "return { x = 3 }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken/lua/broken/init.lua", .data = "error('boom')" });
    const cfg = try tmp.dir.realPathFileAlloc(io, "cfg", arena);
    const cfg_abs = try std.fs.path.join(arena, &.{ cfg, "blitz.lua" });

    var app_state = pluginTestApp(io, cfg, cfg_abs);
    defer app_state.plugins.deinit();
    defer app_state.notifications.deinit(std.testing.allocator);

    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);
    app_state.lua_vm = vm;
    app_state.plugins.begin(.startup);
    vm.plugin_scope = .global;
    try vm.load(cfg_abs);
    app_state.plugins.finish(true);

    try vm.exec(
        \\assert(RETURNS == 0 and BEFORE == nil, "declaring runs no plugin code")
        \\assert(OK, tostring(PLUG))
        \\assert(LOADS == 1 and require("plug") == PLUG and LOADS == 1)
        \\assert(PLUG.tools.main == "p_tool" and PLUG.util.x == 3)
        \\assert(not pcall(require, "plug.missing"))
        \\assert(H.available and H.name == "plug" and H.path ~= nil and H.source == nil and H.commit == nil)
        \\assert(not pcall(function() H.name = "x" end))
        \\local seen = 0
        \\for k in pairs(H) do seen = seen + 1 end
        \\assert(seen >= 4, "pairs over handle")
        \\assert(blitz.plugins.get("PLUG") == H and blitz.plugins.get("nope") == nil)
        \\assert(#blitz.plugins.list() == 4)
        \\assert(not B_OK and B_ERR:find("boom") and blitz.plugins.get("broken").available, B_ERR)
        \\assert(not M_OK and M_ERR:find("plugin 'missing' is not available", 1, true) and M_ERR:find("not found"), M_ERR)
        \\assert(not blitz.plugins.get("missing").available)
        \\assert(not X_OK and X_ERR:find("no lua/nomodule/init.lua"), X_ERR)
        \\local function fails(name, spec, needle)
        \\  local ok, err = pcall(blitz.plugin, name, spec)
        \\  assert(not ok and err:find(needle, 1, true), tostring(err))
        \\end
        \\fails("Plug", { path = "../plug" }, "duplicate plugin name")
        \\fails("bad.name", { path = "../plug" }, "invalid name")
        \\fails("x", { path = "../plug", tag = "x" }, "unknown field 'tag'")
        \\fails("x", { path = "../plug", opts = {} }, "unknown field 'opts'")
        \\fails("x", { url = "owner/repo" }, "not a full git URL")
        \\fails("x", { path = "../plug", url = "https://x/y.git" }, "exactly one of url or path")
        \\fails("x", { path = "../plug", ref = "v1" }, "ref requires url")
        \\fails({ path = "../plug" }, nil, "string expected")
    );
    try std.testing.expect(findEntry(vm, "p_tool") != null);
    try std.testing.expect(app_state.plugins.find("plug").?.loaded);
    try std.testing.expect(!app_state.plugins.find("missing").?.loaded);

    vm.plugin_scope = .project;
    try std.testing.expectError(error.LuaExecFailed, vm.exec("blitz.plugin('y', { url = 'https://x/y.git' })"));
    try std.testing.expect(std.mem.indexOf(u8, vm.getLastError(), "not allowed in the project") != null);

    // The sandbox replays the config and resolves only what the main VM made available.
    {
        const tool_vm = try LuaVm.initTool(std.testing.allocator);
        defer tool_vm.deinit();
        tool_vm.setApp(&app_state);
        try loadToolConfig(tool_vm, &app_state);
        try tool_vm.exec(
            \\assert(OK and LOADS == 1 and PLUG.tools.main == "p_tool")
            \\assert(not B_OK and B_ERR:find("boom"))
        );
        try std.testing.expect(findEntry(tool_vm, "p_tool") != null);
    }

    // A plugin the main VM rejected never resolves in a sandbox.
    app_state.plugins.begin(.startup);
    app_state.plugins.record(.{ .name = "plug", .dir = "/nowhere", .err = "rejected" });
    app_state.plugins.finish(false);
    {
        const tool_vm = try LuaVm.initTool(std.testing.allocator);
        defer tool_vm.deinit();
        tool_vm.setApp(&app_state);
        try loadToolConfig(tool_vm, &app_state);
        try tool_vm.exec("assert(not OK and PLUG:find('rejected') and LOADS == nil and not H.available)");
        try std.testing.expect(findEntry(tool_vm, "p_tool") == null);
        try tool_vm.exec("assert(not M_OK and M_ERR:find('not loaded in main VM'))");
    }

    app_state.plugins.disabled = true;
    try vm.reset();
    vm.plugin_scope = .global;
    try vm.load(cfg_abs);
    try vm.exec("assert(not OK and PLUG:find('plugins disabled') and not H.available and LOADS == nil)");

    // Collect mode never runs plugin code; require yields an inert stub.
    app_state.plugins.disabled = false;
    app_state.plugins.collect = true;
    try vm.reset();
    vm.stubBlitzApi();
    vm.plugin_scope = .global;
    try vm.load(cfg_abs);
    try vm.exec(
        \\blitz.add_tool(blitz.AGENT_GENERAL, PLUG.tools.main)
        \\blitz.set_agent_model(PLUG.agent, 3)
        \\assert(blitz.plugins.get("plug") ~= nil)
    );
    try vm.exec(
        \\assert(OK and LOADS == nil and tostring(PLUG) == "<plugin stub>")
        \\local deep = PLUG.tools.main.x("y") .. "z"
        \\assert(tostring(deep) == "<plugin stub>")
        \\for _ in ipairs(PLUG.tools) do error("stub iterates") end
        \\assert(tostring(require("plug.util")) == "<plugin stub>")
        \\assert(tostring(require("other-module")) == "<plugin stub>")
    );
    try std.testing.expect(findEntry(vm, "p_tool") == null);
    try std.testing.expectEqual(@as(usize, 4), app_state.plugins.collected.items.len);
}

test "later registrations of tools, commands, and binds replace earlier ones" {
    var app_state = permissionTestApp();
    const vm = try LuaVm.init(std.testing.allocator);
    defer vm.deinit();
    vm.setApp(&app_state);
    app_state.lua_vm = vm;
    std.testing.log_level = .err;
    try vm.exec(
        \\blitz.register_tool({ name = "t", description = "first", func = function() return {} end })
        \\blitz.register_tool({ name = "t", description = "second", func = function() return {} end })
        \\blitz.add_command("c", function(rem) end, "first")
        \\blitz.add_command("/c", function(rem) end, "second")
        \\blitz.bind("<C-x>", function() end, "first")
        \\blitz.bind("<C-x>", function() end, "second")
    );
    try std.testing.expectEqual(@as(usize, 1), vm.tool_entries.items.len);
    try std.testing.expectEqualStrings("second", vm.tool_entries.items[0].descSlice());
    try std.testing.expectEqual(@as(usize, 1), vm.command_entries.items.len);
    try std.testing.expectEqualStrings("second", vm.command_entries.items[0].descriptionSlice().?);
    try std.testing.expectEqual(@as(usize, 1), vm.bind_entries.items.len);
    try std.testing.expectEqualStrings("second", vm.bind_entries.items[0].descriptionSlice());
}
