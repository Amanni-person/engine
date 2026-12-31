// Copyright (C) 2023-2025    Lightpanda (Selecy SAS)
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

const http = @import("../../../network/http.zig");
const Notification = @import("../../../Notification.zig");
const HttpClient = @import("../../../network/HttpClient.zig");

const id = @import("../id.zig");
const CDP = @import("../CDP.zig");
const SafeString = @import("../SafeString.zig");

const network = @import("network.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        disable,
        enable,
        continueRequest,
        continueResponse,
        failRequest,
        fulfillRequest,
        continueWithAuth,
        getResponseBody,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .disable => return disable(cmd),
        .enable => return enable(cmd),
        .continueRequest => return continueRequest(cmd),
        .continueResponse => return continueResponse(cmd),
        .getResponseBody => return getResponseBody(cmd),
        .continueWithAuth => return continueWithAuth(cmd),
        .failRequest => return failRequest(cmd),
        .fulfillRequest => return fulfillRequest(cmd),
    }
}

pub const RequestPattern = struct {
    // Wildcards ('*' -> zero or more, '?' -> exactly one) are allowed.
    // Escape character is backslash. Omitting is equivalent to "*".
    urlPattern: []const u8 = "*",
    resourceType: ?ResourceType = null,
    requestStage: RequestStage = .Request,
};
const ResourceType = enum {
    Document,
    Stylesheet,
    Image,
    Media,
    Font,
    Script,
    TextTrack,
    XHR,
    Fetch,
    Prefetch,
    EventSource,
    WebSocket,
    Manifest,
    SignedExchange,
    Ping,
    CSPViolationReport,
    Preflight,
    FedCM,
    Other,
};
const RequestStage = enum {
    Request,
    Response,
};

const EnableParam = struct {
    // null (omitted) means every request; an explicit empty list means none.
    patterns: ?[]RequestPattern = null,
    handleAuthRequests: bool = false,
};

fn commandSessionId(cmd: *CDP.Command, target: *CDP.Target) ![]const u8 {
    if (cmd.routing_session_id) |session_id| {
        return cmd.cdp.resolveSessionId(session_id) orelse error.UnknownSessionId;
    }
    return target.session_id orelse error.UnknownSessionId;
}

fn disable(cmd: *CDP.Command) !void {
    if (browserRoute(cmd)) |route| {
        cmd.cdp.browser_fetch.disableForSession(route.session_id);
        return cmd.sendResult(null, .{});
    }
    const target = try cmd.target();
    target.fetchDisableForSession(try commandSessionId(cmd, target));
    return cmd.sendResult(null, .{});
}

fn enable(cmd: *CDP.Command) !void {
    const params = (try cmd.params(EnableParam)) orelse EnableParam{};
    if (params.patterns) |patterns| {
        if (patterns.len == 0 and params.handleAuthRequests) {
            return cmd.sendError(-32602, "Can't specify empty patterns with handleAuth set", .{});
        }
    }
    if (browserRoute(cmd)) |route| {
        try cmd.cdp.browser_fetch.enable(params.patterns, params.handleAuthRequests, route.session_id);
        return cmd.sendResult(null, .{});
    }
    const target = try cmd.target();
    try target.fetchEnable(params.patterns, params.handleAuthRequests, try commandSessionId(cmd, target));
    return cmd.sendResult(null, .{});
}

// A Fetch command for the browser layer: sent with no session (as in Chrome,
// the connection is itself the browser's session) or through a browser
// session (Target.attachToBrowserTarget). Null for a page session's.
const BrowserRoute = struct {
    // null for the connection's own
    session_id: ?[]const u8,
};

fn browserRoute(cmd: *const CDP.Command) ?BrowserRoute {
    const session_id = cmd.routing_session_id orelse return .{ .session_id = null };
    return .{ .session_id = cmd.cdp.browser_sessions.getKey(session_id) orelse return null };
}

// The layer whose request ids a command answers
fn commandOwner(cmd: *CDP.Command) !?*CDP.Target {
    if (browserRoute(cmd) != null) {
        // the browser's session
        return null;
    }
    return try cmd.target();
}

fn interceptState(cdp: *CDP, owner: ?*CDP.Target) *InterceptState {
    const target = owner orelse return &cdp.browser_fetch.intercept_state;
    return &target.intercept_state;
}

