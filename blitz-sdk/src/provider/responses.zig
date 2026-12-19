//! OpenAI Responses API provider: streamed events, reasoning replay, and conversation compaction.

const std = @import("std");
const model = @import("../model.zig");
const types = @import("../types.zig");
const auth = @import("../auth.zig");
const jsonx = @import("jsonx.zig");

pub const default_base_url = "https://api.openai.com/v1";
pub const api_key_env = "OPENAI_API_KEY";
const provider_name = "openai.responses";

pub const Options = struct {
    api_key: ?[]const u8 = null,
    base_url: []const u8 = default_base_url,
    headers: []const std.http.Header = &.{},
    env: auth.Env = .{},
    rate_limit: u32 = 0,
    session_key_header: []const u8 = "",
};

pub const CompactResult = struct {
    parts: []const types.Part = &.{},
    usage: types.Usage = .{},

    pub fn deinit(self: *CompactResult, alloc: std.mem.Allocator) void {
        for (self.parts) |part| types.freePart(alloc, part);
        alloc.free(self.parts);
        self.* = .{};
    }
};

pub const Chat = struct {
    allocator: std.mem.Allocator,
    model_id: []const u8,
    api_key: []const u8,
    base_url: []const u8,
    extra_headers: []const std.http.Header,
    rate_limit: u32,
    session_key_header: []const u8,
    client: ?*std.http.Client = null,

    pub fn init(alloc: std.mem.Allocator, model_id: []const u8, opts: Options) !Chat {
        const key = opts.api_key orelse auth.resolveKey(opts.env, api_key_env) orelse "";
        const owned_model = try alloc.dupe(u8, model_id);
        errdefer alloc.free(owned_model);
        const owned_key = try alloc.dupe(u8, key);
        errdefer alloc.free(owned_key);
        const owned_url = try alloc.dupe(u8, opts.base_url);
        errdefer alloc.free(owned_url);
        const headers = try auth.cloneHeaders(alloc, opts.headers);
        errdefer auth.freeHeaders(alloc, headers);
        const session_header = try alloc.dupe(u8, opts.session_key_header);
        return .{
            .allocator = alloc,
            .model_id = owned_model,
            .api_key = owned_key,
            .base_url = owned_url,
            .extra_headers = headers,
            .rate_limit = opts.rate_limit,
            .session_key_header = session_header,
        };
    }

    pub fn deinit(self: *Chat) void {
        self.allocator.free(self.model_id);
        self.allocator.free(self.api_key);
        self.allocator.free(self.base_url);
        auth.freeHeaders(self.allocator, self.extra_headers);
        self.allocator.free(self.session_key_header);
        if (self.client) |c| {
            c.deinit();
            self.allocator.destroy(c);
        }
    }

    fn ensureClient(self: *Chat, io: std.Io) !*std.http.Client {
        if (self.client) |c| return c;
        const c = try self.allocator.create(std.http.Client);
        c.* = .{ .allocator = self.allocator, .io = io };
        self.client = c;
        return c;
    }

    pub fn languageModel(self: *Chat) model.LanguageModel {
        return .{ .ctx = self, .vtable = &vtable };
    }

    pub fn compact(
        self: *Chat,
        alloc: std.mem.Allocator,
        io: std.Io,
        params: model.GenerateParams,
        client: ?*std.http.Client,
        max_retries: u32,
    ) !CompactResult {
        const body = try buildRequest(alloc, self, params, false, true);
        defer alloc.free(body);
        const headers = try self.authHeaders(alloc, params.headers, params.cache_key);
        defer auth.freeHeaders(alloc, headers);
        const url = try std.fmt.allocPrint(alloc, "{s}/responses/compact", .{self.base_url});
        defer alloc.free(url);
        const response = try jsonx.postWithRetry(alloc, io, client orelse try self.ensureClient(io), url, body, headers, max_retries, requestOptions(self, params));
        defer alloc.free(response);
        const generated = try parseResponse(alloc, response);
        defer {
            generated.deinit(alloc);
            alloc.destroy(generated);
        }
        const parts = generated.provider_parts;
        generated.provider_parts = &.{};
        return .{ .parts = parts, .usage = generated.usage };
    }

    const vtable = model.ModelVTable{
        .model_id = modelId,
        .generate = generate,
        .stream = stream,
    };

    fn modelId(ctx: *anyopaque) []const u8 {
        const self: *Chat = @ptrCast(@alignCast(ctx));
        return self.model_id;
    }

    fn authHeaders(self: *Chat, a: std.mem.Allocator, request_headers: []const std.http.Header, cache_key: ?[]const u8) ![]std.http.Header {
        const extra_count: usize = @intFromBool(self.api_key.len > 0);
        const session_count: usize = @intFromBool(self.session_key_header.len > 0 and cache_key != null and cache_key.?.len > 0);
        const headers = try a.alloc(std.http.Header, extra_count + session_count + self.extra_headers.len + request_headers.len);
        var filled: usize = 0;
        errdefer {
            for (headers[0..filled]) |header| {
                a.free(header.name);
                a.free(header.value);
            }
            a.free(headers);
        }
        if (self.api_key.len > 0) {
            headers[filled] = try auth.bearerHeader(a, self.api_key);
            filled += 1;
        }
        if (self.session_key_header.len > 0) {
            if (cache_key) |key| {
                if (key.len > 0) {
                    const name = try a.dupe(u8, self.session_key_header);
                    errdefer a.free(name);
                    const value = try a.dupe(u8, key);
                    headers[filled] = .{ .name = name, .value = value };
                    filled += 1;
                }
            }
        }
        for (self.extra_headers) |header| {
            headers[filled] = .{
                .name = try a.dupe(u8, header.name),
                .value = try a.dupe(u8, header.value),
            };
            filled += 1;
        }
        for (request_headers) |header| {
            headers[filled] = .{
                .name = try a.dupe(u8, header.name),
                .value = try a.dupe(u8, header.value),
            };
            filled += 1;
        }
        return headers;
    }

    fn generate(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        io: std.Io,
        params: model.GenerateParams,
        client: ?*std.http.Client,
        max_retries: u32,
    ) anyerror!*model.GenerateResult {
        const self: *Chat = @ptrCast(@alignCast(ctx));

        const body = try buildRequest(alloc, self, params, false, false);
        defer alloc.free(body);
        const headers = try self.authHeaders(alloc, params.headers, params.cache_key);
        defer auth.freeHeaders(alloc, headers);
        const url = try std.fmt.allocPrint(alloc, "{s}/responses", .{self.base_url});
        defer alloc.free(url);
        const response = try jsonx.postWithRetry(alloc, io, client orelse try self.ensureClient(io), url, body, headers, max_retries, requestOptions(self, params));
        defer alloc.free(response);
        return parseResponse(alloc, response);
    }

    fn stream(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        io: std.Io,
        params: model.GenerateParams,
        client: ?*std.http.Client,
        max_retries: u32,
        sctx: *model.StreamContext,
    ) anyerror!*model.GenerateResult {
        const self: *Chat = @ptrCast(@alignCast(ctx));
        const body = try buildRequest(alloc, self, params, true, false);
        defer alloc.free(body);
        const headers = try self.authHeaders(alloc, params.headers, params.cache_key);
        defer auth.freeHeaders(alloc, headers);
        const url = try std.fmt.allocPrint(alloc, "{s}/responses", .{self.base_url});
        defer alloc.free(url);
        const request_options = requestOptions(self, params);
        var live = LiveStream{ .alloc = alloc, .sctx = sctx, .options = request_options };
        const sse_text = try jsonx.postSseWithRetry(alloc, io, client orelse try self.ensureClient(io), url, body, headers, max_retries, request_options, &live, emitLiveEvent);
        defer alloc.free(sse_text);
        if (!jsonx.sseHasData(sse_text)) return error.NetworkError;
        var final_ctx = model.StreamContext{ .emit = emitFinalTool, .emit_ctx = sctx };
        const result = try parseStream(alloc, sse_text, &final_ctx);
        return result.requireFinished(alloc);
    }
};

