//! Core SDK data model: messages, parts, tools, usage, finish reasons, stream chunks, and results.

const std = @import("std");

pub const Role = enum {
    system,
    developer,
    user,
    assistant,
    tool,

    pub fn string(self: Role) []const u8 {
        return switch (self) {
            .system => "system",
            .developer => "developer",
            .user => "user",
            .assistant => "assistant",
            .tool => "tool",
        };
    }

    pub fn fromString(s: []const u8) ?Role {
        const map = std.StaticStringMap(Role).initComptime(.{
            .{ "system", .system },
            .{ "developer", .developer },
            .{ "user", .user },
            .{ "assistant", .assistant },
            .{ "tool", .tool },
        });
        return map.get(s);
    }
};

pub const Part = union(enum) {
    text: []const u8,
    reasoning: struct {
        text: []const u8,
        signature: []const u8,
        redacted: bool = false,
    },
    image: struct {
        url: []const u8,
        media_type: []const u8,
        detail: []const u8 = "",
    },
    tool_call: struct {
        id: []const u8,
        name: []const u8,
        input: []const u8,
    },
    tool_result: struct {
        id: []const u8,
        name: []const u8,
        output: []const u8,
        is_error: bool = false,
        exit_loop: bool = false,
    },
    file: struct {
        url: []const u8,
        media_type: []const u8,
        filename: []const u8,
    },
    provider_data: struct {
        provider: []const u8,
        data: []const u8,
    },

    pub fn textPart(text: []const u8) Part {
        return .{ .text = text };
    }

    pub fn reasoningPart(text: []const u8, signature: []const u8) Part {
        return .{ .reasoning = .{ .text = text, .signature = signature } };
    }

    pub fn imagePart(url: []const u8, media_type: []const u8) Part {
        return .{ .image = .{ .url = url, .media_type = media_type } };
    }

    pub fn toolCallPart(id: []const u8, name: []const u8, input: []const u8) Part {
        return .{ .tool_call = .{ .id = id, .name = name, .input = input } };
    }

    pub fn toolResultPart(id: []const u8, name: []const u8, output: []const u8) Part {
        return .{ .tool_result = .{ .id = id, .name = name, .output = output } };
    }

    pub fn filePart(url: []const u8, media_type: []const u8, filename: []const u8) Part {
        return .{ .file = .{ .url = url, .media_type = media_type, .filename = filename } };
    }

    pub fn providerDataPart(provider: []const u8, data: []const u8) Part {
        return .{ .provider_data = .{ .provider = provider, .data = data } };
    }
};

pub const PartType = std.meta.Tag(Part);

pub const Message = struct {
    role: Role,
    content: []const Part = &.{},
    single: ?Part = null,

    pub fn parts(self: *const Message) []const Part {
        if (self.single != null) return @as(*const [1]Part, @ptrCast(&self.single.?));
        return self.content;
    }

    pub fn text(self: Message) []const u8 {
        for (self.parts()) |p| {
            switch (p) {
                .text => |value| return value,
                else => {},
            }
        }
        return "";
    }

    pub fn joinedText(self: Message, alloc: std.mem.Allocator) ![]u8 {
        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(alloc);
        for (self.parts()) |part| if (part == .text) try joined.appendSlice(alloc, part.text);
        return joined.toOwnedSlice(alloc);
    }
};

pub fn SystemMessage(text: []const u8) Message {
    return .{ .role = .system, .single = Part.textPart(text) };
}

pub fn UserMessage(text: []const u8) Message {
    return .{ .role = .user, .single = Part.textPart(text) };
}

pub fn AssistantMessage(text: []const u8) Message {
    return .{ .role = .assistant, .single = Part.textPart(text) };
}

pub fn DeveloperMessage(text: []const u8) Message {
    return .{ .role = .developer, .single = Part.textPart(text) };
}

