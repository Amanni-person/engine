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

const id = @import("../id.zig");
const CDP = @import("../CDP.zig");
const target_domain = @import("target.zig");
const network = @import("network.zig");

const js = @import("../../../browser/js/js.zig");
const URL = @import("../../../browser/URL.zig");
const Frame = @import("../../../browser/Frame.zig");
const History = @import("../../../browser/webapi/History.zig");
const referrer = @import("../../../browser/referrer.zig");
const Notification = @import("../../../Notification.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        enable,
        disable,
        getFrameTree,
        getNavigationHistory,
        setLifecycleEventsEnabled,
        addScriptToEvaluateOnNewDocument,
        removeScriptToEvaluateOnNewDocument,
        createIsolatedWorld,
        navigate,
        navigateToHistoryEntry,
        reload,
        stopLoading,
        close,
        captureScreenshot,
        printToPDF,
        getLayoutMetrics,
        handleJavaScriptDialog,
        setBypassCSP,
        bringToFront,
        setInterceptFileChooserDialog,
        setDocumentContent,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .enable => return pageEnable(cmd, true),
        .disable => return pageEnable(cmd, false),
        .getFrameTree => return getFrameTree(cmd),
        .getNavigationHistory => return getNavigationHistory(cmd),
        .setLifecycleEventsEnabled => return setLifecycleEventsEnabled(cmd),
        .addScriptToEvaluateOnNewDocument => return addScriptToEvaluateOnNewDocument(cmd),
        .removeScriptToEvaluateOnNewDocument => return removeScriptToEvaluateOnNewDocument(cmd),
        .createIsolatedWorld => return createIsolatedWorld(cmd),
        .navigate => return navigate(cmd),
        .navigateToHistoryEntry => return navigateToHistoryEntry(cmd),
        .reload => return doReload(cmd),
        .stopLoading => return stopLoading(cmd),
        .close => return close(cmd),
        .captureScreenshot => return captureScreenshot(cmd),
        .printToPDF => return printToPDF(cmd),
        .getLayoutMetrics => return getLayoutMetrics(cmd),
        .handleJavaScriptDialog => return handleJavaScriptDialog(cmd),
        .setDocumentContent => return setDocumentContent(cmd),
        .setInterceptFileChooserDialog => return setInterceptFileChooserDialog(cmd),
        // CSP isn't enforced, and headless pages are all in front: each of
        // these already holds.
        .setBypassCSP, .bringToFront => return cmd.sendResult(null, .{}),
    }
}

// Historically, we always treated this as enabled. With `--experimental-features
// sharedbrowser`  that changes a little. The first page still gets this by
// default. But guest sessions have to opt-in.
fn pageEnable(cmd: *CDP.Command, enabled: bool) !void {
    if (cmd.routing_session_id) |session_id| {
        if (cmd.browser_context) |bc| {
            if (bc.attached_sessions.get(session_id)) |attached| {
                attached.page_enabled = enabled;
            }
        }
    }
    return cmd.sendResult(null, .{});
}

fn getFrameTree(cmd: *CDP.Command) !void {
    // Stagehand parses the response and error if we don't return a
    // correct one for this call when browser context or target id are missing.
    const startup = .{
        .frameTree = .{
            .frame = .{
                .id = "TID-STARTUP",
                .loaderId = "LID-STARTUP",
                .securityOrigin = @import("../CDP.zig").URL_BASE,
                .url = "about:blank",
                .secureContextType = "Secure",
            },
        },
    };
    const target = cmd.target() catch return cmd.sendResult(startup, .{});
    if (target.target_id == null) {
        return cmd.sendResult(startup, .{});
    }
    const frame = target.mainFrame() orelse return cmd.sendResult(startup, .{});

    return cmd.sendResult(.{
        .frameTree = FrameTreeWriter{ .target = target, .frame = frame },
    }, .{});
}

fn setLifecycleEventsEnabled(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        enabled: bool,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();

    if (params.enabled == false) {
        target.lifecycleEventsDisable();
        return cmd.sendResult(null, .{});
    }

    // Enable lifecycle events.
    try target.lifecycleEventsEnable();

    // When we enable lifecycle events, we must dispatch events for all
    // attached targets.
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    switch (frame._load_state) {
        .parsing, .interactive, .load => {
            // The page is in progress, events will be dispatch later.
            return cmd.sendResult(null, .{});
        },
        .waiting, .complete => {
            // The page is loaded (or waiting for navigation) always dispatch
            // load event.
            const frame_id = &id.toFrameId(frame._frame_id);
            const loader_id = &id.toLoaderId(frame._loader_id);

            const now = lp.datetime.floatTimestamp(.boot);
            try sendPageLifecycle(target, "DOMContentLoaded", now, frame_id, loader_id);
            try sendPageLifecycle(target, "load", now, frame_id, loader_id);

            // Dispatch network events only for complete page, ie. w/ real nav
            // done.
            if (frame._load_state == .complete) {
                const http_client = frame._session.browser.http_client;
                const http_active = http_client.http_active;
                const http_buffered = http_client.dispatch_count;
                const total_network_activity = http_active + http_buffered + http_client.intercepted;
                if (frame._notified_network_almost_idle.check(total_network_activity <= 2)) {
                    try sendPageLifecycle(target, "networkAlmostIdle", now, frame_id, loader_id);
                }
                if (frame._notified_network_idle.check(total_network_activity == 0)) {
                    try sendPageLifecycle(target, "networkIdle", now, frame_id, loader_id);
                }
                if (frame.checkSettled()) {
                    try sendPageLifecycle(target, "settled", now, frame_id, loader_id);
                }
            }
        },
    }

    return cmd.sendResult(null, .{});
}

fn addScriptToEvaluateOnNewDocument(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        source: []const u8,
        worldName: ?[]const u8 = null,
        includeCommandLineAPI: bool = false,
        runImmediately: bool = false,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const arena = target.arena.allocator();

    // A worldName registers the world itself.
    var world_name: ?[]const u8 = null;
    if (params.worldName) |name| {
        if (name.len > 0) {
            _ = try target.createIsolatedWorld(name, true);
            world_name = try arena.dupe(u8, name);
        }
    }

    const script_id = target.next_script_id;
    target.next_script_id += 1;

    const source_dupe = try arena.dupe(u8, params.source);
    try target.scripts_on_new_document.append(arena, .{
        .identifier = script_id,
        .source = source_dupe,
        .world_name = world_name,
    });

    // runImmediately: also evaluate in the current document, in the requested world.
    if (params.runImmediately) {
        if (target.mainFrame()) |frame| {
            const js_context = if (world_name) |name| blk: {
                const world = target.findIsolatedWorld(name) orelse break :blk null;
                break :blk world.contextFor(frame);
            } else frame.js;
            if (js_context) |context| {
                var ls: js.Local.Scope = undefined;
                context.localScope(&ls);
                defer ls.deinit();

                var try_catch: lp.js.TryCatch = undefined;
                try_catch.init(&ls.local);
                defer try_catch.deinit();

                ls.local.eval(source_dupe, null) catch |err| {
                    const caught = try_catch.caughtOrError(cmd.arena, err);
                    log.debug(.cdp, "script on new doc", .{ .caught = caught });
                };
            }
        }
    }

    var id_buf: [16]u8 = undefined;
    const id_str = std.mem.print(&id_buf, "{d}", .{script_id}) catch "1";
    return cmd.sendResult(.{
        .identifier = id_str,
    }, .{});
}

