//! Single conversation agent. Agent owns identity, model settings, message
//! history, tools, usage accounting, and the run and compaction tasks that
//! stream responses and shrink context.
const std = @import("std");
const sdk = @import("blitz-sdk");
const models = @import("models");
const agent_run = @import("agent_run.zig");
const compact = @import("compact.zig");
const inject = @import("inject.zig");
pub const state = @import("agent-state");

const stream_timeout_ms: u64 = 5 * 60 * 1000;
const stream_idle_timeout_ms: u64 = 120 * 1000;

const PrepareHook = *const fn (?*anyopaque, sdk.options.PrepareStepInfo) anyerror!sdk.options.PrepareStepResult;
const ToolCallHook = *const fn (?*anyopaque, sdk.options.ToolCallInfo) void;
const StopHook = *const fn (?*anyopaque, sdk.options.StopInfo) bool;

const LifetimeHooks = struct {
    reminder: ?*const fn (?*anyopaque, *Agent) anyerror!?[]const u8 = null,
    reminder_ctx: ?*anyopaque = null,
    refresh_tools: ?*const fn (?*anyopaque, *Agent) anyerror!void = null,
    refresh_tools_ctx: ?*anyopaque = null,
};

const RunHooks = struct {
    history: ?*const fn (?*anyopaque, sdk.options.HistoryChange, []const sdk.Message) anyerror!void = null,
    history_ctx: ?*anyopaque = null,
    prepare: ?PrepareHook = null,
    prepare_ctx: ?*anyopaque = null,
    tool_call: ?ToolCallHook = null,
    tool_call_ctx: ?*anyopaque = null,
    stop: ?StopHook = null,
    stop_ctx: ?*anyopaque = null,
};

pub const Status = enum {
    idle,
    running,
    retrying,
    compacting,
    complete,
    failed,
    canceled,
};

pub const Activity = enum { idle, processing, thinking, writing, calling, retrying };

pub const ContextState = struct {
    tokens: u64 = 0,
    from_provider: bool = false,
    estimate: u64 = 0,
};

pub const Identity = struct {
    type_idx: u8 = 0,
    name: []const u8 = "",
    task_description: []const u8 = "",
    parent: ?u32 = null,
    depth: u16 = 0,
    cwd: []const u8 = "",
    clean: bool = false,
};

pub const InitOptions = struct {
    identity: Identity = .{},
    context_limit: u64 = 128 * 1024,
};

pub const Flags = struct {
    cwd_seen: bool = false,
    agents_context_files_seen: bool = false,
    cancel: bool = false,
    turn_canceled: bool = false,
    overflow_recovery: bool = false,
    vision: bool = false,
};