// A browser session's Fetch.enable (or one sent with no session) pauses the requests of every target,
// popups included, and sends its events to that session. This actually nests
// outsid eof each Target's own fetch, so that a request will pause on its page
// session first and then on the browser session (and a response does that the
// other way around).
pub const BrowserFetch = struct {
    enabled: bool = false,
    // Where its events go: null for the connection's own session.
    session_id: ?[]const u8 = null,
    handle_auth: bool = false,
    intercept_state: InterceptState,

    pub fn deinit(self: *BrowserFetch) void {
        self.intercept_state.deinit();
    }

    fn cdp(self: *BrowserFetch) *CDP {
        return @fieldParentPtr("browser_fetch", self);
    }

    fn enable(self: *BrowserFetch, patterns: ?[]const RequestPattern, handle_auth: bool, session_id: ?[]const u8) !void {
        self.disable(); // in case of multiple calls
        errdefer self.disable();
        try self.intercept_state.setPatterns(patterns);
        self.enabled = true;
        self.session_id = session_id;
        self.handle_auth = handle_auth;
        if (self.cdp().browser_context) |*bc| {
            try self.register(bc.notification);
        }
    }

    // On Fetch.enable, and for a browser context created after it.
    pub fn register(self: *BrowserFetch, notification: *Notification) !void {
        if (!self.enabled) {
            return;
        }
        try notification.register(.http_request_intercept, self, onRequestIntercept);
        try notification.register(.http_response_intercept, self, onResponseIntercept);
        if (self.handle_auth) {
            try notification.register(.http_request_auth_required, self, onAuthRequired);
        }
    }

    pub fn contextClosing(self: *BrowserFetch, notification: *Notification) void {
        const client = &self.cdp().browser.http_client;
        while (self.intercept_state.waiting.pop()) |entry| {
            const transfer = pausedTransfer(client, entry.value) orelse continue;
            transfer.abortParked(error.ClientDisconnect);
        }
        notification.unregisterAll(self);
    }

    // `session_id` null: the connection's own session.
    pub fn disableForSession(self: *BrowserFetch, session_id: ?[]const u8) void {
        if (!self.enabled) {
            return;
        }
        const same = if (self.session_id) |active| (if (session_id) |sid| std.mem.eql(u8, active, sid) else false) else session_id == null;
        if (same) {
            self.disable();
            releaseIntercepts(self.cdp(), null);
        }
    }

    fn disable(self: *BrowserFetch) void {
        if (self.cdp().browser_context) |*bc| {
            bc.notification.unregister(.http_request_intercept, self);
            bc.notification.unregister(.http_response_intercept, self);
            bc.notification.unregister(.http_request_auth_required, self);
        }
        self.intercept_state.clearPatterns();
        self.enabled = false;
        self.session_id = null;
        self.handle_auth = false;
    }

    fn onRequestIntercept(ctx: *anyopaque, intercept: *const Notification.RequestIntercept) !void {
        const self: *BrowserFetch = @ptrCast(@alignCast(ctx));
        const c = self.cdp();
        const layer = Layer.ofBrowser(c) orelse return;
        const transfer = intercept.transfer;
        if (!layer.pausesRequest(transfer)) {
            return;
        }
        // The target's own Fetch pauses it first, and hands it on.
        if (ownerLayer(c, transfer)) |inner| {
            if (inner.pausesRequest(transfer)) {
                return;
            }
        }
        const bc = &c.browser_context.?;
        const arena = bc.acquireNotificationArena();
        defer bc.releaseNotificationArena();
        try pauseRequest(arena, c, layer, transfer);
        intercept.wait_for_interception.* = true;
    }

    fn onResponseIntercept(ctx: *anyopaque, intercept: *const Notification.ResponseIntercept) !void {
        const self: *BrowserFetch = @ptrCast(@alignCast(ctx));
        const c = self.cdp();
        const layer = Layer.ofBrowser(c) orelse return;
        if (!layer.pausesResponse(intercept.transfer)) {
            return;
        }
        const bc = &c.browser_context.?;
        const arena = bc.acquireNotificationArena();
        defer bc.releaseNotificationArena();
        try pauseResponse(arena, c, layer, intercept.transfer);
        intercept.wait_for_interception.* = true;
    }

    // Answered by one layer: the target's when it handles auth, else this one.
    fn onAuthRequired(ctx: *anyopaque, intercept: *const Notification.RequestAuthRequired) !void {
        const self: *BrowserFetch = @ptrCast(@alignCast(ctx));
        const c = self.cdp();
        const layer = Layer.ofBrowser(c) orelse return;
        const transfer = intercept.transfer;
        if (!layer.pausesRequest(transfer)) {
            return;
        }
        if (ownerLayer(c, transfer)) |inner| {
            if (inner.target.?.fetch_handle_auth and inner.pausesRequest(transfer)) {
                return;
            }
        }
        const bc = &c.browser_context.?;
        const arena = bc.acquireNotificationArena();
        defer bc.releaseNotificationArena();
        try pauseAuth(arena, c, layer, transfer);
        intercept.wait_for_interception.* = true;
    }
};

// A Fetch.enable a request can pause on, and the session its events go to.
const Layer = struct {
    // null for the connection's own (the browser layer's only)
    session_id: ?[]const u8,
    state: *InterceptState,
    // null for the browser session's
    target: ?*CDP.Target,

    fn ofTarget(target: *CDP.Target) ?Layer {
        return .{
            .session_id = target.fetch_session_id orelse return null,
            .state = &target.intercept_state,
            .target = target,
        };
    }

    fn ofBrowser(cdp: *CDP) ?Layer {
        if (!cdp.browser_fetch.enabled) {
            return null;
        }
        return .{
            .session_id = cdp.browser_fetch.session_id,
            .state = &cdp.browser_fetch.intercept_state,
            .target = null,
        };
    }

    fn pausesRequest(self: Layer, transfer: *const HttpClient.Transfer) bool {
        return self.state.matches(.Request, transfer.req.url, transfer.req.resource_type);
    }

    fn pausesResponse(self: Layer, transfer: *const HttpClient.Transfer) bool {
        // continueRequest's interceptResponse overrides the patterns for this
        // hop. Only a page session sets it (see continueRequest).
        if (self.target != null) {
            if (transfer._intercept_response) |pause| {
                return pause;
            }
        }
        return self.state.matches(.Response, transfer.req.url, transfer.req.resource_type);
    }

    fn postDataLimit(self: Layer) usize {
        const target = self.target orelse return (network.BufferLimits{}).post_data;
        return target.network_limits.post_data;
    }
};