fn removeScriptToEvaluateOnNewDocument(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        identifier: []const u8,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();

    const target_id = std.fmt.parseInt(u32, params.identifier, 10) catch
        return cmd.sendResult(null, .{});

    for (target.scripts_on_new_document.items, 0..) |script, i| {
        if (script.identifier == target_id) {
            _ = target.scripts_on_new_document.orderedRemove(i);
            break;
        }
    }
    return cmd.sendResult(null, .{});
}

fn close(cmd: *CDP.Command) !void {
    const target = try cmd.target();

    if (target.target_id == null) {
        return error.TargetNotLoaded;
    }

    // can't be null if we have a target_id
    lp.assert(target.session.hasPage(), "CDP.frame.close null frame", .{});

    try cmd.sendResult(null, .{});
    try target.bc.closeTarget(target);
}

fn createIsolatedWorld(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        frameId: []const u8,
        worldName: []const u8,
        grantUniveralAccess: bool = false,
    })) orelse return error.InvalidParams;
    if (!params.grantUniveralAccess) {
        log.debug(.not_implemented, "Page.createIsolatedWorld", .{ .param = "grantUniveralAccess" });
        // When grantUniveralAccess == false and the client attempts to resolve
        // or otherwise access a DOM or other JS Object from another context that should fail.
    }
    const target = try cmd.target();

    const frame_id = try id.parseFrameId(params.frameId);
    const frame = target.findFrame(frame_id) orelse {
        return cmd.sendError(-32000, "Frame with the given id does not belong to the target.", .{});
    };

    const gop = try target.createIsolatedWorld(params.worldName, params.grantUniveralAccess);
    const world = gop.world;

    errdefer if (gop.found_existing == false) {
        target.removeIsolatedWorld(world);
    };

    // Seed before creating: frameNavigated only rebuilds contexts for frames
    // the world was seeded into.
    try world.seed(frame._frame_id);

    // use the existing world context for a frame if we have it, else create one
    const js_context = world.contextFor(frame) orelse try createIsolatedWorldContext(cmd.arena, target, world, frame, null);

    var ls: js.Local.Scope = undefined;
    js_context.localScope(&ls);
    defer ls.deinit();
    const context_id = target.bc.inspector().getContextId(&ls.local);
    return cmd.sendResult(.{ .executionContextId = context_id }, .{});
}

// Creates `world`'s context for `frame` and registers it with the inspector
fn createIsolatedWorldContext(arena: Allocator, target: *CDP.Target, world: *CDP.IsolatedWorld, frame: *Frame, loader_id: ?[]const u8) !*js.Context {
    const js_context = try world.createContext(frame);
    errdefer world.removeContext(frame);
    try registerIsolatedWorldContext(arena, target, world, js_context, frame, loader_id);
    return js_context;
}

// Registers a world context with the inspector, which assigns the id clients
// use and sends Runtime.executionContextCreated. We may re-register a living
// context, the client will get a new id, but both ids are still valid. This
// happens when we fast-path via `canNavigateInPlace`, `frameNavigated` still
// fires so registerIsolatedWorldContext gets re-called for the same context.
// Not the end of the world since it's bound to a single about:blank -> navigate
// and necessary since we call executionContextsCleared which tells the client
// the old id is invalid
fn registerIsolatedWorldContext(arena: Allocator, target: *CDP.Target, world: *CDP.IsolatedWorld, js_context: *js.Context, frame: *const Frame, loader_id: ?[]const u8) !void {
    const frame_id = &id.toFrameId(frame._frame_id);
    const aux_data = if (loader_id) |lid|
        try arena.print("{{\"isDefault\":false,\"type\":\"isolated\",\"frameId\":\"{s}\",\"loaderId\":\"{s}\"}}", .{ frame_id, lid })
    else
        try arena.print("{{\"isDefault\":false,\"type\":\"isolated\",\"frameId\":\"{s}\"}}", .{frame_id});

    var ls: js.Local.Scope = undefined;
    js_context.localScope(&ls);
    defer ls.deinit();

    try target.bc.inspector().contextCreated(
        target.group_id,
        &ls.local,
        world.name,
        frame.origin orelse "",
        aux_data,
        false,
    );
}

fn navigate(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        url: [:0]const u8,
        referrer: ?[:0]const u8 = null,
        // transitionType: ?[]const u8 = null, // TODO: enum
        // frameId: ?[]const u8 = null,
        referrerPolicy: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    // Chrome applies the default policy, not unsafe-url, when none is given.
    const policy: referrer.Policy = if (params.referrerPolicy) |name|
        cdp_referrer_policies.get(name) orelse return cmd.sendError(-32602, "Invalid referrerPolicy", .{})
    else
        .default;

    const target = try cmd.target();

    // didn't create?
    // const target_id = target.target_id orelse return error.TargetIdNotLoaded;

    // didn't attach?
    if (target.session_id == null) {
        return error.SessionIdNotLoaded;
    }

    const session = target.session;
    const frame = try rootFrameToNavigate(target);

    const encoded_url = try URL.resolveNavigation(cmd.arena, params.url, .{});

    const opts: Frame.NavigateOpts = .{
        .reason = .address_bar,
        .cdp_id = cmd.input.id,
        .kind = .{ .push = null },
        .referer = if (params.referrer) |source| try referrer.compute(cmd.arena, policy, source, encoded_url) else null,
        .referrer_policy = policy,
    };

    // A URL that only changes the fragment of the current document is a
    // same-document navigation: Chrome scrolls to the fragment instead of
    // reloading, reports Page.navigatedWithinDocument and answers without a
    // loaderId, which Puppeteer and Playwright read as "no new document".
    // https://html.spec.whatwg.org/multipage/browsing-the-web.html#navigate
    if (std.mem.findScalar(u8, encoded_url, '#') != null and URL.eqlDocument(frame.url, encoded_url)) {
        var fragment_opts = opts;
        fragment_opts.cdp_id = null;
        try frame.scheduleNavigation(encoded_url, fragment_opts, .{ .script = null });
        return cmd.sendResult(.{ .frameId = &id.toFrameId(frame._frame_id) }, .{});
    }

    if (canNavigateInPlace(target, frame)) {
        return frame.navigate(encoded_url, opts);
    }
    try session.initiateRootNavigation(frame._frame_id, encoded_url, opts);
}

