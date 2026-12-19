//! Conversation compaction: pick a safe cut point, request a structured summary,
//! reinstall it with carried-over file lists, and track auto-compact and retry state.
const std = @import("std");
const sdk = @import("blitz-sdk");
const agent_run = @import("agent_run.zig");
const models = @import("models");
const util = @import("util.zig");

pub const SUMMARY_SYSTEM_PROMPT =
    \\You are a context summarization assistant. Your task is to read a conversation between a user and an AI assistant, then produce a structured summary following the exact format specified.
    \\
    \\Do NOT continue the conversation. Do NOT respond to any questions in the conversation. ONLY output the structured summary.
    \\
;

pub const SUMMARIZATION_PROMPT =
    \\The messages above are a conversation to summarize. Create a structured context checkpoint summary that another LLM will use to continue the work.
    \\
    \\Use this EXACT format:
    \\
    \\## Goal
    \\[What is the user trying to accomplish? Can be multiple items if the session covers different tasks.]
    \\
    \\## Constraints & Preferences
    \\- [Any constraints, preferences, or requirements mentioned by user]
    \\- [Or "(none)" if none were mentioned]
    \\
    \\## Progress
    \\### Done
    \\- [x] [Completed tasks/changes]
    \\
    \\### In Progress
    \\- [ ] [Current work]
    \\
    \\### Blocked
    \\- [Issues preventing progress, if any]
    \\
    \\## Key Decisions
    \\- **[Decision]**: [Brief rationale]
    \\
    \\## Next Steps
    \\1. [Ordered list of what should happen next]
    \\
    \\## Critical Context
    \\- [Any data, examples, or references needed to continue]
    \\- [Or "(none)" if not applicable]
    \\
    \\## Relevant skills
    \\1. [Ordered list of skills, which are "suggested" to load]
    \\2. [Or "(none)" if not applicable]
    \\
    \\Rules:
    \\- Keep each section concise. Preserve exact file paths, function names, and error messages.
    \\- If the conversation contains an earlier checkpoint summary, merge its content into the matching sections instead of duplicating or nesting it.
    \\- Do not add meta commentary about this summarization request; describe the work itself.
    \\
;

const SPLIT_TURN_PROMPT =
    \\
    \\The conversation is cut in the middle of a turn: the messages after the cut are kept verbatim, but the user request that started the turn is not. Add this section after "## Goal":
    \\
    \\## Current Request
    \\[The latest user request above, quoted verbatim when short, with the progress made on it and the findings needed to understand the later work. Do not infer the later messages.]
    \\
;

pub const SUMMARY_PREFIX =
    \\This message is an automatically generated checkpoint condensing an earlier span of this conversation. The messages after it are the most recent part, kept verbatim.
    \\You also have access to the state of the tools that were used before the checkpoint.
    \\Continue the task from the most recent messages; where they differ from this summary, they win. Do not re-introduce or restart the work. If asked about missing context, say earlier messages were condensed into this summary.
    \\Here is the checkpoint summary:
    \\
;

const READ_FILES_TAG = "read-files";
const MODIFIED_FILES_TAG = "modified-files";

pub const KEEP_RECENT_TOKENS: u64 = 1024 * 16;
pub const COMPACT_HEAD_CHARS: usize = 4096;
pub const COMPACT_TAIL_CHARS: usize = 1024;
pub const RESERVE_TOKENS: u64 = 1024 * 16;
pub const IMAGE_ESTIMATE_TOKENS: u64 = 4096;
pub const TIMEOUT_MS: u64 = 5 * 60_000;
const COMPACT_RETRY_BASE_MS: u64 = 30_000;
const COMPACT_RETRY_MAX_MS: u64 = 10 * 60_000;
const COMPACT_MAX_CONSECUTIVE_FAILURES: u32 = 5;

pub const Request = enum(u8) {
    none,
    auto,
    external,
};