pub const Agent = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    model: models.Model,
    reasoning_effort: models.ReasoningEffort = .medium,
    reasoning: bool = true,
    params: models.ModelParams = .{ .openai = .{} },
    metadata: std.heap.ArenaAllocator,
    tool_arena: std.heap.ArenaAllocator,
    injection_arena: std.heap.ArenaAllocator,
    step_arena: std.heap.ArenaAllocator,
    state_arena: std.heap.ArenaAllocator,
    injection_mutex: std.Io.Mutex = .init,
    queued_messages: std.ArrayList(sdk.Message) = .empty,
    compaction: compact.State = .{},
    messages: ?agent_run.OwnedMessages = null,
    history_gen: u64 = 0,
    journal: ?*@import("session_store.zig").Store = null,
    journal_id: u32 = 0,
    turn_checkpoint: usize = 0,
    tools: []const sdk.Tool = &.{},
    flags: Flags = .{},
    type_idx: u8,
    name: []const u8,
    task_description: []const u8,
    parent: ?u32,
    depth: u16,
    background: bool = false,
    clean: bool = false,
    /// reap() report consumed; survives until the next run restarts the agent
    reported_task_done: bool = false,
    cwd: []const u8,
    system_prompt: []const u8 = "",
    skill_catalog_digest: ?u64 = null,
    capability_catalog_digest: ?u64 = null,
    mcp_catalog_digest: ?u64 = null,
    started_mcps: std.ArrayList([]const u8) = .empty,
    agent_catalog_digest: ?u64 = null,
    lua_hook_digests: inject.LuaHookDigests = .{},
    lua_reload_generation_seen: u64 = 0,
    usage: sdk.Usage = .{},
    context_state: ContextState = .{},
    context_mutex: std.Io.Mutex = .init,
    compaction_handoff: ?[]u8 = null,
    context_limit: u64,
    status: Status = .idle,
    activity: Activity = .idle,
    last_error: ?anyerror = null,
    last_provider_retryable: bool = false,
    retry_count: u32 = 0,
    max_retries: u32 = 10,
    retry_delay_ms: u64 = 10_000,
    retry_at_ns: i128 = 0,
    provider_retry_after_ms: ?u64 = null,
    last_active_ns: std.atomic.Value(i64) = .init(0),
    stream_started_ns: i128 = 0,
    stream_output_bytes: u64 = 0,
    tokens_per_second: f32 = 0,
    stop_requested: std.atomic.Value(bool) = .init(false),
    lifetime: LifetimeHooks = .{},
    run_hooks: RunHooks = .{},
    tools_dirty: std.atomic.Value(bool) = .init(false),
    task: ?agent_run.RunTask = null,
    compact_task: ?compact.Task = null,
    resume_options: ?agent_run.OwnedOptions = null,
    cache_key: ?[]const u8 = null,
    turn_prompt: ?[]const u8 = null,
    run_model: ?sdk.LanguageModel = null,
    pending_model: ?models.Model = null,
    pending_vision: ?bool = null,
    pending_effort: ?models.ReasoningEffort = null,
    pending_reasoning: ?bool = null,
    pending_params: ?models.ModelParams = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, config: models.Config, options: InitOptions) !Agent {
        var metadata = std.heap.ArenaAllocator.init(alloc);
        errdefer metadata.deinit();
        const name = try metadata.allocator().dupe(u8, options.identity.name);
        const task_description = try metadata.allocator().dupe(u8, options.identity.task_description);
        const cwd = try metadata.allocator().dupe(u8, options.identity.cwd);
        const params = try config.params.clone(metadata.allocator());
        const model = try models.Model.init(alloc, config);
        var agent = Agent{
            .alloc = alloc,
            .io = io,
            .model = model,
            .params = params,
            .metadata = metadata,
            .tool_arena = std.heap.ArenaAllocator.init(alloc),
            .injection_arena = std.heap.ArenaAllocator.init(alloc),
            .step_arena = std.heap.ArenaAllocator.init(alloc),
            .state_arena = .init(alloc),
            .type_idx = options.identity.type_idx,
            .name = name,
            .task_description = task_description,
            .parent = options.identity.parent,
            .depth = options.identity.depth,
            .cwd = cwd,
            .clean = options.identity.clean,
            .context_limit = options.context_limit,
        };
        agent.reasoning_effort = config.reasoning_effort orelse agent.reasoning_effort;
        agent.reasoning = config.reasoning;
        agent.flags.vision = config.vision;
        return agent;
    }

    pub fn deinit(self: *Agent) void {
        if (self.resume_options) |*options| options.deinit();
        if (self.compact_task) |*task| task.deinit();
        if (self.task) |*task| task.deinit();
        if (self.messages) |*messages| messages.deinit();
        if (self.compaction_handoff) |handoff| self.alloc.free(handoff);
        if (self.pending_model) |*model| model.deinit();
        self.model.deinit();
        if (self.cache_key) |key| self.alloc.free(key);
        self.state_arena.deinit();
        self.step_arena.deinit();
        self.injection_arena.deinit();
        self.tool_arena.deinit();
        self.metadata.deinit();
        self.lua_hook_digests.map.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn setMessages(self: *Agent, messages: []const sdk.Message) !void {
        try self.replaceMessages(messages, .history_replace);
    }

    pub fn replaceMessages(self: *Agent, messages: []const sdk.Message, change: sdk.options.HistoryChange) !void {
        if (self.task != null) return error.RunInProgress;
        var owned = try agent_run.OwnedMessages.clone(self.alloc, messages);
        errdefer owned.deinit();
        try self.publishHistory(change, messages);
        if (self.messages) |*previous| previous.deinit();
        self.messages = owned;
        self.history_gen +%= 1;
        self.turn_checkpoint = 0;
    }

    pub fn setSystemPrompt(self: *Agent, prompt: []const u8) !void {
        self.system_prompt = try self.metadata.allocator().dupe(u8, prompt);
    }

    pub fn setTaskDescription(self: *Agent, task: []const u8) !void {
        self.task_description = try self.metadata.allocator().dupe(u8, task);
        try self.publishMetadata(.agent_update);
    }

    pub fn setCwd(self: *Agent, cwd: []const u8) !void {
        self.cwd = try self.metadata.allocator().dupe(u8, cwd);
        try self.publishMetadata(.agent_update);
        self.flags.cwd_seen = false;
        self.flags.agents_context_files_seen = false;
    }

    pub fn hasTool(self: *const Agent, name: []const u8) bool {
        for (self.tools) |tool| {
            if (std.mem.eql(u8, tool.name, name)) return true;
        }
        return false;
    }

    pub fn setTools(self: *Agent, tools: []const sdk.Tool) !void {
        if (self.task != null) return error.RunInProgress;
        try self.setToolsLive(tools);
    }

    pub fn setToolsLive(self: *Agent, tools: []const sdk.Tool) !void {
        _ = self.tool_arena.reset(.free_all);
        self.tools = &.{};
        const alloc = self.tool_arena.allocator();
        const cloned = try alloc.alloc(sdk.Tool, tools.len);
        for (tools, 0..) |tool, i| cloned[i] = .{
            .name = try alloc.dupe(u8, tool.name),
            .description = try alloc.dupe(u8, tool.description),
            .input_schema = try alloc.dupe(u8, tool.input_schema),
            .execute = tool.execute,
            .execute_ctx = tool.execute_ctx,
        };
        self.tools = cloned;
    }

    pub fn startMcp(self: *Agent, name: []const u8) !bool {
        for (self.started_mcps.items) |started| {
            if (std.mem.eql(u8, started, name)) return false;
        }
        const alloc = self.state_arena.allocator();
        try self.started_mcps.append(alloc, try alloc.dupe(u8, name));
        return true;
    }

    pub fn markToolsDirty(self: *Agent) void {
        self.tools_dirty.store(true, .release);
    }

    pub fn updateModel(self: *Agent, config: models.Config) !void {
        const params = try config.params.clone(self.metadata.allocator());
        const replacement = try models.Model.init(self.alloc, config);
        const effort = config.reasoning_effort orelse self.reasoning_effort;
        if (self.task != null or self.compact_task != null) {
            if (self.pending_model) |*stale| stale.deinit();
            self.pending_model = replacement;
            self.pending_effort = effort;
            self.pending_vision = config.vision;
            self.pending_reasoning = config.reasoning;
            self.pending_params = params;
            return;
        }
        self.reasoning_effort = effort;
        self.reasoning = config.reasoning;
        self.params = params;
        self.flags.vision = config.vision;
        self.installModel(replacement);
        self.markToolsDirty();
    }

    fn installModel(self: *Agent, replacement: models.Model) void {
        self.run_model = null;
        self.model.deinit();
        self.model = replacement;
        self.setContextState(.{});
    }

    pub fn applyPendingModel(self: *Agent) void {
        if (self.pending_model == null) return;
        if (self.task != null or self.compact_task != null) return;
        self.flags.vision = self.pending_vision.?;
        self.pending_vision = null;
        self.installModel(self.pending_model.?);
        self.pending_model = null;
        if (self.pending_effort) |effort| self.reasoning_effort = effort;
        self.pending_effort = null;
        if (self.pending_reasoning) |reasoning| self.reasoning = reasoning;
        self.pending_reasoning = null;
        if (self.pending_params) |params| self.params = params;
        self.pending_params = null;
        self.markToolsDirty();
    }

    pub fn history(self: *const Agent) []const sdk.Message {
        return if (self.messages) |messages| messages.messages else &.{};
    }

    pub fn queueMessages(self: *Agent, messages: []const sdk.Message) !void {
        self.injection_mutex.lockUncancelable(self.io);
        defer self.injection_mutex.unlock(self.io);
        if (self.queued_messages.items.len == 0) {
            _ = self.injection_arena.reset(.free_all);
            self.queued_messages = .empty;
        }
        const alloc = self.injection_arena.allocator();
        const cloned = try agent_run.cloneMessages(alloc, messages);
        try self.queued_messages.appendSlice(alloc, cloned);
    }

    pub fn start(self: *Agent, options: sdk.GenerateOptions) !void {
        if (self.resume_options) |*previous| previous.deinit();
        self.resume_options = try agent_run.OwnedOptions.clone(self.alloc, options);
        errdefer {
            self.resume_options.?.deinit();
            self.resume_options = null;
        }
        self.flags.overflow_recovery = false;
        try self.startModel(self.model.languageModel(), options);
    }

    pub fn requestCompaction(self: *Agent, reason: compact.Request, continue_after: bool) void {
        self.compaction.continue_after = continue_after;
        self.compaction.request(reason);
    }

    pub fn startCompaction(self: *Agent, fallback_cache_key: ?[]const u8) !bool {
        if (self.task != null or self.compact_task != null) return error.RunInProgress;
        const estimate = self.currentContextEstimate(self.history());
        if (!self.compaction.shouldStart(self.history().len, estimate, self.context_limit, self.failureNow())) {
            _ = self.compaction.requested.swap(.none, .acq_rel);
            return false;
        }
        const request = self.compaction.requested.swap(.none, .acq_rel);
        const force = request == .external;
        const cut_index = if (force) compact.computeForcedCutIndex(self.history()) else compact.computeCutIndex(self.history());
        if (cut_index == 0 and self.model != .response) return false;
        if (self.cache_key == null or self.cache_key.?.len == 0) {
            if (fallback_cache_key) |key| {
                if (key.len > 0) {
                    const owned = try self.alloc.dupe(u8, key);
                    if (self.cache_key) |old| self.alloc.free(old);
                    self.cache_key = owned;
                }
            }
        }
        self.compaction.completed_continue_after = null;
        self.compaction.estimated_input_tokens = estimate;
        self.compact_task = compact.Task.init(self.alloc, self.io, &self.model, self.tools, self.history(), force);
        self.compact_task.?.cache_key = self.cache_key;
        _ = self.last_active_ns.swap(@intCast(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds), .monotonic);
        self.status = .compacting;
        self.compact_task.?.start();
        return true;
    }

    pub fn startModel(self: *Agent, model: sdk.LanguageModel, options: sdk.GenerateOptions) !void {
        if (self.task != null or self.compact_task != null) return error.RunInProgress;
        const cache_key = if (options.cache_key) |key| try self.alloc.dupe(u8, key) else null;
        if (self.cache_key) |key| self.alloc.free(key);
        self.cache_key = cache_key;
        const continue_turn = self.flags.turn_canceled;
        self.flags.turn_canceled = false;
        self.run_model = model;
        self.last_error = null;
        self.last_provider_retryable = false;
        self.stop_requested.store(false, .release);
        self.flags.cancel = false;
        self.retry_at_ns = 0;
        self.provider_retry_after_ms = null;
        self.endStream();
        self.tokens_per_second = 0;
        self.activity = .processing;
        var run_options = options;
        models.applyParams(self.params, self.reasoning_effort, self.reasoning, &run_options);
        run_options.cache_key = self.cache_key;
        if (run_options.timeout_ms == null) run_options.timeout_ms = stream_timeout_ms;
        if (run_options.idle_timeout_ms == null) run_options.idle_timeout_ms = stream_idle_timeout_ms;
        if (run_options.system.len == 0) run_options.system = self.system_prompt;
        if (!continue_turn and (run_options.prompt.len > 0 or self.queued_messages.items.len > 0)) {
            self.turn_checkpoint = self.history().len;
            self.recordTurnPrompt(run_options.prompt);
        }
        if (run_options.prompt.len > 0) {
            try self.appendHistory(&.{sdk.UserMessage(run_options.prompt)});
            run_options.prompt = "";
        }
        run_options.messages = self.history();
        run_options.tools = self.tools;
        self.run_hooks = .{
            .history = run_options.hooks.on_history,
            .history_ctx = run_options.hooks.on_history_ctx,
            .prepare = run_options.hooks.on_prepare_step,
            .prepare_ctx = run_options.hooks.on_prepare_step_ctx,
            .tool_call = run_options.hooks.on_tool_call,
            .tool_call_ctx = run_options.hooks.on_tool_call_ctx,
            .stop = run_options.hooks.stop_when,
            .stop_ctx = run_options.hooks.stop_when_ctx,
        };
        run_options.hooks.on_prepare_step = prepareStep;
        run_options.hooks.on_prepare_step_ctx = self;
        run_options.hooks.on_tool_call = toolCall;
        run_options.hooks.on_tool_call_ctx = self;
        run_options.hooks.stop_when = stopWhen;
        run_options.hooks.stop_when_ctx = self;
        run_options.hooks.on_request = requestStart;
        run_options.hooks.on_request_ctx = self;
        run_options.hooks.on_history = historyChanged;
        run_options.hooks.on_history_ctx = self;
        self.task = agent_run.RunTask.init(self.alloc, self.io, model, run_options) catch |err| {
            self.clearRunHooks();
            return err;
        };
        const context = self.contextSnapshot();
        self.task.?.provider_context_tokens = if (context.from_provider) context.tokens else null;
        self.task.?.provider_context_estimate = context.estimate;
        self.task.?.journal = self.journal;
        self.task.?.journal_id = self.journal_id;
        self.task.?.journal_usage = self.usage;
        self.task.?.compaction_count = self.compaction.completion_count.load(.acquire);
        self.status = .running;
        self.task.?.start();
    }

    fn recordTurnPrompt(self: *Agent, prompt: []const u8) void {
        const text = if (prompt.len > 0) prompt else blk: {
            for (self.queued_messages.items) |message| {
                if (message.role != .user) continue;
                break :blk message.text();
            }
            break :blk "";
        };
        self.turn_prompt = self.metadata.allocator().dupe(u8, text) catch return;
    }

    pub fn drain(self: *Agent, max: usize, ctx: ?*anyopaque, handler: *const fn (?*anyopaque, agent_run.Event) void) usize {
        if (self.task) |*task| return task.queue.drain(max, ctx, handler);
        return 0;
    }

    pub fn observe(self: *Agent, event: agent_run.Event) !void {
        switch (event) {
            .text => |text| {
                self.activity = .writing;
                self.recordOutput(text.len);
            },
            .reasoning => |reasoning| {
                self.activity = .thinking;
                self.recordOutput(reasoning.len);
            },
            .tool => |tool| {
                self.activity = .calling;
                self.recordOutput(tool.text.len + tool.tool_input.len + tool.tool_output.len);
            },
            .tool_done => {},
            .step => |step| {
                self.usage.add(step.usage);
                const step_context_tokens = step.usage.input_tokens + step.usage.cache_read_tokens + step.usage.cache_write_tokens;
                if (step_context_tokens > 0) self.applyProviderContext(step_context_tokens, step.context_estimate, step.compaction_count);
                self.endStream();
                self.activity = .processing;
                self.provider_retry_after_ms = null;
            },
            .provider_error => |provider_error| {
                self.endStream();
                self.last_provider_retryable = provider_error.is_retryable;
                self.provider_retry_after_ms = provider_error.retry_after_ms;
                if (provider_error.will_retry) {
                    self.status = .retrying;
                    self.activity = .retrying;
                }
            },
            .complete => {
                self.status = .complete;
                self.activity = .idle;
                self.tokens_per_second = 0;
                self.endStream();
            },
            .failed => |err| {
                self.last_error = err;
                self.status = if (err == error.Canceled) .canceled else .failed;
                self.tokens_per_second = 0;
                self.endStream();
            },
        }
    }

    /// A live slot may be parked between turns while its children work.
    pub fn isBusy(self: *const Agent) bool {
        return self.task != null or self.compact_task != null or self.status == .retrying or self.status == .compacting;
    }

    pub fn reap(self: *Agent) bool {
        if (self.reapCompaction()) return true;
        const task = if (self.task) |*value| value else {
            if (self.status == .canceled) return true;
            return false;
        };
        if (!task.isFinished() or task.queue.count() != 0) return false;
        task.wait();
        self.usage = task.journal_usage;
        if (task.provider_context_tokens) |tokens| self.setContextState(.{ .tokens = tokens, .from_provider = true, .estimate = task.provider_context_estimate });
        const completed = task.result != null;
        const next_messages = if (completed) task.takeMessages() else null;
        const failure = task.failure;
        const is_overflow = if (failure) |err| err == error.ContextOverflow else false;
        const checkpoint = if (!completed) task.takeCheckpoint() else null;
        task.deinit();
        self.task = null;
        self.clearRunHooks();
        self.applyPendingModel();
        if (next_messages) |owned| {
            if (self.messages) |*previous| previous.deinit();
            self.messages = owned;
            self.history_gen +%= 1;
            self.flags.turn_canceled = false;
            self.status = .complete;
            self.last_error = null;
            self.last_provider_retryable = false;
            self.retry_count = 0;
            self.retry_at_ns = 0;
            self.provider_retry_after_ms = null;
            self.flags.overflow_recovery = false;
            if (self.resume_options) |*options| options.deinit();
            self.resume_options = null;
        } else {
            const has_checkpoint = checkpoint != null;
            if (checkpoint) |owned| {
                if (self.messages) |*previous| previous.deinit();
                self.messages = owned;
                self.history_gen +%= 1;
            }
            const blocked_retry = failure != null and failure.? != error.Canceled and self.contextNearLimit();
            if ((is_overflow or blocked_retry) and !self.flags.overflow_recovery and has_checkpoint) {
                self.flags.overflow_recovery = true;
                self.clearProviderBasis();
                self.requestCompaction(.auto, true);
                if (!(self.startCompaction(null) catch false)) {
                    self.last_error = if (is_overflow) error.ContextOverflow else failure.?;
                    self.status = .failed;
                }
            } else if (failure) |err| {
                self.last_error = err;
                if (self.shouldAutoRetry(err)) {
                    self.scheduleRetry();
                    return true;
                }
                if (self.status != .canceled or !self.flags.cancel) self.status = .failed;
            }
        }
        return true;
    }

    pub fn shouldAutoRetry(self: *const Agent, failure: anyerror) bool {
        if (self.flags.cancel) return false;
        if (self.retry_count >= self.max_retries) return false;
        if (failure == error.Canceled) return true;
        if (failure == error.EmptyToolCalls) return self.retry_count == 0;
        if (self.contextNearLimit()) return false;
        if (failure == error.NetworkError or failure == error.Timeout) return true;
        if (failure != error.RateLimited and failure != error.ApiError) return false;
        return self.last_provider_retryable;
    }

    pub fn contextNearLimit(self: *const Agent) bool {
        if (self.context_limit == 0) return false;
        return self.contextSnapshot().tokens >= compact.autoCompactLimit(self.context_limit);
    }

    pub fn contextSnapshot(self: *const Agent) ContextState {
        const mutable: *Agent = @constCast(self);
        mutable.context_mutex.lockUncancelable(mutable.io);
        defer mutable.context_mutex.unlock(mutable.io);
        return mutable.context_state;
    }

    pub fn setContextState(self: *Agent, next: ContextState) void {
        self.context_mutex.lockUncancelable(self.io);
        defer self.context_mutex.unlock(self.io);
        self.context_state = next;
    }

    pub fn refreshContextEstimate(self: *Agent) void {
        self.setContextState(.{ .tokens = self.estimateContext(self.history()) });
    }

    fn resetContextEstimate(self: *Agent, messages: []const sdk.Message) void {
        self.setContextState(.{ .tokens = self.estimateContext(messages) });
        if (self.task) |*task| {
            task.provider_context_tokens = null;
            task.provider_context_estimate = 0;
        }
    }

    fn publishCompactionContext(self: *Agent, messages: []const sdk.Message) void {
        const estimate = self.estimateContext(messages);
        const handoff = compact.handoffMarkdown(self.alloc, messages) catch null;
        self.context_mutex.lockUncancelable(self.io);
        defer self.context_mutex.unlock(self.io);
        if (self.compaction_handoff) |previous| self.alloc.free(previous);
        self.compaction_handoff = handoff;
        const count = self.compaction.completion_count.fetchAdd(1, .release) +% 1;
        if (self.task) |*task| task.compaction_count = count;
        self.context_state = .{ .tokens = estimate };
    }

    pub fn takeCompactionHandoff(self: *Agent, alloc: std.mem.Allocator) ?[]u8 {
        self.context_mutex.lockUncancelable(self.io);
        defer self.context_mutex.unlock(self.io);
        const handoff = self.compaction_handoff orelse return null;
        const copy = alloc.dupe(u8, handoff) catch return null;
        self.alloc.free(handoff);
        self.compaction_handoff = null;
        return copy;
    }

    fn applyProviderContext(self: *Agent, tokens: u64, estimate: u64, compaction_count: usize) void {
        self.context_mutex.lockUncancelable(self.io);
        defer self.context_mutex.unlock(self.io);
        if (compaction_count != self.compaction.completion_count.load(.acquire)) return;
        self.context_state = .{ .tokens = tokens, .from_provider = true, .estimate = estimate };
    }

    fn clearProviderBasis(self: *Agent) void {
        self.context_mutex.lockUncancelable(self.io);
        defer self.context_mutex.unlock(self.io);
        self.context_state.from_provider = false;
    }

    pub fn retryDue(self: *const Agent) bool {
        if (self.status != .retrying or self.retry_at_ns == 0) return false;
        const now: i128 = @intCast(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds);
        return now >= self.retry_at_ns;
    }

    pub fn retryNow(self: *Agent) !void {
        var options: sdk.GenerateOptions = .{};
        if (self.resume_options) |*opts| options = opts.value;
        options.prompt = "";
        const model = self.run_model orelse self.model.languageModel();
        try self.startModel(model, options);
    }

    fn scheduleRetry(self: *Agent) void {
        self.retry_count += 1;
        const delay_ms = if (self.provider_retry_after_ms) |retry_after| @min(@max(retry_after, 1000), 60_000) else self.retry_delay_ms;
        const now: i128 = @intCast(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds);
        self.retry_at_ns = now + @as(i128, delay_ms) * std.time.ns_per_ms;
        self.provider_retry_after_ms = null;
        self.status = .retrying;
        self.activity = .retrying;
    }

    pub fn cancel(self: *Agent) void {
        self.flags.cancel = true;
        if (self.task != null) self.flags.turn_canceled = true;
        self.activity = .idle;
        if (self.compact_task) |*task| task.cancel();
        if (self.task) |*task| task.cancel();
        self.status = .canceled;
    }

    pub fn cancelAndWait(self: *Agent) void {
        self.cancel();
        if (self.compact_task) |*task| {
            task.wait();
            _ = self.reapCompaction();
        }
        const task = if (self.task) |*value| value else return;
        task.wait();
        while (task.queue.drain(64, null, discardEvent) != 0) {}
        _ = self.reap();
    }

    pub fn contextPercent(self: *const Agent) u8 {
        if (self.context_limit == 0) return 0;
        return @intCast(@min(100, self.contextSnapshot().tokens * 100 / self.context_limit));
    }

    fn requestStart(ctx: ?*anyopaque, info: sdk.options.RequestInfo) void {
        const self: *Agent = @ptrCast(@alignCast(ctx.?));
        _ = self.last_active_ns.swap(@intCast(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds), .monotonic);
        if (self.task) |*task| task.request_estimate = self.estimateContext(info.messages);
    }

    fn prepareStep(ctx: ?*anyopaque, info: sdk.options.PrepareStepInfo) anyerror!sdk.options.PrepareStepResult {
        const self: *Agent = @ptrCast(@alignCast(ctx.?));
        _ = self.step_arena.reset(.free_all);
        const upstream = if (self.run_hooks.prepare) |hook|
            try hook(self.run_hooks.prepare_ctx, info)
        else
            sdk.options.PrepareStepResult{};

        var base = upstream.messages;
        var replace = upstream.replace;
        var replacement_kind = upstream.replacement_kind;
        if (!replace) {
            if (self.maybeCompactForStep(info.messages)) |compacted| {
                base = compacted;
                replace = true;
                replacement_kind = .compaction;
            }
        }

        var refreshed_tools: ?[]const sdk.Tool = null;
        if (self.tools_dirty.swap(false, .acq_rel)) {
            if (self.lifetime.refresh_tools) |hook| {
                hook(self.lifetime.refresh_tools_ctx, self) catch |err| {
                    std.log.scoped(.agent).warn("tool refresh failed: {s}", .{@errorName(err)});
                };
            }
            refreshed_tools = self.tools;
        }

        const reminder = if (info.number > 0)
            if (self.lifetime.reminder) |hook| try hook(self.lifetime.reminder_ctx, self) else null
        else
            null;
        self.injection_mutex.lockUncancelable(self.io);
        defer self.injection_mutex.unlock(self.io);
        if (self.queued_messages.items.len == 0 and reminder == null) {
            return .{ .messages = base, .replace = replace, .replacement_kind = replacement_kind, .tools = refreshed_tools };
        }
        const alloc = self.step_arena.allocator();
        const combined = try alloc.alloc(sdk.Message, base.len + @intFromBool(reminder != null) + self.queued_messages.items.len);
        @memcpy(combined[0..base.len], base);
        if (reminder) |text| combined[base.len] = sdk.UserMessage(text);
        const queued = try agent_run.cloneMessages(alloc, self.queued_messages.items);
        @memcpy(combined[combined.len - queued.len ..], queued);
        self.queued_messages.clearRetainingCapacity();
        return .{ .messages = combined, .replace = replace, .replacement_kind = replacement_kind, .tools = refreshed_tools };
    }

    fn estimateContext(self: *Agent, messages: []const sdk.Message) u64 {
        const model_id = if (self.task) |*task| task.model.modelId() else self.model.languageModel().modelId();
        const replay = switch (self.model) {
            .openai => |chat| chat.replay_reasoning,
            else => true,
        };
        return compact.estimateRequestTokens(model_id, self.tools, messages, replay);
    }

    fn currentContextEstimate(self: *Agent, messages: []const sdk.Message) u64 {
        const estimate = self.estimateContext(messages);
        if (self.task) |*task| {
            if (task.provider_context_tokens) |tokens| {
                return tokens +| (if (task.provider_context_estimate > 0) estimate -| task.provider_context_estimate else 0);
            }
            return estimate;
        }
        const context = self.contextSnapshot();
        if (context.from_provider) {
            return context.tokens +| (if (context.estimate > 0) estimate -| context.estimate else 0);
        }
        return @max(context.tokens, estimate);
    }

    fn maybeCompactForStep(self: *Agent, messages: []const sdk.Message) ?[]const sdk.Message {
        const estimate = self.currentContextEstimate(messages);
        if (!self.compaction.shouldStart(messages.len, estimate, self.context_limit, self.failureNow())) return null;
        const request = self.compaction.requested.swap(.none, .acq_rel);
        const force = request == .external;
        const cut_index = if (force) compact.computeForcedCutIndex(messages) else compact.computeCutIndex(messages);
        if (self.model != .response and cut_index == 0) return null;

        self.status = .compacting;
        defer self.status = .running;

        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const cancellation = if (self.task) |*task| &task.cancellation else null;
        const cache_key = self.cache_key;
        var outcome = switch (self.model) {
            .response => |*model| compact.compactResponses(scratch.allocator(), self.io, model, self.tools, messages, cancellation, cache_key),
            inline else => |*model| compact.compactOrdinary(scratch.allocator(), self.io, self.run_model orelse model.languageModel(), messages, cancellation, force, cache_key),
        } catch |err| {
            std.log.scoped(.agent).warn("in-step compaction failed ({s}); backing off before retry", .{@errorName(err)});
            self.compaction.noteFailure(self.failureNow(), err);
            self.last_error = error.CompactFailed;
            return null;
        };
        defer outcome.deinit();

        const cloned = agent_run.cloneMessages(self.step_arena.allocator(), outcome.messages.messages) catch |err| {
            self.compaction.noteFailure(self.failureNow(), err);
            self.last_error = error.CompactFailed;
            return null;
        };
        self.compaction.noteSuccess();
        self.usage.add(outcome.usage);
        const context_estimate = self.estimateContext(cloned);
        self.compaction.last_compacted_message_count = cloned.len;
        self.compaction.last_compacted_estimate = context_estimate;
        self.compaction.must_progress_past_message_count = cloned.len;
        self.compaction.resetInFlight();
        if (self.task) |*task| {
            task.provider_context_tokens = null;
            task.provider_context_estimate = 0;
            task.journal_usage.add(outcome.usage);
        }
        self.turn_checkpoint = 0;
        return cloned;
    }

    fn toolCall(ctx: ?*anyopaque, info: sdk.options.ToolCallInfo) void {
        const self: *Agent = @ptrCast(@alignCast(ctx.?));
        if (self.run_hooks.tool_call) |hook| hook(self.run_hooks.tool_call_ctx, info);
    }

    fn stopWhen(ctx: ?*anyopaque, info: sdk.options.StopInfo) bool {
        const self: *Agent = @ptrCast(@alignCast(ctx.?));
        if (self.run_hooks.stop) |hook| if (hook(self.run_hooks.stop_ctx, info)) return true;
        return self.stop_requested.load(.acquire);
    }

    fn clearRunHooks(self: *Agent) void {
        self.run_hooks = .{};
        self.stop_requested.store(false, .release);
    }

    fn reapCompaction(self: *Agent) bool {
        const task = if (self.compact_task) |*value| value else return false;
        if (!task.isFinished()) return false;
        const failure = task.failure;
        const outcome = task.takeOutcome();
        task.deinit();
        self.compact_task = null;
        self.applyPendingModel();
        if (outcome) |value| {
            self.compaction.noteSuccess();
            self.compaction.completed_continue_after = self.compaction.continue_after;
            self.usage.add(value.usage);
            self.publishHistory(.compaction, value.messages.messages) catch |err| {
                var orphan = value.messages;
                orphan.deinit();
                self.compaction.resetInFlight();
                self.last_error = err;
                self.status = .failed;
                return true;
            };
            if (self.messages) |*previous| previous.deinit();
            self.messages = value.messages;
            self.history_gen +%= 1;
            self.turn_checkpoint = 0;
            self.compaction.last_compacted_message_count = self.history().len;
            self.compaction.last_compacted_estimate = self.contextSnapshot().tokens;
            self.compaction.must_progress_past_message_count = self.history().len;
            self.compaction.resetInFlight();
            self.status = .complete;
            self.last_error = null;
            if (self.compaction.completed_continue_after == true and self.resume_options != null) {
                var options = self.resume_options.?.value;
                options.prompt = "";
                self.startModel(self.model.languageModel(), options) catch |err| {
                    self.last_error = err;
                    self.status = .failed;
                };
            }
        } else if (failure) |err| {
            self.compaction.noteFailure(self.failureNow(), err);
            self.compaction.resetInFlight();
            self.last_error = err;
            self.status = if (err == error.Canceled) .canceled else .failed;
        }
        return true;
    }

    fn failureNow(self: *Agent) i128 {
        return @intCast(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds);
    }

    fn appendHistory(self: *Agent, messages: []const sdk.Message) !void {
        if (messages.len == 0) return;
        try self.publishHistory(.append, messages);
        if (self.messages) |*owned| {
            const alloc = owned.arena.allocator();
            const appended = try agent_run.cloneMessages(alloc, messages);
            const combined = try alloc.alloc(sdk.Message, owned.messages.len + appended.len);
            @memcpy(combined[0..owned.messages.len], owned.messages);
            @memcpy(combined[owned.messages.len..], appended);
            owned.messages = combined;
        } else {
            self.messages = try agent_run.OwnedMessages.clone(self.alloc, messages);
        }
    }

    pub fn publishMetadata(self: *Agent, kind: @import("session_store.zig").Kind) !void {
        const store = self.journal orelse return;
        try store.enqueue(.{ .kind = kind, .agentID = self.journal_id, .name = self.name, .type_idx = self.type_idx, .parent = self.parent, .depth = self.depth, .cwd = self.cwd, .background = self.background, .clean = self.clean, .task_description = self.task_description });
    }

    fn historyChanged(ctx: ?*anyopaque, change: sdk.options.HistoryChange, messages: []const sdk.Message) !void {
        const self: *Agent = @ptrCast(@alignCast(ctx.?));
        try self.publishHistory(change, messages);
        if (self.run_hooks.history) |hook| try hook(self.run_hooks.history_ctx, change, messages);
    }

    fn resetInjectDigests(self: *Agent) void {
        self.flags.cwd_seen = false;
        self.flags.agents_context_files_seen = false;
        self.skill_catalog_digest = null;
        self.capability_catalog_digest = null;
        self.mcp_catalog_digest = null;
        self.agent_catalog_digest = null;
        self.lua_hook_digests.map.clearRetainingCapacity();
    }

    fn publishHistory(self: *Agent, change: sdk.options.HistoryChange, messages: []const sdk.Message) !void {
        if (change == .compaction) {
            self.publishCompactionContext(messages);
            self.resetInjectDigests();
        } else if (change != .append) {
            self.resetContextEstimate(messages);
        }
        if (self.journal) |store| {
            const context = self.contextSnapshot();
            try store.publishState(self.journal_id, change, messages, .{
                .usage = if (self.task) |*task| task.journal_usage else self.usage,
                .context_tokens = context.tokens,
                .context_from_provider = context.from_provider,
                .context_estimate = context.estimate,
                .model = self.model.languageModel().modelId(),
            });
        }
    }

    pub fn removeFromJournal(self: *Agent) void {
        if (self.journal) |store| store.enqueue(.{ .kind = .agent_remove, .agentID = self.journal_id }) catch |err| {
            std.log.scoped(.session).err("agent removal: {s}", .{@errorName(err)});
        };
        self.journal = null;
    }

    fn recordOutput(self: *Agent, bytes: usize) void {
        self.stream_output_bytes += bytes;
        const now: i128 = @intCast(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds);
        if (self.stream_started_ns == 0) self.stream_started_ns = now;
        const elapsed = now - self.stream_started_ns;
        const min_ns: i128 = std.time.ns_per_s / 50;
        if (elapsed < min_ns) return;
        const tokens = self.stream_output_bytes / 3;
        const rate: f64 = @as(f64, @floatFromInt(tokens)) * @as(f64, std.time.ns_per_s) / @as(f64, @floatFromInt(elapsed));
        if (self.tokens_per_second == 0) {
            self.tokens_per_second = @floatCast(rate);
        } else {
            self.tokens_per_second = @floatCast(rate + (self.tokens_per_second - rate) * 0.5);
        }
    }

    fn endStream(self: *Agent) void {
        self.stream_output_bytes = 0;
        self.stream_started_ns = 0;
        self.tokens_per_second = 0;
    }
};