pub fn ToolMessage(call_id: []const u8, tool_name: []const u8, output: []const u8) Message {
    return .{
        .role = .tool,
        .single = Part.toolResultPart(call_id, tool_name, output),
    };
}

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    input: []const u8,
};

pub const ToolResult = struct {
    tool_call_id: []const u8,
    tool_name: []const u8,
    output: []const u8,
    is_error: bool = false,
    exit_loop: bool = false,
    image: ?ToolImage = null,
};

pub const ToolImage = struct {
    url: []const u8,
    media_type: []const u8,
};

pub const Usage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    total_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,

    pub fn add(self: *Usage, other: Usage) void {
        self.input_tokens += other.input_tokens;
        self.output_tokens += other.output_tokens;
        self.total_tokens += other.total_tokens;
        self.reasoning_tokens += other.reasoning_tokens;
        self.cache_read_tokens += other.cache_read_tokens;
        self.cache_write_tokens += other.cache_write_tokens;
    }

    pub fn since(self: Usage, previous: Usage) Usage {
        return .{
            .input_tokens = self.input_tokens -| previous.input_tokens,
            .output_tokens = self.output_tokens -| previous.output_tokens,
            .total_tokens = self.total_tokens -| previous.total_tokens,
            .reasoning_tokens = self.reasoning_tokens -| previous.reasoning_tokens,
            .cache_read_tokens = self.cache_read_tokens -| previous.cache_read_tokens,
            .cache_write_tokens = self.cache_write_tokens -| previous.cache_write_tokens,
        };
    }

    pub fn contextTokens(self: Usage) u64 {
        return self.input_tokens + self.cache_read_tokens + self.cache_write_tokens;
    }

    pub fn isZero(self: Usage) bool {
        return std.meta.eql(self, Usage{});
    }
};

pub const FinishReason = enum {
    stop,
    tool_calls,
    length,
    content_filter,
    err,
    other,

    pub fn string(self: FinishReason) []const u8 {
        return switch (self) {
            .stop => "stop",
            .tool_calls => "tool-calls",
            .length => "length",
            .content_filter => "content_filter",
            .err => "error",
            .other => "other",
        };
    }
};

pub const StreamChunkType = enum {
    text,
    reasoning,
    tool_call,
    tool_call_delta,
    tool_call_streaming_start,
    tool_result,
    step_finish,
    finish,
    err,
};

pub const StreamChunk = struct {
    type: StreamChunkType,

    text: []const u8 = "",
    tool_call_id: []const u8 = "",
    tool_name: []const u8 = "",
    tool_input: []const u8 = "",
    tool_output: []const u8 = "",
    number: usize = 0,

    finish_reason: ?FinishReason = null,
    usage: ?Usage = null,
    response: ?ResponseMetadata = null,
    err: ?anyerror = null,
};

pub const ResponseMetadata = struct {
    id: []const u8 = "",
    model: []const u8 = "",
};

pub const Source = struct {
    id: []const u8 = "",
    type: []const u8 = "",
    url: []const u8 = "",
    title: []const u8 = "",
    start_index: usize = 0,
    end_index: usize = 0,
};

pub const StepResult = struct {
    number: usize,
    text: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    tool_results: []const ToolResult = &.{},
    finish_reason: FinishReason = .other,
    usage: Usage = .{},
    response: ResponseMetadata = .{},

    pub fn deinit(self: StepResult, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        alloc.free(self.reasoning);
        for (self.tool_calls) |call| {
            alloc.free(call.id);
            alloc.free(call.name);
            alloc.free(call.input);
        }
        alloc.free(self.tool_calls);
        for (self.tool_results) |result| {
            alloc.free(result.tool_call_id);
            alloc.free(result.tool_name);
            alloc.free(result.output);
            if (result.image) |image| {
                alloc.free(image.url);
                alloc.free(image.media_type);
            }
        }
        alloc.free(self.tool_results);
        alloc.free(self.response.id);
        alloc.free(self.response.model);
    }
};