fn requestOptions(self: *const Chat, params: model.GenerateParams) jsonx.RequestOptions {
    return .{
        .timeout_ms = params.timeout_ms,
        .idle_timeout_ms = params.idle_timeout_ms,
        .cancellation = params.cancellation,
        .on_provider_error = params.on_provider_error,
        .on_provider_error_ctx = params.on_provider_error_ctx,
        .rate_limit = self.rate_limit,
        .rate_limit_url = self.base_url,
    };
}

const LiveStream = struct {
    alloc: std.mem.Allocator,
    sctx: *model.StreamContext,
    options: jsonx.RequestOptions,
};

fn emitLive(ctx: ?*anyopaque, chunk: types.StreamChunk) void {
    const sctx: *model.StreamContext = @ptrCast(@alignCast(ctx.?));
    if (chunk.type != .tool_call) sctx.send(chunk);
}

fn emitFinalTool(ctx: ?*anyopaque, chunk: types.StreamChunk) void {
    const sctx: *model.StreamContext = @ptrCast(@alignCast(ctx.?));
    if (chunk.type == .tool_call) sctx.send(chunk);
}

fn emitLiveEvent(ctx: ?*anyopaque, data: []const u8) !void {
    const live: *LiveStream = @ptrCast(@alignCast(ctx.?));
    if (jsonx.reportStreamError(live.alloc, live.options, data)) |err| return err;
    const event = try std.fmt.allocPrint(live.alloc, "data: {s}\n", .{data});
    defer live.alloc.free(event);
    var event_ctx = model.StreamContext{ .emit = emitLive, .emit_ctx = live.sctx };
    const result = try parseStream(live.alloc, event, &event_ctx);
    defer live.alloc.destroy(result);
    defer result.deinit(live.alloc);
}