pub const State = struct {
    requested: std.atomic.Value(Request) = .init(.none),
    estimated_input_tokens: u64 = 0,
    last_compacted_message_count: usize = 0,
    last_compacted_estimate: u64 = 0,
    must_progress_past_message_count: usize = 0,
    continue_after: bool = true,
    completed_continue_after: ?bool = null,
    completion_count: std.atomic.Value(usize) = .init(0),
    failure_count: u32 = 0,
    retry_after_ns: i128 = 0,

    pub fn request(self: *State, reason: Request) void {
        self.requested.store(reason, .release);
    }

    pub fn resetInFlight(self: *State) void {
        self.estimated_input_tokens = 0;
        self.continue_after = true;
    }

    pub fn noteFailure(self: *State, now_ns: i128, err: anyerror) void {
        if (err == error.Canceled) return;
        self.failure_count = @min(self.failure_count + 1, COMPACT_MAX_CONSECUTIVE_FAILURES);
        const backoff = @min(
            COMPACT_RETRY_BASE_MS * (@as(u64, 1) << @intCast(self.failure_count -| 1)),
            COMPACT_RETRY_MAX_MS,
        );
        self.retry_after_ns = now_ns + @as(i128, backoff) * std.time.ns_per_ms;
    }

    pub fn noteSuccess(self: *State) void {
        self.failure_count = 0;
        self.retry_after_ns = 0;
    }

    fn coolingDown(self: *const State, now_ns: i128) bool {
        return self.failure_count > 0 and now_ns < self.retry_after_ns;
    }

    fn exhausted(self: *const State) bool {
        return self.failure_count >= COMPACT_MAX_CONSECUTIVE_FAILURES;
    }

    pub fn shouldStart(self: *const State, message_count: usize, estimate: u64, context_limit: u64, now_ns: i128) bool {
        if (self.requested.load(.acquire) == .external) return true;
        if (self.coolingDown(now_ns)) return false;
        if (self.exhausted()) return false;
        if (self.must_progress_past_message_count != 0 and message_count <= self.must_progress_past_message_count) return false;
        if (message_count <= 3) return false;
        if (self.last_compacted_message_count == message_count and self.last_compacted_estimate >= autoCompactLimit(context_limit)) return false;
        return estimate >= autoCompactLimit(context_limit);
    }
};

pub const Outcome = struct {
    messages: agent_run.OwnedMessages,
    usage: sdk.Usage,

    pub fn deinit(self: *Outcome) void {
        self.messages.deinit();
        self.* = undefined;
    }
};

pub const Task = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    model: *models.Model,
    tools: []const sdk.Tool,
    messages: []const sdk.Message,
    force: bool,
    cache_key: ?[]const u8 = null,
    max_output_tokens: u32 = 0,
    cancellation: sdk.CancellationToken = .{},
    finished: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    result: ?Outcome = null,
    failure: ?anyerror = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, model: *models.Model, tools: []const sdk.Tool, messages: []const sdk.Message, force: bool) Task {
        return .{ .alloc = alloc, .io = io, .model = model, .tools = tools, .messages = messages, .force = force };
    }

    pub fn start(self: *Task) void {
        self.finished.store(false, .release);
        self.future = std.Io.concurrent(self.io, run, .{self}) catch {
            run(self);
            return;
        };
    }

    pub fn isFinished(self: *const Task) bool {
        return self.finished.load(.acquire);
    }

    pub fn cancel(self: *Task) void {
        self.cancellation.cancel(self.io);
    }

    pub fn wait(self: *Task) void {
        if (self.future) |*future| future.await(self.io);
        self.future = null;
    }

    pub fn takeOutcome(self: *Task) ?Outcome {
        self.wait();
        const result = self.result;
        self.result = null;
        return result;
    }

    pub fn deinit(self: *Task) void {
        self.cancel();
        self.wait();
        if (self.result) |*result| result.deinit();
        self.* = undefined;
    }

    fn run(self: *Task) void {
        defer self.finished.store(true, .release);
        self.result = switch (self.model.*) {
            .response => |*model| compactResponses(self.alloc, self.io, model, self.tools, self.messages, &self.cancellation, self.cache_key),
            inline else => |*model| compactOrdinary(self.alloc, self.io, model.languageModel(), self.messages, &self.cancellation, self.force, self.cache_key, self.max_output_tokens),
        } catch |err| {
            if (!@import("builtin").is_test) std.log.scoped(.compact).warn("compaction failed for {s}: {s}", .{ self.model.languageModel().modelId(), @errorName(err) });
            self.failure = err;
            return;
        };
    }
};

pub fn autoCompactLimit(context_limit: u64) u64 {
    return context_limit -| RESERVE_TOKENS;
}

pub fn estimateNextRequestTokens(model_id: []const u8, tools: []const sdk.Tool, messages: []const sdk.Message) u64 {
    return estimateRequestTokens(model_id, tools, messages, true);
}

pub fn estimateRequestTokens(model_id: []const u8, tools: []const sdk.Tool, messages: []const sdk.Message, replay_reasoning: bool) u64 {
    var bytes: u64 = model_id.len;
    for (tools) |tool| {
        bytes += tool.name.len;
        bytes += tool.description.len;
        bytes += tool.input_schema.len;
    }
    for (messages) |message| bytes += messageBytes(message, replay_reasoning);
    return approxTokens(bytes);
}