const cdp_referrer_policies = std.StaticStringMap(referrer.Policy).initComptime(.{
    .{ "noReferrer", .no_referrer },
    .{ "noReferrerWhenDowngrade", .no_referrer_when_downgrade },
    .{ "origin", .origin },
    .{ "originWhenCrossOrigin", .origin_when_cross_origin },
    .{ "sameOrigin", .same_origin },
    .{ "strictOrigin", .strict_origin },
    .{ "strictOriginWhenCrossOrigin", .strict_origin_when_cross_origin },
    .{ "unsafeUrl", .unsafe_url },
});

fn stopLoading(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    target.session.stopLoading(frame._frame_id);
    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#method-setDocumentContent
// Puppeteer's page.setContent() sends this. Blink answers it with
// Document::SetContent: open() the document, write the markup, close().
fn setDocumentContent(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        frameId: []const u8,
        html: []const u8,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    const frame_id = try id.parseFrameId(params.frameId);
    const frame = target.findFrame(frame_id) orelse {
        return cmd.sendError(-32000, "No frame for given id found", .{});
    };

    // open() is a no-op while the frame's own parser is running, which would
    // leave the document untouched and still report success. Blink aborts the
    // load instead; until we do too, say so.
    if (frame._load_state == .parsing) {
        return cmd.sendError(-32000, "Document is still loading", .{});
    }

    const doc = frame.document;
    _ = try doc.open(frame);
    try doc.write(.init(&.{params.html}), frame);
    try doc.close(frame);
    return cmd.sendResult(null, .{});
}

// The page's root frame, for a navigation.
fn rootFrameToNavigate(target: *const CDP.Target) !*Frame {
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    if (frame.window._closed) {
        return error.TargetClosed;
    }
    return frame;
}

// Fast path that allows using the initial about:blank Frame as-is. Only safe
// when the frame is still waiting for a navigate AND no JS has been run in the
// instance (for about:blank, that's only possible via an Runtime.* call)
fn canNavigateInPlace(target: *const CDP.Target, frame: *const Frame) bool {
    return frame._load_state == .waiting and !target.main_world_touched;
}

fn doReload(cmd: *CDP.Command) !void {
    const params = try cmd.params(struct {
        ignoreCache: ?bool = null,
        scriptToEvaluateOnLoad: ?[]const u8 = null,
    });

    const target = try cmd.target();

    if (target.session_id == null) {
        return error.SessionIdNotLoaded;
    }

    const session = target.session;
    const frame = try rootFrameToNavigate(target);

    // Capture URL plus the prior navigation's method/body/header before
    // we free the old frame's arena. Replaying the same HTTP
    // method on reload matches Chrome's F5 behavior — POST navigations
    // re-submit, GET navigations re-fetch.
    const reload_url = try cmd.arena.dupeSentinel(u8, frame.url, 0);
    const prev_nav = frame._navigated_options;
    const prev_body: ?[]const u8, const prev_header: ?[:0]const u8 = blk: {
        const p = prev_nav orelse break :blk .{ null, null };
        break :blk .{
            if (p.body) |b| try cmd.arena.dupe(u8, b) else null,
            if (p.header) |h| try cmd.arena.dupeSentinel(u8, h, 0) else null,
        };
    };

    try session.initiateRootNavigation(frame._frame_id, reload_url, .{
        .reason = .address_bar,
        .cdp_id = cmd.input.id,
        .kind = .reload,
        .force = if (params) |p| p.ignoreCache orelse false else false,
        .method = if (prev_nav) |p| p.method else .GET,
        .body = prev_body,
        .header = prev_header,
    });
}

const NavigationEntry = struct {
    id: i64,
    url: []const u8,
    userTypedURL: []const u8,
    title: []const u8,
    transitionType: []const u8,
};

fn getNavigationHistory(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    if (target.session_id == null) {
        return error.SessionIdNotLoaded;
    }

    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    const nav = target.session.navigationFor(frame);
    const entries_in = nav._entries.items;

    const entries_out = try cmd.arena.alloc(NavigationEntry, entries_in.len);
    for (entries_in, 0..) |entry, i| {
        // Navigation.pushEntry always formats _id as a decimal usize counter,
        // so parse failure here is an internal invariant violation, not a
        // recoverable runtime error.
        const eid = std.fmt.parseInt(i64, entry._id, 10) catch @panic("Navigation entry _id is not a base-10 integer");
        entries_out[i] = .{
            .id = eid,
            .url = entry._url orelse "",
            .userTypedURL = entry._url orelse "",
            .title = "",
            .transitionType = "other",
        };
    }

    return cmd.sendResult(.{
        .currentIndex = @as(i64, @intCast(nav._index)),
        .entries = entries_out,
    }, .{});
}

fn navigateToHistoryEntry(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        entryId: i64,
    })) orelse return error.InvalidParams;

    const target = try cmd.target();
    if (target.session_id == null) {
        return error.SessionIdNotLoaded;
    }

    const session = target.session;
    const frame = try rootFrameToNavigate(target);
    const nav = session.navigationFor(frame);

    var target_index: ?usize = null;
    var target_url: ?[:0]const u8 = null;
    for (nav._entries.items, 0..) |entry, i| {
        const eid = std.fmt.parseInt(i64, entry._id, 10) catch @panic("Navigation entry _id is not a base-10 integer");
        if (eid == params.entryId) {
            target_index = i;
            target_url = entry._url;
            break;
        }
    }

    const idx = target_index orelse return error.InvalidParams;
    const url = target_url orelse return error.InvalidParams;

    // An entry of the current document (pushState, fragment) is restored in
    // place, as history.back() does: same document, popstate, no reload.
    if (nav._entries.items[idx].sameDocument(frame)) {
        try History.traverse(idx, frame);
        return cmd.sendResult(null, .{});
    }

    const opts = Frame.NavigateOpts{
        .reason = .history,
        .cdp_id = cmd.input.id,
        .kind = .{ .traverse = idx },
    };

    if (canNavigateInPlace(target, frame)) {
        return frame.navigate(url, opts);
    }

    try session.initiateRootNavigation(frame._frame_id, url, opts);
}

