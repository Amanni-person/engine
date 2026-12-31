// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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

const js = @import("js/js.zig");
const Frame = @import("Frame.zig");
const URL = @import("URL.zig");
const Browser = @import("Browser.zig");
const Session = @import("Session.zig");
const HttpClient = @import("../network/HttpClient.zig");

const Node = @import("webapi/Node.zig");
const Selector = @import("webapi/selector/Selector.zig");
const SelectorParser = @import("webapi/selector/Parser.zig");

const log = lp.log;

const Runner = @This();

session: *Session,
browser: *Browser,
http_client: *HttpClient,

const network_idle_hold_ms = 500;

pub const Opts = struct {};

pub fn init(session: *Session, _: Opts) Runner {
    return .{
        .session = session,
        .browser = session.browser,
        .http_client = &session.browser.http_client,
    };
}

pub const WaitSelector = []const Selector.Selector;

pub const WaitCondition = struct {
    frame_id: u32,
    until: lp.Config.WaitUntil = .done,
    /// Optional parsed CSS selector to wait for instead of `until`. Matches as
    /// soon as an element exists in the document, even while late subresources
    /// keep `load` pending.
    selector: ?WaitSelector = null,
    /// Also complete once the page's popup count exceeds this. A
    /// navigation's replacement page starts with no popups, so there `until`
    /// alone bounds the wait.
    popups_above: ?usize = null,
    status: Status = .pending,

    const Status = union(enum) {
        pending,
        complete,
        err: anyerror,
    };
};

const WaitForFrameOpts = struct {
    until: lp.Config.WaitUntil = .done,
};
pub fn waitForFrame(self: *Runner, frame_id: u32, timeout_ms: u32, opts: WaitForFrameOpts) !void {
    _ = try self.waitForFrameResult(frame_id, timeout_ms, opts);
}

/// `waitForFrame`, telling a met condition from a timeout.
pub fn waitForFrameResult(self: *Runner, frame_id: u32, timeout_ms: u32, opts: WaitForFrameOpts) !WaitResult {
    const condition = WaitCondition{ .frame_id = frame_id, .until = opts.until };
    var conditions = [_]WaitCondition{condition};
    const result = try self._wait(false, timeout_ms, &conditions);
    try firstConditionError(&conditions);
    return result;
}

pub fn waitForFrameCDP(self: *Runner, frame_id: u32, timeout_ms: u32, until: lp.Config.WaitUntil) !void {
    const condition = WaitCondition{ .frame_id = frame_id, .until = until };
    var conditions = [_]WaitCondition{condition};
    // Unlike waitForFrame, we deliberately don't surface a per-frame error here.
    // The frame we're waiting on can legitimately disappear mid-wait.
    _ = try self._wait(true, timeout_ms, &conditions);
}

// Helper to wait for all currently loaded frames
pub fn waitForAll(self: *Runner, timeout_ms: u32, opts: WaitForFrameOpts) !void {
    const session = self.session;
    const arena = try session.getArena("Runner.waitForAll");
    defer arena.release();

    var pages_to_wait: usize = 0;
    for (session.pages.items) |page| {
        if (page.replacement == null) {
            pages_to_wait += 1;
        }
    }

    const conditions = try arena.alloc(WaitCondition, pages_to_wait);
    var i: usize = 0;
    for (session.pages.items) |page| {
        if (page.replacement == null) {
            conditions[i] = .{ .frame_id = page.frame._frame_id, .until = opts.until };
            i += 1;
        }
    }
    _ = try self._wait(false, timeout_ms, conditions);
    try firstConditionError(conditions);
}

pub fn wait(self: *Runner, timeout_ms: u32, conditions: []WaitCondition) !void {
    try self._wait(false, timeout_ms, conditions);
}

pub const WaitResult = enum { completed, timeout };
pub fn waitResult(self: *Runner, timeout_ms: u32, conditions: []WaitCondition) !WaitResult {
    return self._wait(false, timeout_ms, conditions);
}