pub fn computeCutIndex(messages: []const sdk.Message) usize {
    var accumulated: u64 = 0;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const message = messages[i];
        if (message.role == .system or isSummaryMessage(message)) continue;
        accumulated += approxTokens(messageBytes(message, true));
        if (accumulated < KEEP_RECENT_TOKENS) continue;
        var cut = i;
        while (cut < messages.len) : (cut += 1) {
            if (isCutPoint(messages[cut])) return cut;
        }
        return 0;
    }
    return 0;
}

pub fn computeForcedCutIndex(messages: []const sdk.Message) usize {
    for (messages) |message| if (message.role != .system) return messages.len;
    return 0;
}

pub fn buildCompactPrompt(alloc: std.mem.Allocator, io: std.Io, messages: []const sdk.Message, cut_index: usize) ![]const sdk.Message {
    var transcript: std.Io.Writer.Allocating = .init(alloc);
    errdefer transcript.deinit();
    try transcript.writer.writeAll("<conversation>\n");
    for (messages[0..cut_index]) |message| {
        if (message.role == .system) continue;
        try writeMessageForSummary(&transcript.writer, io, alloc, message);
        try transcript.writer.writeAll("\n\n");
    }
    try transcript.writer.writeAll("</conversation>\n\n");
    try transcript.writer.writeAll(SUMMARIZATION_PROMPT);
    if (splitsTurn(messages, cut_index)) try transcript.writer.writeAll(SPLIT_TURN_PROMPT);
    const text = try transcript.toOwnedSlice();
    const prompt = try alloc.alloc(sdk.Message, 2);
    prompt[0] = sdk.SystemMessage(SUMMARY_SYSTEM_PROMPT);
    prompt[1] = sdk.UserMessage(text);
    return prompt;
}

fn installSummaryAt(alloc: std.mem.Allocator, messages: []const sdk.Message, summary: []const u8, cut_index: usize) !agent_run.OwnedMessages {
    var next: std.ArrayList(sdk.Message) = .empty;
    defer next.deinit(alloc);
    if (findSystemMessage(messages)) |system| try next.append(alloc, system);
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const file_lists = try collectFileLists(scratch.allocator(), messages[0..cut_index]);
    const summary_text = try formatSummaryText(alloc, summary, file_lists);
    defer alloc.free(summary_text);
    try next.append(alloc, sdk.UserMessage(summary_text));
    for (messages[cut_index..]) |message| {
        if (message.role != .system) try next.append(alloc, message);
    }
    return agent_run.OwnedMessages.clone(alloc, next.items);
}

const FileLists = struct {
    read: std.ArrayList([]const u8) = .empty,
    modified: std.ArrayList([]const u8) = .empty,
};

fn collectFileLists(alloc: std.mem.Allocator, messages: []const sdk.Message) !FileLists {
    var lists: FileLists = .{};
    for (messages) |message| {
        if (isSummaryMessage(message)) {
            for (message.parts()) |part| switch (part) {
                .text => |text| try carryFileTags(alloc, text, &lists),
                else => {},
            };
            continue;
        }
        for (message.parts()) |part| switch (part) {
            .tool_call => |call| {
                if (isPatchToolName(call.name)) try collectPatchTargets(alloc, call.input, &lists.modified);
                const path = toolFilePath(alloc, call.input) orelse continue;
                if (isMutatingToolName(call.name)) {
                    try appendFileOp(&lists.modified, alloc, path);
                } else if (isReadingToolName(call.name)) {
                    try appendFileOp(&lists.read, alloc, path);
                }
            },
            else => {},
        };
    }
    return lists;
}

fn appendFileOp(list: *std.ArrayList([]const u8), alloc: std.mem.Allocator, path: []const u8) !void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, path)) return;
    try list.append(alloc, try alloc.dupe(u8, path));
}

fn toolFilePath(alloc: std.mem.Allocator, input: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, input, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    for ([_][]const u8{ "file_path", "path" }) |key| {
        const value = parsed.value.object.get(key) orelse continue;
        if (value != .string) continue;
        const path = std.mem.trim(u8, value.string, " \t\r\n");
        if (path.len == 0) continue;
        if (std.mem.indexOfAny(u8, path, "\n\r") != null) continue;
        if (std.mem.startsWith(u8, path, "http://") or std.mem.startsWith(u8, path, "https://")) continue;
        return alloc.dupe(u8, path) catch null;
    }
    return null;
}

fn isPatchToolName(name: []const u8) bool {
    return containsIgnoreCase(name, "patch");
}

fn isMutatingToolName(name: []const u8) bool {
    return containsIgnoreCase(name, "write") or
        containsIgnoreCase(name, "edit") or
        containsIgnoreCase(name, "patch");
}

