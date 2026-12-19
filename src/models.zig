//! Model configuration across providers. Owns the OpenAI chat, OpenAI responses
//! and Anthropic option sets, the reasoning effort mapping, and the SDK chat
//! client chosen for each kind.
const std = @import("std");
const sdk = @import("blitz-sdk");

pub const Kind = enum {
    openai,
    response,
    anthropic,
};

pub const ReasoningEffort = enum {
    none,
    low,
    medium,
    high,
    xhigh,
    max,
};

pub fn parseReasoningEffort(value: []const u8) ?ReasoningEffort {
    return std.meta.stringToEnum(ReasoningEffort, value);
}

pub const Thinking = struct {
    type: []const u8,
    budget_tokens: ?u32 = null,
};

pub const OpenAIOptions = struct {
    temperature: ?f32 = null,
    max_tokens: ?u32 = null,
    max_completion_tokens: ?u32 = null,
    enable_thinking: ?bool = null,
    thinking: ?Thinking = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    frequency_penalty: ?f32 = null,
    presence_penalty: ?f32 = null,
    stop: ?[]const []const u8 = null,
};

pub const ResponseOptions = struct {
    temperature: ?f32 = null,
    max_output_tokens: ?u32 = null,
    top_p: ?f32 = null,
};

pub const AnthropicOptions = struct {
    max_tokens: u32 = 16_384,
    prompt_caching: bool = true,
    thinking: ?Thinking = null,
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    top_k: ?u32 = null,
    stop: ?[]const []const u8 = null,
};

pub const ModelParams = union(Kind) {
    openai: OpenAIOptions,
    response: ResponseOptions,
    anthropic: AnthropicOptions,

    /// Copy all borrowed slices into the owner's arena. Superseded copies
    /// remain valid until that arena is destroyed.
    pub fn clone(self: ModelParams, arena: std.mem.Allocator) !ModelParams {
        var copied = self;
        switch (copied) {
            inline else => |*p| {
                if (comptime @hasField(@TypeOf(p.*), "thinking")) {
                    if (p.thinking) |*thinking| thinking.type = try arena.dupe(u8, thinking.type);
                }
                if (comptime @hasField(@TypeOf(p.*), "stop")) {
                    if (p.stop) |stops| {
                        const owned = try arena.alloc([]const u8, stops.len);
                        for (stops, 0..) |stop, i| owned[i] = try arena.dupe(u8, stop);
                        p.stop = owned;
                    }
                }
            },
        }
        return copied;
    }
};

pub fn wireEffort(effort: ReasoningEffort) []const u8 {
    return @tagName(effort);
}

pub fn applyParams(params: ModelParams, effort: ?ReasoningEffort, reasoning: bool, opts: *sdk.GenerateOptions) void {
    const wire = if (reasoning) if (effort) |value| wireEffort(value) else null else null;
    switch (params) {
        .openai => |p| {
            if (p.max_tokens) |value| opts.max_output_tokens = value;
            if (p.max_completion_tokens) |value| opts.max_completion_tokens = value;
            if (p.temperature) |value| opts.temperature = @floatCast(value);
            if (p.top_p) |value| opts.top_p = @floatCast(value);
            if (p.top_k) |value| opts.top_k = value;
            if (p.frequency_penalty) |value| opts.frequency_penalty = @floatCast(value);
            if (p.presence_penalty) |value| opts.presence_penalty = @floatCast(value);
            if (p.stop) |value| opts.stop_sequences = value;
            if (p.enable_thinking) |value| opts.enable_thinking = value;
            if (p.thinking) |value| opts.thinking = .{ .type = value.type, .budget_tokens = value.budget_tokens };
            if (wire) |value| opts.reasoning_effort = value;
        },
        .response => |p| {
            if (p.max_output_tokens) |value| opts.max_output_tokens = value;
            if (p.temperature) |value| opts.temperature = @floatCast(value);
            if (p.top_p) |value| opts.top_p = @floatCast(value);
            if (wire) |value| opts.reasoning_effort = value;
        },
        .anthropic => |p| {
            opts.max_output_tokens = p.max_tokens;
            opts.prompt_caching = p.prompt_caching;
            if (p.temperature) |value| opts.temperature = @floatCast(value);
            if (p.top_p) |value| opts.top_p = @floatCast(value);
            if (p.top_k) |value| opts.top_k = value;
            if (p.stop) |value| opts.stop_sequences = value;
            if (p.thinking) |value| opts.thinking = .{ .type = value.type, .budget_tokens = value.budget_tokens };
            if (effort != ReasoningEffort.none) {
                if (wire) |value| opts.reasoning_effort = value;
            }
        },
    }
}

pub fn requiredOutputLimit(params: ModelParams) u32 {
    return switch (params) {
        .anthropic => |p| p.max_tokens,
        .openai, .response => 0,
    };
}

pub const Config = struct {
    api_key: []const u8,
    model: []const u8,
    base_url: []const u8,
    reasoning_effort: ?ReasoningEffort = null,
    reasoning: bool = true,
    rate_limit: u32 = 0,
    replay_reasoning: bool = true,
    session_key_header: []const u8 = "",
    vision: bool = false,
    params: ModelParams,
};

pub const Model = union(Kind) {
    openai: sdk.openai.Chat,
    response: sdk.responses.Chat,
    anthropic: sdk.anthropic.Chat,

    pub fn init(alloc: std.mem.Allocator, config: Config) !Model {
        return switch (config.params) {
            .openai => .{ .openai = try sdk.openai.Chat.init(alloc, config.model, .{
                .api_key = config.api_key,
                .base_url = config.base_url,
                .rate_limit = config.rate_limit,
                .replay_reasoning = config.replay_reasoning,
                .session_key_header = config.session_key_header,
            }) },
            .response => .{ .response = try sdk.responses.Chat.init(alloc, config.model, .{
                .api_key = config.api_key,
                .base_url = config.base_url,
                .rate_limit = config.rate_limit,
                .session_key_header = config.session_key_header,
            }) },
            .anthropic => .{ .anthropic = try sdk.anthropic.Chat.init(alloc, config.model, .{
                .api_key = config.api_key,
                .base_url = config.base_url,
                .rate_limit = config.rate_limit,
                .session_key_header = config.session_key_header,
            }) },
        };
    }

    pub fn deinit(self: *Model) void {
        switch (self.*) {
            inline else => |*chat| chat.deinit(),
        }
    }

    pub fn languageModel(self: *Model) sdk.LanguageModel {
        return switch (self.*) {
            inline else => |*chat| chat.languageModel(),
        };
    }
};