pub fn frameNavigate(target: *CDP.Target, event: *const Notification.FrameNavigate) !void {
    // detachTarget could be called, in which case, we still have a frame doing
    // things, but no session.
    if (target.session_id == null) {
        return;
    }

    // Child-frame navigations must not invalidate node IDs owned by other
    // frames. A pending root keeps its old page addressable until frameRemove;
    // other root navigations can clear the registry immediately.
    if (!event.is_pending_root) {
        const root_frame = target.mainFrame() orelse return error.FrameNotLoaded;
        if (event.frame_id == root_frame._frame_id) {
            target.reset();
        }
    }

    const frame_id = &id.toFrameId(event.frame_id);
    const loader_id = &id.toLoaderId(event.loader_id);

    const reason_: ?[]const u8 = switch (event.opts.reason) {
        .anchor => "anchorClick",
        .script, .history, .navigation => "scriptInitiated",
        .form => switch (event.opts.method) {
            .GET => "formSubmissionGet",
            .POST => "formSubmissionPost",
            else => unreachable,
        },
        .address_bar => null,
        .initialFrameNavigation => "initialFrameNavigation",
    };
    if (reason_) |reason| {
        if (event.opts.reason != .initialFrameNavigation) {
            try sendPageEvent(target, "Page.frameScheduledNavigation", .{
                .frameId = frame_id,
                .delay = 0,
                .reason = reason,
                .url = event.url,
            });
        }
        try sendPageEvent(target, "Page.frameRequestedNavigation", .{
            .frameId = frame_id,
            .reason = reason,
            .url = event.url,
            .disposition = "currentTab",
        });
    }

    // frameStartedNavigating event
    try sendPageEvent(target, "Page.frameStartedNavigating", .{
        .frameId = frame_id,
        .url = event.url,
        .loaderId = loader_id,
        .navigationType = "differentDocument",
    });

    // frameStartedLoading event
    try sendPageEvent(target, "Page.frameStartedLoading", .{
        .frameId = frame_id,
    });
}

pub fn frameRemove(target: *CDP.Target) void {
    // Clear all remote object mappings to prevent stale objectIds from being used
    // after the context is destroy
    target.bc.inspector().resetContextGroup(target.group_id);

    // The main frame is going to be removed, we need to remove contexts from other worlds first.
    for (target.isolated_worlds.items) |isolated_world| {
        isolated_world.removeAllContexts();
    }

    // node_registry / node_search_list reference Nodes from the page being
    // torn down — clear them before the page's memory is freed. For pending
    // root commits this is the only reset, because frameNavigate set
    // is_pending_root=true and deliberately skipped its own reset so the
    // OLD page's nodes stayed addressable during the in-flight HTTP. For
    // synthetic / non-pending navs frameNavigate also calls target.reset()
    // (via the !is_pending_root branch); the two are redundant but harmless.
    target.reset();
}

pub fn frameCreated(target: *CDP.Target) !void {
    // Detect "in commit" mode: Session.commitPendingPage dispatches frame_
    // created BEFORE clearing `replaces` (deliberate ordering — see
    // Session.commitPendingPage), so the replacement still reports as in-flight.
    // The captured_response for the request we just committed was inserted by
    // onHttpResponseHeadersDone moments ago and lives in the target's
    // frame_arena; resetting either would lose it.
    const in_commit = target.inCommit();

    if (!in_commit) {
        _ = target.frame_arena.reset(.{ .retain_with_limit = 1024 * 512 });
        target.main_world_touched = false;
    }

    if (in_commit == false) {
        // Only retain captured responses until a navigation event. In CDP
        // terms, this is called a "renderer" and the cache-duration can be
        // controlled via Network.configureDurableMessages (which we don't
        // support).
        target.captured_requests = .empty;
        target.clearCapturedResponses();
    }
}

// A root navigation failed before commit — the pending Page is being
// discarded and no frameNavigated will ever fire, but the Page.navigate
// command that initiated it is still awaiting its response. Answer it with
// an errorText (Chrome semantics: "present if and only if navigation has
// failed") so the client isn't left waiting on the command id forever.
pub fn frameNavigateFailed(target: *CDP.Target, event: *const Notification.FrameNavigateFailed) !void {
    const session_id = target.session_id orelse return;

    const input_id = event.opts.cdp_id orelse return;
    try target.cdp.sendJSON(.{
        .id = input_id,
        .result = .{
            .frameId = &id.toFrameId(event.frame_id),
            .loaderId = &id.toLoaderId(event.loader_id),
            .errorText = network.errorText(event.err),
        },
        .sessionId = session_id,
    }, .{ .session_id = session_id });
}

// Fired from Frame.deinit while the frame's JS is still alive.
pub fn frameDestroyed(target: *CDP.Target, frame: *const Frame) void {
    for (target.isolated_worlds.items) |isolated_world| {
        isolated_world.removeContext(frame);
    }
}

pub fn frameChildFrameCreated(target: *CDP.Target, event: *const Notification.FrameChildFrameCreated) !void {
    const session_id = target.session_id orelse return;

    const cdp = target.cdp;
    const frame_id = &id.toFrameId(event.frame_id);

    try sendPageEvent(target, "Page.frameAttached", .{
        .frameId = frame_id,
        .parentFrameId = &id.toFrameId(event.parent_id),
    });

    if (target.page_life_cycle_events) {
        try cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
            .name = "init",
            .frameId = frame_id,
            .loaderId = &id.toLoaderId(event.loader_id),
            .timestamp = lp.datetime.fractionalSeconds(event.timestamp_us),
        }, .{ .session_id = session_id });
    }
}

pub fn frameChildFrameDetached(target: *CDP.Target, event: *const Notification.FrameChildFrameDetached) !void {
    if (target.session_id == null) {
        return;
    }
    try sendPageEvent(target, "Page.frameDetached", .{
        .frameId = &id.toFrameId(event.frame_id),
        .reason = "remove",
    });
}