fn buildRequest(
    a: std.mem.Allocator,
    chat: *Chat,
    params: model.GenerateParams,
    stream: bool,
    compact_request: bool,
) ![]const u8 {
    var invalid_inputs: std.StringHashMapUnmanaged(void) = .empty;
    defer invalid_inputs.deinit(a);
    for (params.messages) |msg| {
        for (msg.parts()) |part| switch (part) {
            .tool_call => |call| if (!isJsonObject(a, call.input)) try invalid_inputs.put(a, call.id, {}),
            else => {},
        };
    }

    var w = std.Io.Writer.Allocating.init(a);
    defer w.deinit();
    var s: std.json.Stringify = .{ .writer = &w.writer };

    try s.beginObject();
    try s.objectField("model");
    try s.write(chat.model_id);
    try s.objectField("prompt_cache_key");
    try s.write(params.cache_key orelse chat.model_id);

    if (params.system.len > 0) {
        try s.objectField("instructions");
        try s.write(params.system);
    }

    try s.objectField("input");
    try s.beginArray();
    var pending_images: std.ArrayList(types.Part) = .empty;
    defer pending_images.deinit(a);
    var run_has_output = false;
    for (params.messages, 0..) |msg, i| {
        var replayed = false;
        for (msg.parts()) |part| {
            const value = switch (part) {
                .provider_data => |value| value,
                else => continue,
            };
            if (!std.mem.eql(u8, value.provider, provider_name)) continue;
            var parsed = std.json.parseFromSlice(std.json.Value, a, value.data, .{}) catch continue;
            defer parsed.deinit();
            if (isInvalidFunctionCall(a, parsed.value)) {
                try writeSanitizedFunctionCall(&s, parsed.value);
            } else {
                try jsonx.writeRaw(&s, value.data);
            }
            replayed = true;
        }
        if (replayed) continue;
        if (msg.role == .system) continue;
        if (msg.role == .tool) {
            for (msg.parts()) |part| switch (part) {
                .image => try pending_images.append(a, part),
                else => {},
            };
            for (msg.parts()) |part| {
                const result = switch (part) {
                    .tool_result => |result| result,
                    else => continue,
                };
                run_has_output = true;
                try s.beginObject();
                try s.objectField("type");
                try s.write("function_call_output");
                try s.objectField("call_id");
                try s.write(result.id);
                try s.objectField("output");
                try s.write(result.output);
                try s.endObject();
            }
            const run_ends = i + 1 == params.messages.len or params.messages[i + 1].role != .tool;
            if (run_ends) {
                if (run_has_output) try writeImageUserMessage(&s, pending_images.items);
                pending_images.clearRetainingCapacity();
                run_has_output = false;
            }
            continue;
        }
        var image_count: usize = 0;
        for (msg.parts()) |part| switch (part) {
            .image => image_count += 1,
            else => {},
        };
        const text = try msg.joinedText(a);
        defer a.free(text);
        if (text.len > 0 or image_count > 0) {
            try s.beginObject();
            try s.objectField("role");
            try s.write(msg.role.string());
            try s.objectField("content");
            if (image_count == 0) {
                try s.write(text);
            } else {
                try s.beginArray();
                if (text.len > 0) {
                    try s.beginObject();
                    try s.objectField("type");
                    try s.write("input_text");
                    try s.objectField("text");
                    try s.write(text);
                    try s.endObject();
                }
                for (msg.parts()) |part| switch (part) {
                    .image => try writeInputImage(&s, part),
                    else => {},
                };
                try s.endArray();
            }
            try s.endObject();
        }
        if (msg.role == .assistant) {
            for (msg.parts()) |part| {
                const call = switch (part) {
                    .tool_call => |call| call,
                    else => continue,
                };
                try s.beginObject();
                try s.objectField("type");
                try s.write("function_call");
                try s.objectField("call_id");
                try s.write(call.id);
                try s.objectField("name");
                try s.write(call.name);
                try s.objectField("arguments");
                try s.write(if (invalid_inputs.contains(call.id)) "{}" else call.input);
                try s.endObject();
            }
        }
    }
    try s.endArray();

    if (params.tools.len > 0) {
        try s.objectField("tools");
        try s.beginArray();
        for (params.tools) |tool| {
            try s.beginObject();
            try s.objectField("type");
            try s.write("function");
            try s.objectField("name");
            try s.write(tool.name);
            try s.objectField("description");
            try s.write(tool.description);
            try s.objectField("parameters");
            try jsonx.writeRaw(&s, tool.input_schema);
            try s.endObject();
        }
        try s.endArray();
    }

    if (params.max_output_tokens > 0) {
        try s.objectField("max_output_tokens");
        try s.write(params.max_output_tokens);
    }
    if (params.temperature) |t| {
        try s.objectField("temperature");
        try s.write(t);
    }
    if (params.top_p) |t| {
        try s.objectField("top_p");
        try s.write(t);
    }
    if (params.reasoning_effort.len > 0) {
        try s.objectField("reasoning");
        try s.beginObject();
        try s.objectField("effort");
        try s.write(params.reasoning_effort);
        try s.endObject();
    }
    switch (params.tool_choice) {
        .auto => {},
        .none => {
            try s.objectField("tool_choice");
            try s.write("none");
        },
        .required => {
            try s.objectField("tool_choice");
            try s.write("required");
        },
        .tool => |name| {
            try s.objectField("tool_choice");
            try s.beginObject();
            try s.objectField("type");
            try s.write("function");
            try s.objectField("name");
            try s.write(name);
            try s.endObject();
        },
    }
    if (params.response_format) |format| {
        try s.objectField("text");
        try s.beginObject();
        try s.objectField("format");
        try s.beginObject();
        try s.objectField("type");
        try s.write("json_schema");
        try s.objectField("name");
        try s.write(format.name);
        try s.objectField("strict");
        try s.write(true);
        try s.objectField("schema");
        try jsonx.writeRaw(&s, format.schema);
        try s.endObject();
        try s.endObject();
    }
    if (params.prompt_caching) {
        if (params.cache_ttl) |value| {
            try s.objectField("prompt_cache_retention");
            try s.write(value);
        }
    }
    try jsonx.writeProviderOptions(&s, params.provider_options);
    if (!compact_request) {
        try s.objectField("stream");
        try s.write(stream);
        try s.objectField("store");
        try s.write(false);
        try s.objectField("include");
        try s.beginArray();
        try s.write("reasoning.encrypted_content");
        try s.endArray();
    }
    try s.endObject();
    return w.toOwnedSlice();
}