// The Fetch layer of the target the transfer belongs to, if it enabled one.
fn ownerLayer(cdp: *CDP, transfer: *const HttpClient.Transfer) ?Layer {
    const bc = &(cdp.browser_context orelse return null);
    for (bc.targets.items) |target| {
        if (target.ownsTransfer(transfer)) {
            return Layer.ofTarget(target);
        }
    }
    return null;
}

// The layer `from` is done with a paused request: the browser session's
// pauses it next, else it goes out.
fn passRequest(arena: Allocator, cdp: *CDP, from: ?*CDP.Target, transfer: *HttpClient.Transfer) !void {
    if (from != null) {
        if (Layer.ofBrowser(cdp)) |outer| {
            if (outer.pausesRequest(transfer)) {
                return pauseRequest(arena, cdp, outer, transfer);
            }
        }
    }
    return cdp.browser.http_client.continueIntercepted(transfer);
}

// The layer `from` is done with a paused response: the target's pauses it
// next, else it's delivered.
fn passResponse(arena: Allocator, cdp: *CDP, from: ?*CDP.Target, transfer: *HttpClient.Transfer) !void {
    if (from == null) {
        if (ownerLayer(cdp, transfer)) |inner| {
            if (inner.pausesResponse(transfer)) {
                return pauseResponse(arena, cdp, inner, transfer);
            }
        }
    }
    return cdp.browser.http_client.continueInterceptedResponse(transfer);
}

pub fn requestIntercept(arena: Allocator, target: *CDP.Target, intercept: *const Notification.RequestIntercept) !void {
    // The session that enabled Fetch owns its interception events.
    const layer = Layer.ofTarget(target) orelse return;
    if (!layer.pausesRequest(intercept.transfer)) {
        // Leaves wait_for_interception false: the request proceeds untouched.
        return;
    }
    try pauseRequest(arena, target.cdp, layer, intercept.transfer);
    intercept.wait_for_interception.* = true;
}

// We keep it around to wait for modifications to the request.
// TODO: What to do when receiving replies for a previous frame's requests?
fn pauseRequest(arena: Allocator, cdp: *CDP, layer: Layer, transfer: *HttpClient.Transfer) !void {
    const intercept_id = try layer.state.put(transfer.id);
    errdefer _ = layer.state.remove(intercept_id);

    try cdp.sendEvent("Fetch.requestPaused", .{
        .requestId = &id.toInterceptId(intercept_id),
        .frameId = &id.toFrameId(transfer.req.frame_id),
        .request = network.RequestWriter.init(arena, transfer, layer.postDataLimit()),
        .resourceType = fetchResourceType(transfer.req.resource_type),
        .networkId = &id.toRequestId(transfer), // matches the Network REQ-ID
    }, .{ .session_id = layer.session_id });

    log.debug(.cdp, "request intercept", .{
        .state = "paused",
        .id = transfer.id,
        .url = transfer.req.url,
        .browser = layer.target == null,
    });
    // Await either continueRequest, failRequest or fulfillRequest
}

pub fn responseIntercept(arena: Allocator, target: *CDP.Target, intercept: *const Notification.ResponseIntercept) !void {
    const layer = Layer.ofTarget(target) orelse return;
    const transfer = intercept.transfer;
    if (!layer.pausesResponse(transfer)) {
        // Leaves wait_for_interception false: the response is delivered untouched.
        return;
    }
    // The browser session's Fetch pauses it first, and hands it on.
    if (Layer.ofBrowser(target.cdp)) |outer| {
        if (outer.pausesResponse(transfer)) {
            return;
        }
    }
    try pauseResponse(arena, target.cdp, layer, transfer);
    intercept.wait_for_interception.* = true;
}

fn pauseResponse(arena: Allocator, cdp: *CDP, layer: Layer, transfer: *HttpClient.Transfer) !void {
    const intercept_id = try layer.state.put(transfer.id);
    errdefer _ = layer.state.remove(intercept_id);

    // The stage is told by the fields present: a network failure carries
    // responseErrorReason, a response (final or redirect) its status and headers.
    switch (transfer._response_pause) {
        .failed => |failure| try cdp.sendEvent("Fetch.requestPaused", .{
            .requestId = &id.toInterceptId(intercept_id),
            .frameId = &id.toFrameId(transfer.req.frame_id),
            .request = network.RequestWriter.init(arena, transfer, layer.postDataLimit()),
            .resourceType = fetchResourceType(transfer.req.resource_type),
            .responseErrorReason = cdpErrorReason(failure.err),
            .networkId = &id.toRequestId(transfer), // matches the Network REQ-ID
        }, .{ .session_id = layer.session_id }),
        .final, .cached, .redirect => {
            const head = transfer.res.header orelse return error.MissingResponseHead;
            try cdp.sendEvent("Fetch.requestPaused", .{
                .requestId = &id.toInterceptId(intercept_id),
                .frameId = &id.toFrameId(transfer.req.frame_id),
                .request = network.RequestWriter.init(arena, transfer, layer.postDataLimit()),
                .resourceType = fetchResourceType(transfer.req.resource_type),
                .responseStatusCode = head.status,
                .responseStatusText = SafeString.wrap(transfer.statusText() orelse ""),
                .responseHeaders = HeaderEntriesWriter{ .headers = transfer.responseHeaders() },
                .networkId = &id.toRequestId(transfer), // matches the Network REQ-ID
            }, .{ .session_id = layer.session_id });
        },
    }

    log.debug(.cdp, "response intercept", .{
        .state = "paused",
        .id = transfer.id,
        .url = transfer.req.url,
        .pause = std.meta.activeTag(transfer._response_pause),
        .browser = layer.target == null,
    });
    // Await continueResponse, continueRequest, fulfillRequest or failRequest
}

