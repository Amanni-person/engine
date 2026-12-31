// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");
const lp = @import("lightpanda");

const Schema = @import("Schema.zig");
const NodeRegistry = @import("../NodeRegistry.zig");
const TelemetryOutcome = @import("../telemetry/telemetry.zig").Event.Tool.Outcome;

const v8 = lp.js.v8;
const browser_tools = lp.tools;
const BrowserTool = browser_tools.Tool;

const Runtime = @This();

allocator: std.mem.Allocator,
app: *lp.App,
session: *lp.Session,
registry: *NodeRegistry,
env: lp.js.Env,
context: v8.Global,
has_context: bool,
page_ctor: v8.Global,
has_page_ctor: bool,
call_arena: std.heap.ArenaAllocator,
primitive_data: [scriptable_tool_count]PrimitiveData,
console_data: [std.enums.values(ConsoleMethod).len]ConsoleData,
/// Notified before each `console.*` line is written. The REPL uses it to
/// clear the live spinner so script output starts on a clean line instead
/// of colliding with the indicator; MCP streams the line to the caller.
console_observer: ?ConsoleObserver = null,
/// When set, every console line writes here — stderr-bound methods included.
console_sink: ?*std.Io.Writer = null,
/// When set, the script's return value writes here instead of as a console
/// line, so a caller can cap console output without losing it.
result_sink: ?*std.Io.Writer = null,
/// In-flight async `goto`s; emptied before each `runSource` returns.
pending_gotos: std.ArrayList(PendingGoto),
/// In-flight `evaluate`s whose page promise hasn't settled; emptied before each
/// `runSource` returns.
pending_evaluates: std.ArrayList(PendingEvaluate),
/// Restarted per `runSource`; backs the pending entries' `deadline_ms`.
run_timer: std.Io.Timestamp,
/// Cancels a run that outlives it. Null runs without a deadline.
timeout_ms: ?u32 = null,
timed_out: bool = false,
/// Refuses every tool `BrowserTool.replaySafe` rules out, throwing at the call,
/// so a check replay can't repeat an act on the world.
read_only: bool = false,
/// The first tool `read_only` refused in the last run.
refused: ?BrowserTool = null,
cancelled: std.atomic.Value(bool) = .init(false),
/// The `$LP_*` names this run's tool calls had substituted, in `call_arena`.
/// What a run reports to a model or MCP client has their values put back as
/// placeholders, since the client may have written the script.
substituted_env: std.ArrayList([]const u8) = .empty,

/// The runtime installs the scriptable browser tools as script primitives — a
/// superset of what the recorder writes — so every recorded call replays. `buildArgs` adapts each tool's JS calling convention to the JSON
/// `browser_tools.call` expects.
const scriptable_tool_count = blk: {
    var n: usize = 0;
    for (std.enums.values(BrowserTool)) |t| {
        if (t.isScriptable()) n += 1;
    }
    break :blk n;
};

const PrimitiveData = struct {
    runtime: *Runtime,
    tool: BrowserTool,
};

const PendingSelector = struct {
    arena: std.heap.ArenaAllocator,
    parsed: lp.Session.Runner.WaitSelector,

    fn deinit(self: *PendingSelector) void {
        self.arena.deinit();
    }
};

/// An async `goto` not yet settled. The resolver and receiver (`this`) are
/// Globals so they survive the microtask drains between driver iterations.
const PendingGoto = struct {
    frame_id: u32,
    resolver: v8.Global,
    receiver: v8.Global,
    /// `run_timer` reading (ms) past which the navigation is abandoned.
    deadline_ms: u64,
    until: lp.Config.WaitUntil,
    /// `datetime.milliTimestamp(.awake)` at start, for telemetry.
    started_ms: u64,
    selector: ?PendingSelector = null,

    fn reset(self: *PendingGoto) void {
        if (self.selector) |*ps| ps.deinit();
        self.selector = null;
        v8.v8__Global__Reset(&self.resolver);
        v8.v8__Global__Reset(&self.receiver);
    }
};

/// An `evaluate` waiting on its page promise.
const PendingEvaluate = struct {
    handle: browser_tools.EvaluateHandle,
    resolver: v8.Global,
    /// Owns the call's arguments and, later, its result text.
    arena: std.heap.ArenaAllocator,
    call: EvaluateCall,
    /// `run_timer` reading (ms) past which the promise is given up on.
    deadline_ms: u64,

    fn deinit(self: *PendingEvaluate) void {
        v8.v8__Global__Reset(&self.resolver);
        self.arena.deinit();
    }
};

/// What reporting an evaluate needs once it settles.
const EvaluateCall = struct {
    frame_id: ?u32,
    args: ?std.json.Value,
    /// `datetime.milliTimestamp(.awake)` at start, for telemetry.
    started_ms: u64,
};

/// Why `failAllPending` gives up on what is still in flight, as the message
/// each kind of call rejects with.
const Abandon = struct {
    goto: []const u8,
    evaluate: []const u8,

    const cancelled: Abandon = .{ .goto = "navigation cancelled", .evaluate = "promise: cancelled" };
    const abandoned: Abandon = .{ .goto = "navigation abandoned", .evaluate = "promise: the script ended before it settled" };
    const failed: Abandon = .{ .goto = "navigation failed", .evaluate = "promise: tick failed" };
    const out_of_memory: Abandon = .{ .goto = "out of memory", .evaluate = "out of memory" };
};

pub const ConsoleMethod = enum {
    debug,
    @"error",
    info,
    log,
    warn,

    pub fn writesStderr(self: ConsoleMethod) bool {
        return switch (self) {
            .@"error", .warn => true,
            .debug, .info, .log => false,
        };
    }
};

const ConsoleData = struct {
    runtime: *Runtime,
    method: ConsoleMethod,
};

const ConsoleObserver = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque, method: ConsoleMethod, line: []const u8) void,
};

const InitError = error{
    OutOfMemory,
    RuntimeInitFailed,
    TooManyContexts,
};

const RunError = error{
    OutOfMemory,
};

pub fn init(
    allocator: std.mem.Allocator,
    app: *lp.App,
    session: *lp.Session,
    registry: *NodeRegistry,
) InitError!*Runtime {
    const self = try allocator.create(Runtime);
    errdefer allocator.destroy(self);

    self.* = .{
        .allocator = allocator,
        .app = app,
        .session = session,
        .registry = registry,
        .env = undefined,
        .context = undefined,
        .has_context = false,
        .page_ctor = undefined,
        .has_page_ctor = false,
        .call_arena = .init(allocator),
        .primitive_data = undefined,
        .console_data = undefined,
        .pending_gotos = .empty,
        .pending_evaluates = .empty,
        .run_timer = undefined,
    };
    errdefer self.call_arena.deinit();

    // Separate isolate from the page. The full `Env` is used only as an isolate
    // + terminate/microtask carrier; the agent context is bare (no WebAPIs).
    self.env = lp.js.Env.init(app, .{}) catch return error.RuntimeInitFailed;
    errdefer self.env.deinit();
    self.env.protectHeapLimit();

    try self.createContext();
    errdefer self.resetContext();

    return self;
}

pub fn deinit(self: *Runtime) void {
    // A cancel that lands after the run returned leaves the isolate terminating.
    self.env.cancelTerminate();
    // Free leftover Globals while the isolate is still alive (a run terminated
    // mid-flight can leave some).
    for (self.pending_gotos.items) |*pending| pending.reset();
    self.pending_gotos.deinit(self.allocator);
    self.dropPendingEvaluates();
    self.pending_evaluates.deinit(self.allocator);
    self.resetContext();
    self.env.deinit();
    self.call_arena.deinit();
    const allocator = self.allocator;
    allocator.destroy(self);
}

/// Stops the run in flight, from any thread: script JS, page JS it is waiting
/// on, and session waits (`goto`, `waitForSelector`, …).
pub fn cancel(self: *Runtime) void {
    self.cancelled.store(true, .release);
    self.session.browser.env.requestTerminate();
    self.env.requestTerminate();
}

fn checkCancel(context: *anyopaque) bool {
    const self: *Runtime = @ptrCast(@alignCast(context));
    return self.cancelled.load(.acquire);
}

