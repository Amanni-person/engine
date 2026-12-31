// Copyright (C) 2023-2024  Lightpanda (Selecy SAS)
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
const Link = @import("../../Link.zig");

const URL = @import("../../../browser/URL.zig");
const js = @import("../../../browser/js/js.zig");

const log = lp.log;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        getTargets,
        attachToTarget,
        attachToBrowserTarget,
        closeTarget,
        createBrowserContext,
        createTarget,
        detachFromTarget,
        disposeBrowserContext,
        getBrowserContexts,
        getTargetInfo,
        sendMessageToTarget,
        setAutoAttach,
        setDiscoverTargets,
        activateTarget,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .getTargets => return getTargets(cmd),
        .attachToTarget => return attachToTarget(cmd),
        .attachToBrowserTarget => return attachToBrowserTarget(cmd),
        .closeTarget => return closeTarget(cmd),
        .createBrowserContext => return createBrowserContext(cmd),
        .createTarget => return createTarget(cmd),
        .detachFromTarget => return detachFromTarget(cmd),
        .disposeBrowserContext => return disposeBrowserContext(cmd),
        .getBrowserContexts => return getBrowserContexts(cmd),
        .getTargetInfo => return getTargetInfo(cmd),
        .sendMessageToTarget => return sendMessageToTarget(cmd),
        .setAutoAttach => return setAutoAttach(cmd),
        .setDiscoverTargets => return setDiscoverTargets(cmd),
        .activateTarget => return cmd.sendResult(null, .{}),
    }
}

fn getTargets(cmd: *CDP.Command) !void {
    // If no context available, return an empty array.
    const bc = cmd.browser_context orelse {
        return cmd.sendResult(.{
            .targetInfos = [_]TargetInfo{},
        }, .{});
    };

    var infos: std.ArrayList(TargetInfo) = .empty;
    for (bc.targets.items) |target| {
        const info = targetInfo(target) orelse continue;
        try infos.append(cmd.arena, info);
    }
    return cmd.sendResult(.{ .targetInfos = infos.items }, .{});
}

fn targetInfo(target: *const CDP.Target) ?TargetInfo {
    const target_id = if (target.target_id) |*tid| tid else return null;
    const frame = target.mainFrame();
    return .{
        .targetId = target_id,
        .attached = target.session_id != null,
        .title = target.getTitle() orelse "",
        .url = target.getURL() orelse "about:blank",
        .browserContextId = target.bc.id,
        .openerId = if (target.opener_id) |*oid| oid else null,
        .openerFrameId = if (target.opener_frame_id) |*fid| fid else null,
        .canAccessOpener = if (frame) |f| f.window._opener != null else false,
    };
}

/// A popup a page opened. Drivers find the opener's page from openerId.
pub fn popupOpened(target: *CDP.Target) !void {
    const cdp = target.cdp;
    if (cdp.target_discover) {
        try cdp.sendEvent("Target.targetCreated", .{ .targetInfo = targetInfo(target).? }, .{});
    }
    if (cdp.target_auto_attach) {
        try doAttachtoTarget(cdp, target, &cdp.link);
    }
}

/// Clients such as Browser Use track a tab's URL and title only through this
/// event, as Chrome sends it whenever either changes.
pub fn sendTargetInfoChanged(target: *const CDP.Target, frame_id: u32) !void {
    if (!target.cdp.target_discover) return;
    const main = target.mainFrame() orelse return;
    if (main._frame_id != frame_id) return;
    const info = targetInfo(target) orelse return;
    try target.cdp.sendEvent("Target.targetInfoChanged", .{ .targetInfo = info }, .{});
}

fn getBrowserContexts(cmd: *CDP.Command) !void {
    var browser_context_ids: []const []const u8 = undefined;
    if (cmd.browser_context) |bc| {
        browser_context_ids = &.{bc.id};
    } else {
        browser_context_ids = &.{};
    }

    return cmd.sendResult(.{
        .browserContextIds = browser_context_ids,
    }, .{});
}

