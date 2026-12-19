//! Anthropic Messages provider: chat, streaming, and tool-call translation against the Messages API.

const std = @import("std");
const model = @import("../model.zig");
const types = @import("../types.zig");
const auth = @import("../auth.zig");
const jsonx = @import("jsonx.zig");
const reasoning_mod = @import("../reasoning.zig");
const options_mod = @import("../options.zig");
const log = std.log.scoped(.sdk_anthropic);

pub const default_base_url = "https://api.anthropic.com/v1";
pub const api_key_env = "ANTHROPIC_API_KEY";
pub const api_version = "2023-06-01";

const beta_header = "anthropic-beta";
const binding_controls_beta = "thinking-binding-controls-2026-08-01";
const prefix_mismatch_message = "bound to a different conversation";

pub const Options = struct {
    api_key: ?[]const u8 = null,
    base_url: []const u8 = default_base_url,
    headers: []const std.http.Header = &.{},
    env: auth.Env = .{},
    rate_limit: u32 = 0,
    session_key_header: []const u8 = "",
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
    drop_mismatched_thinking: bool = false,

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

    const vtable = model.ModelVTable{
        .model_id = modelId,
        .generate = generate,
        .stream = stream,
    };

    fn modelId(ctx: *anyopaque) []const u8 {
        const self: *Chat = @ptrCast(@alignCast(ctx));
        return self.model_id;
    }

    fn requestHeaders(self: *Chat, a: std.mem.Allocator, params: model.GenerateParams) ![]std.http.Header {
        if (!self.dropsMismatchedThinking(params)) return self.authHeaders(a, params.headers, params.cache_key);
        var betas: std.ArrayList(u8) = .empty;
        defer betas.deinit(a);
        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(a);
        for ([_][]const std.http.Header{ self.extra_headers, params.headers }) |group| for (group) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, beta_header)) {
                try betas.print(a, "{s},", .{header.value});
            } else {
                try headers.append(a, header);
            }
        };
        try betas.appendSlice(a, binding_controls_beta);
        try headers.append(a, .{ .name = beta_header, .value = betas.items });
        var base = self.*;
        base.extra_headers = &.{};
        return base.authHeaders(a, headers.items, params.cache_key);
    }

    fn dropsMismatchedThinking(self: *const Chat, params: model.GenerateParams) bool {
        return self.drop_mismatched_thinking and thinksAdaptively(params);
    }

    fn authHeaders(self: *Chat, a: std.mem.Allocator, request_headers: []const std.http.Header, cache_key: ?[]const u8) ![]std.http.Header {
        const extra_count: usize = @intFromBool(self.api_key.len > 0);
        const session_count: usize = @intFromBool(self.session_key_header.len > 0 and cache_key != null and cache_key.?.len > 0);
        const headers = try a.alloc(std.http.Header, extra_count + session_count + 1 + self.extra_headers.len + request_headers.len);
        var filled: usize = 0;
        errdefer {
            for (headers[0..filled]) |header| {
                a.free(header.name);
                a.free(header.value);
            }
            a.free(headers);
        }
        if (self.api_key.len > 0) {
            headers[filled] = try auth.apiKeyHeader(a, self.api_key);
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
        headers[filled] = .{
            .name = try a.dupe(u8, "anthropic-version"),
            .value = try a.dupe(u8, api_version),
        };
        filled += 1;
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

        const body = try buildRequest(alloc, self.model_id, params, false, self.dropsMismatchedThinking(params));
        defer alloc.free(body);
        const headers = try self.requestHeaders(alloc, params);
        defer auth.freeHeaders(alloc, headers);
        const url = try std.fmt.allocPrint(alloc, "{s}/messages", .{self.base_url});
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
        const request_options = requestOptions(self, params);
        if (self.drop_mismatched_thinking or !thinksAdaptively(params)) {
            return self.streamOnce(alloc, io, params, client, max_retries, sctx, request_options);
        }
        var detector = MismatchDetector{ .inner = request_options };
        return self.streamOnce(alloc, io, params, client, max_retries, sctx, detector.options()) catch |err| {
            if (!detector.mismatched) return err;
            log.warn("replayed thinking no longer matches the conversation; the API drops it from now on", .{});
            self.drop_mismatched_thinking = true;
            return self.streamOnce(alloc, io, params, client, max_retries, sctx, request_options);
        };
    }

    fn streamOnce(
        self: *Chat,
        alloc: std.mem.Allocator,
        io: std.Io,
        params: model.GenerateParams,
        client: ?*std.http.Client,
        max_retries: u32,
        sctx: *model.StreamContext,
        request_options: jsonx.RequestOptions,
    ) !*model.GenerateResult {
        const body = try buildRequest(alloc, self.model_id, params, true, self.dropsMismatchedThinking(params));
        defer alloc.free(body);
        const headers = try self.requestHeaders(alloc, params);
        defer auth.freeHeaders(alloc, headers);
        const url = try std.fmt.allocPrint(alloc, "{s}/messages", .{self.base_url});
        defer alloc.free(url);
        var live = LiveStream{ .alloc = alloc, .sctx = sctx, .options = request_options };
        const sse_text = try jsonx.postSseWithRetry(alloc, io, client orelse try self.ensureClient(io), url, body, headers, max_retries, request_options, &live, emitLiveEvent);
        defer alloc.free(sse_text);
        if (!jsonx.sseHasData(sse_text)) return error.NetworkError;
        var final_ctx = model.StreamContext{ .emit = emitFinalTool, .emit_ctx = sctx };
        const result = try parseStream(alloc, sse_text, &final_ctx);
        return result.requireFinished(alloc);
    }
};