fn createContext(self: *Runtime) InitError!void {
    var hs: lp.js.HandleScope = undefined;
    hs.init(self.env.isolate);
    defer hs.deinit();

    const context = v8.v8__Context__New(self.env.isolate.handle, null, null) orelse
        return error.RuntimeInitFailed;
    v8.v8__Global__New(self.env.isolate.handle, context, &self.context);
    self.has_context = true;

    v8.v8__Context__Enter(context);
    defer v8.v8__Context__Exit(context);

    // The promise-reject callback every `Env` installs reads a browser `Context`
    // from embedder slot 1; this bare context has none. Pin the slot to null so
    // the callback no-ops instead of aligncasting garbage — the script body runs
    // inside an async wrapper, so unhandled rejections happen routinely.
    v8.v8__Context__SetAlignedPointerInEmbedderData(context, 1, null);

    const global = v8.v8__Context__Global(context) orelse return error.RuntimeInitFailed;

    // `Page` is the only global verb; `new Page()` attaches a method for each
    // scriptable tool, reusing these `primitive_data` entries — so fill them here.
    var i: usize = 0;
    for (std.enums.values(BrowserTool)) |t| {
        if (!t.isScriptable()) continue;
        self.primitive_data[i] = .{ .runtime = self, .tool = t };
        i += 1;
    }
    try self.installPage(context, global);
    try self.installConsole(context, global);
}

fn resetContext(self: *Runtime) void {
    if (self.has_page_ctor) {
        v8.v8__Global__Reset(&self.page_ctor);
        self.has_page_ctor = false;
    }
    if (!self.has_context) return;
    v8.v8__Global__Reset(&self.context);
    self.env.isolate.notifyContextDisposed();
    self.has_context = false;
}

const Callback = *const fn (?*const v8.FunctionCallbackInfo) callconv(.c) void;

/// Install `callback` (carrying `data` as its `External`) under `name` on `object`.
fn installFunction(
    self: *Runtime,
    context: *const v8.Context,
    object: *const v8.Object,
    name: []const u8,
    callback: Callback,
    data: *anyopaque,
) InitError!void {
    const external = self.env.isolate.createExternal(data);
    const func = v8.v8__Function__New__DEFAULT2(context, callback, external) orelse
        return error.RuntimeInitFailed;
    try self.setObjectProperty(context, object, name, @ptrCast(func));
}

/// `Page` is a template so `status` can be an accessor: a page can navigate
/// without a `goto` (a click, a form submit), which would leave a value stale.
fn installPage(self: *Runtime, context: *const v8.Context, global: *const v8.Object) InitError!void {
    const isolate = self.env.isolate;
    const external: *const v8.Value = @ptrCast(isolate.createExternal(self));
    const template = v8.v8__FunctionTemplate__New__DEFAULT3(isolate.handle, pageConstructor, external) orelse
        return error.RuntimeInitFailed;
    const getter = v8.v8__FunctionTemplate__New__DEFAULT3(isolate.handle, statusCallback, external) orelse
        return error.RuntimeInitFailed;
    const key = isolate.initStringHandle("status") catch return error.RuntimeInitFailed;
    const prototype = v8.v8__FunctionTemplate__PrototypeTemplate(template);
    v8.v8__Template__SetAccessorProperty(@ptrCast(prototype), @ptrCast(key), getter, null, v8.ReadOnly);

    const func = v8.v8__FunctionTemplate__GetFunction(template, context) orelse
        return error.RuntimeInitFailed;
    v8.v8__Global__New(isolate.handle, func, &self.page_ctor);
    self.has_page_ctor = true;
    try self.setObjectProperty(context, global, "Page", @ptrCast(func));
}

fn installConsole(
    self: *Runtime,
    context: *const v8.Context,
    global: *const v8.Object,
) InitError!void {
    const console = v8.v8__Object__New(self.env.isolate.handle) orelse
        return error.RuntimeInitFailed;

    for (std.enums.values(ConsoleMethod), 0..) |method, i| {
        self.console_data[i] = .{ .runtime = self, .method = method };
        try self.installFunction(context, console, @tagName(method), consoleCallback, &self.console_data[i]);
    }

    try setObjectProperty(self, context, global, "console", @ptrCast(console));
}

fn setObjectProperty(
    self: *Runtime,
    context: *const v8.Context,
    object: *const v8.Object,
    name: []const u8,
    value: *const v8.Value,
) InitError!void {
    var out: v8.MaybeBool = undefined;
    v8.v8__Object__Set(
        object,
        context,
        @ptrCast(self.env.isolate.initStringHandle(name) catch return error.RuntimeInitFailed),
        value,
        &out,
    );
    if (!out.has_value or !out.value) return error.RuntimeInitFailed;
}

/// What a captured run printed and returned, in the caller's arena.
pub const Captured = struct {
    /// Every console line, capped, ending in a note when the cap dropped some.
    console: []const u8,
    /// Kept apart from the console, so the cap can't drop it.
    returned: []const u8,
    /// The thrown error, formatted; null when the run completed.
    message: ?[]const u8,
    timed_out: bool,
};

/// `runSource` with the console capped at `console_cap` bytes and the return
/// value captured, as the MCP `run` tool and the `--save` check replay report it.
pub fn runCaptured(self: *Runtime, arena: std.mem.Allocator, source: []const u8, name: []const u8, console_cap: u32) RunError!Captured {
    var console: std.Io.Writer.Allocating = .init(arena);
    var capped: lp.LimitedWriter = .init(&console.writer, console_cap);
    var returned: std.Io.Writer.Allocating = .init(arena);
    const sinks = .{ self.console_sink, self.result_sink };
    self.console_sink = &capped.writer;
    self.result_sink = &returned.writer;
    defer self.console_sink, self.result_sink = sinks;

    const message = try self.runSource(source, name);
    var printed = console.toArrayList();
    if (capped.truncated) {
        if (!std.mem.endsWith(u8, printed.items, "\n")) try printed.append(arena, '\n');
        try printed.print(arena, "[console output truncated at {d} bytes]\n", .{console_cap});
    }
    const names = self.substituted_env.items;
    return .{
        .console = printed.items,
        .returned = try browser_tools.restorePlaceholders(arena, returned.written(), names),
        .message = if (message) |m| try browser_tools.restorePlaceholders(arena, try arena.dupe(u8, m), names) else null,
        .timed_out = self.timed_out,
    };
}

/// Run script source in the agent context. Returns null on success; on a JS
/// compile/runtime exception returns a formatted error allocated in this
/// runtime's call arena and valid until deinit or the next run.
pub fn runSource(self: *Runtime, source: []const u8, name: []const u8) RunError!?[]const u8 {
    _ = self.call_arena.reset(.retain_capacity);
    self.substituted_env = .empty;
    self.timed_out = false;
    self.refused = null;

    const previous_hook = self.session.cancel_hook;
    self.session.cancel_hook = .{ .context = @ptrCast(self), .check = checkCancel };
    defer self.session.cancel_hook = previous_hook;

    var done: std.Io.Event = .unset;
    const deadline = if (self.timeout_ms) |ms|
        std.Thread.spawn(.{}, cancelAtDeadline, .{ self, &done, ms }) catch
            return try self.dupeError("could not start the script timer")
    else
        null;
    const result = self.evaluate(source, name);
    if (deadline) |thread| {
        done.set(lp.io);
        thread.join();
    }
    if (self.cancelled.swap(false, .acq_rel)) {
        self.env.cancelTerminate();
        self.session.browser.env.cancelTerminate();
    }
    return result;
}

fn cancelAtDeadline(self: *Runtime, done: *std.Io.Event, timeout_ms: u32) void {
    const deadline: std.Io.Clock.Timestamp = .fromNow(lp.io, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake });
    // Spurious wakeups also report Timeout; only the deadline counts.
    while (true) {
        if (done.waitTimeout(lp.io, .{ .deadline = deadline })) |_| return else |_| {}
        if (deadline.compare(.lte, .now(lp.io, .awake))) break;
    }
    self.timed_out = true;
    self.cancel();
}