fn discardEvent(_: ?*anyopaque, _: agent_run.Event) void {}

test "agent owns SDK state and adopts completed history" {
    const Fixture = struct {
        fn modelId(_: *anyopaque) []const u8 {
            return "fake";
        }

        fn generate(_: *anyopaque, alloc: std.mem.Allocator, _: std.Io, _: sdk.model.GenerateParams, _: ?*std.http.Client, _: u32) anyerror!*sdk.model.GenerateResult {
            const result = try alloc.create(sdk.model.GenerateResult);
            result.* = .{
                .text = try alloc.dupe(u8, "done"),
                .finish_reason = .stop,
                .usage = .{ .input_tokens = 12, .output_tokens = 3, .total_tokens = 15 },
            };
            return result;
        }

        fn stream(ctx: *anyopaque, alloc: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, client: ?*std.http.Client, retries: u32, _: *sdk.model.StreamContext) anyerror!*sdk.model.GenerateResult {
            return generate(ctx, alloc, io, params, client, retries);
        }

        fn collect(ctx: ?*anyopaque, event: agent_run.Event) void {
            const agent: *Agent = @ptrCast(@alignCast(ctx.?));
            agent.observe(event) catch unreachable;
        }
    };

    var io_state = std.Io.Threaded.init(std.heap.page_allocator, .{});
    var agent = try Agent.init(std.testing.allocator, io_state.io(), .{
        .api_key = "key",
        .model = "model",
        .base_url = "https://example.com/v1",
        .params = .{ .openai = .{} },
    }, .{ .identity = .{ .name = "worker", .cwd = "/tmp", .type_idx = 2 } });
    defer agent.deinit();
    try agent.setMessages(&.{sdk.UserMessage("old")});
    try agent.queueMessages(&.{sdk.UserMessage("queued")});
    var tool_name = [_]u8{ 'r', 'u', 'n' };
    try agent.setTools(&.{.{ .name = &tool_name }});
    tool_name[0] = 'x';
    try std.testing.expectEqualStrings("run", agent.tools[0].name);
    var fixture: u8 = 0;
    const vtable = sdk.model.ModelVTable{ .model_id = Fixture.modelId, .generate = Fixture.generate, .stream = Fixture.stream };
    var prompt = [_]u8{ 'n', 'e', 'w' };
    try agent.startModel(.{ .ctx = &fixture, .vtable = &vtable }, .{ .prompt = &prompt, .cache_key = "chat-session" });
    prompt[0] = 'x';
    agent.task.?.wait();
    while (agent.drain(2, &agent, Fixture.collect) != 0) {}
    try std.testing.expect(agent.reap());
    try std.testing.expectEqual(Status.complete, agent.status);
    try std.testing.expectEqualStrings("chat-session", agent.cache_key.?);
    try std.testing.expectEqual(@as(usize, 4), agent.history().len);
    try std.testing.expectEqualStrings("old", agent.history()[0].text());
    try std.testing.expectEqualStrings("new", agent.history()[1].text());
    try std.testing.expectEqualStrings("queued", agent.history()[2].text());
    try std.testing.expectEqualStrings("done", agent.history()[3].text());
    try std.testing.expectEqual(@as(u64, 15), agent.usage.total_tokens);
    try std.testing.expectEqualStrings("worker", agent.name);
    try std.testing.expectEqualStrings("/tmp", agent.cwd);
    Agent.toolCall(&agent, .{ .tool_call_id = "call", .tool_name = "run", .step = 1 });
    try std.testing.expect(!Agent.stopWhen(&agent, .{ .step = 1, .messages = &.{}, .tool_results = &.{} }));
}