const MismatchDetector = struct {
    inner: jsonx.RequestOptions,
    mismatched: bool = false,

    fn options(self: *MismatchDetector) jsonx.RequestOptions {
        var observed = self.inner;
        observed.on_provider_error = observe;
        observed.on_provider_error_ctx = self;
        return observed;
    }

    fn observe(ctx: ?*anyopaque, info: options_mod.ProviderErrorInfo) void {
        const self: *MismatchDetector = @ptrCast(@alignCast(ctx.?));
        if (info.status_code == 400 and std.mem.indexOf(u8, info.response_body, prefix_mismatch_message) != null) {
            self.mismatched = true;
            return;
        }
        if (self.inner.on_provider_error) |callback| callback(self.inner.on_provider_error_ctx, info);
    }
};

fn thinksAdaptively(params: model.GenerateParams) bool {
    const thinking = params.thinking orelse return true;
    return std.mem.eql(u8, thinking.type, "adaptive");
}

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
    const result = parseStream(live.alloc, event, &event_ctx) catch |err| {
        if (err == error.ContextOverflow) if (live.options.on_provider_error) |callback| callback(live.options.on_provider_error_ctx, .{
            .status_code = 0,
            .response_body = data,
            .is_retryable = false,
            .context_overflow = true,
        });
        return err;
    };
    defer live.alloc.destroy(result);
    defer result.deinit(live.alloc);
}