fn evaluate(self: *Runtime, source: []const u8, name: []const u8) RunError!?[]const u8 {
    self.run_timer = .now(lp.io, .boot);

    var hs: lp.js.HandleScope = undefined;
    hs.init(self.env.isolate);
    defer hs.deinit();

    const context: *const v8.Context = @ptrCast(v8.v8__Global__Get(&self.context, self.env.isolate.handle) orelse
        return try self.dupeError("agent script context is not available"));
    v8.v8__Context__Enter(context);
    defer v8.v8__Context__Exit(context);

    var try_catch: v8.TryCatch = undefined;
    v8.v8__TryCatch__CONSTRUCT(&try_catch, self.env.isolate.handle);
    defer v8.v8__TryCatch__DESTRUCT(&try_catch);

    const script_name = self.env.isolate.initStringHandle(name) catch
        return try self.dupeError("RangeError: Invalid string length");
    // Wrap in an async IIFE so the source can use top-level `await` (e.g.
    // `await page.goto(...)`). The wrapper evaluates to a Promise; a top-level
    // `return <expr>` becomes that Promise's value, which we echo. (A bare
    // trailing expression no longer auto-prints — `await` and a script
    // completion value are mutually exclusive in JS.)
    const wrapped = self.call_arena.allocator().print("(async () => {{\n{s}\n}})()", .{source}) catch
        return try self.dupeError("out of memory");
    const script_source = self.env.isolate.initStringHandle(wrapped) catch
        return try self.dupeError("RangeError: Invalid string length");

    var origin: v8.ScriptOrigin = undefined;
    v8.v8__ScriptOrigin__CONSTRUCT(&origin, script_name);

    var compiler_source: v8.ScriptCompilerSource = undefined;
    v8.v8__ScriptCompiler__Source__CONSTRUCT2(script_source, &origin, null, &compiler_source);
    defer v8.v8__ScriptCompiler__Source__DESTRUCT(&compiler_source);

    const script = v8.v8__ScriptCompiler__Compile(
        context,
        &compiler_source,
        v8.kNoCompileOptions,
        v8.kNoCacheNoReason,
    ) orelse return try self.formatCaught(context, &try_catch, "compile failed");

    const completion = v8.v8__Script__Run(script, context) orelse
        return try self.formatCaught(context, &try_catch, "script failed");

    // `goto` only *starts* a navigation, so the root Promise is usually still
    // pending; drive the in-flight ones to completion.
    const root: *const v8.Promise = @ptrCast(completion);
    self.driveAsync(context, &try_catch, root);
    if (v8.v8__TryCatch__HasCaught(&try_catch)) {
        return try self.formatCaught(context, &try_catch, "script failed");
    }

    // A still-pending root means the script awaited something we can't settle
    // (no async navigation is in flight) — stay silent.
    const state = promiseState(root);
    if (state != v8.kFulfilled and state != v8.kRejected) return null;
    const completion_value = v8.v8__Promise__Result(root) orelse return null;
    if (state == v8.kRejected) return try self.formatRejection(context, completion_value);
    self.printCompletion(context, completion_value);
    return null;
}

/// `v8__Promise__State` returns the `c_uint` `PromiseState`, but the `k*`
/// constants are `c_int`; normalize so comparisons and switches type-check.
fn promiseState(promise: *const v8.Promise) c_int {
    return @intCast(v8.v8__Promise__State(promise));
}

/// Format a script's rejection reason into a run-arena message. Prefers a thrown
/// Error's `.message` so the caller's own "Error:" label isn't doubled
/// (`Value.toString` on an Error yields "Error: <message>").
fn formatRejection(self: *Runtime, context: *const v8.Context, reason: *const v8.Value) RunError![]const u8 {
    const value = self.errorMessage(context, reason) orelse reason;
    const text = self.valueToString(self.call_arena.allocator(), context, value) catch
        return try self.dupeError("script failed");
    return try self.dupeError(text);
}

/// The `.message` of a thrown Error (a string), or null when `reason` is not an
/// Error-like object — in which case the caller stringifies the value itself.
fn errorMessage(self: *Runtime, context: *const v8.Context, reason: *const v8.Value) ?*const v8.Value {
    if (!v8.v8__Value__IsObject(reason)) return null;
    const key: *const v8.Value = @ptrCast(self.env.isolate.initStringHandle("message") catch return null);
    const message = v8.v8__Object__Get(@ptrCast(reason), context, key) orelse return null;
    return if (v8.v8__Value__IsString(message)) message else null;
}

/// Echo a script's output — the value it `return`s from the async wrapper, so a
/// script ending in `return page.extract(...)` prints without `console.log`.
/// `undefined` — no `return`, or a bare trailing expression — stays silent.
fn printCompletion(self: *Runtime, context: *const v8.Context, value: *const v8.Value) void {
    if (v8.v8__Value__IsUndefined(value)) return;

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const text = self.displayString(arena_state.allocator(), context, value) catch return;
    if (self.result_sink) |sink| {
        sink.print("{s}\n", .{text}) catch {};
        return;
    }
    self.writeConsoleLine(.log, text);
}

/// Unwrap a callback's info handle and its `External` payload (the `*T` passed
/// to `installFunction`). Returns null — so the callback no-ops — if either is
/// missing.
fn callbackData(comptime T: type, info_handle: ?*const v8.FunctionCallbackInfo) ?struct { *const v8.FunctionCallbackInfo, *T } {
    const info = info_handle orelse return null;
    const raw_data = v8.v8__FunctionCallbackInfo__Data(info) orelse return null;
    const data: *T = @ptrCast(@alignCast(v8.v8__External__Value(@ptrCast(raw_data)) orelse return null));
    return .{ info, data };
}

fn primitiveCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const data = callbackData(PrimitiveData, info_handle) orelse return;
    data.runtime.invoke(data.tool, info);
}

fn consoleCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const data = callbackData(ConsoleData, info_handle) orelse return;
    data.runtime.invokeConsole(data.method, info);
}

fn pageConstructor(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const self = callbackData(Runtime, info_handle) orelse return;
    self.construct(info);
}

fn closeCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const self = callbackData(Runtime, info_handle) orelse return;
    self.invokeClose(info);
}

fn popupsCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const self = callbackData(Runtime, info_handle) orelse return;
    self.invokePopups(info);
}

/// `new Page()`: attach a method for every scriptable tool (including `goto`) plus
/// `page_methods`. `__lpFrameId` is left unset until the first `goto` navigates the page.
fn construct(self: *Runtime, info: *const v8.FunctionCallbackInfo) void {
    if (!v8.v8__FunctionCallbackInfo__IsConstructCall(info)) {
        return self.throwTypeError("Page must be called with new");
    }
    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse
        return self.throwError("internal: missing callback context");
    const this = v8.v8__FunctionCallbackInfo__This(info) orelse
        return self.throwError("internal: missing receiver");

    for (&self.primitive_data) |*data| {
        self.installFunction(context, this, @tagName(data.tool), primitiveCallback, data) catch
            return self.throwError("failed to construct page");
    }
    for (page_methods) |m| {
        self.installFunction(context, this, m.name, m.callback, self) catch
            return self.throwError("failed to construct page");
    }
}

const PageMethod = struct {
    name: []const u8,
    callback: Callback,
    /// Rendered by `zig build docs`.
    summary: []const u8,
    returns: []const u8,
};

/// The page methods besides the scriptable tools.
pub const page_methods = [_]PageMethod{
    .{ .name = "close", .callback = closeCallback, .summary = "Stales the handle, so later calls on it fail. The page itself is reclaimed on the next `goto` or at script end.", .returns = "Nothing" },
    .{ .name = "popups", .callback = popupsCallback, .summary = "Returns `Page` handles for other live popups in this page's tab group (excluding the receiver and opener). This handle stays on its own tab. Closing a returned handle with `close()` only stales the handle; the tab stays open.", .returns = "Array of `Page`" },
};

pub fn isPageMethod(name: []const u8) bool {
    for (page_methods) |m| {
        if (std.mem.eql(u8, m.name, name)) return true;
    }
    return false;
}

/// Property carrying a page handle's claim on a live frame. Numeric while the
/// page is navigated; absent/undefined once never-navigated or closed.
const frame_id_key = "__lpFrameId";

/// `page.close()`: stale the wrapper so later method calls error. A single
/// synchronous page has no popups to free; the active page is reclaimed on the
/// next `goto` or at script end.
fn invokeClose(self: *Runtime, info: *const v8.FunctionCallbackInfo) void {
    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse return;
    const this = v8.v8__FunctionCallbackInfo__This(info) orelse return;
    self.setObjectProperty(context, this, frame_id_key, self.env.isolate.initUndefined()) catch {};
}