// Wait until either a parse-state / load goal is reached or `opts.ms`
// elapses. Returns as soon as _tick reports .done.
fn _wait(self: *Runner, comptime is_cdp: bool, timeout_ms: u32, conditions: []WaitCondition) !WaitResult {
    const io = lp.io;
    const browser = self.browser;

    const timer: std.Io.Timestamp = .now(io, .boot);

    defer if (comptime is_cdp == false) {
        // reset it (this is never set when is_cdp == true)
        self.http_client.setWaitDeadline(null);
    };

    // Periodic V8 GC hint during long waits. V8 is otherwise only nudged on
    // session/page teardown (Session.zig, Page.zig), so a page that stays
    // alive for seconds while running heavy JS accumulates wrappers and
    // external-ref'd Zig allocations V8 has no reason to drop.
    const gc_hint_period_ns: u64 = std.time.ns_per_s * 5;
    var gc_hint_timer: std.Io.Timestamp = .now(io, .boot);

    while (true) {
        // The CDP path can have its session closed mid-wait: a command
        // dispatched by the previous tick (e.g. disposeBrowserContext) can call
        // browser.closeSession (see the `browser` field comment). So re-derive
        // the live session each pass there and end the wait once it's gone.
        // Non-CDP callers hold a stable session, so they skip the check.
        const session = if (comptime is_cdp)
            (if (browser.session) |*s| s else return .completed)
        else
            self.session;

        // Cooperative cancellation. Set by the agent so SIGINT can break
        // out of a long wait without the user sitting through the timeout.
        if (session.isCancelled()) {
            return error.Cancelled;
        }

        if (gc_hint_timer.untilNow(io, .boot).toNanoseconds() >= gc_hint_period_ns) {
            gc_hint_timer = .now(io, .boot);
            browser.env.memoryPressureNotification(.moderate);
        }
        session.processDestroyQueues();

        if (comptime is_cdp == false) {
            const elapsed_ms: u32 = @intCast(timer.untilNow(io, .boot).toMilliseconds());
            const remaining_ms = timeout_ms -| elapsed_ms;
            self.http_client.setWaitDeadline(lp.datetime.milliTimestamp(.boot) + remaining_ms);
        }

        const tick_result = self._tick(is_cdp, 200, conditions) catch |err| {
            switch (err) {
                error.JsError => {}, // already logged (with hopefully more context)
                error.ClientDisconnected => {}, // CDP layer already logged this
                error.WaitDeadlineExceeded => return .timeout,
                else => log.err(.browser, "session wait", .{ .err = err }),
            }
            return err;
        };

        const next_ms = switch (tick_result) {
            .ok => |next_ms| next_ms,
            .done => done_blk: {
                if (comptime is_cdp == false) {
                    return .completed;
                }

                // is_cdp keeps the loop alive past .done so the worker
                // can observe CDP commands. We have nothing useful to do here
                // but we can ask the http_client to wait for CDP messages.
                const elapsed: u32 = @intCast(timer.untilNow(io, .boot).toMilliseconds());
                if (elapsed >= timeout_ms) {
                    return .timeout;
                }
                _ = try self.http_client.tick(@min(timeout_ms - elapsed, 200));
                break :done_blk 0;
            },
        };

        const ms_elapsed: u32 = @intCast(timer.untilNow(io, .boot).toMilliseconds());
        if (ms_elapsed >= timeout_ms) {
            return .timeout;
        }
        if (next_ms > 0) {
            io.sleep(.fromMilliseconds(@intCast(next_ms)), .awake) catch {};
        }
    }
}

const TickResult = union(enum) {
    done,
    ok: u32,
};
pub fn tickForFrame(self: *Runner, frame_id: u32, timeout_ms: u32, opts: WaitForFrameOpts) !TickResult {
    const condition = WaitCondition{ .frame_id = frame_id, .until = opts.until };
    var conditions = [_]WaitCondition{condition};
    const result = try self.tick(timeout_ms, &conditions);
    try firstConditionError(&conditions);
    return result;
}
pub fn tick(self: *Runner, timeout_ms: u32, conditions: []WaitCondition) !TickResult {
    return self._tick(false, timeout_ms, conditions);
}