fn createBrowserContext(cmd: *CDP.Command) !void {
    const params = try cmd.params(struct {
        disposeOnDetach: bool = false,
        proxyServer: ?[:0]const u8 = null,
        proxyBypassList: ?[]const u8 = null,
        originsWithUniversalNetworkAccess: ?[]const []const u8 = null,
    });
    if (params) |p| {
        if (p.disposeOnDetach or p.proxyBypassList != null or p.originsWithUniversalNetworkAccess != null) {
            log.debug(.not_implemented, "Target.createBrowserContext", .{ .disposeOnDetach = p.disposeOnDetach, .has_proxyBypassList = p.proxyBypassList != null, .has_originsWithUniversalNetworkAccess = p.originsWithUniversalNetworkAccess != null });
        }
    }

    const bc = cmd.createBrowserContext() catch |err| switch (err) {
        error.AlreadyExists => return cmd.sendError(-32000, "Cannot have more than one browser context at a time", .{}),
        else => return err,
    };

    if (params) |p| {
        if (p.proxyServer) |proxy| {
            // For now the http client is not in the browser context so we assume there is just 1.
            try cmd.cdp.browser.http_client.changeProxy(proxy);
            bc.http_proxy_changed = true;
        }
    }

    return cmd.sendResult(.{
        .browserContextId = bc.id,
    }, .{});
}

fn disposeBrowserContext(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        browserContextId: []const u8,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return sendContextNotFound(cmd, params.browserContextId);
    if (std.mem.eql(u8, bc.id, params.browserContextId) == false) {
        return sendContextNotFound(cmd, params.browserContextId);
    }

    // Disposing a context closes its targets; drivers wait on those events.
    // closeTarget removes the target from bc.targets.
    while (bc.targets.items.len > 0) {
        try bc.closeTarget(bc.targets.items[0]);
    }
    cmd.cdp.disposeBrowserContext();
    try cmd.sendResult(null, .{});
}

fn sendContextNotFound(cmd: *CDP.Command, context_id: []const u8) !void {
    const message = try std.fmt.allocPrint(cmd.arena, "Failed to find context with id {s}", .{context_id});
    return cmd.sendError(-32000, message, .{});
}

fn createTarget(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        url: [:0]const u8 = "about:blank",
        // width: ?u64 = null,
        // height: ?u64 = null,
        browserContextId: ?[]const u8 = null,
        // enableBeginFrameControl: bool = false,
        // newWindow: bool = false,
        // background: bool = false,
        // forTab: ?bool = null,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse cmd.createBrowserContext() catch |err| switch (err) {
        error.AlreadyExists => unreachable,
        else => return err,
    };

    if (params.browserContextId) |param_browser_context_id| {
        if (std.mem.eql(u8, param_browser_context_id, bc.id) == false) {
            return error.UnknownBrowserContextId;
        }
    }

    if (bc.targets.items.len >= CDP.Target.max_targets) {
        const message = try cmd.arena.print("Cannot have more than {d} targets at a time", .{CDP.Target.max_targets});
        return cmd.sendError(-32000, message, .{});
    }

    // Creating the page creates its target, see BrowserContext.onFrameCreated.
    const page = try bc.session.createPage();
    const frame = page.frame().?;
    const target = bc.findTargetByRootFrameId(page.frame_id) orelse {
        // TODO we keep the assert in release builds, but this should only fail on
        // OOM in BrowserContext.onFrameCreated (the notification dispatch logs its
        // error instead of returning it), and we generally don't handle OOMs. Move
        // it to debug builds only later; release would then close `page` and return
        // an error.
        lp.assert(false, "CDP.target.createTarget no target", .{ .frame_id = page.frame_id });
    };

    // the target_id == the frame_id of the "root" frame
    target.target_id = id.toFrameId(page.frame_id);
    const target_id = &target.target_id.?;
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        const aux_data = try cmd.arena.print("{{\"isDefault\":true,\"type\":\"default\",\"frameId\":\"{s}\"}}", .{target_id});
        try bc.inspector().contextCreated(
            target.group_id,
            &ls.local,
            "",
            "", // @ZIGDOM
            // try frame.origin(arena),
            aux_data,
            true,
        );
    }

    // change CDP state
    target.security_origin = "://";
    target.secure_context_type = "InsecureScheme";

    // send targetCreated event
    // TODO: should this only be sent when Target.setDiscoverTargets
    // has been enabled?
    try cmd.sendEvent("Target.targetCreated", .{
        .targetInfo = TargetInfo{
            .attached = false,
            .targetId = target_id,
            .title = "",
            .browserContextId = bc.id,
            .url = "about:blank",
        },
    }, .{});

    // attach to the target only if auto attach is set (by the browser's own
    // connection, whoever created the target)
    if (cmd.cdp.target_auto_attach) {
        try doAttachtoTarget(cmd.cdp, target, &cmd.cdp.link);
    }

    // The new page is already at about:blank. Navigate for any other URL,
    // including about:blank with a query or a fragment.
    if (std.mem.eql(u8, "about:blank", params.url) == false) {
        const encoded_url = try URL.resolveNavigation(cmd.arena, params.url, .{});
        try frame.navigate(
            encoded_url,
            .{ .reason = .address_bar, .kind = .{ .push = null } },
        );
    }

    try cmd.sendResult(.{
        .targetId = target_id,
    }, .{});
}