// A Fetch.HeaderEntry array. Names and values are the server's octets, which
// need not be UTF-8: SafeString keeps them strings.
const HeaderEntriesWriter = struct {
    headers: []const http.Header,

    pub fn jsonStringify(self: *const HeaderEntriesWriter, jws: anytype) !void {
        try jws.beginArray();
        for (self.headers) |hdr| {
            try jws.beginObject();
            try jws.objectField("name");
            try jws.write(SafeString.wrap(hdr.name));
            try jws.objectField("value");
            try jws.write(SafeString.wrap(hdr.value));
            try jws.endObject();
        }
        try jws.endArray();
    }
};

// The transfer a response-stage intercept id holds, left in the intercept
// state. Null when the id is unknown, the transfer is gone, or the pause is
// not at the response stage.
fn pausedResponse(cdp: *CDP, intercept_state: *const InterceptState, request_id: []const u8) !?*HttpClient.Transfer {
    const intercept_id = try idFromRequestId(request_id);
    const transfer_id = intercept_state.get(intercept_id) orelse return null;
    const transfer = cdp.browser.http_client.findTransfer(transfer_id) orelse return null;
    if (transfer.state != .parked or transfer.state.parked != .intercept_response) {
        return null;
    }
    return transfer;
}

// The transfer behind an interception pause, or null once it's no longer paused.
fn pausedTransfer(client: *HttpClient, transfer_id: u32) ?*HttpClient.Transfer {
    const transfer = client.findTransfer(transfer_id) orelse return null;
    if (transfer.state != .parked) {
        // the transfer can be aborted and still findable.
        return null;
    }
    return switch (transfer.state.parked) {
        .intercept_request, .intercept_auth, .intercept_response => transfer,
        .cors, .robots => {
            if (comptime lp.IS_DEBUG) {
                // should not be reachable: every resume removes the id first,
                // and these gates come after interception
                unreachable;
            }
            // safer fallback in release
            return null;
        },
    };
}

// The session that enabled Fetch (`owner`'s, null for the browser session's)
// detached or disabled it. Like Chrome, each request it paused goes on as if
// that layer had never intercepted it: the other layer can still pause it.
// This one's Fetch is already off, so none of them pauses here again.
pub fn releaseIntercepts(cdp: *CDP, owner: ?*CDP.Target) void {
    const state = interceptState(cdp, owner);
    const bc = &(cdp.browser_context orelse {
        // no context, no transfers left to release
        state.waiting.clearRetainingCapacity();
        return;
    });
    const arena = bc.acquireNotificationArena();
    defer bc.releaseNotificationArena();

    const client = &cdp.browser.http_client;
    while (state.waiting.pop()) |entry| {
        const transfer = pausedTransfer(client, entry.value) orelse continue;
        const released = switch (transfer.state.parked) {
            .intercept_request => passRequest(arena, cdp, owner, transfer),
            .intercept_response => passResponse(arena, cdp, owner, transfer),
            .intercept_auth => client.cancelAuthChallenge(transfer),
            .cors, .robots => unreachable,
        };
        released catch |err| log.err(.cdp, "release intercept", .{ .id = entry.value, .err = err });
    }
}

fn continueResponse(cmd: *CDP.Command) !void {
    const owner = try commandOwner(cmd);
    const intercept_state = interceptState(cmd.cdp, owner);
    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
        responseCode: ?u16 = null,
        responsePhrase: ?[]const u8 = null,
        responseHeaders: ?[]const http.Header = null,
        binaryResponseHeaders: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    if (params.responseCode != null or params.responsePhrase != null or params.responseHeaders != null or params.binaryResponseHeaders != null) {
        log.debug(.not_implemented, "Fetch.continueResponse", .{ .params = "response overrides" });
        return error.NotImplemented;
    }

    const transfer = (try pausedResponse(cmd.cdp, intercept_state, params.requestId)) orelse {
        return cmd.sendError(-32000, "Invalid InterceptionId.", .{});
    };
    _ = intercept_state.remove(try idFromRequestId(params.requestId));

    log.debug(.cdp, "response intercept", .{
        .state = "continue",
        .id = transfer.id,
        .url = transfer.req.url,
    });

    try passResponse(cmd.arena, cmd.cdp, owner, transfer);
    return cmd.sendResult(null, .{});
}

fn getResponseBody(cmd: *CDP.Command) !void {
    const intercept_state = interceptState(cmd.cdp, try commandOwner(cmd));
    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
    })) orelse return error.InvalidParams;

    const no_body = "Can only get response body on requests captured after headers received.";
    const transfer = (try pausedResponse(cmd.cdp, intercept_state, params.requestId)) orelse {
        return cmd.sendError(-32000, no_body, .{});
    };
    const body = switch (transfer._response_pause) {
        .final, .cached => transfer.res.buffer.items(),
        .redirect, .failed => return cmd.sendError(-32000, no_body, .{}),
    };
    // Like Chrome, always base64, whatever the body is.
    return cmd.sendResult(.{
        .body = network.Base64Body{ .data = body },
        .base64Encoded = true,
    }, .{ .size_hint = std.base64.standard.Encoder.calcSize(body.len) });
}