fn writeInputImage(s: *std.json.Stringify, part: types.Part) !void {
    const image = part.image;
    try s.beginObject();
    try s.objectField("type");
    try s.write("input_image");
    try s.objectField("image_url");
    try s.write(image.url);
    if (image.detail.len > 0) {
        try s.objectField("detail");
        try s.write(image.detail);
    }
    try s.endObject();
}

fn writeImageUserMessage(s: *std.json.Stringify, images: []const types.Part) !void {
    if (images.len == 0) return;
    try s.beginObject();
    try s.objectField("role");
    try s.write("user");
    try s.objectField("content");
    try s.beginArray();
    try s.beginObject();
    try s.objectField("type");
    try s.write("input_text");
    try s.objectField("text");
    try s.write("Tool returned an image");
    try s.endObject();
    for (images) |part| try writeInputImage(s, part);
    try s.endArray();
    try s.endObject();
}

fn parseResponse(a: std.mem.Allocator, body: []const u8) !*model.GenerateResult {
    var parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch return error.InvalidResponse;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.InvalidResponse;

    const result = try a.create(model.GenerateResult);
    errdefer {
        result.deinit(a);
        a.destroy(result);
    }
    result.* = .{};

    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(a);
    var reasoning: std.ArrayList(u8) = .empty;
    errdefer reasoning.deinit(a);
    var calls: std.ArrayList(types.ToolCall) = .empty;
    errdefer {
        for (calls.items) |tc| {
            a.free(tc.id);
            a.free(tc.name);
            a.free(tc.input);
        }
        calls.deinit(a);
    }
    var provider_parts: std.ArrayList(types.Part) = .empty;
    errdefer {
        for (provider_parts.items) |part| types.freePart(a, part);
        provider_parts.deinit(a);
    }

    if (root.object.get("output")) |output| {
        if (output == .array) {
            for (output.array.items) |item| {
                if (item != .object) continue;
                const itype = item.object.get("type") orelse continue;
                if (itype != .string) continue;
                if (isInvalidFunctionCall(a, item)) continue;
                try appendProviderPart(a, &provider_parts, item);
                if (std.mem.eql(u8, itype.string, "message")) {
                    if (item.object.get("content")) |content| {
                        if (content == .array) {
                            for (content.array.items) |c| {
                                if (c != .object) continue;
                                const ctype = c.object.get("type") orelse continue;
                                if (ctype == .string and std.mem.eql(u8, ctype.string, "output_text")) {
                                    if (c.object.get("text")) |t| {
                                        if (t == .string) try text.appendSlice(a, t.string);
                                    }
                                }
                            }
                        }
                    }
                } else if (std.mem.eql(u8, itype.string, "reasoning")) {
                    if (item.object.get("summary")) |summary| {
                        if (summary == .array) {
                            for (summary.array.items) |sv| {
                                if (sv == .object) {
                                    if (sv.object.get("text")) |t| {
                                        if (t == .string) try reasoning.appendSlice(a, t.string);
                                    }
                                }
                            }
                        }
                    }
                } else if (std.mem.eql(u8, itype.string, "function_call")) {
                    var id: []const u8 = "";
                    var name: []const u8 = "";
                    var input: []const u8 = "";
                    if (item.object.get("call_id")) |v| {
                        if (v == .string) id = v.string;
                    }
                    if (item.object.get("name")) |v| {
                        if (v == .string) name = v.string;
                    }
                    if (item.object.get("arguments")) |v| {
                        if (v == .string) input = v.string;
                    }
                    try calls.append(a, .{
                        .id = try a.dupe(u8, id),
                        .name = try a.dupe(u8, name),
                        .input = try a.dupe(u8, input),
                    });
                }
            }
        }
    }
    result.text = try text.toOwnedSlice(a);
    result.reasoning = try reasoning.toOwnedSlice(a);
    result.tool_calls = try calls.toOwnedSlice(a);
    result.provider_parts = try provider_parts.toOwnedSlice(a);

    if (root.object.get("id")) |v| {
        if (v == .string) result.response.id = try a.dupe(u8, v.string);
    }
    if (root.object.get("model")) |v| {
        if (v == .string) result.response.model = try a.dupe(u8, v.string);
    }
    if (root.object.get("usage")) |_| {
        result.usage = parseUsage(root);
    }
    if (root.object.get("status")) |v| {
        if (v == .string) {
            if (std.mem.eql(u8, v.string, "incomplete")) result.finish_reason = incompleteReason(root);
            if (std.mem.eql(u8, v.string, "completed")) result.finish_reason = if (calls.items.len > 0) .tool_calls else .stop;
        }
    }
    return result;
}