// The target the client knows by `target_id`. When there's none, the error
// is the one of the single-target code: TargetNotLoaded when no target was
// reported to the client yet, else UnknownTargetId.
fn resolveTarget(bc: *const CDP.BrowserContext, target_id: []const u8) !*CDP.Target {
    if (bc.findTarget(target_id)) |target| {
        return target;
    }
    for (bc.targets.items) |target| {
        if (target.target_id != null) {
            return error.UnknownTargetId;
        }
    }
    return error.TargetNotLoaded;
}

fn attachToTarget(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        targetId: []const u8,
        flatten: bool = true,
    })) orelse return error.InvalidParams;

    // Puppeteer attaches to the discovered browser by targetId, rather than
    // using Target.attachToBrowserTarget as Playwright does.
    if (std.mem.eql(u8, params.targetId, browser_target_id)) {
        return attachToBrowserTarget(cmd);
    }

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const target = try resolveTarget(bc, params.targetId);

    // The first attach becomes the page's primary session, which all
    // Page/Network/... events are emitted to. Later attaches — e.g.
    // Playwright's browserContext.newCDPSession(page), sent through its
    // browser session while the page session is live — get a distinct
    // auxiliary session so they don't collide with the primary one.
    if (target.session_id == null) {
        try doAttachtoTarget(cmd.cdp, target, cmd.link);
        return cmd.sendResult(.{ .sessionId = target.session_id }, .{});
    }

    // attachedToTarget is sent to the parent session. Use the message's own
    // sessionId, not cmd.routing_session_id: a message wrapped by
    // Target.sendMessageToTarget has none, so the event is sent with no
    // sessionId, where that client reads it. Events are never wrapped, so
    // an event with the wrapped session's id would be missed.
    const parent_id = if (cmd.input.session_id) |session_id|
        cmd.cdp.resolveSessionId(session_id) orelse return error.UnknownSessionId
    else
        null;
    const session = try bc.attachSession(target, cmd.cdp.session_id_gen.next(), parent_id, cmd.link);

    try cmd.sendEvent("Target.attachedToTarget", AttachToTarget{
        .sessionId = session.id,
        .targetInfo = targetInfo(target).?,
    }, .{ .session_id = parent_id, .link = cmd.link });

    return cmd.sendResult(.{ .sessionId = session.id }, .{});
}

fn attachToBrowserTarget(cmd: *CDP.Command) !void {
    const cdp = cmd.cdp;
    // As in Chrome, each call opens a session of its own. Browser-target
    // sessions are independent from page-target sessions and can be created
    // before a browser context exists.
    const arena = cdp.browser_session_arena.allocator();
    const session_id = try arena.dupe(u8, cdp.browser_session_id_gen.next());
    const parent_id = if (cmd.input.session_id) |parent| try arena.dupe(u8, parent) else null;
    try cdp.browser_sessions.put(cdp.allocator, session_id, parent_id);

    try cmd.sendEvent("Target.attachedToTarget", AttachToTarget{
        .sessionId = session_id,
        .targetInfo = browserTargetInfo(),
    }, .{ .session_id = parent_id, .link = cmd.link });

    return cmd.sendResult(.{ .sessionId = session_id }, .{});
}

fn closeTarget(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        targetId: []const u8,
    })) orelse return error.InvalidParams;

    if (cmd.cdp.startup_target == .attached and std.mem.eql(u8, params.targetId, startup_target_id)) {
        return closeStartupTarget(cmd, .{ .success = true });
    }

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const target = try resolveTarget(bc, params.targetId);

    try cmd.sendResult(.{ .success = true }, .{});
    try bc.closeTarget(target);
}