test "forced model update swaps idle agents and defers busy agents" {
    const Fixture = struct {
        var release = std.atomic.Value(bool).init(false);

        fn modelId(_: *anyopaque) []const u8 {
            return "fake";
        }

        fn generate(_: *anyopaque, alloc: std.mem.Allocator, io: std.Io, _: sdk.model.GenerateParams, _: ?*std.http.Client, _: u32) anyerror!*sdk.model.GenerateResult {
            while (!release.load(.acquire)) {
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            const result = try alloc.create(sdk.model.GenerateResult);
            result.* = .{ .text = try alloc.dupe(u8, "done"), .finish_reason = .stop };
            return result;
        }

        fn stream(ctx: *anyopaque, alloc: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, client: ?*std.http.Client, retries: u32, _: *sdk.model.StreamContext) anyerror!*sdk.model.GenerateResult {
            return generate(ctx, alloc, io, params, client, retries);
        }

        fn collect(ctx: ?*anyopaque, event: agent_run.Event) void {
            const agent: *Agent = @ptrCast(@alignCast(ctx.?));
            agent.observe(event) catch unreachable;
        }
    };

    var io_state = std.Io.Threaded.init(std.heap.page_allocator, .{});
    var agent = try Agent.init(std.testing.allocator, io_state.io(), .{
        .api_key = "key",
        .model = "model-a",
        .base_url = "https://example.com/v1",
        .reasoning_effort = .low,
        .params = .{ .openai = .{} },
    }, .{});
    defer agent.deinit();
    try std.testing.expectEqual(models.ReasoningEffort.low, agent.reasoning_effort);

    try agent.updateModel(.{
        .api_key = "key",
        .model = "model-b",
        .base_url = "https://example.com/v1",
        .reasoning_effort = .medium,
        .params = .{ .openai = .{} },
    });
    try std.testing.expectEqualStrings("model-b", agent.model.languageModel().modelId());
    try std.testing.expectEqual(models.ReasoningEffort.medium, agent.reasoning_effort);
    try std.testing.expect(agent.pending_model == null);

    var fixture: u8 = 0;
    const vtable = sdk.model.ModelVTable{ .model_id = Fixture.modelId, .generate = Fixture.generate, .stream = Fixture.stream };
    try agent.startModel(.{ .ctx = &fixture, .vtable = &vtable }, .{ .prompt = "go" });
    try agent.updateModel(.{
        .api_key = "key",
        .model = "model-c",
        .base_url = "https://example.com/v1",
        .reasoning_effort = .max,
        .params = .{ .openai = .{} },
    });
    try std.testing.expectEqualStrings("model-b", agent.model.languageModel().modelId());
    try std.testing.expectEqual(models.ReasoningEffort.medium, agent.reasoning_effort);
    try std.testing.expectEqual(models.ReasoningEffort.max, agent.pending_effort.?);
    try std.testing.expect(agent.pending_model != null);

    Fixture.release.store(true, .release);
    agent.task.?.wait();
    while (agent.drain(2, &agent, Fixture.collect) != 0) {}
    try std.testing.expect(agent.reap());
    try std.testing.expectEqualStrings("model-c", agent.model.languageModel().modelId());
    try std.testing.expectEqual(models.ReasoningEffort.max, agent.reasoning_effort);
    try std.testing.expect(agent.pending_model == null);
    try std.testing.expect(agent.pending_effort == null);
    try std.testing.expect(agent.run_model == null);
}

test "agent schedules auto retry on retryable provider failure and resets on success" {
    const Fixture = struct {
        calls: usize = 0,

        fn modelId(_: *anyopaque) []const u8 {
            return "fake";
        }

        fn generate(ctx: *anyopaque, alloc: std.mem.Allocator, _: std.Io, params: sdk.model.GenerateParams, _: ?*std.http.Client, _: u32) anyerror!*sdk.model.GenerateResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls == 1) {
                params.on_provider_error.?(params.on_provider_error_ctx, .{
                    .status_code = 429,
                    .response_body = "rate limited",
                    .is_retryable = true,
                    .retry_after_ms = 1000,
                });
                return error.RateLimited;
            }
            const result = try alloc.create(sdk.model.GenerateResult);
            result.* = .{ .text = try alloc.dupe(u8, "done"), .finish_reason = .stop };
            return result;
        }

        fn stream(ctx: *anyopaque, alloc: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, client: ?*std.http.Client, retries: u32, _: *sdk.model.StreamContext) anyerror!*sdk.model.GenerateResult {
            return generate(ctx, alloc, io, params, client, retries);
        }

        fn collect(ctx: ?*anyopaque, event: agent_run.Event) void {
            const agent: *Agent = @ptrCast(@alignCast(ctx.?));
            agent.observe(event) catch unreachable;
        }
    };

    var fixture = Fixture{};
    var io_state = std.Io.Threaded.init(std.heap.page_allocator, .{});
    var agent = try Agent.init(std.testing.allocator, io_state.io(), .{
        .api_key = "key",
        .model = "model",
        .base_url = "https://example.com/v1",
        .params = .{ .openai = .{} },
    }, .{});
    defer agent.deinit();
    const vtable = sdk.model.ModelVTable{ .model_id = Fixture.modelId, .generate = Fixture.generate, .stream = Fixture.stream };
    try agent.startModel(.{ .ctx = &fixture, .vtable = &vtable }, .{ .prompt = "hi" });
    agent.task.?.wait();
    while (agent.drain(2, &agent, Fixture.collect) != 0) {}
    try std.testing.expect(agent.reap());
    try std.testing.expectEqual(Status.retrying, agent.status);
    try std.testing.expectEqual(@as(u32, 1), agent.retry_count);
    try std.testing.expect(agent.retry_at_ns > 0);

    try agent.retryNow();
    agent.task.?.wait();
    while (agent.drain(2, &agent, Fixture.collect) != 0) {}
    try std.testing.expect(agent.reap());
    try std.testing.expectEqual(Status.complete, agent.status);
    try std.testing.expectEqual(@as(u32, 0), agent.retry_count);
    try std.testing.expectEqual(@as(i128, 0), agent.retry_at_ns);
}