/// `page.popups()`: return live `Page` handles for other popups in this page's
/// tab group (excluding the receiver and opener). The opener handle stays bound
/// to its own tab.
fn invokePopups(self: *Runtime, info: *const v8.FunctionCallbackInfo) void {
    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse {
        self.throwError("internal: missing callback context");
        return;
    };
    const frame_id = self.checkedReceiverFrame(context, info) catch return;

    var popup_ids: std.ArrayList(u32) = .empty;
    defer popup_ids.deinit(self.allocator);

    if (self.session.findFrameByFrameId(frame_id)) |frame| {
        const owner = self.session.popupOwner(frame.page);
        for (owner.popups.items) |popup_id| {
            if (popup_id == frame_id) continue;
            if (self.session.findFrameByFrameId(popup_id) == null) continue;
            popup_ids.append(self.allocator, popup_id) catch return self.throwError("out of memory");
        }
    }

    const arr = v8.v8__Array__New(self.env.isolate.handle, @intCast(popup_ids.items.len)) orelse
        return self.throwError("internal: array alloc failed");
    const ctor: *const v8.Function = @ptrCast(v8.v8__Global__Get(&self.page_ctor, self.env.isolate.handle) orelse
        return self.throwError("internal: missing Page constructor"));
    for (popup_ids.items, 0..) |popup_id, i| {
        const page_obj = v8.v8__Function__NewInstance(ctor, context, 0, null) orelse
            return self.throwError("failed to construct popup page");
        self.bindFrameId(context, page_obj, popup_id) catch
            return self.throwError("internal: page bind failed");
        var out: v8.MaybeBool = undefined;
        v8.v8__Object__SetAtIndex(@ptrCast(arr), context, @intCast(i), @ptrCast(page_obj), &out);
        if (!out.has_value or !out.value) return self.throwError("internal: array set failed");
    }
    self.setReturnValue(info, @ptrCast(arr));
}

fn statusCallback(info_handle: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info, const self = callbackData(Runtime, info_handle) orelse return;
    self.getStatus(info);
}

/// `page.status`: the HTTP status of the document the page holds now, null when
/// it has none (`about:blank`), undefined without a page: never navigated,
/// closed, or lost to a failed `goto`.
fn getStatus(self: *Runtime, info: *const v8.FunctionCallbackInfo) void {
    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse return;
    const frame_id = self.receiverFrameId(context, info) orelse return;
    const frame = self.session.findFrameByFrameId(frame_id) orelse return;
    const status = frame._http_status orelse return self.setReturnValue(info, self.env.isolate.initNull());
    const value = v8.v8__Integer__NewFromUnsigned(self.env.isolate.handle, status) orelse return;
    self.setReturnValue(info, @ptrCast(value));
}

fn invoke(self: *Runtime, tool: BrowserTool, info: *const v8.FunctionCallbackInfo) void {
    // Owned, not shared: marshalling runs JS (`toJSON`) that can re-enter a
    // primitive; a shared arena would let the nested call reset ours mid-flight.
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse {
        self.throwError("internal: missing callback context");
        return;
    };

    if (self.read_only and !tool.replaySafe()) {
        if (self.refused == null) self.refused = tool;
        return self.throwError("this run only reads pages; it doesn't click, type keys, run page JavaScript, log in or write files");
    }

    // Its arguments go in an arena that can outlive this call.
    if (tool == .evaluate) return self.invokeEvaluate(context, info);

    const args = self.checkedArgs(arena, context, tool, info) catch return;

    if (tool == .goto) return self.invokeGoto(arena, context, info, args);
    std.debug.assert(!tool.isAsync());

    const frame_id = self.checkedReceiverFrame(context, info) catch return;

    self.session.setToolFrameOverride(frame_id);
    defer self.session.setToolFrameOverride(null);

    const result = self.callTool(arena, tool, args) catch |err| switch (err) {
        error.OutOfMemory => return self.throwError("out of memory"),
    };

    switch (result) {
        .ok => |ok| {
            if (ok.warning) |warning| {
                const msg = if (std.mem.startsWith(u8, warning, "extract: "))
                    arena.print("warning: page.{s}", .{warning}) catch return self.throwError("out of memory")
                else
                    warning;
                self.writeConsoleLine(.warn, msg);
            }
            if (!tool.returnsJson()) return self.setReturnString(info, ok.text);
            const json = if (tool == .extract) self.normalizeExtractReturnJson(arena, ok.text) catch |err| switch (err) {
                error.OutOfMemory => return self.throwError("out of memory"),
            } else ok.text;
            self.setReturnJson(context, info, json);
        },
        .fail => |message| self.throwError(message),
    }
}

/// Start the receiver Page's navigation and return a *pending* Promise of the
/// page object; `driveAsync` settles it once the frame loads. This is what lets
/// `Promise.all([a.goto(x), b.goto(y)])` fetch both in parallel.
fn invokeGoto(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    args: ?std.json.Value,
) void {
    const resolver = v8.v8__Promise__Resolver__New(context) orelse
        return self.throwError("internal: resolver alloc failed");
    const promise = v8.v8__Promise__Resolver__GetPromise(resolver) orelse
        return self.throwError("internal: promise alloc failed");
    self.setReturnValue(info, @ptrCast(promise));

    const this = v8.v8__FunctionCallbackInfo__This(info) orelse
        return self.rejectResolver(context, resolver, "navigation failed");

    const started_ms = lp.datetime.milliTimestamp(.awake);
    var selector_arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer selector_arena.deinit();

    // Non-null on a re-goto: startGoto replaces only that page, not its siblings.
    const receiver_frame_id = self.receiverFrameId(context, info);
    // startGoto is browser-side work; run it under the browser's isolate.
    // Settle the resolver only after the block: a `return` inside it runs
    // script-isolate work before the deferred exit.
    const maybe_started: browser_tools.ToolError!browser_tools.StartedGoto = blk: {
        self.session.browser.env.isolate.enter();
        defer self.session.browser.env.isolate.exit();
        break :blk browser_tools.startGoto(arena, selector_arena.allocator(), self.session, self.registry, args, receiver_frame_id);
    };
    const started = switch (maybe_started catch |err| {
        const message = if (err == error.OutOfMemory) "out of memory" else "navigation failed";
        self.recordGoto(browser_tools.errorOutcome(err), started_ms);
        return self.rejectResolver(context, resolver, message);
    }) {
        .started => |started| started,
        .invalid => |message| {
            self.recordGoto(browser_tools.errorOutcome(error.InvalidParams), started_ms);
            return self.rejectResolver(context, resolver, message);
        },
    };

    var pending: PendingGoto = .{
        .frame_id = started.frame_id,
        .resolver = undefined,
        .receiver = undefined,
        .deadline_ms = self.elapsedMs() + started.timeout_ms,
        .until = started.until,
        .started_ms = started_ms,
        .selector = if (started.selector) |parsed| .{ .arena = selector_arena, .parsed = parsed } else null,
    };
    if (pending.selector != null) selector_arena = .init(self.allocator);
    v8.v8__Global__New(self.env.isolate.handle, resolver, &pending.resolver);
    v8.v8__Global__New(self.env.isolate.handle, this, &pending.receiver);
    self.pending_gotos.append(self.allocator, pending) catch {
        pending.reset();
        return self.rejectResolver(context, resolver, "out of memory");
    };
}