fn buildRequest(
    a: std.mem.Allocator,
    model_id: []const u8,
    params: model.GenerateParams,
    stream: bool,
    drop_mismatched_thinking: bool,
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
    try s.write(model_id);

    if (params.system.len > 0) {
        try s.objectField("system");
        if (params.prompt_caching) {
            try s.beginArray();
            try s.beginObject();
            try s.objectField("type");
            try s.write("text");
            try s.objectField("text");
            try s.write(params.system);
            try writeCacheControl(&s, params.cache_ttl);
            try s.endObject();
            try s.endArray();
        } else {
            try s.write(params.system);
        }
    }

    try s.objectField("messages");
    try s.beginArray();
    for (params.messages, 0..) |msg, i| {
        if (msg.role == .system or msg.role == .developer) continue;
        if (!hasContent(msg)) continue;
        try s.beginObject();
        try s.objectField("role");
        try s.write(if (msg.role == .assistant) "assistant" else "user");
        try s.objectField("content");
        try writeContent(&s, msg, &invalid_inputs, params.prompt_caching and i + 1 == params.messages.len, params.cache_ttl);
        try s.endObject();
    }
    try s.endArray();

    const thinking_type: []const u8 = if (params.thinking) |t|
        (if (t.type.len > 0) t.type else "enabled")
    else if (drop_mismatched_thinking)
        "adaptive"
    else
        "";
    const thinking_on = thinking_type.len > 0 and !std.mem.eql(u8, thinking_type, "disabled");
    const manual_thinking = std.mem.eql(u8, thinking_type, "enabled");
    var max_tokens: u32 = if (params.max_output_tokens > 0) params.max_output_tokens else 4096;
    var budget: u32 = 0;
    if (manual_thinking) {
        if (max_tokens < 2048) max_tokens = 2048;
        budget = @min(@max(params.thinking.?.budget_tokens orelse 8192, 1024), max_tokens - 1);
    }

    try s.objectField("max_tokens");
    try s.write(max_tokens);

    if (!thinking_on) {
        if (params.temperature) |t| {
            try s.objectField("temperature");
            try s.write(t);
        }
    }
    if (params.top_p) |t| {
        try s.objectField("top_p");
        try s.write(t);
    }
    if (!thinking_on) {
        if (params.top_k) |t| {
            try s.objectField("top_k");
            try s.write(t);
        }
    }
    if (params.stop_sequences.len > 0) {
        try s.objectField("stop_sequences");
        try s.write(params.stop_sequences);
    }
    if (thinking_type.len > 0) {
        try s.objectField("thinking");
        try s.beginObject();
        try s.objectField("type");
        try s.write(thinking_type);
        if (manual_thinking) {
            try s.objectField("budget_tokens");
            try s.write(budget);
        }
        if (drop_mismatched_thinking) {
            try s.objectField("block_binding");
            try s.beginObject();
            try s.objectField("prefix_mismatch_behavior");
            try s.write("drop_block");
            try s.endObject();
        }
        try s.endObject();
    }

    if (params.tools.len > 0) {
        try s.objectField("tools");
        try s.beginArray();
        for (params.tools, 0..) |tool, i| {
            try s.beginObject();
            try s.objectField("name");
            try s.write(tool.name);
            try s.objectField("description");
            try s.write(tool.description);
            try s.objectField("input_schema");
            try jsonx.writeRaw(&s, tool.input_schema);
            if (params.prompt_caching and i + 1 == params.tools.len) try writeCacheControl(&s, params.cache_ttl);
            try s.endObject();
        }
        try s.endArray();
    }

    switch (params.tool_choice) {
        .auto => {},
        .none => {
            try s.objectField("tool_choice");
            try s.beginObject();
            try s.objectField("type");
            try s.write("none");
            try s.endObject();
        },
        .required => {
            try s.objectField("tool_choice");
            try s.beginObject();
            try s.objectField("type");
            try s.write("any");
            try s.endObject();
        },
        .tool => |name| {
            try s.objectField("tool_choice");
            try s.beginObject();
            try s.objectField("type");
            try s.write("tool");
            try s.objectField("name");
            try s.write(name);
            try s.endObject();
        },
    }
    if (params.response_format != null or params.reasoning_effort.len > 0) {
        try s.objectField("output_config");
        try s.beginObject();
        if (params.reasoning_effort.len > 0) {
            try s.objectField("effort");
            try s.write(params.reasoning_effort);
        }
        if (params.response_format) |format| {
            try s.objectField("format");
            try s.beginObject();
            try s.objectField("type");
            try s.write("json_schema");
            try s.objectField("schema");
            try jsonx.writeRaw(&s, format.schema);
            try s.endObject();
        }
        try s.endObject();
    }
    try jsonx.writeProviderOptions(&s, params.provider_options);

    try s.objectField("stream");
    try s.write(stream);
    try s.endObject();
    return w.toOwnedSlice();
}