pub fn frameNavigated(arena: Allocator, target: *CDP.Target, event: *const Notification.FrameNavigated) !void {
    const frame_id = &id.toFrameId(event.frame_id);
    const loader_id = &id.toLoaderId(event.loader_id);

    const session_id = target.session_id orelse {
        // No session, e.g. a target not attched yet. Discovery sitll follows the
        // URL so that a session can attach later to find thew new document's context
        const frame = target.session.findFrameByFrameId(event.frame_id) orelse return error.FrameNotFound;
        const root_frame = target.mainFrame() orelse return error.FrameNotLoaded;
        try target_domain.sendTargetInfoChanged(target, event.frame_id);
        return registerDefaultContext(arena, target, frame, frame_id, loader_id, event.frame_id == root_frame._frame_id);
    };

    var cdp = target.cdp;

    // Drivers are sensitive to the order of events. Some more than others.
    // The result for the Page.navigate seems like it _must_ come after
    // the frameStartedLoading, but before any lifecycleEvent. So we
    // unfortunately have to put the input_id ito the NavigateOpts which gets
    // passed back into the notification.
    if (event.opts.cdp_id) |input_id| {
        try cdp.sendJSON(.{
            .id = input_id,
            .result = .{
                .frameId = frame_id,
                .loaderId = loader_id,
            },
            .sessionId = session_id,
        }, .{ .session_id = session_id });
    }

    if (target.page_life_cycle_events) {
        try cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
            .name = "init",
            .frameId = frame_id,
            .loaderId = loader_id,
            .timestamp = lp.datetime.fractionalSeconds(event.timestamp_us),
        }, .{ .session_id = session_id });
    }

    const reason_: ?[]const u8 = switch (event.opts.reason) {
        .anchor => "anchorClick",
        .script, .history, .navigation => "scriptInitiated",
        .form => switch (event.opts.method) {
            .GET => "formSubmissionGet",
            .POST => "formSubmissionPost",
            else => unreachable,
        },
        .address_bar => null,
        .initialFrameNavigation => "initialFrameNavigation",
    };

    if (reason_ != null) {
        try sendPageEvent(target, "Page.frameClearedScheduledNavigation", .{
            .frameId = frame_id,
        });
    }

    const root_frame = target.mainFrame() orelse return error.FrameNotLoaded;
    const is_root_frame = event.frame_id == root_frame._frame_id;

    // When we actually recreated the context we should have the inspector send
    // this event, see: resetContextGroup. Sending this event will tell the
    // client that the context ids they had are invalid and the context should
    // be dropped. The client will expect us to send new contextCreated events,
    // such that the client has new id's for the active contexts.
    // Only send executionContextsCleared for main frame navigations. For child
    // frames (iframes), clearing all contexts would destroy the main frame's
    // context, causing Puppeteer's frame.evaluate()/frame.content() to hang
    // forever.
    if (is_root_frame) {
        target.emit(.runtime, "Runtime.executionContextsCleared", null);
    }

    // Look up the actual navigated frame. For main frame navigations this is
    // the root frame; for iframes it is the child frame. Using the correct
    // frame's JS context for inspector.contextCreated prevents re-registering
    // the root context under a new id (which silently invalidates the
    // previous id on the V8 side).
    const frame = target.session.findFrameByFrameId(event.frame_id) orelse return error.FrameNotFound;

    // frameNavigated event
    try sendPageEvent(target, "Page.frameNavigated", .{
        .type = "Navigation",
        .frame = FrameWriter{ .target = target, .frame = frame },
    });
    try target_domain.sendTargetInfoChanged(target, event.frame_id);
    try registerDefaultContext(arena, target, frame, frame_id, loader_id, is_root_frame);
    // A worldName preload script seeds its world into every frame. This is the
    // only way for a world to reach a frame besides the explicit Page.createIsolatedWorld.
    for (target.scripts_on_new_document.items) |script| {
        const world = target.findIsolatedWorld(script.world_name orelse continue) orelse continue;
        world.seed(frame._frame_id) catch |err| {
            log.warn(.cdp, "isolated world seed", .{ .err = err, .world = world.name, .frame_id = frame._frame_id });
        };
    }

    // Every world seeded into this frame gets a context, rebuilt on each
    // navigation as blink rebuilds a detached isolated-world window proxy.
    for (target.isolated_worlds.items) |isolated_world| {
        if (isolated_world.contextFor(frame)) |js_context| {
            // The context was already created ahead of time and still carries
            // the origin the frame had then. Move it onto the navigated origin.
            js_context.setOrigin(frame.origin) catch |err| {
                log.warn(.cdp, "isolated world origin", .{ .err = err, .world = isolated_world.name, .frame_id = frame._frame_id });
            };
            // A child keeps the id the client was given. The root's id was just
            // invalidated by executionContextsCleared: the first navigation of a
            // pristine about:blank keeps the Frame and its contexts.
            if (!is_root_frame) {
                continue;
            }
            registerIsolatedWorldContext(arena, target, isolated_world, js_context, frame, loader_id) catch |err| {
                log.warn(.cdp, "isolated world context", .{ .err = err, .world = isolated_world.name, .frame_id = frame._frame_id });
            };
            continue;
        }

        if (!isolated_world.isSeeded(frame._frame_id)) {
            continue;
        }

        _ = createIsolatedWorldContext(arena, target, isolated_world, frame, loader_id) catch |err| {
            log.warn(.cdp, "isolated world context", .{ .err = err, .world = isolated_world.name, .frame_id = frame._frame_id });
        };
    }

    // Evaluate scripts registered via Page.addScriptToEvaluateOnNewDocument.
    // Must run after the execution context is created but before the client
    // receives frameNavigated/loadEventFired so polyfills are available for
    // subsequent CDP commands.
    for (target.scripts_on_new_document.items) |script| {
        const js_context = if (script.world_name) |name| blk: {
            const world = target.findIsolatedWorld(name) orelse continue;
            break :blk world.contextFor(frame) orelse continue;
        } else frame.js;

        var ls: js.Local.Scope = undefined;
        js_context.localScope(&ls);
        defer ls.deinit();

        var try_catch: lp.js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();

        ls.local.eval(script.source, null) catch |err| {
            const caught = try_catch.caughtOrError(arena, err);
            log.debug(.cdp, "script on new doc", .{ .caught = caught });
        };
    }

    // The DOM.documentUpdated event must be send after the frameNavigated one.
    // chromedp client expects to receive the events is this order.
    // see https://github.com/chromedp/chromedp/issues/1558
    try cdp.sendEvent("DOM.documentUpdated", null, .{ .session_id = session_id });
}

// The inspector assigns the context its id and announces it to the sessions
// with Runtime enabled, now or when one enables it later.
fn registerDefaultContext(arena: Allocator, target: *CDP.Target, frame: *Frame, frame_id: []const u8, loader_id: []const u8, is_root_frame: bool) !void {
    const aux_data = try arena.print("{{\"isDefault\":true,\"type\":\"default\",\"frameId\":\"{s}\",\"loaderId\":\"{s}\"}}", .{ frame_id, loader_id });

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try target.bc.inspector().contextCreated(
        target.group_id,
        &ls.local,
        "",
        frame.origin orelse "",
        aux_data,
        is_root_frame,
    );
}