const startup_target_id = "TID-STARTUP";

/// Closes the STARTUP placeholder page, which Playwright lists as the first
/// page of its default context: page.close() settles on its detach, as for
/// a real target (see Target.close). Target.closeTarget and Page.close on
/// the STARTUP session, each answered with its own `result`.
pub fn closeStartupTarget(cmd: *CDP.Command, result: anytype) !void {
    const cdp = cmd.cdp;
    if (cdp.startup_target != .attached) {
        return error.TargetNotLoaded;
    }
    cdp.startup_target = .closed;

    try cmd.sendResult(result, .{});
    try cmd.sendEvent("Target.detachedFromTarget", .{
        .targetId = startup_target_id,
        .sessionId = "STARTUP",
    }, .{});
    try cmd.sendEvent("Target.targetDestroyed", .{ .targetId = startup_target_id }, .{});
}

fn getTargetInfo(cmd: *CDP.Command) !void {
    const Params = struct {
        targetId: ?[]const u8 = null,
    };
    const params = (try cmd.params(Params)) orelse Params{};

    if (params.targetId) |param_target_id| {
        if (std.mem.eql(u8, param_target_id, browser_target_id)) {
            return cmd.sendResult(.{ .targetInfo = browserTargetInfo() }, .{});
        }
        const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
        const target = try resolveTarget(bc, param_target_id);
        return cmd.sendResult(.{ .targetInfo = targetInfo(target).? }, .{});
    }

    // Like Chrome, describe the target of the session the command came
    // through. Clients such as Playwright's CDPSession find their page this way.
    if (cmd.browser_context) |bc| {
        if (cmd.routing_session_id) |session_id| {
            if (bc.attached_sessions.get(session_id)) |attached| {
                return cmd.sendResult(.{ .targetInfo = targetInfo(attached.target).? }, .{});
            }
        }
    }

    return cmd.sendResult(.{ .targetInfo = browserTargetInfo() }, .{});
}

fn sendMessageToTarget(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        message: []const u8,
        sessionId: []const u8,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    if (bc.targets.items.len == 0) {
        return error.TargetNotLoaded;
    }
    if (bc.attached_sessions.contains(params.sessionId) == false) {
        return error.UnknownSessionId;
    }

    var aw = std.Io.Writer.Allocating.init(cmd.arena);
    cmd.cdp.dispatch(cmd.arena, .{ .capture = &aw.writer }, cmd.link, params.message, params.sessionId) catch |err| {
        log.debug(.cdp, "internal dispatch error", .{ .err = err, .id = cmd.input.id, .message = params.message });
        return err;
    };

    try cmd.sendEvent("Target.receivedMessageFromTarget", .{
        .message = aw.written(),
        .sessionId = params.sessionId,
    }, .{ .link = cmd.link });
}

fn detachFromTarget(cmd: *CDP.Command) !void {
    const Params = struct {
        sessionId: ?[]const u8 = null,
        targetId: ?[]const u8 = null,
    };
    const params = (try cmd.params(Params)) orelse Params{};

    // A browser session detaches alone: the other sessions keep working.
    if (params.sessionId) |session_id| {
        if (cmd.cdp.browser_sessions.fetchSwapRemove(session_id)) |kv| {
            cmd.cdp.browser_fetch.disableForSession(session_id);
            try cmd.sendEvent("Target.detachedFromTarget", .{
                .sessionId = session_id,
            }, .{ .session_id = kv.value, .link = cmd.link });
            return cmd.sendResult(null, .{});
        }
    }

    const bc = cmd.browser_context orelse {
        return cmd.sendResult(null, .{});
    };

    // Without a sessionId, detach the target's primary session (if any).
    // Without a targetId either, the target is the command's: the one of
    // the session it was sent through, else the first one.
    const requested_session_id: ?[]const u8 = blk: {
        // params.sessionId is set, ignore targetId.
        if (params.sessionId) |session_id| {
            break :blk session_id;
        }

        if (params.targetId) |target_id| {
            const target = try resolveTarget(bc, target_id);
            break :blk target.session_id;
        }

        const target = cmd.target() catch break :blk null;
        break :blk target.session_id;
    };

    if (requested_session_id) |requested| {
        const session = bc.attached_sessions.get(requested) orelse return error.UnknownSessionId;
        if (session.link != cmd.link) {
            // another connection's (via -experimental-features sharedbrowser)
            return error.UnknownSessionId;
        }
        const session_id = session.id;
        const parent_id = session.parent_id;

        session.target.fetchDisableForSession(session_id);
        try cmd.sendEvent("Target.detachedFromTarget", .{
            .sessionId = session_id,
        }, .{ .session_id = parent_id, .link = session.link });
        _ = bc.detachSession(session_id);
    }

    return cmd.sendResult(null, .{});
}