fn writeCacheControl(s: *std.json.Stringify, ttl: ?[]const u8) !void {
    try s.objectField("cache_control");
    try s.beginObject();
    try s.objectField("type");
    try s.write("ephemeral");
    if (ttl) |value| {
        try s.objectField("ttl");
        try s.write(value);
    }
    try s.endObject();
}

fn writeContent(s: *std.json.Stringify, msg: types.Message, invalid_inputs: *const std.StringHashMapUnmanaged(void), cache: bool, ttl: ?[]const u8) !void {
    const last = cacheTargetIndex(msg);
    try s.beginArray();
    for (msg.parts(), 0..) |part, i| {
        switch (part) {
            .text => |text| {
                try s.beginObject();
                try s.objectField("type");
                try s.write("text");
                try s.objectField("text");
                try s.write(text);
                if (cache and last == i) try writeCacheControl(s, ttl);
                try s.endObject();
            },
            .tool_call => |call| {
                try s.beginObject();
                try s.objectField("type");
                try s.write("tool_use");
                try s.objectField("id");
                try s.write(call.id);
                try s.objectField("name");
                try s.write(call.name);
                try s.objectField("input");
                try jsonx.writeRaw(s, if (invalid_inputs.contains(call.id)) "{}" else call.input);
                if (cache and last == i) try writeCacheControl(s, ttl);
                try s.endObject();
            },
            .tool_result => |result| {
                try s.beginObject();
                try s.objectField("type");
                try s.write("tool_result");
                try s.objectField("tool_use_id");
                try s.write(result.id);
                try s.objectField("content");
                try s.write(result.output);
                if (result.is_error or std.mem.startsWith(u8, result.output, "error:")) {
                    try s.objectField("is_error");
                    try s.write(true);
                }
                if (cache and last == i) try writeCacheControl(s, ttl);
                try s.endObject();
            },
            .reasoning => |reasoning| {
                if (!isReplayable(part)) continue;
                try s.beginObject();
                try s.objectField("type");
                if (reasoning.redacted) {
                    try s.write("redacted_thinking");
                    try s.objectField("data");
                } else {
                    try s.write("thinking");
                    try s.objectField("thinking");
                    try s.write(reasoning.text);
                    try s.objectField("signature");
                }
                try s.write(reasoning.signature);
                try s.endObject();
            },
            .image => try writeImageBlock(s, part, cache and last == i, ttl),
            else => {},
        }
    }
    try s.endArray();
}

fn writeImageBlock(s: *std.json.Stringify, part: types.Part, cache: bool, ttl: ?[]const u8) !void {
    const image = part.image;
    try s.beginObject();
    try s.objectField("type");
    try s.write("image");
    try s.objectField("source");
    try s.beginObject();
    if (jsonx.decodeDataUri(image.url)) |data| {
        try s.objectField("type");
        try s.write("base64");
        try s.objectField("media_type");
        try s.write(image.media_type);
        try s.objectField("data");
        try s.write(data);
    } else {
        try s.objectField("type");
        try s.write("url");
        try s.objectField("url");
        try s.write(image.url);
    }
    try s.endObject();
    if (cache) try writeCacheControl(s, ttl);
    try s.endObject();
}

fn isJsonObject(a: std.mem.Allocator, value: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, a, value, .{}) catch return false;
    defer parsed.deinit();
    return parsed.value == .object;
}

fn hasContent(msg: types.Message) bool {
    for (msg.parts()) |part| if (isReplayable(part)) return true;
    return false;
}

fn isReplayable(part: types.Part) bool {
    return switch (part) {
        .tool_call, .tool_result, .text, .image => true,
        .reasoning => |reasoning| !reasoning_mod.isDetails(reasoning.signature) and
            (reasoning.signature.len > 0 or (reasoning.text.len > 0 and !reasoning.redacted)),
        .file, .provider_data => false,
    };
}