/// Run the receiver Page's `evaluate` and return a Promise of its result. Page
/// code that returns a still-pending promise leaves it to `driveAsync`, which
/// is what lets `Promise.all([page.evaluate(a), page.evaluate(b)])` overlap
/// their fetches.
fn invokeEvaluate(self: *Runtime, context: *const v8.Context, info: *const v8.FunctionCallbackInfo) void {
    // Moves into `pending_evaluates` when the page promise is still pending.
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    var keep_arena = false;
    defer if (!keep_arena) arena_state.deinit();
    const arena = arena_state.allocator();

    const args = self.checkedArgs(arena, context, .evaluate, info) catch return;
    const frame_id = self.receiverFrameId(context, info);

    const resolver = v8.v8__Promise__Resolver__New(context) orelse
        return self.throwError("internal: resolver alloc failed");
    const promise = v8.v8__Promise__Resolver__GetPromise(resolver) orelse
        return self.throwError("internal: promise alloc failed");
    self.setReturnValue(info, @ptrCast(promise));

    var call: EvaluateCall = .{ .frame_id = frame_id, .args = args, .started_ms = lp.datetime.milliTimestamp(.awake) };
    // Settle the resolver only after the block, as in `invokeGoto`.
    const maybe_started: browser_tools.ToolError!browser_tools.StartedEvaluate = blk: {
        self.session.browser.env.isolate.enter();
        defer self.session.browser.env.isolate.exit();
        break :blk browser_tools.startEvaluate(arena, self.session, self.registry, args, frame_id);
    };
    const started = maybe_started catch |err|
        return self.settleEvaluate(context, resolver, arena, call, err);

    call.frame_id = started.frame_id;
    const frame_changed = started.frame_id != null and started.frame_id != frame_id;
    if (frame_changed) {
        const new_frame_id = started.frame_id.?;
        const bound = if (v8.v8__FunctionCallbackInfo__This(info)) |this|
            if (self.bindFrameId(context, this, new_frame_id)) |_| true else |_| false
        else
            false;
        if (!bound) {
            if (started.state == .pending) self.abandonEvaluate(&started.state.pending);
            self.closeUnboundGotoPage(new_frame_id);
            return self.settleEvaluate(context, resolver, arena, call, error.InternalError);
        }
    }

    switch (started.state) {
        .done => |result| self.settleEvaluate(context, resolver, arena, call, result),
        .pending => |handle| {
            var pending: PendingEvaluate = .{
                .handle = handle,
                .resolver = undefined,
                .arena = arena_state,
                .call = call,
                .deadline_ms = self.elapsedMs() + handle.timeout_ms,
            };
            v8.v8__Global__New(self.env.isolate.handle, resolver, &pending.resolver);
            self.pending_evaluates.append(self.allocator, pending) catch {
                v8.v8__Global__Reset(&pending.resolver);
                self.abandonEvaluate(&handle);
                return self.settleEvaluate(context, resolver, arena, call, error.OutOfMemory);
            };
            keep_arena = true;
        },
    }
}

/// Resolve or reject one evaluate's Promise with its result, and report the
/// call: it settles here, outside `browser_tools.call`.
fn settleEvaluate(
    self: *Runtime,
    context: *const v8.Context,
    resolver: *const v8.PromiseResolver,
    arena: std.mem.Allocator,
    call: EvaluateCall,
    result: browser_tools.ToolError!browser_tools.ToolResult,
) void {
    {
        self.session.setToolFrameOverride(call.frame_id);
        defer self.session.setToolFrameOverride(null);
        browser_tools.reportCall(self.session, .evaluate, "evaluate", call.args, .script, result, call.started_ms);
    }
    const r = result catch |err| return self.rejectResolver(context, resolver, toolErrorMessage(arena, .evaluate, err));
    if (r.is_error) return self.rejectResolver(context, resolver, r.text);
    const text = self.env.isolate.initStringHandle(r.text) catch
        return self.rejectResolver(context, resolver, "RangeError: Invalid string length");
    self.resolveResolver(context, resolver, @ptrCast(text));
}

fn settlePendingEvaluate(self: *Runtime, context: *const v8.Context, pending: *PendingEvaluate, result: browser_tools.ToolError!browser_tools.ToolResult) void {
    const resolver: *const v8.PromiseResolver = @ptrCast(v8.v8__Global__Get(&pending.resolver, self.env.isolate.handle));
    self.settleEvaluate(context, resolver, pending.arena.allocator(), pending.call, result);
}

/// The result of a pending evaluate that settled, lost its document or ran past
/// its deadline, null while it is still waiting.
fn pollPending(self: *Runtime, pending: *PendingEvaluate, now_ms: u64) browser_tools.ToolError!?browser_tools.ToolResult {
    // Browser-side work, under the browser's isolate and aimed at the
    // evaluate's own page: finishing reads `session.currentFrame()`.
    self.session.setToolFrameOverride(pending.handle.frame_id);
    defer self.session.setToolFrameOverride(null);
    self.session.browser.env.isolate.enter();
    defer self.session.browser.env.isolate.exit();

    if (try browser_tools.pollEvaluate(pending.arena.allocator(), self.session, self.registry, &pending.handle)) |result| return result;
    if (now_ms < pending.deadline_ms) return null;
    browser_tools.abandonEvaluate(self.session, &pending.handle);
    return .{ .text = "promise: timed out waiting for resolution", .is_error = true };
}

/// Settle each pending evaluate whose page promise settled, whose document went
/// away or whose deadline passed, compacting survivors back in place. Returns
/// whether any settled.
fn settleEvaluates(self: *Runtime, context: *const v8.Context) bool {
    if (self.pending_evaluates.items.len == 0) return false;
    const now_ms = self.elapsedMs();
    var write: usize = 0;
    for (self.pending_evaluates.items) |*pending| {
        const settled: browser_tools.ToolError!browser_tools.ToolResult = if (self.pollPending(pending, now_ms)) |polled|
            polled orelse {
                self.pending_evaluates.items[write] = pending.*;
                write += 1;
                continue;
            }
        else |err|
            err;
        self.settlePendingEvaluate(context, pending, settled);
        pending.deinit();
    }
    const settled_any = write != self.pending_evaluates.items.len;
    self.pending_evaluates.shrinkRetainingCapacity(write);
    return settled_any;
}

fn abandonEvaluate(self: *Runtime, handle: *const browser_tools.EvaluateHandle) void {
    self.session.browser.env.isolate.enter();
    defer self.session.browser.env.isolate.exit();
    browser_tools.abandonEvaluate(self.session, handle);
}

/// Free every still-pending evaluate without settling its Promise.
fn dropPendingEvaluates(self: *Runtime) void {
    for (self.pending_evaluates.items) |*pending| {
        self.abandonEvaluate(&pending.handle);
        pending.deinit();
    }
    self.pending_evaluates.clearRetainingCapacity();
}

fn toolErrorMessage(arena: std.mem.Allocator, tool: BrowserTool, err: browser_tools.ToolError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.FrameNotLoaded => "no page loaded - run page.goto(url) first",
        else => arena.print("{s} failed: {s}", .{ @tagName(tool), browser_tools.errorMessage(err) }) catch "out of memory",
    };
}

/// Drive every in-flight `goto` and `evaluate` to completion: each pass ticks
/// the browser over their frames, settles those that finished, then drains
/// microtasks so awaiting continuations run (and may start more). Ends when the
/// root Promise settles, nothing is in flight, or the script is cancelled.
fn driveAsync(self: *Runtime, context: *const v8.Context, try_catch: *const v8.TryCatch, root: *const v8.Promise) void {
    const tick_ms = 50;
    var runner = self.session.runner(.{});

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();

    // Settle anything resolved synchronously, so a goto-free run still drains.
    self.env.performIsolateMicrotasks();

    while (true) {
        const state = promiseState(root);
        if (state == v8.kFulfilled or state == v8.kRejected) break;
        if (v8.v8__TryCatch__HasCaught(try_catch)) break;
        if (self.pending_gotos.items.len == 0 and self.pending_evaluates.items.len == 0) break;
        if (self.session.isCancelled()) {
            self.failAllPending(context, .cancelled);
            break;
        }

        // The gotos' conditions come first, lined up with `pending_gotos`. An
        // evaluate's only keeps its page ticking: without a condition the tick
        // doesn't pump HTTP, and its fetches would never land.
        const goto_count = self.pending_gotos.items.len;
        _ = arena_state.reset(.retain_capacity);
        const conditions = arena_state.allocator().alloc(lp.Session.Runner.WaitCondition, goto_count + self.pending_evaluates.items.len) catch {
            self.failAllPending(context, .out_of_memory);
            break;
        };
        var soonest: u64 = std.math.maxInt(u64);
        for (self.pending_gotos.items, conditions[0..goto_count]) |pending, *condition| {
            condition.* = .{
                .frame_id = pending.frame_id,
                .until = pending.until,
                .selector = if (pending.selector) |ps| ps.parsed else null,
            };
            soonest = @min(soonest, pending.deadline_ms);
        }
        for (self.pending_evaluates.items, conditions[goto_count..]) |pending, *condition| {
            condition.* = .{ .frame_id = pending.handle.frame_id };
            soonest = @min(soonest, pending.deadline_ms);
        }
        const until_soonest_ms = soonest -| self.elapsedMs();

        // Browser-side tick: run under the browser's isolate, exit before the
        // agent-side settling below (the Runtime owns a separate isolate).
        var tick_failed = false;
        // How long the page has nothing due for, when the tick didn't wait.
        var idle_ms: u64 = 0;
        {
            // Publish the soonest pending deadline as the http client's sync
            // deadline: a parser-blocking subresource fetched during this tick
            // spins inside `submitSync` on the same stack and would otherwise
            // hold the tick past every deadline (see HttpClient.wait_deadline_ms).
            const http_client = &self.session.browser.http_client;
            http_client.setWaitDeadline(lp.datetime.milliTimestamp(.boot) + until_soonest_ms);
            defer http_client.setWaitDeadline(null);

            self.session.browser.env.isolate.enter();
            defer self.session.browser.env.isolate.exit();
            if (runner.tick(tick_ms, conditions)) |ticked| {
                idle_ms = switch (ticked) {
                    .done => tick_ms,
                    .ok => |next_ms| next_ms,
                };
            } else |_| {
                tick_failed = true;
            }
        }
        if (tick_failed) {
            self.failAllPending(context, .failed);
            break;
        }

        const settled_goto = self.settleCompleted(context, conditions[0..goto_count]);
        const settled_evaluate = self.settleEvaluates(context);
        self.env.performIsolateMicrotasks();

        // When nothing settled and the tick returned a wait hint (for example
        // an idle page waiting on a `waitSelector` timer or page promise),
        // sleep here rather than spinning CPU.
        if (!settled_goto and !settled_evaluate and self.pending_gotos.items.len == goto_count and (goto_count > 0 or self.pending_evaluates.items.len > 0)) {
            const sleep_ms: u32 = @intCast(@min(until_soonest_ms, idle_ms));
            if (sleep_ms > 0) lp.io.sleep(.fromMilliseconds(sleep_ms), .awake) catch {};
        }
    }

    // Reject anything still in flight (fire-and-forget call, or a broken-out loop).
    self.failAllPending(context, .abandoned);
}