fn continueRequest(cmd: *CDP.Command) !void {
    const owner = try commandOwner(cmd);
    const intercept_state = interceptState(cmd.cdp, owner);
    const params = (try cmd.params(struct {
        requestId: []const u8, // INT-{d}"
        url: ?[]const u8 = null,
        method: ?[]const u8 = null,
        postData: ?[]const u8 = null,
        headers: ?[]const http.Header = null,
        interceptResponse: ?bool = null,
    })) orelse return error.InvalidParams;

    if (owner == null and params.interceptResponse != null) {
        // A transfer has one interceptResponse override, the page session's.
        log.debug(.not_implemented, "Fetch.continueRequest", .{ .param = "interceptResponse on a browser session" });
        return error.NotImplemented;
    }

    if (try pausedResponse(cmd.cdp, intercept_state, params.requestId)) |transfer| {
        // The request has already been sent: like Chrome, its overrides are
        // ignored, except that a url on a redirect replaces its Location.
        if (params.url) |url| switch (transfer._response_pause) {
            .redirect => transfer._response_pause = .{ .redirect = try transfer.arena.dupe(u8, url) },
            else => {},
        };
        _ = intercept_state.remove(try idFromRequestId(params.requestId));
        try passResponse(cmd.arena, cmd.cdp, owner, transfer);
        return cmd.sendResult(null, .{});
    }

    const client = &cmd.cdp.browser.http_client;
    const intercept_id = try idFromRequestId(params.requestId);

    const transfer_id = intercept_state.remove(intercept_id) orelse return error.RequestNotFound;
    // Transfer may have been destroyed out-of-band between pause and now
    // (e.g. frame shutdown). Treat as a no-op rather than an error — the CDP
    // client's view of "this request still exists" is just stale.
    const transfer = pausedTransfer(client, transfer_id) orelse {
        log.debug(.cdp, "intercept lookup miss", .{ .id = transfer_id, .op = "continue" });
        return cmd.sendResult(null, .{});
    };

    log.debug(.cdp, "request intercept", .{
        .state = "continue",
        .id = transfer.id,
        .url = transfer.req.url,
        .new_url = params.url,
    });

    const arena = transfer.arena;
    const request = &transfer.req;
    // Update the request with the new parameters
    if (params.url) |url| {
        request.url = try arena.dupeSentinel(u8, url, 0);
    }
    if (params.method) |method| {
        request.method = std.meta.stringToEnum(http.Method, method) orelse return error.InvalidParams;
    }

    if (params.headers) |headers| {
        try transfer.replaceRequestHeaders(headers);
    }

    if (params.postData) |b| {
        const decoder = std.base64.standard.Decoder;
        const body = try arena.alloc(u8, try decoder.calcSizeForSlice(b));
        try decoder.decode(body, b);
        request.body = body;
    }

    if (params.interceptResponse) |intercept_response| {
        transfer._intercept_response = intercept_response;
    }

    try passRequest(cmd.arena, cmd.cdp, owner, transfer);
    return cmd.sendResult(null, .{});
}

// https://chromedevtools.github.io/devtools-protocol/tot/Fetch/#type-AuthChallengeResponse
const AuthChallengeResponse = enum {
    Default,
    CancelAuth,
    ProvideCredentials,
};

fn continueWithAuth(cmd: *CDP.Command) !void {
    const intercept_state = interceptState(cmd.cdp, try commandOwner(cmd));
    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
        authChallengeResponse: struct {
            response: AuthChallengeResponse,
            username: []const u8 = "",
            password: []const u8 = "",
        },
    })) orelse return error.InvalidParams;

    const client = &cmd.cdp.browser.http_client;
    const intercept_id = try idFromRequestId(params.requestId);

    const transfer_id = intercept_state.get(intercept_id) orelse return error.RequestNotFound;
    const transfer = client.findTransfer(transfer_id) orelse {
        _ = intercept_state.remove(intercept_id);
        log.debug(.cdp, "intercept lookup miss", .{ .id = transfer_id, .op = "auth" });
        return cmd.sendResult(null, .{});
    };
    // Only an authRequired pause can be answered with continueWithAuth: a
    // request- or response-stage pause stays paused, as in Chrome.
    if (transfer.state != .parked or transfer.state.parked != .intercept_auth) {
        return cmd.sendError(-32000, "Invalid InterceptionId.", .{});
    }
    _ = intercept_state.remove(intercept_id);

    log.debug(.cdp, "request intercept", .{
        .state = "continue with auth",
        .id = transfer.id,
        .response = params.authChallengeResponse.response,
    });

    // Like Chrome, Default and CancelAuth give up on the challenge and let
    // the page see the 401/407 that raised it.
    const response = params.authChallengeResponse;
    const credentials: ?http.AuthCredentials = if (response.response == .ProvideCredentials)
        .{ .username = response.username, .password = response.password }
    else
        null;
    try client.answerAuthChallenge(transfer, credentials);
    return cmd.sendResult(null, .{});
}