const ContentBlocks = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Block) = .empty,

    const Kind = enum { text, thinking, redacted_thinking, tool_use };
    const Block = struct {
        kind: Kind,
        text: std.ArrayList(u8) = .empty,
        signature: std.ArrayList(u8) = .empty,
    };

    fn init(a: std.mem.Allocator) ContentBlocks {
        return .{ .arena = std.heap.ArenaAllocator.init(a) };
    }

    fn deinit(self: *ContentBlocks) void {
        self.arena.deinit();
    }

    fn open(self: *ContentBlocks, kind: Kind) !void {
        try self.items.append(self.arena.allocator(), .{ .kind = kind });
    }

    fn current(self: *ContentBlocks, kind: Kind) !*Block {
        if (self.items.items.len == 0 or self.items.items[self.items.items.len - 1].kind != kind) try self.open(kind);
        return &self.items.items[self.items.items.len - 1];
    }

    fn appendText(self: *ContentBlocks, kind: Kind, value: []const u8) !void {
        const block = try self.current(kind);
        try block.text.appendSlice(self.arena.allocator(), value);
    }

    fn appendSignature(self: *ContentBlocks, kind: Kind, value: []const u8) !void {
        const block = try self.current(kind);
        try block.signature.appendSlice(self.arena.allocator(), value);
    }

    fn toParts(self: *const ContentBlocks, a: std.mem.Allocator, calls: []const types.ToolCall, finish_reason: types.FinishReason) ![]const types.Part {
        var blocks = self.items.items;
        if (finish_reason == .length) while (blocks.len > 0) {
            const kind = blocks[blocks.len - 1].kind;
            if (kind != .thinking and kind != .redacted_thinking) break;
            blocks.len -= 1;
        };
        var parts: std.ArrayList(types.Part) = .empty;
        errdefer {
            for (parts.items) |part| types.freePart(a, part);
            parts.deinit(a);
        }
        try parts.ensureTotalCapacity(a, blocks.len);
        var next_call: usize = 0;
        for (blocks) |block| switch (block.kind) {
            .text => if (block.text.items.len > 0) parts.appendAssumeCapacity(types.Part.textPart(try a.dupe(u8, block.text.items))),
            .thinking, .redacted_thinking => {
                const text = try a.dupe(u8, block.text.items);
                errdefer a.free(text);
                parts.appendAssumeCapacity(.{ .reasoning = .{
                    .text = text,
                    .signature = try a.dupe(u8, block.signature.items),
                    .redacted = block.kind == .redacted_thinking,
                } });
            },
            .tool_use => {
                const call = calls[next_call];
                next_call += 1;
                const id = try a.dupe(u8, call.id);
                errdefer a.free(id);
                const name = try a.dupe(u8, call.name);
                errdefer a.free(name);
                parts.appendAssumeCapacity(types.Part.toolCallPart(id, name, try a.dupe(u8, call.input)));
            },
        };
        return parts.toOwnedSlice(a);
    }
};