fn isReadingToolName(name: []const u8) bool {
    return containsIgnoreCase(name, "read");
}

fn collectPatchTargets(alloc: std.mem.Allocator, input: []const u8, modified: *std.ArrayList([]const u8)) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, input, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const value = parsed.value.object.get("patch") orelse return;
    if (value != .string) return;
    var lines = std.mem.splitScalar(u8, value.string, '\n');
    while (lines.next()) |line| {
        const path = patchEnvelopePath(line) orelse continue;
        try appendFileOp(modified, alloc, path);
    }
}

fn patchEnvelopePath(line: []const u8) ?[]const u8 {
    const headers = [_][]const u8{ "*** Add File: ", "*** Update File: ", "*** Delete File: ", "*** Move to: " };
    for (headers) |header| {
        if (!std.mem.startsWith(u8, line, header)) continue;
        const path = std.mem.trim(u8, line[header.len..], " \t\r");
        if (path.len == 0) return null;
        return path;
    }
    return null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn carryFileTags(alloc: std.mem.Allocator, text: []const u8, lists: *FileLists) !void {
    try extractFileTag(alloc, text, READ_FILES_TAG, &lists.read);
    try extractFileTag(alloc, text, MODIFIED_FILES_TAG, &lists.modified);
}

fn extractFileTag(alloc: std.mem.Allocator, text: []const u8, tag: []const u8, list: *std.ArrayList([]const u8)) !void {
    var open_buf: [64]u8 = undefined;
    var close_buf: [64]u8 = undefined;
    const open = std.fmt.bufPrint(&open_buf, "<{s}>", .{tag}) catch return;
    const close = std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}) catch return;
    const start = std.mem.lastIndexOf(u8, text, open) orelse return;
    const body_start = start + open.len;
    const end = std.mem.indexOf(u8, text[body_start..], close) orelse return;
    var lines = std.mem.splitScalar(u8, text[body_start .. body_start + end], '\n');
    while (lines.next()) |line| {
        const path = std.mem.trim(u8, line, " \t\r");
        if (path.len == 0) continue;
        try appendFileOp(list, alloc, path);
    }
}

fn formatSummaryText(alloc: std.mem.Allocator, summary: []const u8, lists: FileLists) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("{s}\n{s}", .{ SUMMARY_PREFIX, summary });
    try writeFileTag(&out.writer, READ_FILES_TAG, lists.read.items);
    try writeFileTag(&out.writer, MODIFIED_FILES_TAG, lists.modified.items);
    return out.toOwnedSlice();
}

fn writeFileTag(writer: *std.Io.Writer, tag: []const u8, paths: []const []const u8) !void {
    if (paths.len == 0) return;
    try writer.print("\n<{s}>", .{tag});
    for (paths) |path| try writer.print("\n{s}", .{path});
    try writer.print("\n</{s}>", .{tag});
}

pub fn installResponseParts(alloc: std.mem.Allocator, messages: []const sdk.Message, parts: []const sdk.Part) !agent_run.OwnedMessages {
    var next: std.ArrayList(sdk.Message) = .empty;
    defer next.deinit(alloc);
    if (findSystemMessage(messages)) |system| try next.append(alloc, system);
    try next.append(alloc, .{ .role = .assistant, .content = parts });
    return agent_run.OwnedMessages.clone(alloc, next.items);
}

pub fn compactOrdinary(
    alloc: std.mem.Allocator,
    io: std.Io,
    model: sdk.LanguageModel,
    messages: []const sdk.Message,
    cancellation: ?*sdk.CancellationToken,
    force: bool,
    cache_key: ?[]const u8,
    max_output_tokens: u32,
) !Outcome {
    const cut_index = if (force) computeForcedCutIndex(messages) else computeCutIndex(messages);
    if (cut_index == 0) return error.NothingToCompact;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const prompt = try buildCompactPrompt(scratch.allocator(), io, messages, cut_index);
    const result = try sdk.complete(scratch.allocator(), io, model, .{
        .system = SUMMARY_SYSTEM_PROMPT,
        .messages = prompt[1..],
        .max_steps = 1,
        .max_output_tokens = max_output_tokens,
        .hooks = .{ .on_provider_error = logProviderError },
        .timeout_ms = TIMEOUT_MS,
        .cancellation = cancellation,
        .cache_key = cache_key,
    });
    if (result.finish_reason == .length) return error.SummaryTruncated;
    if (std.mem.trim(u8, result.text, " \t\r\n").len == 0) return error.SummaryEmpty;
    return .{
        .messages = try installSummaryAt(alloc, messages, result.text, cut_index),
        .usage = result.total_usage,
    };
}