fn _tick(self: *Runner, comptime is_cdp: bool, timeout_ms: u32, conditions: []WaitCondition) !TickResult {
    const session = self.session;
    const browser = self.browser;
    const http_client = self.http_client;
    defer {
        browser.flushArenaMemory();
        browser.sampleJsHeap();
    }

    // Arms the watchdog (and proves liveness): a stall anywhere in this tick
    // ages this stamp until the watchdog fires.
    http_client.heartbeat.touch();

    // Drain queued navigations across every live page (one page per call)
    // A navigation can swap a frame pointer or the page set,
    // so restart the tick to re-resolve cleanly.
    if (try session.processQueuedNavigation()) {
        return .{ .ok = 0 };
    }

    const has_runnable_page = hasRunnablePage(session);

    if (has_runnable_page) {
        try browser.runMacrotasks();
    }

    const activity = http_client.activity();
    const total_http_activity = activity.http;

    const network_idle = activity.idle();
    const is_done = browser.hasMacrotasks() == false and network_idle;

    // Not Frame._notified_network_idle: that latches for CDP's one-shot
    // lifecycle event, so a frame idle once reads idle forever.
    const network_idle_held, const network_almost_idle_held = blk: {
        const http_idle, const http_almost_idle = http_client.idleMs();
        break :blk .{ http_idle >= network_idle_hold_ms, http_almost_idle >= network_idle_hold_ms };
    };

    // Outside the condition loop: it skips resolved conditions, but an idle
    // notification needs a check 500ms+ after the hold starts, and on a quiet
    // page one tick both starts the hold and resolves the condition.
    var page_index: usize = 0;
    while (page_index < session.pages.items.len) : (page_index += 1) {
        // Indexed: notifyNetworkIdle dispatches to listeners.
        const page = session.pages.items[page_index];
        if (page.replacement != null) continue; // frozen; the replacement is live
        page.frame.checkIdleNotifications(total_http_activity);
    }

    // _we_ have nothing to run, but v8 is working on background tasks. We'll
    // wait for them. Don't do this for CDP, since new CDP messages can always
    // come in at any time.
    if ((comptime is_cdp) == false and network_idle and browser.hasBackgroundTasks()) {
        // We _are_ calling into v8, but these background tasks are v8-specific,
        // meaning v8 is working, not stuck. We don't want the watchdog to kill this.
        http_client.heartbeat.enterWait();
        defer http_client.heartbeat.exitWait();
        browser.waitForBackgroundTasks();
        return .{ .ok = 0 };
    }

    var want_http_tick = false;

    for (conditions) |*condition| {
        if (condition.status != .pending) {
            // this condition is at a terminal state
            continue;
        }

        const page = session.pendingOrLivePage(condition.frame_id) orelse {
            condition.status = .{ .err = error.FrameNotFound };
            continue;
        };

        if (condition.popups_above) |count| {
            if (page.popups.items.len > count) {
                condition.status = .complete;
                continue;
            }
        }

        const frame = &page.frame;
        switch (frame._parse_state) {
            .err => |err| {
                frame._parse_state = .raw_done;
                condition.status = .{ .err = err };
            },
            .raw_done => {
                if (condition.selector != null) {
                    if (network_idle) {
                        condition.status = .{ .err = error.NotHtmlDocument };
                    } else {
                        want_http_tick = true;
                    }
                } else {
                    condition.status = .complete;
                }
            },
            .text, .image, .download => {
                if (condition.selector != null and network_idle) {
                    condition.status = .{ .err = error.NotHtmlDocument };
                } else if (condition.selector == null and network_idle) {
                    condition.status = .complete;
                } else {
                    want_http_tick = true;
                }
            },
            .pre, .raw => {
                // Includes pending: another client may hold every connection.
                if (condition.selector == null and network_idle) {
                    condition.status = .complete;
                } else {
                    want_http_tick = true;
                }
            },
            .html, .complete => {
                if (condition.selector) |sel| {
                    const found = matchSelector(sel, frame) catch |err| {
                        condition.status = .{ .err = err };
                        continue;
                    };
                    if (found != null and frame._queued_navigation == null) {
                        condition.status = .complete;
                    } else {
                        want_http_tick = true;
                    }
                    continue;
                }
                const no_root_navigation = frame._queued_navigation == null;
                const page_done = is_done and no_root_navigation;
                const met = switch (condition.until) {
                    .done => page_done,
                    .domcontentloaded => frame._load_state == .load or frame._load_state == .complete,
                    .load => frame._load_state == .complete,
                    .networkidle => network_idle_held,
                    .networkalmostidle => network_almost_idle_held,
                    .settled => frame._load_state == .complete and page.settle.pending == 0 and no_root_navigation,
                };

                // `met` resolves the condition. Otherwise, as long as there's
                // still work in flight (network or pending macrotasks), keep
                // ticking. `is_done` means the page went fully idle without
                // reaching the goal — there's nothing left to wait on, so
                // resolve rather than spin forever.
                if (met or page_done) {
                    condition.status = .complete;
                } else {
                    want_http_tick = true;
                }
            },
        }
    }

    // Always taken for is_cdp and every exit returns .ok, so _tick never yields
    // .done to the CDP pump: _wait's .done/is_cdp arm is dormant.
    if ((comptime is_cdp) or want_http_tick) {
        const ms_to_next_task = blk: {
            if (has_runnable_page == false) {
                break :blk 200;
            }
            if (browser.foreground_task_posted.load(.acquire)) {
                break :blk 0;
            }
            break :blk browser.msToNextTask() orelse 200;
        };
        const ms_to_wait = @min(timeout_ms, ms_to_next_task);

        const waited = try http_client.tick(@intCast(ms_to_wait));

        // If the HttpClient didn't wait/poll then it has nothing to do, and we
        // should tell our callerto wait until the next task is ready.
        if ((comptime is_cdp) == false and waited == false) {
            return .{ .ok = @intCast(ms_to_wait) };
        }
        return .{ .ok = 0 };
    }

    // WebSocket often remain open forever. We can't wait for them to "complete".
    // But, if we have web socket connections, we still want to make progress on
    // them, so we tick with no delay.
    if (activity.ws_conns > 0 or activity.ws_events > 0) {
        _ = try http_client.tick(0);
    }

    return .done;
}