fn fulfillRequest(cmd: *CDP.Command) !void {
    const intercept_state = interceptState(cmd.cdp, try commandOwner(cmd));

    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
        responseCode: u16,
        responseHeaders: ?[]const http.Header = null,
        binaryResponseHeaders: ?[]const u8 = null,
        body: ?[]const u8 = null,
        responsePhrase: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    if (params.binaryResponseHeaders != null) {
        log.debug(.not_implemented, "Fetch.fulfillRequest", .{ .param = "binaryResponseHeaders" });
        return error.NotImplemented;
    }

    const client = &cmd.cdp.browser.http_client;
    const intercept_id = try idFromRequestId(params.requestId);

    const transfer_id = intercept_state.remove(intercept_id) orelse return error.RequestNotFound;
    const transfer = pausedTransfer(client, transfer_id) orelse {
        log.debug(.cdp, "intercept lookup miss", .{ .id = transfer_id, .op = "fulfill" });
        return cmd.sendResult(null, .{});
    };

    log.debug(.cdp, "request intercept", .{
        .state = "fulfilled",
        .id = transfer.id,
        .url = transfer.req.url,
        .status = params.responseCode,
        .body = params.body != null,
    });

    var body: ?[]const u8 = null;
    if (params.body) |b| {
        const decoder = std.base64.standard.Decoder;
        const buf = try transfer.arena.alloc(u8, try decoder.calcSizeForSlice(b));
        try decoder.decode(buf, b);
        body = buf;
    }

    try client.fulfillIntercepted(transfer, params.responseCode, params.responseHeaders orelse &.{}, body);
    return cmd.sendResult(null, .{});
}

fn failRequest(cmd: *CDP.Command) !void {
    const intercept_state = interceptState(cmd.cdp, try commandOwner(cmd));
    const params = (try cmd.params(struct {
        requestId: []const u8, // "INT-{d}"
        errorReason: network.ErrorReason,
    })) orelse return error.InvalidParams;

    const client = &cmd.cdp.browser.http_client;
    const intercept_id = try idFromRequestId(params.requestId);

    const transfer_id = intercept_state.remove(intercept_id) orelse return error.RequestNotFound;
    const transfer = pausedTransfer(client, transfer_id) orelse {
        log.debug(.cdp, "intercept lookup miss", .{ .id = transfer_id, .op = "fail" });
        return cmd.sendResult(null, .{});
    };

    defer transfer.abortParked(params.errorReason.toError());

    log.info(.cdp, "request intercept", .{
        .state = "fail",
        .id = transfer.id,
        .url = transfer.req.url,
        .reason = params.errorReason,
    });
    return cmd.sendResult(null, .{});
}

pub fn requestAuthRequired(arena: Allocator, target: *CDP.Target, intercept: *const Notification.RequestAuthRequired) !void {
    const layer = Layer.ofTarget(target) orelse return;
    // Auth challenges are only surfaced for requests the patterns select.
    if (!layer.pausesRequest(intercept.transfer)) {
        return;
    }
    try pauseAuth(arena, target.cdp, layer, intercept.transfer);
    intercept.wait_for_interception.* = true;
}

// We keep it around to wait for modifications to the request.
// NOTE: we assume whomever created the request created it with a lifetime of the Page.
// TODO: What to do when receiving replies for a previous frame's requests?
fn pauseAuth(arena: Allocator, cdp: *CDP, layer: Layer, transfer: *HttpClient.Transfer) !void {
    const challenge = transfer._auth_challenge orelse return error.NullAuthChallenge;
    const intercept_id = try layer.state.put(transfer.id);
    errdefer _ = layer.state.remove(intercept_id);
    const request = &transfer.req;

    try cdp.sendEvent("Fetch.authRequired", .{
        .requestId = &id.toInterceptId(intercept_id),
        .frameId = &id.toFrameId(request.frame_id),
        .request = network.RequestWriter.init(arena, transfer, layer.postDataLimit()),
        .resourceType = fetchResourceType(request.resource_type),
        .authChallenge = .{
            .origin = "", // TODO get origin, could be the proxy address for example.
            .source = if (challenge.source) |s| (if (s == .server) "Server" else "Proxy") else "",
            .scheme = if (challenge.scheme) |s| (if (s == .digest) "digest" else "basic") else "",
            .realm = challenge.realm orelse "",
        },
        .networkId = &id.toRequestId(transfer),
    }, .{ .session_id = layer.session_id });

    log.debug(.cdp, "request auth required", .{
        .state = "paused",
        .id = transfer.id,
        .url = transfer.req.url,
        .browser = layer.target == null,
    });
    // Await continueWithAuth
}

// The CDP Network.ErrorReason for a network failure paused at the response
// stage. Failed is CDP's own generic reason, for failures it has no narrower
// value for (TLS, protocol and size errors among them).
fn cdpErrorReason(err: anyerror) network.ErrorReason {
    return switch (err) {
        error.OperationTimedout => .TimedOut,
        error.CouldntResolveHost, error.CouldntResolveProxy => .NameNotResolved,
        error.CouldntConnect => .ConnectionFailed,
        error.GotNothing => .ConnectionClosed,
        error.SendError, error.RecvError => .ConnectionReset,
        else => .Failed,
    };
}

fn fetchResourceType(resource_type: HttpClient.Request.ResourceType) []const u8 {
    return @tagName(InterceptState.cdpResourceType(resource_type));
}

// Get u32 from requestId which is formatted as: "INT-{d}"
fn idFromRequestId(request_id: []const u8) !u32 {
    if (!std.mem.startsWith(u8, request_id, "INT-")) {
        return error.InvalidParams;
    }
    return std.fmt.parseInt(u32, request_id[4..], 10) catch return error.InvalidParams;
}