test "scheduled retry waits for the provider retry-after hint instead of the default delay" {
    const retry_after_ms: u64 = 2_500;
    const Fixture = struct {
        fn modelId(_: *anyopaque) []const u8 {
            return "fake";
        }

        fn generate(_: *anyopaque, _: std.mem.Allocator, _: std.Io, params: sdk.model.GenerateParams, _: ?*std.http.Client, _: u32) anyerror!*sdk.model.GenerateResult {
            params.on_provider_error.?(params.on_provider_error_ctx, .{
                .status_code = 429,
                .response_body = "rate limited",
                .is_retryable = true,
                .retry_after_ms = retry_after_ms,
            });
            return error.RateLimited;
        }

        fn stream(ctx: *anyopaque, alloc: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, client: ?*std.http.Client, retries: u32, stream_ctx: *sdk.model.StreamContext) anyerror!*sdk.model.GenerateResult {
            _ = stream_ctx;
            return generate(ctx, alloc, io, params, client, retries);
        }

        fn collect(ctx: ?*anyopaque, event: agent_run.Event) void {
            const agent: *Agent = @ptrCast(@alignCast(ctx.?));
            agent.observe(event) catch unreachable;
        }
    };

    var fixture: u8 = 0;
    var io_state = std.Io.Threaded.init(std.heap.page_allocator, .{});
    var agent = try Agent.init(std.testing.allocator, io_state.io(), .{
        .api_key = "key",
        .model = "model",
        .base_url = "https://example.com/v1",
        .params = .{ .openai = .{} },
    }, .{});
    defer agent.deinit();
    const vtable = sdk.model.ModelVTable{ .model_id = Fixture.modelId, .generate = Fixture.generate, .stream = Fixture.stream };
    try agent.startModel(.{ .ctx = &fixture, .vtable = &vtable }, .{ .prompt = "hi" });
    agent.task.?.wait();
    while (agent.drain(2, &agent, Fixture.collect) != 0) {}
    const before_reap_ns: i128 = @intCast(std.Io.Clock.Timestamp.now(agent.io, .real).raw.nanoseconds);
    try std.testing.expect(agent.reap());
    try std.testing.expectEqual(Status.retrying, agent.status);
    try std.testing.expectEqual(@as(u32, 1), agent.retry_count);
    const scheduled_wait_ns = agent.retry_at_ns - before_reap_ns;
    const hint_wait_ns = @as(i128, @intCast(retry_after_ms)) * std.time.ns_per_ms;
    const default_wait_ns = @as(i128, @intCast(agent.retry_delay_ms)) * std.time.ns_per_ms;
    try std.testing.expect(scheduled_wait_ns >= hint_wait_ns);
    try std.testing.expect(scheduled_wait_ns < default_wait_ns);
}