pub fn compactResponses(
    alloc: std.mem.Allocator,
    io: std.Io,
    model: *sdk.responses.Chat,
    tools: []const sdk.Tool,
    messages: []const sdk.Message,
    cancellation: ?*sdk.CancellationToken,
    cache_key: ?[]const u8,
) !Outcome {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const result = try model.compact(scratch.allocator(), io, .{
        .messages = messages,
        .tools = tools,
        .on_provider_error = logProviderError,
        .timeout_ms = TIMEOUT_MS,
        .cancellation = cancellation,
        .cache_key = cache_key,
    }, null, 2);
    return .{
        .messages = try installResponseParts(alloc, messages, result.parts),
        .usage = result.usage,
    };
}

fn logProviderError(_: ?*anyopaque, info: sdk.options.ProviderErrorInfo) void {
    if (!@import("builtin").is_test) std.log.scoped(.compact).warn("provider error status={d} retry={any}: {s}", .{ info.status_code, info.will_retry, info.response_body });
}

fn messageBytes(message: sdk.Message, replay_reasoning: bool) u64 {
    var bytes: u64 = message.role.string().len + 8;
    for (message.parts()) |part| {
        if (part == .reasoning and !replay_reasoning) continue;
        bytes += partBytes(part);
    }
    return bytes;
}

fn partBytes(part: sdk.Part) u64 {
    return switch (part) {
        .text => |text| text.len,
        .reasoning => |reasoning| reasoning.text.len,
        .image => IMAGE_ESTIMATE_TOKENS * 3,
        .tool_call => |call| call.id.len + call.name.len + call.input.len,
        .tool_result => |result| result.id.len + result.name.len + result.output.len + 16,
        .file => |file| file.url.len + file.media_type.len + file.filename.len,
        .provider_data => |data| data.provider.len + sdk.reasoning.providerBytes(data.data),
    };
}

fn approxTokens(bytes: u64) u64 {
    return @max(1, (bytes + 2) / 3);
}

fn isCutPoint(message: sdk.Message) bool {
    if (message.role == .system or message.role == .tool or isSummaryMessage(message)) return false;
    return true;
}

pub fn isSummaryMessage(message: sdk.Message) bool {
    for (message.parts()) |part| switch (part) {
        .text => |text| if (std.mem.startsWith(u8, text, SUMMARY_PREFIX)) return true,
        else => {},
    };
    return false;
}

pub fn handoffMarkdown(alloc: std.mem.Allocator, messages: []const sdk.Message) !?[]u8 {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const text = messages[i].text();
        if (!std.mem.startsWith(u8, text, SUMMARY_PREFIX)) continue;

        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        var lists: FileLists = .{};
        try carryFileTags(scratch.allocator(), text, &lists);

        var body = text[SUMMARY_PREFIX.len..];
        inline for (.{ READ_FILES_TAG, MODIFIED_FILES_TAG }) |tag| {
            if (std.mem.lastIndexOf(u8, body, "<" ++ tag ++ ">")) |at| body = body[0..at];
        }

        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        try out.writer.writeAll(std.mem.trim(u8, body, " \t\r\n"));
        inline for (.{ "Read files", "Modified files" }, .{ lists.read.items, lists.modified.items }) |title, paths| {
            if (paths.len > 0) try out.writer.writeAll("\n\n## " ++ title);
            for (paths) |path| try out.writer.print("\n- `{s}`", .{path});
        }
        return try out.toOwnedSlice();
    }
    return null;
}

fn findSystemMessage(messages: []const sdk.Message) ?sdk.Message {
    for (messages) |message| if (message.role == .system) return message;
    return null;
}

fn splitsTurn(messages: []const sdk.Message, cut_index: usize) bool {
    for (messages[cut_index..]) |message| {
        if (message.role == .user and std.mem.startsWith(u8, message.text(), "<system-reminder>")) continue;
        return message.role != .user;
    }
    return false;
}