fn setDiscoverTargets(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        discover: bool,
        filter: ?[]const TargetFilter = null,
    })) orelse return error.InvalidParams;

    cmd.cdp.target_discover = params.discover and filterIncludesPage(params.filter);
    // The default CDP filter excludes browser targets. An explicit filter
    // such as Puppeteer's [{}] can opt in to the browser, even before a
    // context exists.
    const discover_browser = params.discover and if (params.filter) |filter| filterIncludes(filter, "browser") else false;
    if (discover_browser and !cmd.cdp.browser_target_discover) {
        try cmd.sendEvent("Target.targetCreated", .{ .targetInfo = browserTargetInfo() }, .{ .session_id = cmd.input.session_id, .link = cmd.link });
    }
    cmd.cdp.browser_target_discover = discover_browser;
    return cmd.sendResult(null, .{});
}

/// One entry of Target.setAutoAttach's `filter`: `type`
/// selects the target type it matches (absent matches any
/// type), `exclude` turns the entry into an exclusion.
const TargetFilter = struct {
    type: ?[]const u8 = null,
    exclude: bool = false,
};

/// Does the client's target filter include page targets?
/// Entries are checked in order: the first entry matching the
/// target type decides; an absent type matches any type.
fn filterIncludesPage(filter: ?[]const TargetFilter) bool {
    return filterIncludes(filter orelse return true, "page");
}

fn filterIncludes(filter: []const TargetFilter, target_type: []const u8) bool {
    for (filter) |f| {
        const t = f.type orelse return !f.exclude;
        if (std.mem.eql(u8, t, target_type)) return !f.exclude;
    }
    return false;
}

fn setAutoAttach(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        autoAttach: bool,
        waitForDebuggerOnStart: bool,
        flatten: bool = true,
        filter: ?[]const TargetFilter = null,
    })) orelse return error.InvalidParams;

    // Sent on a page session, it's about the page's own children (iframes,
    // workers), which aren't targets here. Only the browser-level call
    // decides whether new pages are auto-attached: chromedp sends it on its
    // first tab, then attaches each new tab itself.
    if (cmd.routing_session_id) |session_id| {
        if (cmd.browser_context) |bc| {
            if (bc.attached_sessions.contains(session_id)) {
                return cmd.sendResult(null, .{});
            }
        }
    }

    // set a flag to send Target.attachedToTarget events
    cmd.cdp.target_auto_attach = params.autoAttach;

    if (cmd.cdp.target_auto_attach == false) {
        // detach from all currently attached targets.
        if (cmd.browser_context) |bc| {
            for (bc.targets.items) |target| {
                const session_id = target.session_id orelse continue;
                target.fetchDisableForSession(session_id);
                try cmd.sendEvent("Target.detachedFromTarget", .{
                    .sessionId = session_id,
                }, .{ .link = cmd.cdp.linkFor(session_id) });
                _ = bc.detachSession(session_id);
            }
        }
        try cmd.sendResult(null, .{});
        return;
    }

    // autoAttach is set to true, we must attach to all existing targets.
    if (cmd.browser_context) |bc| {
        for (bc.targets.items) |target| {
            if (target.target_id != null) {
                continue;
            }
            if (target.mainFrame()) |frame| {
                // the target_id == the frame_id of the "root" frame
                target.target_id = id.toFrameId(frame._frame_id);
                try doAttachtoTarget(cmd.cdp, target, cmd.link);
            }
        }
        try cmd.sendResult(null, .{});
        return;
    }

    // This is a hack. Puppeteer, and probably others, expect the Browser to
    // automatically started creating targets. Things like an empty tab, or
    // a blank frame. And they block until this happens. So we send an event
    // telling them that they've been attached to our Browser. Hopefully, the
    // first thing they'll do is create a real BrowserContext and progress from
    // there.
    // This hack requires the main cdp dispatch handler to special case
    // messages from this "STARTUP" session.
    //
    // A client that excluded page targets from auto-attach
    // (puppeteer does) must not hear about this placeholder:
    // navigating it would land on the page-less STARTUP session.
    //
    // Once the client closed the placeholder, it stays closed.
    if (filterIncludesPage(params.filter) and cmd.cdp.startup_target != .closed) {
        cmd.cdp.startup_target = .attached;
        try cmd.sendEvent("Target.attachedToTarget", AttachToTarget{
            .sessionId = "STARTUP",
            .targetInfo = TargetInfo{
                .type = "page",
                .targetId = startup_target_id,
                .title = "",
                .url = "about:blank",
                .browserContextId = "BID-STARTUP",
            },
        }, .{});
    }

    try cmd.sendResult(null, .{});
}