pub fn frameNavigatedWithinDocument(target: *CDP.Target, event: *const Notification.FrameNavigatedWithinDocument) !void {
    if (target.session_id == null) {
        return target_domain.sendTargetInfoChanged(target, event.frame_id);
    }
    const frame_id = &id.toFrameId(event.frame_id);

    // Same-document navigation (pushState / replaceState / fragment). The
    // document and its execution context are unchanged, so — unlike
    // frameNavigated — we deliberately do NOT send Runtime.executionContextsCleared
    // or DOM.documentUpdated; doing so would invalidate the client's live
    // execution context ids and break Puppeteer's frame.evaluate().
    try sendPageEvent(target, "Page.navigatedWithinDocument", .{
        .frameId = frame_id,
        .url = event.url,
        .navigationType = @tagName(event.navigation_type),
    });
    try target_domain.sendTargetInfoChanged(target, event.frame_id);
}

pub fn frameDOMContentLoaded(target: *CDP.Target, event: *const Notification.FrameDOMContentLoaded) !void {
    const session_id = target.session_id orelse return;
    const timestamp = lp.datetime.fractionalSeconds(event.timestamp_us);
    var cdp = target.cdp;

    try sendPageEvent(target, "Page.domContentEventFired", .{ .timestamp = timestamp });

    if (target.page_life_cycle_events) {
        const frame_id = &id.toFrameId(event.frame_id);
        const loader_id = &id.toLoaderId(event.loader_id);
        try cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
            .timestamp = timestamp,
            .name = "DOMContentLoaded",
            .frameId = frame_id,
            .loaderId = loader_id,
        }, .{ .session_id = session_id });
    }
}

pub fn frameLoaded(target: *CDP.Target, event: *const Notification.FrameLoaded) !void {
    const session_id = target.session_id orelse return;
    const timestamp = lp.datetime.fractionalSeconds(event.timestamp_us);
    var cdp = target.cdp;

    const frame_id = &id.toFrameId(event.frame_id);

    try sendPageEvent(target, "Page.loadEventFired", .{ .timestamp = timestamp });
    // The title is usually known by now, not at navigation.
    try target_domain.sendTargetInfoChanged(target, event.frame_id);

    if (target.page_life_cycle_events) {
        const loader_id = &id.toLoaderId(event.loader_id);
        try cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
            .timestamp = timestamp,
            .name = "load",
            .frameId = frame_id,
            .loaderId = loader_id,
        }, .{ .session_id = session_id });
    }

    return sendPageEvent(target, "Page.frameStoppedLoading", .{
        .frameId = frame_id,
    });
}

pub fn frameNetworkIdle(target: *CDP.Target, event: *const Notification.FrameNetworkIdle) !void {
    return sendPageLifecycle(target, "networkIdle", lp.datetime.fractionalSeconds(event.timestamp_us), &id.toFrameId(event.frame_id), &id.toLoaderId(event.loader_id));
}

pub fn frameNetworkAlmostIdle(target: *CDP.Target, event: *const Notification.FrameNetworkAlmostIdle) !void {
    return sendPageLifecycle(target, "networkAlmostIdle", lp.datetime.fractionalSeconds(event.timestamp_us), &id.toFrameId(event.frame_id), &id.toLoaderId(event.loader_id));
}

// Puppeteer and Playwright ignore names they don't know, so it is harmless to
// them and useful through a raw CDP session.
pub fn frameSettled(target: *CDP.Target, event: *const Notification.FrameSettled) !void {
    return sendPageLifecycle(target, "settled", lp.datetime.fractionalSeconds(event.timestamp_us), &id.toFrameId(event.frame_id), &id.toLoaderId(event.loader_id));
}