fn hugeInflatedHistory() [4]sdk.Message {
    const payload: [900_000]u8 = @splat('x');
    const part = [_]sdk.Part{.{ .text = &payload }};
    return .{
        sdk.SystemMessage("system"),
        sdk.UserMessage("recent"),
        .{ .role = .user, .content = &part },
        sdk.AssistantMessage("answer"),
    };
}

test "overflow recovery falls back to the history estimate when the provider basis is stale" {
    const Fixture = struct {
        calls: usize = 0,

        fn modelId(_: *anyopaque) []const u8 {
            return "fake";
        }

        fn generate(ctx: *anyopaque, alloc: std.mem.Allocator, _: std.Io, _: sdk.model.GenerateParams, _: ?*std.http.Client, _: u32) anyerror!*sdk.model.GenerateResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls == 2) return error.ContextOverflow;
            const calls = try alloc.alloc(sdk.ToolCall, 1);
            calls[0] = .{
                .id = try alloc.dupe(u8, "call_1"),
                .name = try alloc.dupe(u8, "test"),
                .input = try alloc.dupe(u8, "{}"),
            };
            const result = try alloc.create(sdk.model.GenerateResult);
            result.* = .{ .tool_calls = calls, .finish_reason = .tool_calls };
            return result;
        }

        fn stream(ctx: *anyopaque, alloc: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, client: ?*std.http.Client, retries: u32, _: *sdk.model.StreamContext) anyerror!*sdk.model.GenerateResult {
            return generate(ctx, alloc, io, params, client, retries);
        }

        var tool_result_payload: [1_000]u8 = @splat('t');

        fn toolExecute(_: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: sdk.ToolCall) anyerror!sdk.ToolOutput {
            return .{ .content = &tool_result_payload };
        }

        fn collect(_: ?*anyopaque, _: agent_run.Event) void {}
    };

    var fixture = Fixture{};
    var io_state = std.Io.Threaded.init(std.heap.page_allocator, .{});
    var agent = try Agent.init(std.testing.allocator, io_state.io(), .{
        .api_key = "key",
        .model = "model",
        .base_url = "https://example.invalid/v1",
        .params = .{ .openai = .{} },
    }, .{ .context_limit = 300_000 });
    defer agent.deinit();

    var history = hugeInflatedHistory();
    try agent.setMessages(&history);
    try agent.setTools(&.{.{ .name = "test", .execute = Fixture.toolExecute }});

    try agent.observe(.{ .step = .{ .number = 1, .usage = .{ .input_tokens = 50_000 } } });
    const applied = agent.contextSnapshot();
    try std.testing.expect(applied.from_provider);
    try std.testing.expectEqual(@as(u64, 50_000), applied.tokens);

    const vtable = sdk.model.ModelVTable{ .model_id = Fixture.modelId, .generate = Fixture.generate, .stream = Fixture.stream };
    try agent.startModel(.{ .ctx = &fixture, .vtable = &vtable }, .{ .max_steps = 2 });
    agent.task.?.wait();
    while (agent.drain(4, null, Fixture.collect) != 0) {}
    try std.testing.expect(agent.reap());

    try std.testing.expectEqual(Status.compacting, agent.status);
    try std.testing.expect(!agent.contextSnapshot().from_provider);
    try std.testing.expect(agent.compact_task != null);
    try std.testing.expectEqual(true, agent.compaction.continue_after);
}