// Stored in a Target, and in CDP for a browser session. Holds the `Fetch.enable` patterns and maps intercept ids to
// *transfer ids* (not *Transfer pointers) of paused transfers waiting for CDP
// continueRequest/fulfillRequest/failRequest/continueWithAuth. Anyone resolving
// an entry must look the transfer up via `Client.findTransfer(id)` — if the
// transfer has been destroyed out-of-band (e.g. frame shutdown), the lookup
// returns null.
pub const InterceptState = struct {
    allocator: Allocator,
    next_id: u32 = 1,
    waiting: std.AutoArrayHashMapUnmanaged(u32, u32),
    patterns: []const Pattern = &.{},

    const Pattern = struct {
        url: []const u8,
        resource_type: ?ResourceType,
        stage: RequestStage,
    };

    pub fn init(allocator: Allocator) !InterceptState {
        return .{
            .waiting = .empty,
            .allocator = allocator,
        };
    }

    pub fn put(self: *InterceptState, transfer_id: u32) !u32 {
        const intercept_id = self.next_id;
        try self.waiting.put(self.allocator, intercept_id, transfer_id);
        self.next_id +%= 1;
        return intercept_id;
    }

    // The transfer id an intercept id holds, leaving the entry in place.
    pub fn get(self: *const InterceptState, intercept_id: u32) ?u32 {
        return self.waiting.get(intercept_id);
    }

    // Returns the transfer id if the intercept id was present and removed.
    pub fn remove(self: *InterceptState, intercept_id: u32) ?u32 {
        const entry = self.waiting.fetchSwapRemove(intercept_id) orelse return null;
        return entry.value;
    }

    pub fn deinit(self: *InterceptState) void {
        self.clearPatterns();
        self.waiting.deinit(self.allocator);
    }

    pub fn pendingIntercepts(self: *const InterceptState) []u32 {
        return self.waiting.values();
    }

    pub fn setPatterns(self: *InterceptState, patterns: ?[]const RequestPattern) !void {
        self.clearPatterns();

        const source: []const RequestPattern = patterns orelse &.{.{}};

        const owned = try self.allocator.alloc(Pattern, source.len);
        var initialized: usize = 0;
        errdefer {
            for (owned[0..initialized]) |pattern| {
                self.allocator.free(pattern.url);
            }
            self.allocator.free(owned);
        }
        for (source) |pattern| {
            owned[initialized] = .{
                .url = try self.allocator.dupe(u8, pattern.urlPattern),
                .resource_type = pattern.resourceType,
                .stage = pattern.requestStage,
            };
            initialized += 1;
        }
        self.patterns = owned;
    }

    pub fn clearPatterns(self: *InterceptState) void {
        for (self.patterns) |pattern| {
            self.allocator.free(pattern.url);
        }
        self.allocator.free(self.patterns);
        self.patterns = &.{};
    }

    pub fn matches(self: *const InterceptState, stage: RequestStage, url: []const u8, resource_type: HttpClient.Request.ResourceType) bool {
        for (self.patterns) |pattern| {
            if (pattern.stage != stage) {
                continue;
            }
            if (pattern.resource_type) |rt| {
                const wanted: ResourceType = switch (rt) {
                    .Fetch, .EventSource => .XHR,
                    else => rt,
                };
                if (wanted != cdpResourceType(resource_type)) {
                    continue;
                }
            }
            if (wildcardMatch(pattern.url, url)) {
                return true;
            }
        }
        return false;
    }

    // Unlike the Network domain, Chrome's Fetch domain doesn't tell XHR,
    // fetch() and EventSource apart (they are all Blink's kXhr): they pause as
    // XHR, and a pattern for any one of the three matches all of them.
    fn cdpResourceType(resource_type: HttpClient.Request.ResourceType) ResourceType {
        return switch (resource_type) {
            .document => .Document,
            .xhr, .fetch, .eventsource => .XHR,
            .script, .worker => .Script,
            .stylesheet => .Stylesheet,
            .image => .Image,
            .audio, .video => .Media,
            .text_track => .TextTrack,
            .beacon => .Ping,
            .download => .Other,
        };
    }

    // RequestPattern.urlPattern semantics: '*' matches zero or more characters,
    // '?' exactly one, '\' escapes the next character.
    // https://research.swtch.com/glob
    fn wildcardMatch(pattern: []const u8, value: []const u8) bool {
        var value_index: usize = 0;
        var pattern_index: usize = 0;
        // Position just past the most recent '*', and the value position it was
        // matched against; on a mismatch we retry from there with the star
        // consuming one more character.
        var star_index: ?usize = null;
        var star_value_index: usize = 0;

        while (value_index < value.len) {
            if (pattern_index < pattern.len) {
                switch (pattern[pattern_index]) {
                    '*' => {
                        pattern_index += 1;
                        star_index = pattern_index;
                        star_value_index = value_index;
                        continue;
                    },
                    '?' => {
                        pattern_index += 1;
                        value_index += 1;
                        continue;
                    },
                    else => |c| {
                        var literal = c;
                        var advance: usize = 1;
                        if (c == '\\' and pattern_index + 1 < pattern.len) {
                            literal = pattern[pattern_index + 1];
                            advance = 2;
                        }
                        if (literal == value[value_index]) {
                            pattern_index += advance;
                            value_index += 1;
                            continue;
                        }
                    },
                }
            }

            const star = star_index orelse return false;
            pattern_index = star;
            star_value_index += 1;
            value_index = star_value_index;
        }

        while (pattern_index < pattern.len and pattern[pattern_index] == '*') {
            pattern_index += 1;
        }
        return pattern_index == pattern.len;
    }
};