fn sendPageLifecycle(target: *CDP.Target, name: []const u8, timestamp: f64, frame_id: []const u8, loader_id: []const u8) !void {
    // detachTarget could be called, in which case, we still have a frame doing
    // things, but no session.
    const session_id = target.session_id orelse return;

    return target.cdp.sendEvent("Page.lifecycleEvent", LifecycleEvent{
        .name = name,
        .frameId = frame_id,
        .loaderId = loader_id,
        .timestamp = timestamp,
    }, .{ .session_id = session_id });
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#method-handleJavaScriptDialog
fn handleJavaScriptDialog(cmd: *CDP.Command) !void {
    // Dialogs auto-dismiss in headless mode. By the time the CDP client
    // sends this command, the dialog has already returned and there is
    // no pending dialog to accept or dismiss.
    //
    // Lightpanda-aware clients that want to control confirm/prompt return
    // values can pre-arm a response via LP.handleJavaScriptDialog instead
    // (see src/cdp/domains/lp.zig).
    _ = try cmd.params(struct {
        accept: bool,
        promptText: ?[]const u8 = null,
    });
    return cmd.sendError(-32000, "No dialog is showing", .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#event-javascriptDialogOpening
pub fn javascriptDialogOpening(target: *CDP.Target, event: *const Notification.JavascriptDialogOpening) !void {
    // Pop any response pre-armed via LP.handleJavaScriptDialog onto the
    // dispatch's output param so the calling alert/confirm/prompt returns
    // the CDP client's choice. Cleared unconditionally — a stash applies
    // to exactly one dialog.
    if (target.pending_dialog_response) |pending| {
        event.response.* = pending;
        target.pending_dialog_response = null;
    }

    if (target.session_id == null) {
        return;
    }

    try sendPageEvent(target, "Page.javascriptDialogOpening", .{
        .url = event.url,
        .frameId = &id.toFrameId(event.frame_id),
        .message = event.message,
        .type = event.dialog_type,
        .hasBrowserHandler = false,
        .defaultPrompt = event.default_prompt,
    });
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#method-setInterceptFileChooserDialog
// With `cancel`, Chrome also cancels the chooser; there's none to cancel here.
fn setInterceptFileChooserDialog(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        enabled: bool,
        cancel: bool = false,
    })) orelse return error.InvalidParams;
    // Before a page exists there's nothing to intercept yet: accepted, as
    // Chrome does.
    if (cmd.target()) |target| {
        target.intercept_file_chooser = params.enabled;
    } else |_| {}
    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#event-fileChooserOpened
pub fn fileChooserOpening(target: *CDP.Target, event: *const Notification.FileChooserOpening) !void {
    if (target.intercept_file_chooser == false) {
        return;
    }
    const node = try target.node_registry.register(event.input);
    try sendPageEvent(target, "Page.fileChooserOpened", .{
        .frameId = &id.toFrameId(event.frame_id),
        .mode = if (event.multiple) "selectMultiple" else "selectSingle",
        .backendNodeId = node.id,
    });
}

// https://chromedevtools.github.io/devtools-protocol/tot/Page/#event-javascriptDialogClosed
// Sent right after Page.javascriptDialogOpening: our dialogs don't wait for
// Page.handleJavaScriptDialog, so the dialog is already closed.
pub fn javascriptDialogClosed(target: *CDP.Target, event: *const Notification.JavascriptDialogClosed) !void {
    if (target.session_id == null) {
        return;
    }

    try sendPageEvent(target, "Page.javascriptDialogClosed", .{
        .frameId = &id.toFrameId(event.frame_id),
        .result = event.result,
        .userInput = event.user_input orelse "",
    });
}

// Sends a page event to the primary session and to any guest that has called
// Page.enable.
fn sendPageEvent(target: *CDP.Target, method: []const u8, params: anytype) !void {
    const cdp = target.cdp;
    const primary = target.session_id;
    if (primary) |session_id| {
        try cdp.sendEvent(method, params, .{ .session_id = session_id });
    }
    const sessions = target.bc.attached_sessions.values();
    if (sessions.len <= 1) {
        return;
    }
    for (sessions) |attached| {
        if (attached.target != target or attached.page_enabled == false) {
            continue;
        }
        if (primary) |session_id| {
            // target.session_id is the primary's own id slice
            if (session_id.ptr == attached.id.ptr) {
                continue;
            }
        }

        cdp.sendEvent(method, params, .{ .session_id = attached.id }) catch |err| {
            log.debug(.cdp, "page event", .{ .err = err, .method = method, .session_id = attached.id });
        };
    }
}

const FrameWriter = struct {
    frame: *const Frame,
    target: *const CDP.Target,

    pub fn jsonStringify(self: *const FrameWriter, w: anytype) error{WriteFailed}!void {
        try w.beginObject();
        try write(self.target, self.frame, w);
        try w.endObject();
    }

    fn write(target: *const CDP.Target, frame: *const Frame, w: anytype) error{WriteFailed}!void {
        try w.objectField("id");
        try w.write(&id.toFrameId(frame._frame_id));

        if (frame.parent) |parent| {
            try w.objectField("parentId");
            try w.write(&id.toFrameId(parent._frame_id));
        }

        try w.objectField("loaderId");
        try w.write(&id.toLoaderId(frame._loader_id));

        try w.objectField("url");
        try w.write(frame.url);

        try w.objectField("domainAndRegistry");
        try w.write("");

        try w.objectField("securityOrigin");
        try w.write(frame.origin orelse target.security_origin);

        try w.objectField("mimeType");
        try w.write("text/html");

        try w.objectField("adFrameStatus");
        try w.write(.{ .adFrameType = "none" });

        try w.objectField("secureContextType");
        try w.write(target.secure_context_type);

        try w.objectField("crossOriginIsolatedContextType");
        try w.write("NotIsolated");

        try w.objectField("gatedAPIFeatures");
        try w.beginArray();
        try w.endArray();
    }
};

const FrameTreeWriter = struct {
    target: *const CDP.Target,
    frame: *const Frame,

    pub fn jsonStringify(self: *const FrameTreeWriter, w: anytype) error{WriteFailed}!void {
        try write(self.target, self.frame, w);
    }

    fn write(target: *const CDP.Target, frame: *const Frame, w: anytype) error{WriteFailed}!void {
        try w.beginObject();

        try w.objectField("frame");
        try w.beginObject();
        try FrameWriter.write(target, frame, w);
        try w.endObject();

        const child_frames = frame.child_frames.items;
        if (child_frames.len > 0) {
            try w.objectField("childFrames");
            try w.beginArray();
            for (child_frames) |child| {
                try write(target, child, w);
            }
            try w.endArray();
        }

        try w.endObject();
    }
};

const LifecycleEvent = struct {
    frameId: []const u8,
    loaderId: ?[]const u8,
    name: []const u8,
    timestamp: f64,
};

const Viewport = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    scale: f64,
};

fn captureScreenshot(cmd: *CDP.Command) !void {
    const Params = struct {
        format: ?[]const u8 = "png",
        quality: ?u8 = null,
        clip: ?Viewport = null,
        fromSurface: ?bool = false,
        captureBeyondViewport: ?bool = false,
        optimizeForSpeed: ?bool = false,
    };
    const params = try cmd.params(Params) orelse Params{};

    const format = params.format orelse "png";
    if (!std.mem.eql(u8, format, "png")) {
        log.debug(.not_implemented, "Page.captureScreenshot params", .{ .format = format });
        return cmd.sendError(-32000, "unsupported screenshot format.", .{});
    }
    if (params.quality != null) {
        log.debug(.not_implemented, "Page.captureScreenshot params", .{ .quality = params.quality });
    }

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    const viewport = cmd.cdp.browser.getViewport();

    var opts: lp.screenshot.Opts = .fromViewport(viewport, params.captureBeyondViewport orelse false, .layout);
    if (params.clip) |clip| {
        opts.clip = .{
            .x = @floatCast(clip.x),
            .y = @floatCast(clip.y),
            .width = @floatCast(clip.width),
            .height = @floatCast(clip.height),
        };
        opts.scale *= @floatCast(clip.scale);
    }

    // Prepared streams itself as base64 straight into the outgoing message.
    const shot = try lp.screenshot.preparePng(cmd.arena, .{ .root = frame.window._document.asNode() }, opts, frame);
    return cmd.sendResult(.{ .data = shot }, .{});
}

fn printToPDF(cmd: *CDP.Command) !void {
    // Lengths in inches; Chrome's defaults.
    const Params = struct {
        landscape: bool = false,
        displayHeaderFooter: bool = false,
        printBackground: bool = false,
        scale: f32 = 1,
        paperWidth: f32 = 8.5,
        paperHeight: f32 = 11,
        marginTop: f32 = 0.4,
        marginBottom: f32 = 0.4,
        marginLeft: f32 = 0.4,
        marginRight: f32 = 0.4,
        pageRanges: []const u8 = "",
        transferMode: enum { ReturnAsBase64, ReturnAsStream } = .ReturnAsBase64,
    };
    const params = try cmd.params(Params) orelse Params{};
    if (params.displayHeaderFooter) {
        log.debug(.not_implemented, "Page.printToPDF params", .{ .displayHeaderFooter = true });
    }

    const target = try cmd.target();
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    const paper_w = if (params.landscape) params.paperHeight else params.paperWidth;
    const paper_h = if (params.landscape) params.paperWidth else params.paperHeight;
    const opts: lp.pdf.Opts = .{
        .paper_width = paper_w * 96,
        .paper_height = paper_h * 96,
        .margin_top = params.marginTop * 96,
        .margin_right = params.marginRight * 96,
        .margin_bottom = params.marginBottom * 96,
        .margin_left = params.marginLeft * 96,
        .scale = params.scale,
        .print_background = params.printBackground,
        .page_ranges = lp.pdf.parsePageRanges(cmd.arena, params.pageRanges) catch |err| switch (err) {
            error.InvalidPageRangeSyntax => return cmd.sendError(-32000, "Invalid page range syntax", .{}),
            error.InvalidPageRange => return cmd.sendError(-32000, "Invalid page range", .{}),
            error.OutOfMemory => return error.OutOfMemory,
        },
    };
    const prepared = lp.pdf.prepare(cmd.arena, .{ .root = frame.window._document.asNode() }, opts, frame) catch |err| switch (err) {
        error.InvalidPdfOptions => return cmd.sendError(-32602, "invalid print parameters", .{}),
        error.PageRangeExceedsPageCount => return cmd.sendError(-32000, "Page range exceeds page count", .{}),
        else => return err,
    };

    if (params.transferMode == .ReturnAsBase64) {
        return cmd.sendResult(.{ .data = prepared }, .{});
    }

    // Read via IO.read
    var aw: std.Io.Writer.Allocating = .init(cmd.cdp.allocator);
    errdefer aw.deinit();
    try prepared.write(&aw.writer);
    const handle = try cmd.cdp.streams.add(try aw.toOwnedSlice());
    return cmd.sendResult(.{
        .data = "",
        .stream = try cmd.arena.print("{d}", .{handle}),
    }, .{});
}

fn getLayoutMetrics(cmd: *CDP.Command) !void {
    // The viewport override lives on the Browser, so read it there directly:
    // it stays correct even when no page is currently loaded.
    const viewport = cmd.cdp.browser.getViewport();
    const width = viewport.width;
    const height = viewport.height;

    const frame: ?*Frame = blk: {
        const target = cmd.target() catch break :blk null;
        break :blk target.mainFrame();
    };

    // Full-page height as the screenshot lays it out, so a fullPage
    // screenshot (getLayoutMetrics → captureScreenshot) is consistent.
    const content_height: u32 = blk: {
        const f = frame orelse break :blk height;
        const h = lp.screenshot.contentHeight(cmd.arena, f.window._document.asNode(), width, .layout, f) catch break :blk height;
        break :blk @max(height, h);
    };

    // Where the viewport sits in the document. Drivers add it to a node's
    // viewport quads to get the document point DOM.getNodeForLocation takes.
    const page_x: u32 = if (frame) |f| f.window.getScrollX() else 0;
    const page_y: u32 = if (frame) |f| f.window.getScrollY() else 0;

    return cmd.sendResult(.{
        .layoutViewport = .{
            .pageX = page_x,
            .pageY = page_y,
            .clientWidth = width,
            .clientHeight = height,
        },
        .visualViewport = .{
            .offsetX = 0,
            .offsetY = 0,
            .pageX = page_x,
            .pageY = page_y,
            .clientWidth = width,
            .clientHeight = height,
            .scale = 1,
            .zoom = 1,
        },
        .contentSize = .{
            .x = 0,
            .y = 0,
            .width = width,
            .height = content_height,
        },
        .cssLayoutViewport = .{
            .pageX = page_x,
            .pageY = page_y,
            .clientWidth = width,
            .clientHeight = height,
        },
        .cssVisualViewport = .{
            .offsetX = 0,
            .offsetY = 0,
            .pageX = page_x,
            .pageY = page_y,
            .clientWidth = width,
            .clientHeight = height,
            .scale = 1,
            .zoom = 1,
        },
        .cssContentSize = .{
            .x = 0,
            .y = 0,
            .width = width,
            .height = content_height,
        },
    }, .{});
}

const Event = @import("../../../browser/webapi/Event.zig");

// #3347: a world requested for a child frame must evaluate against that
// frame's document, survive the root world, and follow the child across its
// re-navigation.
// The child frame has no context in the world, so its Window isn't a context's
// global there: it's an object made from Window's template. It must have
// Window's members all the same.
// Same, from the child: here the parent has no context in the world.
// A DOM change made from an isolated world queues the MutationObserver
// delivery while the world's context is the frame's current one. The
// main-world callbacks then call natives, and must not reset the frame's
// call_arena, which holds the delivery's snapshot of observers and records.
// A fragment navigation from the client commits without a JS call on the stack:
// the microtasks run after each dispose event, before the next entry's.
// An event caused from an isolated world reaches main-world listeners with
// main-world wrappers: page expandos on the target are visible.
// `navigator.locks` belongs to the main world of its window, whichever world
// reads it first: the requests made on it, and their promises, are that
// realm's.
// The worlds of a frame share its Window, but each has its own realm.
// A script inserted from an isolated world runs in the main world, as
// Playwright's setContent (document.write from its utility world) expects.
// Chrome only puts a world in a frame on an explicit trigger. A world the
// client asked for on the root must not appear in a sibling frame just
// because that frame navigated afterwards.
// A worldName preload script is the one trigger that reaches frames the client
// never named, matching blink's InjectScripts. Puppeteer relies on it to give
// dynamically-added iframes a utility world.
// The initial about:blank is reported as loaded, but stays pristine.
// puppeteer: the utility world is created on the bootstrap about:blank and
// must be announced again for the first document, which navigates the
// pristine Frame in place (no teardown, no frame_destroyed).
// #1550: the kept context was created on the bootstrap about:blank and still
// carried its opaque origin after the in-place navigation. A world context
// shares its frame's Origin (same V8 security token, one Page.origins entry).
// A child's world is created while its load is in flight (drivers do it on
// Page.frameAttached). A cross-origin redirect then moves frame.origin before
// frame_navigated: the kept context must follow, as the root's does.
// A committed root navigation tears the old Page down later, with the same
// frame id as the live page. That teardown must not take the live page's
// world context with it.
// A URL matches about:blank whatever its query and fragment:
// https://html.spec.whatwg.org/multipage/urls-and-fetching.html#matches-about:blank
// https://github.com/lightpanda-io/browser/issues/3215
// The subset matcher can't check order or count; look at the events directly.
// The dialog's two events are the last messages sent: opening, then closed.