fn cacheTargetIndex(msg: types.Message) ?usize {
    var index = msg.parts().len;
    while (index > 0) {
        index -= 1;
        switch (msg.parts()[index]) {
            .tool_call, .tool_result, .text, .image => return index,
            else => {},
        }
    }
    return null;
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
    var blocks = ContentBlocks.init(a);
    defer blocks.deinit();

    if (root.object.get("content")) |content| {
        if (content == .array) {
            for (content.array.items) |block| {
                if (block != .object) continue;
                const btype = block.object.get("type") orelse continue;
                if (btype != .string) continue;
                if (std.mem.eql(u8, btype.string, "text")) {
                    try blocks.open(.text);
                    if (block.object.get("text")) |t| {
                        if (t == .string) {
                            try text.appendSlice(a, t.string);
                            try blocks.appendText(.text, t.string);
                        }
                    }
                } else if (std.mem.eql(u8, btype.string, "thinking")) {
                    try blocks.open(.thinking);
                    if (block.object.get("thinking")) |t| {
                        if (t == .string) {
                            try reasoning.appendSlice(a, t.string);
                            try blocks.appendText(.thinking, t.string);
                        }
                    }
                    if (block.object.get("signature")) |signature| {
                        if (signature == .string) try blocks.appendSignature(.thinking, signature.string);
                    }
                } else if (std.mem.eql(u8, btype.string, "redacted_thinking")) {
                    try blocks.open(.redacted_thinking);
                    if (block.object.get("data")) |payload| {
                        if (payload == .string) try blocks.appendSignature(.redacted_thinking, payload.string);
                    }
                } else if (std.mem.eql(u8, btype.string, "tool_use")) {
                    var id: []const u8 = "";
                    var name: []const u8 = "";
                    if (block.object.get("id")) |v| {
                        if (v == .string) id = v.string;
                    }
                    if (block.object.get("name")) |v| {
                        if (v == .string) name = v.string;
                    }
                    const input = if (block.object.get("input")) |v|
                        (std.json.Stringify.valueAlloc(a, v, .{}) catch "")
                    else
                        "";
                    try calls.append(a, .{
                        .id = try a.dupe(u8, id),
                        .name = try a.dupe(u8, name),
                        .input = input,
                    });
                    try blocks.open(.tool_use);
                }
            }
        }
    }
    result.text = try text.toOwnedSlice(a);
    result.reasoning = try reasoning.toOwnedSlice(a);
    result.tool_calls = try calls.toOwnedSlice(a);

    if (root.object.get("stop_reason")) |sr| {
        if (sr == .string) result.finish_reason = try mapFinish(sr.string);
    }
    result.ordered_content = try blocks.toParts(a, result.tool_calls, result.finish_reason);
    result.usage = parseUsage(root);
    if (root.object.get("id")) |v| {
        if (v == .string) result.response.id = try a.dupe(u8, v.string);
    }
    if (root.object.get("model")) |v| {
        if (v == .string) result.response.model = try a.dupe(u8, v.string);
    }
    return result;
}