pub const TextResult = struct {
    text: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    steps: []const StepResult = &.{},
    total_usage: Usage = .{},
    finish_reason: FinishReason = .other,
    response: ResponseMetadata = .{},
    sources: []const Source = &.{},
    steps_exhausted: bool = false,
    messages: []const Message = &.{},

    pub fn deinit(self: *TextResult, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        alloc.free(self.reasoning);
        alloc.free(self.tool_calls);
        for (self.steps) |step| step.deinit(alloc);
        alloc.free(self.steps);
        alloc.free(self.response.id);
        alloc.free(self.response.model);
        for (self.messages) |msg| freeMessage(alloc, msg);
        alloc.free(self.messages);
        self.* = .{};
    }
};

pub fn freePart(alloc: std.mem.Allocator, part: Part) void {
    switch (part) {
        .text => |text| alloc.free(text),
        .reasoning => |reasoning| {
            alloc.free(reasoning.text);
            alloc.free(reasoning.signature);
        },
        .image => |image| {
            alloc.free(image.url);
            alloc.free(image.media_type);
            alloc.free(image.detail);
        },
        .tool_call => |call| {
            alloc.free(call.id);
            alloc.free(call.name);
            alloc.free(call.input);
        },
        .tool_result => |result| {
            alloc.free(result.id);
            alloc.free(result.name);
            alloc.free(result.output);
        },
        .file => |file| {
            alloc.free(file.url);
            alloc.free(file.media_type);
            alloc.free(file.filename);
        },
        .provider_data => |value| {
            alloc.free(value.provider);
            alloc.free(value.data);
        },
    }
}

pub fn freeMessage(alloc: std.mem.Allocator, msg: Message) void {
    for (msg.parts()) |part| freePart(alloc, part);
    alloc.free(msg.content);
}

pub fn ObjectResult(comptime T: type) type {
    return struct {
        object: T,
        usage: Usage = .{},
        finish_reason: FinishReason = .other,
        response: ResponseMetadata = .{},
        steps: usize = 1,
        arena: std.heap.ArenaAllocator,

        pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            alloc.free(self.response.id);
            alloc.free(self.response.model);
            self.response = .{};
            self.arena.deinit();
        }
    };
}

pub const EmbedResult = struct {
    embeddings: []const []const f64 = &.{},
    usage: Usage = .{},

    pub fn deinit(self: *EmbedResult, alloc: std.mem.Allocator) void {
        for (self.embeddings) |embedding| alloc.free(embedding);
        alloc.free(self.embeddings);
        self.* = .{};
    }
};

pub const ImageData = struct {
    data: []const u8,
    media_type: []const u8,
};

pub const ImageResult = struct {
    images: []const ImageData = &.{},
    usage: Usage = .{},

    pub fn deinit(self: *ImageResult, alloc: std.mem.Allocator) void {
        for (self.images) |image| {
            alloc.free(image.data);
            alloc.free(image.media_type);
        }
        alloc.free(self.images);
        self.* = .{};
    }
};

pub const ToolOutput = struct {
    content: []const u8,
    is_error: bool = false,
    exit_loop: bool = false,
    image: ?ToolImage = null,
};

pub const ToolExecuteFn = *const fn (ctx: ?*anyopaque, alloc: std.mem.Allocator, io: std.Io, call: ToolCall) anyerror!ToolOutput;

pub const Tool = struct {
    name: []const u8,
    description: []const u8 = "",
    input_schema: []const u8 = "{}",
    execute: ?ToolExecuteFn = null,
    execute_ctx: ?*anyopaque = null,

    pub fn run(self: Tool, alloc: std.mem.Allocator, io: std.Io, call: ToolCall) anyerror!ToolOutput {
        const exec = self.execute orelse return error.ToolHasNoExecute;
        return exec(self.execute_ctx, alloc, io, call);
    }
};

pub const ResponseFormat = struct {
    name: []const u8 = "response",
    schema: []const u8,
};