/// Settle each pending goto that finished or timed out, compacting survivors back
/// in place. `conditions[i]` lines up with `pending_gotos.items[i]` (same pass).
fn settleCompleted(self: *Runtime, context: *const v8.Context, conditions: []const lp.Session.Runner.WaitCondition) bool {
    const now_ms = self.elapsedMs();
    var write: usize = 0;
    for (conditions, 0..) |condition, i| {
        const pending = &self.pending_gotos.items[i];
        // Deadline first for pending and complete conditions: a complete set
        // during the deadline tick itself (e.g. the sync deadline aborted the
        // parser-blocking subresource and let the document finish) must still
        // settle as a timeout — the caller's bound already elapsed. A genuine
        // error keeps reporting .failed regardless.
        const outcome: ?Outcome = blk: {
            if (condition.status == .err) break :blk .failed;
            if (now_ms >= pending.deadline_ms) break :blk .timed_out;
            break :blk switch (condition.status) {
                .complete => .loaded,
                .pending => null,
                .err => unreachable,
            };
        };
        if (outcome) |o| {
            self.settlePending(context, pending, o);
        } else {
            self.pending_gotos.items[write] = pending.*;
            write += 1;
        }
    }
    const settled_any = write != self.pending_gotos.items.len;
    self.pending_gotos.shrinkRetainingCapacity(write);
    return settled_any;
}

const Outcome = enum { loaded, failed, timed_out };

/// Resolve or reject one pending goto's Promise and free its Globals.
fn settlePending(self: *Runtime, context: *const v8.Context, pending: *PendingGoto, outcome: Outcome) void {
    const resolver: *const v8.PromiseResolver = @ptrCast(v8.v8__Global__Get(&pending.resolver, self.env.isolate.handle));
    var result: TelemetryOutcome = switch (outcome) {
        .loaded => .ok,
        .failed => .navigation_failed,
        .timed_out => .navigation_timeout,
    };
    switch (outcome) {
        .loaded, .timed_out => done: {
            const frame = self.session.findFrameByFrameId(pending.frame_id);
            // Match MCP goto and Playwright: keep the handle bound when the
            // document started parsing before the deadline; still reject so the
            // caller knows the load did not finish.
            const has_document = frame != null and frame.?._last_navigate_error == null and
                (outcome == .loaded or frame.?._parse_state != .pre);
            if (!has_document) {
                self.closeUnboundGotoPage(pending.frame_id);
                if (outcome == .loaded) {
                    self.rejectResolver(context, resolver, "navigation failed");
                    result = .navigation_failed;
                } else {
                    self.rejectResolver(context, resolver, "navigation timed out");
                }
                break :done;
            }
            const this: *const v8.Object = @ptrCast(v8.v8__Global__Get(&pending.receiver, self.env.isolate.handle));
            self.bindFrameId(context, this, pending.frame_id) catch {
                self.closeUnboundGotoPage(pending.frame_id);
                self.rejectResolver(context, resolver, "internal: page bind failed");
                result = .internal;
                break :done;
            };
            if (outcome == .loaded) {
                self.resolveResolver(context, resolver, @ptrCast(this));
            } else {
                const timeout_msg = if (pending.selector != null) "navigation timed out waiting for selector" else "navigation timed out";
                self.rejectResolver(context, resolver, timeout_msg);
            }
        },
        .failed => {
            self.closeUnboundGotoPage(pending.frame_id);
            self.rejectResolver(context, resolver, "navigation failed");
        },
    }
    self.recordGoto(result, pending.started_ms);
    // Async gotos settle here, outside `browser_tools.call`.
    if (self.session.tool_observer) |observer| {
        const reported: browser_tools.ToolResult = .{ .text = @tagName(outcome), .is_error = outcome != .loaded, .navigated = true };
        observer.onCall(observer.context, "goto", null, &reported, lp.datetime.milliTimestamp(.awake) -| pending.started_ms, self.session.findFrameByFrameId(pending.frame_id));
    }
    pending.reset();
}

fn closeUnboundGotoPage(self: *Runtime, frame_id: u32) void {
    self.session.browser.env.isolate.enter();
    defer self.session.browser.env.isolate.exit();
    if (self.session.livePage(frame_id) != null) {
        browser_tools.closePage(self.session, self.registry, frame_id);
    }
}

fn recordGoto(self: *Runtime, outcome: TelemetryOutcome, started_ms: u64) void {
    self.app.telemetry.recordTool(BrowserTool.goto.telemetryId(), .script, outcome, started_ms);
}

/// Reject every still-pending goto and evaluate and clear both lists, freeing
/// all Globals.
fn failAllPending(self: *Runtime, context: *const v8.Context, why: Abandon) void {
    for (self.pending_gotos.items) |*pending| {
        const resolver: *const v8.PromiseResolver = @ptrCast(v8.v8__Global__Get(&pending.resolver, self.env.isolate.handle));
        self.rejectResolver(context, resolver, why.goto);
        self.recordGoto(.cancelled, pending.started_ms);
        pending.reset();
    }
    self.pending_gotos.clearRetainingCapacity();

    for (self.pending_evaluates.items) |*pending| {
        self.settlePendingEvaluate(context, pending, .{ .text = why.evaluate, .is_error = true });
    }
    self.dropPendingEvaluates();
}

/// Milliseconds since the Runtime started, the clock deadlines are kept on.
fn elapsedMs(self: *const Runtime) u64 {
    return @intCast(self.run_timer.untilNow(lp.io, .boot).toMilliseconds());
}

fn resolveResolver(_: *Runtime, context: *const v8.Context, resolver: *const v8.PromiseResolver, value: *const v8.Value) void {
    var out: v8.MaybeBool = undefined;
    v8.v8__Promise__Resolver__Resolve(resolver, context, value, &out);
}

fn rejectResolver(self: *Runtime, context: *const v8.Context, resolver: *const v8.PromiseResolver, message: []const u8) void {
    var out: v8.MaybeBool = undefined;
    v8.v8__Promise__Resolver__Reject(resolver, context, self.env.isolate.createError(message), &out);
}

/// Bind `__lpFrameId` on a page object to `frame_id` — the handle's claim on the
/// live frame, checked by `invoke` on every later method call.
fn bindFrameId(self: *Runtime, context: *const v8.Context, this: *const v8.Object, frame_id: u32) InitError!void {
    const value = v8.v8__Integer__NewFromUnsigned(self.env.isolate.handle, frame_id) orelse
        return error.RuntimeInitFailed;
    return self.setObjectProperty(context, this, frame_id_key, @ptrCast(value));
}