fn incompleteReason(response: std.json.Value) types.FinishReason {
    const details = response.object.get("incomplete_details") orelse return .length;
    const reason = stringField(details, "reason") orelse return .length;
    return if (std.mem.eql(u8, reason, "content_filter")) .content_filter else .length;
}

fn dropTrailingReasoning(a: std.mem.Allocator, parts: *std.ArrayList(types.Part)) void {
    while (parts.getLastOrNull()) |part| {
        var parsed = std.json.parseFromSlice(std.json.Value, a, part.provider_data.data, .{}) catch return;
        defer parsed.deinit();
        if (!std.mem.eql(u8, stringField(parsed.value, "type") orelse "", "reasoning")) return;
        types.freePart(a, parts.pop().?);
    }
}

fn parseUsage(root: std.json.Value) types.Usage {
    var usage = types.Usage{};
    const u = root.object.get("usage") orelse return usage;
    if (u != .object) return usage;
    if (u.object.get("input_tokens")) |v| {
        if (v == .integer) usage.input_tokens = @intCast(v.integer);
    }
    if (u.object.get("output_tokens")) |v| {
        if (v == .integer) usage.output_tokens = @intCast(v.integer);
    }
    if (u.object.get("output_tokens_details")) |d| {
        if (d == .object) {
            if (d.object.get("reasoning_tokens")) |v| {
                if (v == .integer) usage.reasoning_tokens = @intCast(v.integer);
            }
        }
    }
    if (u.object.get("input_tokens_details")) |d| {
        if (d == .object) {
            if (d.object.get("cached_tokens")) |v| {
                if (v == .integer) usage.cache_read_tokens = @intCast(v.integer);
            }
        }
    }
    usage.input_tokens -|= usage.cache_read_tokens;
    usage.total_tokens = usage.input_tokens + usage.cache_read_tokens + usage.output_tokens;
    return usage;
}