fn writeMessageForSummary(writer: *std.Io.Writer, io: std.Io, alloc: std.mem.Allocator, message: sdk.Message) !void {
    switch (message.role) {
        .system, .developer => {},
        .user => for (message.parts()) |part| switch (part) {
            .text => |text| {
                if (text.len == 0) continue;
                try writer.writeAll("[User]: ");
                try writer.writeAll(text);
                try writer.writeByte('\n');
            },
            .image => |image| try writer.print("[Image {s}, {d} bytes]\n", .{ image.media_type, image.url.len }),
            .file => |file| try writer.print("[File {s}, {s}]\n", .{ file.filename, file.media_type }),
            else => {},
        },
        .assistant => for (message.parts()) |part| switch (part) {
            .reasoning => |reasoning| {
                if (reasoning.text.len == 0) continue;
                try writer.writeAll("[Assistant thinking]: ");
                try writer.writeAll(reasoning.text);
                try writer.writeByte('\n');
            },
            .text => |text| {
                if (text.len == 0) continue;
                try writer.writeAll("[Assistant]: ");
                try writer.writeAll(text);
                try writer.writeByte('\n');
            },
            .tool_call => |call| try writer.print("[Assistant tool calls]: {s}({s})\n", .{ call.name, call.input }),
            else => {},
        },
        .tool => for (message.parts()) |part| switch (part) {
            .tool_result => |result| try writeToolResult(writer, io, alloc, result),
            else => {},
        },
    }
}

fn writeToolResult(writer: *std.Io.Writer, io: std.Io, alloc: std.mem.Allocator, result: anytype) !void {
    try writer.print("[Tool result {s}{s}]: ", .{ result.name, if (result.is_error) " error" else "" });
    const output = result.output;
    const spill_tail = readSpillTail(io, alloc, output);
    defer if (spill_tail) |t| alloc.free(t);

    const owned = try util.sanitizeUtf8(alloc, output);
    defer alloc.free(owned);
    const bytes = owned;
    const total = utf8Count(bytes);
    if (total <= COMPACT_HEAD_CHARS + COMPACT_TAIL_CHARS and spill_tail == null) {
        try writer.writeAll(bytes);
    } else {
        const head = utf8Offset(bytes, COMPACT_HEAD_CHARS);
        const tail_start = utf8Offset(bytes, @min(total, @max(COMPACT_HEAD_CHARS, total - COMPACT_TAIL_CHARS)));
        try writer.writeAll(bytes[0..head]);
        if (tail_start > head) {
            try writer.writeAll("\n\n[... middle pruned ...]\n\n");
            try writer.writeAll(bytes[tail_start..]);
        }
        if (spill_tail) |tail| {
            try writer.writeAll("\n\n[spilled tail]: ");
            try writer.writeAll(tail);
        }
    }
    try writer.writeByte('\n');
}

/// Count Unicode code points, clamping the walk so it never exceeds the slice.
fn utf8Count(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        i = @min(i + utf8SeqLen(s[i]), s.len);
        count += 1;
    }
    return count;
}

/// Byte offset after the first `count` code points, clamped to the slice end.
fn utf8Offset(s: []const u8, count: usize) usize {
    var i: usize = 0;
    var seen: usize = 0;
    while (i < s.len and seen < count) {
        i = @min(i + utf8SeqLen(s[i]), s.len);
        seen += 1;
    }
    return i;
}

fn utf8SeqLen(b: u8) usize {
    return if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
}

/// Detect a spill locator path embedded in a truncated tool result and return
/// the tail of the spilled file (owned, sanitized, best-effort).
fn readSpillTail(io: std.Io, alloc: std.mem.Allocator, output: []const u8) ?[]const u8 {
    const marker = "Full result saved at: ";
    const idx = std.mem.indexOf(u8, output, marker) orelse return null;
    const start = idx + marker.len;
    if (start >= output.len) return null;
    const delim = std.mem.indexOf(u8, output[start..], " — ") orelse
        (std.mem.indexOfScalar(u8, output[start..], ' ') orelse return null);
    const path = std.mem.trim(u8, output[start .. start + delim], " ");
    if (path.len == 0) return null;
    if (std.mem.indexOf(u8, std.fs.path.basename(path), "blitz-spill-") == null) return null;

    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited64(64 * 1024 * 1024 + 1)) catch return null;
    defer alloc.free(raw);
    const content = util.sanitizeUtf8(alloc, raw) catch return null;
    defer alloc.free(content);
    const total = utf8Count(content);
    const tail_chars = @min(COMPACT_TAIL_CHARS, total);
    const tail_start = utf8Offset(content, total - tail_chars);
    return alloc.dupe(u8, content[tail_start..]) catch null;
}