/// Ticks `frame_id` until `condition.met()` returns true: once up front, then
/// after each tick. Between ticks it sleeps until the next timer is due (at
/// most 50 ms when idle), never past `timeout_ms`.
pub fn waitUntil(self: *Runner, frame_id: u32, timeout_ms: u32, condition: anytype) !void {
    if (try condition.met()) {
        return;
    }
    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    while (true) {
        // The tick doesn't poll the cancel hook. Don't move this check into
        // it: Session.idleSlice ticks through a Ctrl-C to keep transfers going.
        if (self.session.isCancelled()) {
            return error.Cancelled;
        }
        const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        if (elapsed >= timeout_ms) {
            return error.Timeout;
        }
        const remaining = timeout_ms - elapsed;
        const ticked = try self.tickForFrame(frame_id, remaining, .{ .until = .done });
        if (try condition.met()) {
            return;
        }
        // Idle or between timers: without a sleep, a condition nothing
        // changes spins the CPU.
        const sleep_ms = @min(remaining, switch (ticked) {
            .done => 50,
            .ok => |next_ms| next_ms,
        });
        if (sleep_ms > 0) {
            lp.io.sleep(.fromMilliseconds(sleep_ms), .awake) catch {};
        }
    }
}

/// Parse and validate a CSS selector for waiting. Rejects empty/whitespace-only
/// input and selector lists that contain only pseudo-elements. The returned
/// selector may borrow slices from `input`, so `input` must outlive it.
pub fn parseWaitSelector(allocator: std.mem.Allocator, input: []const u8) !WaitSelector {
    const trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);
    if (trimmed.len == 0) {
        return error.SyntaxError;
    }

    const selector = try SelectorParser.parseAll(allocator, trimmed);
    for (selector) |s| {
        if (s.hasPseudoElement() == false) {
            break;
        }
    } else return error.InvalidSelector;
    return selector;
}