fn stringifyValue(a: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var w = std.Io.Writer.Allocating.init(a);
    defer w.deinit();
    var s: std.json.Stringify = .{ .writer = &w.writer };
    try s.write(value);
    return w.toOwnedSlice();
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}

fn isJsonObject(a: std.mem.Allocator, value: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, a, value, .{}) catch return false;
    defer parsed.deinit();
    return parsed.value == .object;
}

fn writeSanitizedFunctionCall(s: *std.json.Stringify, value: std.json.Value) !void {
    try s.beginObject();
    try s.objectField("type");
    try s.write("function_call");
    try s.objectField("call_id");
    try s.write(stringField(value, "call_id") orelse "");
    try s.objectField("name");
    try s.write(stringField(value, "name") orelse "");
    try s.objectField("arguments");
    try s.write("{}");
    try s.endObject();
}

fn isInvalidFunctionCall(a: std.mem.Allocator, value: std.json.Value) bool {
    return std.mem.eql(u8, stringField(value, "type") orelse "", "function_call") and !isJsonObject(a, stringField(value, "arguments") orelse "");
}

fn appendProviderPart(a: std.mem.Allocator, parts: *std.ArrayList(types.Part), value: std.json.Value) !void {
    const raw = try stringifyValue(a, value);
    errdefer a.free(raw);
    const provider = try a.dupe(u8, provider_name);
    errdefer a.free(provider);
    try parts.append(a, types.Part.providerDataPart(provider, raw));
}