test "installed summary lists distinct files from read and write calls" {
    const messages = [_]sdk.Message{
        sdk.SystemMessage("system"),
        sdk.UserMessage("work on files"),
        .{ .role = .assistant, .content = &.{
            sdk.Part.toolCallPart("c1", "read", "{\"file_path\": \"src/a.zig\"}"),
            sdk.Part.toolCallPart("c2", "write", "{\"file_path\": \"src/b.zig\"}"),
            sdk.Part.toolCallPart("c3", "write", "{\"file_path\": \"src/b.zig\"}"),
            sdk.Part.toolCallPart("c4", "patch", "{\"patch\": \"*** Update File: src/a.zig\\n*** Add File: src/d.zig\\n*** End Patch\"}"),
            sdk.Part.toolCallPart("c5", "bash", "{\"command\": \"ls\"}"),
            sdk.Part.toolCallPart("c6", "grep", "{\"pattern\": \"x\", \"file_path\": \"src\"}"),
            sdk.Part.toolCallPart("c7", "glob", "not json"),
            sdk.Part.toolCallPart("c8", "read", "{\"file_path\": \"https://example.com/f.zig\"}"),
            sdk.Part.toolCallPart("c9", "read", "{\"file_path\": \"we\\nird\"}"),
        } },
        sdk.UserMessage("recent"),
    };
    var outcome = try installSummaryAt(std.testing.allocator, &messages, "checkpoint", messages.len - 1);
    defer outcome.deinit();
    const summary = outcome.messages[1];
    try std.testing.expect(isSummaryMessage(summary));
    try std.testing.expectEqualStrings("recent", outcome.messages[outcome.messages.len - 1].text());
    const text = summary.text();
    try std.testing.expect(std.mem.indexOf(u8, text, "<read-files>\nsrc/a.zig\n</read-files>") != null);
    const handoff = (try handoffMarkdown(std.testing.allocator, outcome.messages)).?;
    defer std.testing.allocator.free(handoff);
    try std.testing.expect(std.mem.startsWith(u8, handoff, "checkpoint\n\n## Read files\n- `src/a.zig`"));
    try std.testing.expect(std.mem.indexOf(u8, handoff, "<read-files>") == null);
    try std.testing.expect(std.mem.endsWith(u8, text, "<modified-files>\nsrc/b.zig\nsrc/a.zig\nsrc/d.zig\n</modified-files>"));
    try std.testing.expectEqual(@as(usize, 3), outcome.messages.len);
}

test "second compaction carries previous checkpoint file tags forward" {
    const previous = try std.fmt.allocPrint(std.testing.allocator, "{s}\ncheckpoint\n<read-files>\nsrc/a.zig\n</read-files>\n<modified-files>\nsrc/b.zig\n</modified-files>", .{SUMMARY_PREFIX});
    defer std.testing.allocator.free(previous);
    const messages = [_]sdk.Message{
        sdk.SystemMessage("system"),
        sdk.UserMessage(previous),
        .{ .role = .assistant, .content = &.{
            sdk.Part.toolCallPart("c1", "edit", "{\"file_path\": \"src/c.zig\"}"),
        } },
        sdk.UserMessage("recent"),
    };
    var outcome = try installSummaryAt(std.testing.allocator, &messages, "new checkpoint", messages.len - 1);
    defer outcome.deinit();
    const text = outcome.messages[1].text();
    try std.testing.expect(std.mem.indexOf(u8, text, "<read-files>\nsrc/a.zig\n</read-files>") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "<modified-files>\nsrc/b.zig\nsrc/c.zig\n</modified-files>"));
    for (outcome.messages[2..]) |message| {
        try std.testing.expect(!isSummaryMessage(message));
    }
}

test "carry-forward binds to the installed tag block over echoed tag text" {
    const previous = try std.fmt.allocPrint(std.testing.allocator, "{s}\ncheckpoint\nthe plan mentions <read-files> handling below\n1. Run tests\n<read-files>\nsrc/old.zig\n</read-files>\n<modified-files>\nsrc/b.zig\n</modified-files>", .{SUMMARY_PREFIX});
    defer std.testing.allocator.free(previous);
    const messages = [_]sdk.Message{
        sdk.SystemMessage("system"),
        sdk.UserMessage(previous),
        .{ .role = .assistant, .content = &.{
            sdk.Part.toolCallPart("c1", "write", "{\"file_path\": \"src/new.zig\"}"),
        } },
        sdk.UserMessage("recent"),
    };
    var outcome = try installSummaryAt(std.testing.allocator, &messages, "new checkpoint", messages.len - 1);
    defer outcome.deinit();
    const text = outcome.messages[1].text();
    try std.testing.expect(std.mem.indexOf(u8, text, "<read-files>\nsrc/old.zig\n</read-files>") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Run tests") == null);
    try std.testing.expect(std.mem.endsWith(u8, text, "<modified-files>\nsrc/b.zig\nsrc/new.zig\n</modified-files>"));
}

test "summary without file-touched tool calls installs without tags" {
    const messages = [_]sdk.Message{
        sdk.SystemMessage("system"),
        sdk.UserMessage("plain conversation"),
        sdk.UserMessage("recent"),
    };
    var outcome = try installSummaryAt(std.testing.allocator, &messages, "plain checkpoint", messages.len - 1);
    defer outcome.deinit();
    const text = outcome.messages[1].text();
    try std.testing.expect(std.mem.endsWith(u8, text, "plain checkpoint"));
    try std.testing.expect(std.mem.indexOf(u8, text, "<read-files") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "<modified-files") == null);
}