const js = @import("../../../browser/js/js.zig");
const repeat = @import("../../../string.zig").repeat;
// Response-stage tests drive real requests against the test server and read
// the outcome through the request's own callbacks.
// The params of the Fetch.requestPaused event carrying `request_id`.
fn sentPausedParams(ctx: anytype, request_id: []const u8) !std.json.ObjectMap {
    for (ctx.received.items) |message| {
        const method = message.object.get("method") orelse continue;
        if (!std.mem.eql(u8, method.string, "Fetch.requestPaused")) continue;
        const params = message.object.get("params").?.object;
        if (std.mem.eql(u8, params.get("requestId").?.string, request_id)) return params;
    }
    return error.PausedEventNotSent;
}

// A Fetch command with no session is the browser's: a page's goes through its
// session, here the first target's.
fn pageSessionId(ctx: anytype) []const u8 {
    return ctx.cdp().browser_context.?.targets.items[0].session_id.?;
}

fn enableResponseStage(ctx: anytype) !void {
    try ctx.processMessage(.{
        .id = 1,
        .method = "Fetch.enable",
        .sessionId = pageSessionId(ctx),
        .params = .{ .patterns = .{.{ .urlPattern = "*", .requestStage = "Response" }} },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
}

// Like Chrome: once the session that enabled Fetch detaches or disables it, a
// request paused at either stage goes on as if it had never been intercepted.
fn enableAuthHandling(ctx: anytype) !void {
    try ctx.processMessage(.{
        .id = 1,
        .method = "Fetch.enable",
        .sessionId = pageSessionId(ctx),
        .params = .{ .patterns = .{.{ .urlPattern = "*" }}, .handleAuthRequests = true },
    });
    try ctx.expectSentResult(null, .{ .id = 1 });
}

fn sentEventCount(ctx: anytype, method: []const u8) usize {
    var count: usize = 0;
    for (ctx.received.items) |message| {
        const m = message.object.get("method") orelse continue;
        if (std.mem.eql(u8, m.string, method)) count += 1;
    }
    return count;
}

// Answers the challenge on `url` with u:p and expects the redirect target to
// see `expected` as its Authorization header.
// Page.stopLoading cancels a paused request, and the XHR's onabort runs a sync
// XHR. That nested wait dispatches the Fetch command the client had already
// sent for the request: the transfer is still findable, but it's being
// aborted, not paused. The command must not resume or fail it again.
// Attaches a browser session (BSID-1) and enables Fetch on it for `stage`.
fn enableBrowserFetch(ctx: anytype, comptime stage: []const u8) !void {
    return enableBrowserFetchWith(ctx, stage, false);
}

fn enableBrowserFetchWith(ctx: anytype, comptime stage: []const u8, handle_auth: bool) !void {
    try ctx.processMessage(.{ .id = 50, .method = "Target.attachToBrowserTarget" });
    try ctx.expectSentResult(.{ .sessionId = "BSID-1" }, .{ .id = 50 });
    try ctx.processMessage(.{
        .id = 51,
        .method = "Fetch.enable",
        .sessionId = "BSID-1",
        .params = .{ .patterns = .{.{ .urlPattern = "*", .requestStage = stage }}, .handleAuthRequests = handle_auth },
    });
    try ctx.expectSentResult(null, .{ .id = 51, .session_id = "BSID-1" });
}

fn enablePageFetch(ctx: anytype, comptime stage: []const u8) !void {
    try ctx.processMessage(.{
        .id = 52,
        .method = "Fetch.enable",
        .sessionId = pageSessionId(ctx),
        .params = .{ .patterns = .{.{ .urlPattern = "*", .requestStage = stage }} },
    });
    try ctx.expectSentResult(null, .{ .id = 52 });
}

// As in Chrome, a request pauses on its page session, then, as the page
// session changed it, on the browser session.
// The other way around for a response: the browser session first.
// Detaching the browser session releases its pause to the next layer: here
// the page session, which pauses the response in turn.
// #5209: a popup is a target of its own, which its opener's Fetch doesn't
// cover. The browser session's does, from the popup's first request.
// No page teardown reaches an ownerless transfer: the context's own does.
// One layer answers a challenge: the page session when it handles auth.
// The requestPaused events sent, in order, one "<sessionId or ROOT> <url>" a line.
fn pausedEvents(ctx: anytype, arena: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (ctx.received.items) |message| {
        const m = message.object.get("method") orelse continue;
        if (!std.mem.eql(u8, m.string, "Fetch.requestPaused")) continue;
        const session = if (message.object.get("sessionId")) |sid| sid.string else "ROOT";
        const url = message.object.get("params").?.object.get("request").?.object.get("url").?.string;
        try out.print(arena, "{s} {s}\n", .{ session, url });
    }
    return out.items;
}

// As in Chrome, the connection is itself a browser session: a Fetch.enable
// with no session covers every target, the popup's first request included,
// and its events carry no session.
// With Fetch on both the connection and the page session, the page's request
// pauses on the page session, then on the connection's.