fn parseStream(a: std.mem.Allocator, sse_text: []const u8, sctx: *model.StreamContext) !*model.GenerateResult {
    const result = try a.create(model.GenerateResult);
    errdefer {
        result.deinit(a);
        a.destroy(result);
    }
    result.* = .{};

    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(a);
    var reasoning: std.ArrayList(u8) = .empty;
    errdefer reasoning.deinit(a);
    var calls: std.ArrayList(types.ToolCall) = .empty;
    errdefer {
        for (calls.items) |tc| {
            a.free(tc.id);
            a.free(tc.name);
            a.free(tc.input);
        }
        calls.deinit(a);
    }
    var provider_parts: std.ArrayList(types.Part) = .empty;
    errdefer {
        for (provider_parts.items) |part| types.freePart(a, part);
        provider_parts.deinit(a);
    }

    var it = std.mem.splitScalar(u8, sse_text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const data = std.mem.trim(u8, line["data:".len..], " ");
        if (data.len == 0) continue;

        var parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch continue;
        defer parsed.deinit();
        const event = parsed.value;
        if (event != .object) continue;

        const etype = event.object.get("type") orelse continue;
        if (etype != .string) continue;

        if (std.mem.eql(u8, etype.string, "response.output_text.delta")) {
            if (event.object.get("delta")) |d| {
                if (d == .string and d.string.len > 0) {
                    try text.appendSlice(a, d.string);
                    sctx.send(.{ .type = .text, .text = d.string });
                }
            }
        } else if (std.mem.eql(u8, etype.string, "response.reasoning_summary_text.delta")) {
            if (event.object.get("delta")) |d| {
                if (d == .string and d.string.len > 0) {
                    try reasoning.appendSlice(a, d.string);
                    sctx.send(.{ .type = .reasoning, .text = d.string });
                }
            }
        } else if (std.mem.eql(u8, etype.string, "response.output_item.done")) {
            const item = event.object.get("item") orelse continue;
            if (isInvalidFunctionCall(a, item)) continue;
            try appendProviderPart(a, &provider_parts, item);
            if (item == .object) {
                const itype = item.object.get("type") orelse continue;
                if (itype == .string and std.mem.eql(u8, itype.string, "function_call")) {
                    var id: []const u8 = "";
                    var name: []const u8 = "";
                    var input: []const u8 = "";
                    if (item.object.get("call_id")) |v| {
                        if (v == .string) id = v.string;
                    }
                    if (item.object.get("name")) |v| {
                        if (v == .string) name = v.string;
                    }
                    if (item.object.get("arguments")) |v| {
                        if (v == .string) input = v.string;
                    }
                    try calls.append(a, .{
                        .id = try a.dupe(u8, id),
                        .name = try a.dupe(u8, name),
                        .input = try a.dupe(u8, input),
                    });
                    sctx.send(.{ .type = .tool_call_streaming_start, .tool_call_id = calls.items[calls.items.len - 1].id, .tool_name = calls.items[calls.items.len - 1].name });
                }
            }
        } else if (std.mem.eql(u8, etype.string, "response.completed") or std.mem.eql(u8, etype.string, "response.incomplete")) {
            result.finished = true;
            const response = event.object.get("response") orelse continue;
            if (response == .object) {
                result.usage = parseUsage(response);
                if (response.object.get("status")) |v| {
                    if (v == .string) {
                        if (std.mem.eql(u8, v.string, "incomplete")) result.finish_reason = incompleteReason(response);
                        if (std.mem.eql(u8, v.string, "completed")) {
                            result.finish_reason = if (calls.items.len > 0) .tool_calls else .stop;
                        }
                    }
                }
            }
        }
    }

    result.text = try text.toOwnedSlice(a);
    result.reasoning = try reasoning.toOwnedSlice(a);
    for (calls.items) |tc| {
        sctx.send(.{ .type = .tool_call, .tool_call_id = tc.id, .tool_name = tc.name, .tool_input = tc.input });
    }
    result.tool_calls = try calls.toOwnedSlice(a);
    if (result.finish_reason == .length) dropTrailingReasoning(a, &provider_parts);
    result.provider_parts = try provider_parts.toOwnedSlice(a);
    return result;
}