test "run cannot start while an async compaction is in flight" {
    const Fixture = struct {
        fn modelId(_: *anyopaque) []const u8 {
            return "fake";
        }

        fn generate(_: *anyopaque, a: std.mem.Allocator, _: std.Io, _: sdk.model.GenerateParams, _: ?*std.http.Client, _: u32) anyerror!*sdk.model.GenerateResult {
            const result = try a.create(sdk.model.GenerateResult);
            result.* = .{ .text = try a.dupe(u8, "done"), .finish_reason = .stop };
            return result;
        }

        fn stream(ctx: *anyopaque, a: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, client: ?*std.http.Client, retries: u32, _: *sdk.model.StreamContext) anyerror!*sdk.model.GenerateResult {
            return generate(ctx, a, io, params, client, retries);
        }
    };

    var io_state = std.Io.Threaded.init(std.heap.page_allocator, .{});
    var agent = try Agent.init(std.testing.allocator, io_state.io(), .{
        .api_key = "key",
        .model = "model",
        .base_url = "https://example.invalid/v1",
        .params = .{ .openai = .{} },
    }, .{ .context_limit = 60_000 });
    defer agent.deinit();
    const huge: [200_000]u8 = @splat('x');
    try agent.setMessages(&.{
        sdk.SystemMessage("system"),
        sdk.UserMessage("old turn content"),
        sdk.UserMessage(&huge),
        sdk.AssistantMessage("recent"),
    });
    agent.setContextState(.{ .tokens = 55_000, .from_provider = true });

    try std.testing.expect(try agent.startCompaction(null));
    try std.testing.expect(agent.compact_task != null);

    var fixture: u8 = 0;
    const vtable = sdk.model.ModelVTable{ .model_id = Fixture.modelId, .generate = Fixture.generate, .stream = Fixture.stream };
    try std.testing.expectError(error.RunInProgress, agent.startModel(.{ .ctx = &fixture, .vtable = &vtable }, .{ .max_steps = 1 }));
    try std.testing.expect(agent.task == null);

    agent.cancelAndWait();
    try std.testing.expectEqual(Status.canceled, agent.status);
    try std.testing.expect(agent.compact_task == null);
}