/// The receiver's own frame, or a thrown error when it has none: sibling pages
/// may coexist, so `pages[0]` is not necessarily this handle's page.
fn checkedReceiverFrame(self: *Runtime, context: *const v8.Context, info: *const v8.FunctionCallbackInfo) error{Thrown}!u32 {
    const frame_id = self.receiverFrameId(context, info) orelse {
        self.throwError("page is not navigated or has been closed; call page.goto(url) first");
        return error.Thrown;
    };
    if (self.session.findFrameByFrameId(frame_id) == null) {
        self.throwError("page handle is no longer valid; the page was closed");
        return error.Thrown;
    }
    return frame_id;
}

/// Frame id a method's receiver was bound to (`this.__lpFrameId`), or null when
/// the page was never navigated or has been closed.
fn receiverFrameId(self: *Runtime, context: *const v8.Context, info: *const v8.FunctionCallbackInfo) ?u32 {
    const this = v8.v8__FunctionCallbackInfo__This(info) orelse return null;
    const key: *const v8.Value = @ptrCast(self.env.isolate.initStringHandle(frame_id_key) catch return null);
    const prop = v8.v8__Object__Get(this, context, key) orelse return null;
    if (!v8.v8__Value__IsNumber(prop)) return null;
    var out: v8.MaybeU32 = undefined;
    v8.v8__Value__Uint32Value(prop, context, &out);
    return if (out.has_value) out.value else null;
}

fn invokeConsole(self: *Runtime, method: ConsoleMethod, info: *const v8.FunctionCallbackInfo) void {
    // Owned arena (see `invoke`): an argument's `toString` can re-enter a
    // primitive mid-loop and must not reset the buffer we're accumulating.
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const context = v8.v8__Isolate__GetCurrentContext(self.env.isolate.handle) orelse return;
    const argc: usize = @intCast(v8.v8__FunctionCallbackInfo__Length(info));

    var aw: std.Io.Writer.Allocating = .init(arena);
    for (0..argc) |i| {
        if (i > 0) aw.writer.writeByte(' ') catch return;
        const value = v8.v8__FunctionCallbackInfo__INDEX(info, @intCast(i)) orelse continue;
        const text = self.valueToString(arena, context, value) catch "<unprintable>";
        aw.writer.writeAll(text) catch return;
    }

    self.writeConsoleLine(method, aw.written());
}

fn writeConsoleLine(self: *Runtime, method: ConsoleMethod, line: []const u8) void {
    // The observer and the sink reach a model or an MCP client; stdout is the
    // user's own terminal.
    const reported = if (self.console_observer != null or self.console_sink != null)
        browser_tools.restorePlaceholders(self.call_arena.allocator(), line, self.substituted_env.items) catch "out of memory"
    else
        line;
    if (self.console_observer) |obs| obs.notify(obs.context, method, reported);
    if (self.console_sink) |sink| {
        sink.print("{s}\n", .{reported}) catch {};
        return;
    }
    var buf: [4096]u8 = undefined;
    const file = if (method.writesStderr()) std.Io.File.stderr() else std.Io.File.stdout();
    var writer = file.writerStreaming(lp.io, &buf);
    writer.interface.print("{s}\n", .{line}) catch return;
    writer.interface.flush() catch return;
}

const PrimitiveResult = union(enum) {
    ok: struct {
        text: []const u8,
        warning: ?[]const u8 = null,
    },
    fail: []const u8,
};

fn callTool(
    self: *Runtime,
    arena: std.mem.Allocator,
    tool: BrowserTool,
    args: ?std.json.Value,
) error{OutOfMemory}!PrimitiveResult {
    self.session.browser.env.isolate.enter();
    defer self.session.browser.env.isolate.exit();

    const result = browser_tools.call(arena, self.session, self.registry, @tagName(tool), args, .{ .source = .script, .structured = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .fail = toolErrorMessage(arena, tool, err) },
    };

    if (result.is_error) return .{ .fail = result.text };
    return .{ .ok = .{ .text = result.text, .warning = result.warning } };
}

/// `buildArgs`, with its failures already thrown into the script.
fn checkedArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    tool: BrowserTool,
    info: *const v8.FunctionCallbackInfo,
) error{Thrown}!?std.json.Value {
    const args = self.buildArgs(arena, context, tool, info) catch |err| {
        switch (err) {
            error.OutOfMemory => self.throwError("out of memory"),
            error.JsException => {},
            error.InvalidArguments => self.throwTypeError("invalid arguments"),
        }
        return error.Thrown;
    };
    browser_tools.collectSubstitutedNames(self.call_arena.allocator(), tool, args, &self.substituted_env) catch {
        self.throwError("out of memory");
        return error.Thrown;
    };
    return args;
}

const BuildArgsError = error{
    OutOfMemory,
    JsException,
    InvalidArguments,
};

fn buildArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    tool: BrowserTool,
    info: *const v8.FunctionCallbackInfo,
) BuildArgsError!?std.json.Value {
    const argc: usize = @intCast(v8.v8__FunctionCallbackInfo__Length(info));
    return switch (tool) {
        .extract => try self.extractArgs(arena, context, info, argc),
        .classify => try self.classifyArgs(arena, context, info, argc),
        else => try self.marshalArgs(arena, context, info, argc, Schema.positionalFor(tool)),
    };
}

/// Marshals `tool(positionals…, options?)` into the args object `browser_tools.call`
/// expects: leading primitives bind to `positional` by index (a `null` omits its
/// field), a trailing object merges as options (conflict on a repeated field), and a
/// lone object passes through. Positionals stay opaque; the tool's parser types them.
fn marshalArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    argc: usize,
    positional: []const []const u8,
) BuildArgsError!std.json.Value {
    const values = try arena.alloc(std.json.Value, argc);
    for (values, 0..) |*v, i| v.* = try self.argJson(arena, context, info, @intCast(i));

    if (argc == 1 and values[0] == .object) return values[0];

    // A trailing object is the options bag; everything before it is positional.
    var positional_count = argc;
    var options: ?std.json.ObjectMap = null;
    if (argc > 0 and values[argc - 1] == .object) {
        options = values[argc - 1].object;
        positional_count = argc - 1;
    }
    if (positional_count > positional.len) return error.InvalidArguments;

    var obj: std.json.ObjectMap = .empty;
    for (values[0..positional_count], positional[0..positional_count]) |v, field| {
        switch (v) {
            .null => {}, // omit the field — e.g. page/focused-level selector
            .object, .array => return error.InvalidArguments,
            else => try obj.put(arena, field, v),
        }
    }
    if (options) |opts| {
        var it = opts.iterator();
        while (it.next()) |entry| {
            if (obj.contains(entry.key_ptr.*)) return error.InvalidArguments;
            try obj.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        }
    }
    return .{ .object = obj };
}

fn extractArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    argc: usize,
) BuildArgsError!std.json.Value {
    if (argc != 1) return error.InvalidArguments;
    const value = try self.argJson(arena, context, info, 0);
    const schema = switch (value) {
        .string, .array => try extractSchemaString(arena, value),
        .object => |obj| if (obj.get("schema")) |inner| blk: {
            if (obj.count() != 1) return error.InvalidArguments;
            break :blk try extractSchemaString(arena, inner);
        } else try extractSchemaString(arena, value),
        else => return error.InvalidArguments,
    };
    return try objectWith(arena, "schema", .{ .string = schema });
}

fn classifyArgs(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    argc: usize,
) BuildArgsError!std.json.Value {
    if (argc < 1 or argc > 2) return error.InvalidArguments;
    var questions = try self.argJson(arena, context, info, 0);
    var options: ?std.json.Value = if (argc == 2) try self.argJson(arena, context, info, 1) else null;
    if (argc == 1 and questions == .object and isClassifyWrapper(questions.object)) {
        options = questions;
        questions = questions.object.get("questions").?;
    }

    var args = try objectWith(arena, "questions", switch (questions) {
        .string, .array, .object => questions,
        else => return error.InvalidArguments,
    });
    switch (options orelse return args) {
        .string => |selector| try args.object.put(arena, "selector", .{ .string = selector }),
        .object => |opts| {
            if (opts.get("selector")) |s| if (s == .string) try args.object.put(arena, "selector", s);
            if (opts.get("presets")) |p| if (p == .bool) try args.object.put(arena, "presets", p);
        },
        else => return error.InvalidArguments,
    }
    return args;
}