pub fn waitForSelector(self: *Runner, frame_id: u32, input: [:0]const u8, timeout_ms: u32) !*Node.Element {
    const arena = try self.session.getArena("Runner.waitForSelector");
    defer arena.release();

    const selector = try parseWaitSelector(arena.allocator(), input);

    var match: SelectorMatch = .{ .session = self.session, .frame_id = frame_id, .selector = selector };
    try self.waitUntil(frame_id, timeout_ms, &match);
    return match.found.?;
}

fn matchSelector(selector: WaitSelector, frame: *Frame) !?*Node.Element {
    return Selector.query(selector, frame.document.asNode(), frame);
}

const SelectorMatch = struct {
    session: *Session,
    frame_id: u32,
    selector: []const Selector.Selector,
    found: ?*Node.Element = null,

    fn met(self: *SelectorMatch) !bool {
        const page = self.session.pendingOrLivePage(self.frame_id) orelse return error.FrameNotFound;
        const frame = &page.frame;
        self.found = try matchSelector(self.selector, frame);
        return self.found != null;
    }
};

pub fn waitForScript(self: *Runner, frame_id: u32, src: [:0]const u8, timeout_ms: u32) !void {
    const session = self.session;

    // Compile the script once and re-use the compiled form. A tick can create a
    // new context (an internal navigation), so we keep an unbound script (one
    // not bound to a particular context) and bind it to the current context on
    // each tick. Compilation is context-independent, so we can do it up front
    // in whatever context the frame currently has.
    var compiled: js.Script.Unbound.Global = blk: {
        const page = session.pendingOrLivePage(frame_id) orelse {
            return error.FrameNotFound;
        };
        const frame = &page.frame;

        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        var try_catch: js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();

        const result = ls.local.compile(src, "wait_script", .{}) catch |err| {
            const caught = try_catch.caughtOrError(frame.local_arena, err);
            log.err(.app, "wait script error", .{ .err = caught });
            return error.ScriptError;
        };
        break :blk result.script.getUnboundScript().persist(ls.local.isolate);
    };
    defer compiled.deinit();

    var truthy: ScriptTruthy = .{ .session = session, .frame_id = frame_id, .compiled = &compiled };
    return self.waitUntil(frame_id, timeout_ms, &truthy);
}

const ScriptTruthy = struct {
    session: *Session,
    frame_id: u32,
    compiled: *const js.Script.Unbound.Global,

    fn met(self: *ScriptTruthy) !bool {
        const page = self.session.pendingOrLivePage(self.frame_id) orelse return error.FrameNotFound;
        const frame = &page.frame;

        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        var try_catch: js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();

        const script = self.compiled.get(ls.local.isolate).bindToCurrentContext(&ls.local);
        const value = script.run() catch |err| {
            const caught = try_catch.caughtOrError(frame.local_arena, err);
            log.err(.app, "wait script error", .{ .err = caught });
            return error.ScriptError;
        };
        return value.toBool();
    }
};

fn firstConditionError(conditions: []const WaitCondition) !void {
    for (conditions) |condition| {
        switch (condition.status) {
            .err => |err| return err,
            else => {},
        }
    }
}

fn hasRunnablePage(session: *Session) bool {
    for (session.pages.items) |page| {
        switch (page.frame._parse_state) {
            // An image or raw document has a JS context too: its timers and
            // animation frames run like an HTML document's.
            .html, .complete, .raw_done => return true,
            .pre => {
                if (page.frame.document._ready_state == .complete and URL.isAboutBlank(page.frame.url)) return true;
            },
            else => {},
        }
    }
    return false;
}