test "ordinary SDK compaction generates and installs a summary" {
    const Fixture = struct {
        fn modelId(_: *anyopaque) []const u8 {
            return "fake";
        }

        fn generate(_: *anyopaque, alloc: std.mem.Allocator, _: std.Io, params: sdk.model.GenerateParams, _: ?*std.http.Client, _: u32) anyerror!*sdk.model.GenerateResult {
            try std.testing.expectEqualStrings("compaction-session", params.cache_key.?);
            try std.testing.expect(params.on_provider_error != null);
            try std.testing.expectEqualStrings(SUMMARY_SYSTEM_PROMPT, params.system);
            try std.testing.expectEqual(@as(usize, 1), params.messages.len);
            const result = try alloc.create(sdk.model.GenerateResult);
            result.* = .{ .text = try alloc.dupe(u8, "generated summary"), .finish_reason = .stop, .usage = .{ .input_tokens = 10, .output_tokens = 2, .total_tokens = 12 } };
            return result;
        }

        fn stream(ctx: *anyopaque, alloc: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, client: ?*std.http.Client, retries: u32, _: *sdk.model.StreamContext) anyerror!*sdk.model.GenerateResult {
            return generate(ctx, alloc, io, params, client, retries);
        }
    };

    const big: [70_000]u8 = @splat('x');
    const messages = [_]sdk.Message{ sdk.SystemMessage("system"), sdk.UserMessage(&big), sdk.UserMessage("recent") };
    var fixture: u8 = 0;
    const vtable = sdk.model.ModelVTable{ .model_id = Fixture.modelId, .generate = Fixture.generate, .stream = Fixture.stream };
    var outcome = try compactOrdinary(std.testing.allocator, std.testing.io, .{ .ctx = &fixture, .vtable = &vtable }, &messages, null, false, "compaction-session", 0);
    defer outcome.deinit();
    try std.testing.expectEqual(@as(u64, 12), outcome.usage.total_tokens);
    try std.testing.expect(std.mem.endsWith(u8, outcome.messages.messages[1].text(), "generated summary"));

    const small = [_]sdk.Message{ sdk.SystemMessage("system"), sdk.UserMessage("small conversation") };
    var forced = try compactOrdinary(std.testing.allocator, std.testing.io, .{ .ctx = &fixture, .vtable = &vtable }, &small, null, true, "compaction-session", 0);
    defer forced.deinit();
    try std.testing.expectEqual(@as(usize, 2), forced.messages.messages.len);
    try std.testing.expect(std.mem.endsWith(u8, forced.messages.messages[1].text(), "generated summary"));
}

test "reasoning replay signatures do not inflate context or cut points" {
    const tail: [60_000]u8 = @splat('x');
    const signature: [900_000]u8 = @splat('s');
    const plain = [_]sdk.Message{
        sdk.SystemMessage("system"),
        sdk.UserMessage(&tail),
        .{ .role = .assistant, .content = &.{sdk.Part.reasoningPart("thinking", "")} },
    };
    const signed = [_]sdk.Message{
        sdk.SystemMessage("system"),
        sdk.UserMessage(&tail),
        .{ .role = .assistant, .content = &.{sdk.Part.reasoningPart("thinking", &signature)} },
    };
    try std.testing.expectEqual(estimateNextRequestTokens("model", &.{}, &plain), estimateNextRequestTokens("model", &.{}, &signed));
    const cut = computeCutIndex(&plain);
    try std.testing.expect(cut > 0);
    try std.testing.expectEqual(cut, computeCutIndex(&signed));
}
test "context estimates follow reasoning replay settings" {
    const thinking: [8000]u8 = @splat('t');
    const plain = [_]sdk.Message{sdk.AssistantMessage("answer")};
    const traced = [_]sdk.Message{.{ .role = .assistant, .content = &.{ .{ .text = "answer" }, sdk.Part.reasoningPart(&thinking, "signature") } }};
    try std.testing.expectEqual(estimateRequestTokens("model", &.{}, &plain, false), estimateRequestTokens("model", &.{}, &traced, false));
    try std.testing.expect(estimateRequestTokens("model", &.{}, &traced, true) > estimateRequestTokens("model", &.{}, &plain, true));
}