fn mapFinish(reason: []const u8) error{ContextOverflow}!types.FinishReason {
    if (std.mem.eql(u8, reason, "model_context_window_exceeded")) return error.ContextOverflow;
    if (std.mem.eql(u8, reason, "end_turn")) return .stop;
    if (std.mem.eql(u8, reason, "tool_use")) return .tool_calls;
    if (std.mem.eql(u8, reason, "max_tokens")) return .length;
    if (std.mem.eql(u8, reason, "refusal")) return .content_filter;
    if (std.mem.eql(u8, reason, "stop_sequence")) return .stop;
    return .other;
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
    if (u.object.get("cache_read_input_tokens")) |v| {
        if (v == .integer) usage.cache_read_tokens = @intCast(v.integer);
    }
    if (u.object.get("cache_creation_input_tokens")) |v| {
        if (v == .integer) usage.cache_write_tokens = @intCast(v.integer);
    }
    usage.total_tokens = usage.contextTokens() + usage.output_tokens;
    return usage;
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
    var blocks = ContentBlocks.init(a);
    defer blocks.deinit();
    var calls: std.ArrayList(types.ToolCall) = .empty;
    errdefer {
        for (calls.items) |tc| {
            a.free(tc.id);
            a.free(tc.name);
            a.free(tc.input);
        }
        calls.deinit(a);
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

        if (std.mem.eql(u8, etype.string, "content_block_start")) {
            const block = event.object.get("content_block") orelse continue;
            if (block == .object) {
                const btype = block.object.get("type") orelse continue;
                if (btype != .string) continue;
                if (std.mem.eql(u8, btype.string, "text")) {
                    try blocks.open(.text);
                } else if (std.mem.eql(u8, btype.string, "thinking")) {
                    try blocks.open(.thinking);
                } else if (std.mem.eql(u8, btype.string, "redacted_thinking")) {
                    try blocks.open(.redacted_thinking);
                    if (block.object.get("data")) |payload| {
                        if (payload == .string) try blocks.appendSignature(.redacted_thinking, payload.string);
                    }
                } else if (std.mem.eql(u8, btype.string, "tool_use")) {
                    var id: []const u8 = "";
                    var name: []const u8 = "";
                    if (block.object.get("id")) |v| {
                        if (v == .string) id = v.string;
                    }
                    if (block.object.get("name")) |v| {
                        if (v == .string) name = v.string;
                    }
                    var input: []const u8 = "";
                    if (block.object.get("input")) |value| {
                        if (value == .object and value.object.count() > 0) input = try std.json.Stringify.valueAlloc(a, value, .{});
                    }
                    try calls.append(a, .{ .id = try a.dupe(u8, id), .name = try a.dupe(u8, name), .input = input });
                    try blocks.open(.tool_use);
                    sctx.send(.{ .type = .tool_call_streaming_start, .tool_call_id = id });
                }
            }
        } else if (std.mem.eql(u8, etype.string, "content_block_delta")) {
            const delta = event.object.get("delta") orelse continue;
            if (delta != .object) continue;
            const dtype = delta.object.get("type") orelse continue;
            if (dtype != .string) continue;
            if (std.mem.eql(u8, dtype.string, "text_delta")) {
                if (delta.object.get("text")) |t| {
                    if (t == .string and t.string.len > 0) {
                        try text.appendSlice(a, t.string);
                        try blocks.appendText(.text, t.string);
                        sctx.send(.{ .type = .text, .text = t.string });
                    }
                }
            } else if (std.mem.eql(u8, dtype.string, "thinking_delta")) {
                if (delta.object.get("thinking")) |t| {
                    if (t == .string and t.string.len > 0) {
                        try reasoning.appendSlice(a, t.string);
                        try blocks.appendText(.thinking, t.string);
                        sctx.send(.{ .type = .reasoning, .text = t.string });
                    }
                }
            } else if (std.mem.eql(u8, dtype.string, "signature_delta")) {
                if (delta.object.get("signature")) |signature| {
                    if (signature == .string) try blocks.appendSignature(.thinking, signature.string);
                }
            } else if (std.mem.eql(u8, dtype.string, "input_json_delta")) {
                if (delta.object.get("partial_json")) |t| {
                    if (t == .string and t.string.len > 0 and calls.items.len > 0) {
                        const last = &calls.items[calls.items.len - 1];
                        const old = last.input;
                        last.input = try std.mem.concat(a, u8, &.{ old, t.string });
                        if (old.len > 0) a.free(old);
                        sctx.send(.{ .type = .tool_call_delta, .text = t.string });
                    }
                }
            }
        } else if (std.mem.eql(u8, etype.string, "message_delta")) {
            const delta = event.object.get("delta") orelse continue;
            if (delta == .object) {
                if (delta.object.get("stop_reason")) |sr| {
                    if (sr == .string) {
                        result.finish_reason = try mapFinish(sr.string);
                        result.finished = true;
                    }
                }
            }
            if (event.object.get("usage")) |u| {
                if (u == .object) result.usage = parseUsage(event);
            }
        } else if (std.mem.eql(u8, etype.string, "message_stop")) {
            result.finished = true;
        } else if (std.mem.eql(u8, etype.string, "message_start")) {
            const message = event.object.get("message") orelse continue;
            if (message == .object) {
                if (message.object.get("id")) |v| {
                    if (v == .string) result.response.id = try a.dupe(u8, v.string);
                }
                if (message.object.get("model")) |v| {
                    if (v == .string) result.response.model = try a.dupe(u8, v.string);
                }
                if (message.object.get("usage")) |_| {
                    result.usage = parseUsage(message);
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
    result.ordered_content = try blocks.toParts(a, result.tool_calls, result.finish_reason);
    return result;
}