fn testInStepCompaction(initial_context: u64, first_step_context: u64, later_step_context: u64) !void {
    const Fixture = struct {
        agent: *Agent,
        calls: usize = 0,
        compactions: usize = 0,
        injection_available: bool = true,
        first_step_context: u64,
        later_step_context: u64,

        fn modelId(_: *anyopaque) []const u8 {
            return "fake";
        }

        fn generate(ctx: *anyopaque, alloc: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, _: ?*std.http.Client, _: u32) anyerror!*sdk.model.GenerateResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const result = try alloc.create(sdk.model.GenerateResult);
            if (std.mem.eql(u8, params.system, compact.SUMMARY_SYSTEM_PROMPT)) {
                self.compactions += 1;
                if (self.agent.injection_mutex.tryLock()) {
                    self.agent.injection_mutex.unlock(io);
                    try self.agent.queueMessages(&.{sdk.UserMessage("background result during compaction")});
                } else {
                    self.injection_available = false;
                }
                result.* = .{ .text = try alloc.dupe(u8, "checkpoint"), .finish_reason = .stop };
                return result;
            }
            self.calls += 1;
            result.* = .{
                .finish_reason = if (self.calls < 4) .tool_calls else .stop,
                .usage = .{ .input_tokens = if (self.calls == 1) self.first_step_context else self.later_step_context },
            };
            if (self.calls < 4) {
                const calls = try alloc.alloc(sdk.ToolCall, 1);
                calls[0] = .{
                    .id = try std.fmt.allocPrint(alloc, "call_{d}", .{self.calls}),
                    .name = try alloc.dupe(u8, "test"),
                    .input = try alloc.dupe(u8, "{}"),
                };
                result.tool_calls = calls;
            } else {
                result.text = try alloc.dupe(u8, "done");
            }
            return result;
        }

        fn stream(ctx: *anyopaque, alloc: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, client: ?*std.http.Client, retries: u32, _: *sdk.model.StreamContext) anyerror!*sdk.model.GenerateResult {
            return generate(ctx, alloc, io, params, client, retries);
        }

        fn toolExecute(_: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: sdk.ToolCall) anyerror!sdk.ToolOutput {
            return .{ .content = "step result" };
        }

        fn reminder(_: ?*anyopaque, agent: *Agent) anyerror!?[]const u8 {
            if (!agent.injection_mutex.tryLock()) return error.InjectionLocked;
            agent.injection_mutex.unlock(agent.io);
            return null;
        }

        fn collect(ctx: ?*anyopaque, event: agent_run.Event) void {
            const agent: *Agent = @ptrCast(@alignCast(ctx.?));
            agent.observe(event) catch unreachable;
        }
    };

    var io_state = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer io_state.deinit();
    var agent = try Agent.init(std.testing.allocator, io_state.io(), .{
        .api_key = "key",
        .model = "model",
        .base_url = "https://example.invalid/v1",
        .params = .{ .openai = .{} },
    }, .{ .context_limit = 250_000 });
    defer agent.deinit();
    const filler: [6000]u8 = @splat('x');
    var history: [150]sdk.Message = @splat(sdk.UserMessage(&filler));
    history[0] = sdk.SystemMessage("system");
    try agent.setMessages(&history);
    try agent.setTools(&.{.{ .name = "test", .execute = Fixture.toolExecute }});
    try agent.observe(.{ .step = .{ .number = 1, .usage = .{ .input_tokens = initial_context } } });
    agent.lifetime.reminder = Fixture.reminder;

    var fixture = Fixture{ .agent = &agent, .first_step_context = first_step_context, .later_step_context = later_step_context };
    const vtable = sdk.model.ModelVTable{ .model_id = Fixture.modelId, .generate = Fixture.generate, .stream = Fixture.stream };
    try agent.startModel(.{ .ctx = &fixture, .vtable = &vtable }, .{ .max_steps = 4 });
    agent.task.?.wait();
    while (agent.drain(4, &agent, Fixture.collect) != 0) {}
    try std.testing.expect(agent.reap());

    try std.testing.expectEqual(@as(usize, 4), fixture.calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.compactions);
    try std.testing.expect(fixture.injection_available);
    try std.testing.expectEqual(Status.complete, agent.status);
    try std.testing.expectEqual(@as(usize, 1), agent.compaction.completion_count.load(.acquire));
    try std.testing.expect(agent.contextPercent() < 15);
    var notices: usize = 0;
    for (agent.history()) |message| {
        if (std.mem.eql(u8, message.text(), "background result during compaction")) notices += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), notices);
}

test "in-step compaction uses live history when provider usage is absent" {
    try testInStepCompaction(240_000, 0, 0);
}

test "in-step compaction uses current provider usage before UI events drain" {
    try testInStepCompaction(22_500, 240_000, 22_500);
}

test "in-step compaction clears the previous provider context" {
    try testInStepCompaction(240_000, 22_500, 22_500);
}

test "pre-compaction usage events cannot restore the old context" {
    try testInStepCompaction(22_500, 240_000, 0);
}

test "prepared messages retain queued content after another injection" {
    var io_state = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer io_state.deinit();
    var agent = try Agent.init(std.testing.allocator, io_state.io(), .{
        .api_key = "key",
        .model = "model",
        .base_url = "https://example.invalid/v1",
        .params = .{ .openai = .{} },
    }, .{});
    defer agent.deinit();
    try agent.queueMessages(&.{sdk.UserMessage("first notice")});
    const prepared = try Agent.prepareStep(&agent, .{ .number = 1, .messages = &.{} });
    try agent.queueMessages(&.{sdk.UserMessage("next notice")});
    try std.testing.expectEqual(@as(usize, 1), prepared.messages.len);
    try std.testing.expectEqualStrings("first notice", prepared.messages[0].text());
}

test "provider context retains its basis and includes new messages after rewind" {
    var agent = try Agent.init(std.testing.allocator, std.testing.io, .{
        .api_key = "",
        .model = "model",
        .base_url = "unsupported://example",
        .params = .{ .openai = .{} },
    }, .{});
    defer agent.deinit();
    const history = [_]sdk.Message{sdk.UserMessage("before")};
    try agent.setMessages(&history);
    const basis = compact.estimateNextRequestTokens("model", &.{}, &history);
    agent.setContextState(.{ .tokens = 1000, .from_provider = true, .estimate = basis });
    try std.testing.expectEqual(@as(u64, 1000), agent.currentContextEstimate(&history));
    const filler: [3000]u8 = @splat('x');
    const grown = [_]sdk.Message{ history[0], sdk.UserMessage(&filler) };
    const grown_estimate = compact.estimateNextRequestTokens("model", &.{}, &grown);
    try std.testing.expectEqual(@as(u64, 1000) + grown_estimate - basis, agent.currentContextEstimate(&grown));
    try agent.replaceMessages(&history, .rewind);
    try std.testing.expect(!agent.contextSnapshot().from_provider);
    try std.testing.expectEqual(basis, agent.currentContextEstimate(&history));
}

test "worker journals provider usage before UI events are drained" {
    const store_mod = @import("session_store.zig");
    const Fixture = struct {
        fn modelId(_: *anyopaque) []const u8 {
            return "model";
        }
        fn generate(_: *anyopaque, alloc: std.mem.Allocator, _: std.Io, _: sdk.model.GenerateParams, _: ?*std.http.Client, _: u32) anyerror!*sdk.model.GenerateResult {
            const result = try alloc.create(sdk.model.GenerateResult);
            result.* = .{
                .text = try alloc.dupe(u8, "done"),
                .finish_reason = .stop,
                .usage = .{ .input_tokens = 1000, .cache_read_tokens = 200, .cache_write_tokens = 30, .output_tokens = 50, .reasoning_tokens = 20, .total_tokens = 1280 },
            };
            return result;
        }
        fn stream(ctx: *anyopaque, alloc: std.mem.Allocator, io: std.Io, params: sdk.model.GenerateParams, client: ?*std.http.Client, retries: u32, _: *sdk.model.StreamContext) anyerror!*sdk.model.GenerateResult {
            return generate(ctx, alloc, io, params, client, retries);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = store_mod.Store{ .gpa = std.testing.allocator, .io = std.testing.io, .base = .{ .handle = tmp.dir.handle } };
    defer store.deinit();
    try store.create("/project");
    var agent = try Agent.init(std.testing.allocator, std.testing.io, .{ .api_key = "", .model = "model", .base_url = "unsupported://example", .params = .{ .openai = .{} } }, .{});
    defer agent.deinit();
    agent.journal = &store;
    agent.journal_id = 65536;
    try agent.publishMetadata(.agent);
    try store.enqueue(.{ .kind = .main_agent, .agentID = agent.journal_id });
    try agent.setMessages(&.{sdk.UserMessage("before")});
    var fixture: u8 = 0;
    const vtable = sdk.model.ModelVTable{ .model_id = Fixture.modelId, .generate = Fixture.generate, .stream = Fixture.stream };
    try agent.startModel(.{ .ctx = &fixture, .vtable = &vtable }, .{ .prompt = "new prompt" });
    agent.task.?.wait();
    try std.testing.expect(agent.task.?.queue.count() > 0);
    try std.testing.expectEqual(@as(u64, 0), agent.usage.total_tokens);
    try store.flush();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const loaded = (try store_mod.load(arena.allocator(), std.testing.io, store.base, store.file_name.?)).?;
    const tokens = loaded.save.main_metadata.?.tokens;
    try std.testing.expectEqual(@as(u64, 1280), tokens.usage.total_tokens);
    try std.testing.expectEqual(@as(u64, 20), tokens.usage.reasoning_tokens);
    try std.testing.expectEqual(@as(u64, 1230), tokens.context_tokens);
    try std.testing.expect(tokens.context_from_provider);
    try std.testing.expect(tokens.context_estimate > 0);
    try std.testing.expectEqualStrings("model", tokens.model);
}