/// `{ questions, selector?, presets? }` rather than a question set that has
/// a question keyed `questions`: alone, a `questions` key whose value reads
/// as one question is the question.
fn isClassifyWrapper(obj: std.json.ObjectMap) bool {
    const inner = obj.get("questions") orelse return false;
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!std.mem.eql(u8, key, "questions") and !std.mem.eql(u8, key, "selector") and !std.mem.eql(u8, key, "presets")) return false;
    }
    if (obj.count() > 1) return true;
    return switch (inner) {
        .string => false,
        .object => |o| o.get("question") == null,
        else => true,
    };
}

fn extractSchemaString(arena: std.mem.Allocator, value: std.json.Value) error{OutOfMemory}![]const u8 {
    return switch (value) {
        .string => |str| normalizeExtractSchemaString(arena, str),
        .array => |arr| normalizeExtractSchemaString(
            arena,
            try std.json.Stringify.valueAlloc(arena, std.json.Value{ .array = arr }, .{}),
        ),
        else => try std.json.Stringify.valueAlloc(arena, value, .{}),
    };
}

fn normalizeExtractSchemaString(arena: std.mem.Allocator, schema: []const u8) error{OutOfMemory}![]const u8 {
    const trimmed = std.mem.trim(u8, schema, &std.ascii.whitespace);
    if (trimmed.len == 0 or trimmed[0] != '[') return schema;
    return try arena.print("{{\"__root\":{s}}}", .{schema});
}

fn argJson(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    index: u32,
) BuildArgsError!std.json.Value {
    const value = v8.v8__FunctionCallbackInfo__INDEX(info, @intCast(index)) orelse return error.InvalidArguments;
    return self.valueToJson(arena, context, value);
}

fn valueToJson(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    value: *const v8.Value,
) BuildArgsError!std.json.Value {
    const json_string = v8.v8__JSON__Stringify(context, value, null) orelse return error.JsException;
    const json = try self.stringToOwned(arena, json_string);
    if (std.mem.eql(u8, json, "undefined")) return error.InvalidArguments;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch error.InvalidArguments;
}

fn objectWith(arena: std.mem.Allocator, key: []const u8, value: std.json.Value) error{OutOfMemory}!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, key, value);
    return .{ .object = obj };
}

/// Unwraps only the `__root` sentinel that `normalizeExtractSchemaString` injects
/// for array schemas; a real single-field object schema keeps its shape.
fn normalizeExtractReturnJson(_: *Runtime, arena: std.mem.Allocator, value: []const u8) error{OutOfMemory}![]const u8 {
    if (value.len == 0) return value;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return value,
    };
    if (parsed != .object or parsed.object.count() != 1) return value;

    var it = parsed.object.iterator();
    const entry = it.next() orelse return value;
    if (!std.mem.eql(u8, entry.key_ptr.*, "__root")) return value;
    return try std.json.Stringify.valueAlloc(arena, entry.value_ptr.*, .{});
}

fn setReturnString(self: *Runtime, info: *const v8.FunctionCallbackInfo, value: []const u8) void {
    const str = self.env.isolate.initStringHandle(value) catch {
        self.throwRangeError("Invalid string length");
        return;
    };
    self.setReturnValue(info, @ptrCast(str));
}

fn setReturnJson(self: *Runtime, context: *const v8.Context, info: *const v8.FunctionCallbackInfo, value: []const u8) void {
    if (value.len == 0) {
        self.setReturnValue(info, self.env.isolate.initUndefined());
        return;
    }
    const json = self.env.isolate.initStringHandle(value) catch {
        self.throwRangeError("Invalid string length");
        return;
    };
    const parsed = v8.v8__JSON__Parse(context, json) orelse {
        self.throwError("extract returned invalid JSON");
        return;
    };
    self.setReturnValue(info, parsed);
}

fn setReturnValue(_: *Runtime, info: *const v8.FunctionCallbackInfo, value: *const v8.Value) void {
    var rv: v8.ReturnValue = undefined;
    v8.v8__FunctionCallbackInfo__GetReturnValue(info, &rv);
    v8.v8__ReturnValue__Set(rv, value);
}

fn throwError(self: *Runtime, message: []const u8) void {
    _ = v8.v8__Isolate__ThrowException(self.env.isolate.handle, self.env.isolate.createError(message));
}

fn throwRangeError(self: *Runtime, message: []const u8) void {
    _ = v8.v8__Isolate__ThrowException(self.env.isolate.handle, self.env.isolate.createRangeError(message));
}

fn throwTypeError(self: *Runtime, message: []const u8) void {
    _ = v8.v8__Isolate__ThrowException(self.env.isolate.handle, self.env.isolate.createTypeError(message));
}

fn formatCaught(
    self: *Runtime,
    context: *const v8.Context,
    try_catch: *const v8.TryCatch,
    fallback: []const u8,
) RunError![]const u8 {
    const arena = self.call_arena.allocator();
    if (v8.v8__TryCatch__StackTrace(try_catch, context)) |stack_value| {
        const stack = self.valueToString(arena, context, stack_value) catch "";
        if (stack.len > 0) return stack;
    }

    const exception = if (v8.v8__TryCatch__Exception(try_catch)) |exception_value|
        self.valueToString(arena, context, exception_value) catch fallback
    else
        fallback;

    const line: ?u32 = blk: {
        const msg = v8.v8__TryCatch__Message(try_catch) orelse break :blk null;
        const n = v8.v8__Message__GetLineNumber(msg, context);
        break :blk if (n < 0) null else @as(u32, @intCast(n));
    };
    if (line) |n| {
        return arena.print("line {d}: {s}", .{ n, exception }) catch return error.OutOfMemory;
    }
    return try self.dupeError(exception);
}

fn valueToString(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    value: *const v8.Value,
) error{ OutOfMemory, JsException }![]const u8 {
    const string = v8.v8__Value__ToString(value, context) orelse return error.JsException;
    return self.stringToOwned(arena, string);
}

/// Display form for the script's completion value: objects and arrays as JSON
/// (plain coercion gives a useless `[object Object]`), every other value via that
/// coercion. Falls back to coercion when JSON.stringify yields no string — a
/// thrown circular reference, or a value (e.g. a function) that stringifies to
/// `undefined`; the nested TryCatch keeps such a throw from leaking into the
/// caller's scope.
fn displayString(
    self: *Runtime,
    arena: std.mem.Allocator,
    context: *const v8.Context,
    value: *const v8.Value,
) error{ OutOfMemory, JsException }![]const u8 {
    if (v8.v8__Value__IsObject(value)) {
        var try_catch: v8.TryCatch = undefined;
        v8.v8__TryCatch__CONSTRUCT(&try_catch, self.env.isolate.handle);
        defer v8.v8__TryCatch__DESTRUCT(&try_catch);
        if (v8.v8__JSON__Stringify(context, value, null)) |json| {
            return self.stringToOwned(arena, json);
        }
    }
    return self.valueToString(arena, context, value);
}

fn stringToOwned(
    self: *Runtime,
    arena: std.mem.Allocator,
    string: *const v8.String,
) error{OutOfMemory}![]const u8 {
    const len: usize = @intCast(v8.v8__String__Utf8Length(string, self.env.isolate.handle));
    const buf = try arena.alloc(u8, len);
    const written = v8.v8__String__WriteUtf8(
        string,
        self.env.isolate.handle,
        buf.ptr,
        buf.len,
        v8.WRITE_REPLACE_INVALID_UTF8,
        null,
    );
    return buf[0..written];
}

fn dupeError(self: *Runtime, message: []const u8) RunError![]const u8 {
    return self.call_arena.allocator().dupe(u8, message) catch error.OutOfMemory;
}

fn runTestScript(runtime: *Runtime, source: []const u8) !void {
    if (try runtime.runSource(source, "agent-runtime-test.js")) |message| {
        std.debug.print("agent script failed:\n{s}\n", .{message});
        return error.AgentScriptFailed;
    }
}

fn cancelRuntimeSoon(runtime: *Runtime) void {
    lp.io.sleep(.fromMilliseconds(10), .awake) catch {};
    runtime.cancel();
}

extern fn setenv(name: [*:0]u8, value: [*:0]u8, override: c_int) c_int;
extern fn unsetenv(name: [*:0]u8) c_int;

// Complements the fixture-driven MCP test in tools.zig with nodes created at
// runtime.