// Attaches `link`, the connection that asked or the one auto-attaching.
fn doAttachtoTarget(cdp: *CDP, target: *CDP.Target, link: *Link) !void {
    const parent_id = target.session_id;

    if (target.session_id == null) {
        // extra_headers should not be kept on a new frame or tab
        target.extra_headers.clearRetainingCapacity();
        _ = try target.attachPrimarySession(cdp.session_id_gen.next(), link);
    }

    try cdp.sendEvent("Target.attachedToTarget", AttachToTarget{
        .sessionId = target.session_id.?,
        .targetInfo = targetInfo(target).?,
    }, .{ .session_id = parent_id, .link = link });
}

const AttachToTarget = struct {
    sessionId: []const u8,
    targetInfo: TargetInfo,
    waitingForDebugger: bool = false,
};

const browser_target_id = "browser";

fn browserTargetInfo() TargetInfo {
    return .{
        .targetId = browser_target_id,
        .title = "",
        .url = "",
        .type = "browser",
    };
}

const TargetInfo = struct {
    url: []const u8,
    title: []const u8,
    targetId: []const u8,
    attached: bool = true,
    type: []const u8 = "page",
    canAccessOpener: bool = false,
    openerId: ?[]const u8 = null,
    openerFrameId: ?[]const u8 = null,
    browserContextId: ?[]const u8 = null,
};

// Issue #2472: CDP target IDs (`FID-{d:0>10}`) must stay unique for the
// lifetime of a CDP connection. Before the fix, `Session.frame_id_gen`
// reset to 0 on `tearDownActivePage` AND fresh sessions also started
// from 0, so the second `Target.createTarget` after a dispose re-issued
// the same `FID-0000000001` and Playwright clients tripped on
// `Duplicate target FID-...`. The counter now lives on `Browser` and is
// monotonic across BrowserContexts.
// A freshly created blank target (the default CDP Target.createTarget) is
// left unnavigated until a real navigation happens, so Navigation._entries
// is empty. Reading history.state/navigation.currentEntry there used to hit
// the hard `lp.assert(len > 0, ...)` in Navigation.getCurrentEntry and crash
// the whole process instead of just failing the one command.
// A browser-target session (Target.attachToBrowserTarget) is distinct from
// the page-target session. It used to be stored in bc.session_id, which broke
// the "no target => no session_id" invariant asserted in createTarget.
// Playwright attaches one browser session for context.newCDPSession and one
// more per browser.newBrowserCDPSession, then detaches each on its own. As in
// Chrome, every Target.attachToBrowserTarget opens a session of its own.
// A detached session's inspector session goes with it: commands on the old
// id are rejected up front and the primary is unaffected.
// Stopping an inspector session fails its pending evaluations. The client was
// already told the session is detached, so, like Chrome, nothing more is sent.
// Creates `count` targets with auto-attach on, returning them in order.
// The result of the command `msg_id`, if received.
// Every message of `method` received so far.
// Closed over CDP (Playwright's popup.close()), a popup is closed as by
// window.close(): the opener's reference to it stays usable.
// Between the opener's w.close() and the session removing the popup, the
// popup's session can't navigate it back open.
// Like Chrome, a noopener popup still names its opener, which it can't reach.
// One opened by a child frame names that frame.
// A target's state (node registry, isolated worlds) is cleaned up with its
// own page only, so it must not take in another page's frames.
// chromedp's flow: auto-attach set on the first tab's session, then each new
// tab created and attached explicitly. Each tab must get one session, which
// receives its page's events.
