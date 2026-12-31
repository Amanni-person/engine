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
const SafeString = @import("../SafeString.zig");
const Base64Writer = @import("../../../Base64Writer.zig");
const net_error = @import("../../net_error.zig");

const Config = @import("../../../Config.zig");
const URL = @import("../../../browser/URL.zig");
const Mime = @import("../../../browser/Mime.zig");
const html5ever = @import("../../../browser/parser/html5ever.zig");
const Notification = @import("../../../Notification.zig");

const HttpClient = @import("../../../network/HttpClient.zig");
const Cache = @import("../../../network/cache/Cache.zig");
const Transfer = @import("../../../network/HttpClient.zig").Transfer;

const CdpStorage = @import("storage.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;
pub const max_post_data_size = 64 * 1024;

// Network.enable's buffer parameters.
pub const BufferLimits = struct {
    // total bytes that we'll capture before evicting older entries
    total: usize = 200 * 1000 * 1000,
    // max bytes-per-capture that we'll retain
    resource: usize = 20 * 1000 * 1000,
    post_data: usize = max_post_data_size,
};

// Why Fetch.failRequest fails an intercepted request.
pub const ErrorReason = enum {
    Failed,
    Aborted,
    TimedOut,
    AccessDenied,
    ConnectionClosed,
    ConnectionReset,
    ConnectionRefused,
    ConnectionAborted,
    ConnectionFailed,
    NameNotResolved,
    InternetDisconnected,
    AddressUnreachable,
    BlockedByClient,
    BlockedByResponse,

    const Failure = error{
        Failed,
        AccessDenied,
        ConnectionClosed,
        ConnectionReset,
        ConnectionRefused,
        ConnectionAborted,
        ConnectionFailed,
        NameNotResolved,
        InternetDisconnected,
        AddressUnreachable,
        BlockedByClient,
        BlockedByResponse,
    };

    pub fn toError(self: ErrorReason) anyerror {
        return switch (self) {
            .Aborted => error.TransferCanceled, // Like Chrome, Only abort cancels
            .TimedOut => error.OperationTimedout,
            inline else => |reason| @field(Failure, @tagName(reason)),
        };
    }
};

// Chrome's net error for an ErrorReason's error or an unsafe port, else the
// error's name.
pub fn errorText(err: anyerror) []const u8 {
    if (err == error.UnsafePort) {
        // Not a Fetch.failRequest reason, so not in ErrorReason.
        return net_error.netError(err);
    }
    inline for (comptime std.enums.values(ErrorReason)) |reason| {
        if (err == reason.toError()) {
            return net_error.netError(err);
        }
    }
    return @errorName(err);
}

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        enable,
        disable,
        setCacheDisabled,
        setBlockedURLs,
        setExtraHTTPHeaders,
        setUserAgentOverride,
        deleteCookies,
        clearBrowserCookies,
        clearBrowserCache,
        canClearBrowserCache,
        setCookie,
        setCookies,
        getCookies,
        getAllCookies,
        getResponseBody,
        getRequestPostData,
        emulateNetworkConditions,
        setBypassServiceWorker,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .enable => return enable(cmd),
        .disable => return disable(cmd),
        .setCacheDisabled => return setCacheDisabled(cmd),
        .setBlockedURLs => return setBlockedURLs(cmd),
        .setUserAgentOverride => return @import("emulation.zig").setUserAgentOverride(cmd),
        .setExtraHTTPHeaders => return setExtraHTTPHeaders(cmd),
        .deleteCookies => return deleteCookies(cmd),
        .clearBrowserCookies => return clearBrowserCookies(cmd),
        .clearBrowserCache => return clearBrowserCache(cmd),
        .canClearBrowserCache => return canClearBrowserCache(cmd),
        .setCookie => return setCookie(cmd),
        .setCookies => return setCookies(cmd),
        .getCookies => return getCookies(cmd),
        .getAllCookies => return getAllCookies(cmd),
        .getResponseBody => return getResponseBody(cmd),
        .getRequestPostData => return getRequestPostData(cmd),
        .emulateNetworkConditions => return emulateNetworkConditions(cmd),
        // There are no service workers to bypass.
        .setBypassServiceWorker => return cmd.sendResult(null, .{}),
    }
}

fn emulateNetworkConditions(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        offline: bool,
        latency: f64,
        downloadThroughput: f64,
        uploadThroughput: f64,
    })) orelse return error.InvalidParams;

    // -1 disables a throughput limit.
    if (params.latency > 0 or params.downloadThroughput > 0 or params.uploadThroughput > 0) {
        log.debug(.not_implemented, "Network.emulateConditions", .{ .param = "throttling" });
    }

    // Offline: see Session.setOffline. The windows hear it before the result,
    // so a client that awaits the command sees the page's handlers already run.
    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    try bc.session.setOffline(params.offline);
    return cmd.sendResult(null, .{});
}

fn enable(cmd: *CDP.Command) !void {
    const Params = struct {
        maxTotalBufferSize: ?u32 = null,
        maxResourceBufferSize: ?u32 = null,
        maxPostDataSize: ?u32 = null,
    };
    const params = (try cmd.params(Params)) orelse Params{};
    const attached = cmd.attachedSession() orelse return cmd.sendResult(null, .{});

    var limits: BufferLimits = .{};
    if (params.maxTotalBufferSize) |max| {
        limits.total = max;
    }
    if (params.maxResourceBufferSize) |max| {
        limits.resource = max;
    }
    if (params.maxPostDataSize) |max| {
        // 0 is Chrome's "no limit".
        limits.post_data = if (max == 0) std.math.maxInt(usize) else max;
    }
    try attached.target.networkEnable(attached, limits);
    return cmd.sendResult(null, .{});
}

fn disable(cmd: *CDP.Command) !void {
    if (cmd.attachedSession()) |attached| {
        attached.target.networkDisable(attached);
    }
    return cmd.sendResult(null, .{});
}

fn setCacheDisabled(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        cacheDisabled: bool,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const client = &bc.cdp.browser.http_client;
    if (!bc.cdp.disable_set_cache_disabled) {
        client.disableCache(params.cacheDisabled);
    }
    return cmd.sendResult(null, .{});
}

fn setBlockedURLs(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        urlPatterns: []const HttpClient.BlockPattern,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    try bc.cdp.browser.http_client.setBlockedUrlPatterns(params.urlPatterns);
    bc.blocked_urls_changed = true;
    return cmd.sendResult(null, .{});
}

fn setExtraHTTPHeaders(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        headers: std.json.ArrayHashMap([]const u8),
    })) orelse return error.InvalidParams;

    const target = try cmd.target();

    // Copy the headers onto the target's arena
    const arena = target.arena.allocator();
    const extra_headers = &target.extra_headers;

    extra_headers.clearRetainingCapacity();
    try extra_headers.ensureTotalCapacity(arena, params.headers.map.count());
    var it = params.headers.map.iterator();
    while (it.next()) |header| {
        const key = header.key_ptr.*;
        const value = header.value_ptr.*;

        if (Mime.isHttpToken(key) == false) {
            log.debug(.cdp, "network.setExtraHTTPHeaders", .{ .param = "header", .value = key, .info = "header name must be a non-empty HTTP token" });
            continue;
        }

        if (Mime.isHttpHeaderValue(value) == false) {
            log.debug(.cdp, "network.setExtraHTTPHeaders", .{ .param = "header", .value = key, .info = "header value must be Latin-1 text without CR, LF or NUL" });
            continue;
        }

        if (std.ascii.eqlIgnoreCase(key, "user-agent")) {
            Config.validateUserAgent(value) catch |err| {
                log.debug(.cdp, "network.setExtraHTTPHeaders", .{ .param = "userAgent", .value = value, .err = err });
                try @import("log.zig").sendWarning(cmd, switch (err) {
                    error.Reserved => "User-Agent header ignored: it must not contain Mozilla.",
                    error.NonPrintable => "User-Agent header ignored: it contains non-printable characters.",
                });
                continue;
            };
        }

        extra_headers.appendAssumeCapacity(.{
            .name = try arena.dupe(u8, key),
            .value = try arena.dupe(u8, value),
        });
    }

    return cmd.sendResult(null, .{});
}

const Cookie = @import("../../../browser/webapi/storage/storage.zig").Cookie;

// Only matches the cookie on provided parameters. We do not want to use
// Cookie.appliesTo here, as a Cookie with a shorter path would match. Similar
// to deduplicating with areCookiesEqual, except domain and path are optional.
const CookieMatch = struct {
    name: []const u8,
    domain: ?[]const u8,
    path: ?[]const u8,

    fn matches(self: *const CookieMatch, cookie: *const Cookie) bool {
        if (!std.mem.eql(u8, cookie.name, self.name)) return false;

        if (self.domain) |domain_| {
            const c_no_dot = if (std.mem.startsWith(u8, cookie.domain, ".")) cookie.domain[1..] else cookie.domain;
            const d_no_dot = if (std.mem.startsWith(u8, domain_, ".")) domain_[1..] else domain_;
            if (!std.mem.eql(u8, c_no_dot, d_no_dot)) return false;
        }
        if (self.path) |path_| {
            if (!std.mem.eql(u8, cookie.path, path_)) return false;
        }
        return true;
    }
};

fn deleteCookies(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        name: []const u8,
        url: ?[:0]const u8 = null,
        domain: ?[]const u8 = null,
        path: ?[]const u8 = null,
        partitionKey: ?CdpStorage.CookiePartitionKey = null,
    })) orelse return error.InvalidParams;
    // Silently ignore partitionKey since we don't support partitioned cookies (CHIPS).
    // This allows Puppeteer's frame.setCookie() to work, which sends deleteCookies
    // with partitionKey as part of its cookie-setting workflow.
    if (params.partitionKey != null) {
        log.debug(.not_implemented, "partition key", .{ .src = "deleteCookies" });
    }

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const match: CookieMatch = .{
        .name = params.name,
        .domain = try Cookie.parseDomain(cmd.arena, params.url, params.domain),
        .path = try Cookie.parsePath(cmd.arena, params.url, params.path),
    };
    bc.session.cookie_jar.removeWhere(&match, CookieMatch.matches);
    return cmd.sendResult(null, .{});
}

fn clearBrowserCache(cmd: *CDP.Command) !void {
    // Network.clearBrowserCache takes no parameters per the CDP spec, but most
    // CDP clients (chrome-remote-interface, chromedp, custom websocket clients)
    // include an empty `"params":{}` object on every command for ergonomics.
    // Chrome accepts that and clears the jar; reject only on truly malformed JSON.
    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const network = bc.cdp.browser.http_client.network;
    try network.cache.clear();
    return cmd.sendResult(null, .{});
}

fn canClearBrowserCache(cmd: *CDP.Command) !void {
    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const network = bc.cdp.browser.http_client.network;
    return cmd.sendResult(.{ .result = network.cache.active() != null }, .{});
}

fn clearBrowserCookies(cmd: *CDP.Command) !void {
    // Network.clearBrowserCookies takes no parameters per the CDP spec, but most
    // CDP clients (chrome-remote-interface, chromedp, custom websocket clients)
    // include an empty `"params":{}` object on every command for ergonomics.
    // Chrome accepts that and clears the jar; reject only on truly malformed JSON.
    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    bc.session.cookie_jar.clearRetainingCapacity();
    return cmd.sendResult(null, .{});
}

fn setCookie(cmd: *CDP.Command) !void {
    const params = (try cmd.params(
        CdpStorage.CdpCookie,
    )) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const stored = CdpStorage.setCdpCookies(&bc.session.cookie_jar, &.{params}) catch |err| {
        return cmd.sendError(-32602, CdpStorage.refusal(err) orelse return err, .{});
    };

    try cmd.sendResult(.{ .success = stored == 1 }, .{});
}

fn setCookies(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        cookies: []const CdpStorage.CdpCookie,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    _ = CdpStorage.setCdpCookies(&bc.session.cookie_jar, params.cookies) catch |err| {
        _ = CdpStorage.refusal(err) orelse return err;
        return cmd.sendError(-32602, "Invalid cookie fields", .{});
    };

    try cmd.sendResult(null, .{});
}

const GetCookiesParam = struct {
    urls: ?[]const [:0]const u8 = null,
};
fn getCookies(cmd: *CDP.Command) !void {
    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const params = (try cmd.params(GetCookiesParam)) orelse GetCookiesParam{};

    // If not specified, use the URLs of the page and all of its subframes. TODO subframes
    const target = cmd.target() catch null;
    const frame_url = if (target) |t| if (t.mainFrame()) |frame| frame.url else null else null;
    const param_urls = params.urls orelse &[_][:0]const u8{frame_url orelse return error.InvalidParams};

    var urls = try std.ArrayList(CdpStorage.PreparedUri).initCapacity(cmd.arena, param_urls.len);
    for (param_urls) |url| {
        urls.appendAssumeCapacity(CdpStorage.PreparedUri.init(url));
    }

    var jar = &bc.session.cookie_jar;
    jar.removeExpired(null);
    const writer = CdpStorage.CookieWriter{ .jar = jar, .urls = urls.items };
    try cmd.sendResult(.{ .cookies = writer }, .{});
}

fn getAllCookies(cmd: *CDP.Command) !void {
    // Returns every cookie in the jar regardless of the current frame's origin.
    // Mirrors Chrome's Network.getAllCookies and Storage.getCookies (without
    // the latter's browserContextId filter, since Network commands are scoped
    // to the current browser context already).
    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    var jar = &bc.session.cookie_jar;
    jar.removeExpired(null);
    const writer = CdpStorage.CookieWriter{ .jar = jar };
    try cmd.sendResult(.{ .cookies = writer }, .{});
}

fn getResponseBody(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        requestId: []const u8, // "REQ-{d}" or "LID-{d}"
    })) orelse return error.InvalidParams;

    const key = try keyFromRequestId(params.requestId);
    const target = try cmd.target();
    const resp = target.captured_responses.getPtr(key) orelse return error.RequestNotFound;
    const data = resp.data orelse {
        return cmd.sendError(-32000, "Request content was evicted from inspector cache", .{});
    };

    const raw = data.items;
    const encoding: ?*anyopaque = switch (resp.body) {
        .binary => return sendBase64Body(cmd, raw),
        .utf8 => null,
        .decode => |handle| handle,
        .html_undeclared => blk: {
            const info = html5ever.EncodingInfo.forLabel(Mime.metaCharset(raw)) orelse break :blk null;
            // A UTF-16 <meta> means UTF-8 (it was read as ASCII).
            if (info.isUtf8() or info.isUtf16() or std.mem.eql(u8, info.name(), "replacement")) {
                break :blk null;
            }
            break :blk info.handle;
        },
    };

    // A BOM wins over the charset and isn't part of the text
    if (encoding != null or Mime.bomCharset(raw) != null) {
        const handle = encoding orelse html5ever.EncodingInfo.utf8().handle.?;
        const text = try html5ever.decodeToUtf8(cmd.arena, handle, raw);
        return cmd.sendResult(.{
            .body = text,
            .base64Encoded = false,
        }, .{ .size_hint = text.len });
    }

    // A server can declare UTF-8 and still send invalid bytes.
    if (std.unicode.utf8ValidateSlice(raw)) {
        return cmd.sendResult(.{
            .body = raw,
            .base64Encoded = false,
        }, .{ .size_hint = raw.len });
    }
    return sendBase64Body(cmd, raw);
}

fn sendBase64Body(cmd: *CDP.Command, raw: []const u8) !void {
    return cmd.sendResult(.{
        .body = Base64Body{ .data = raw },
        .base64Encoded = true,
    }, .{ .size_hint = std.base64.standard.Encoder.calcSize(raw.len) });
}

// Encodes straight into the outgoing message, no intermediate buffer.
pub const Base64Body = struct {
    data: []const u8,

    pub fn jsonStringify(self: Base64Body, jws: *std.json.Stringify) std.Io.Writer.Error!void {
        try jws.beginWriteRaw();
        try jws.writer.writeByte('"');
        var b64 = Base64Writer.init(jws.writer, .standard);
        try b64.writer.writeAll(self.data);
        try b64.finish();
        try jws.writer.writeByte('"');
        jws.endWriteRaw();
    }
};

fn getRequestPostData(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        requestId: []const u8, // "REQ-{d}" or "LID-{d}"
    })) orelse return error.InvalidParams;

    const key = try keyFromRequestId(params.requestId);
    const target = try cmd.target();
    const body = target.captured_requests.get(key) orelse return error.RequestNotFound;

    return cmd.sendResult(.{ .postData = SafeString.wrap(body) }, .{});
}

pub fn httpRequestFail(target: *CDP.Target, msg: *const Notification.RequestFail) !void {
    // It's possible that the request failed because we aborted when the client
    // sent Target.closeTarget. In that case, the target's sessions are detached
    // already, and we can skip sending these messages to the client.
    if (!target.enabled(.network)) {
        return;
    }

    // Isn't possible to do a network request within a Browser (which our
    // notification is tied to), without a frame.
    lp.assert(target.session.hasPage(), "CDP.network.httpRequestFail null frame", .{});

    // Consumer-side cancel (stopLoading, xhr.abort, AbortController, ...):
    const canceled = msg.err == error.TransferCanceled;

    // We're missing a bunch of fields, but, for now, this seems like enough
    target.emit(.network, "Network.loadingFailed", .{
        .requestId = &id.toRequestId(msg.transfer),
        .timestamp = lp.datetime.floatTimestamp(.boot),
        // Seems to be what chrome answers with. I assume it depends on the type of error?
        .type = "Ping",
        .errorText = errorText(msg.err),
        .canceled = canceled,
        .blockedReason = msg.blocked_reason,
    });
}

pub fn httpRequestStart(arena: Allocator, target: *CDP.Target, msg: *const Notification.RequestStart) !void {
    const transfer = msg.transfer;
    const req = &transfer.req;
    const frame_id = req.document_frame_id orelse req.frame_id;
    const frame = target.session.findFrameByFrameId(frame_id) orelse return;

    // Modify request with extra CDP headers: the .cdp layer overrides both
    // built-in defaults and script-set headers of the same name (Chrome
    // behavior), but never a .fixed header.
    for (target.extra_headers.items) |extra| {
        try transfer.setHeader(extra.name, extra.value, .{ .source = .cdp });
    }

    // We're missing a bunch of fields, but, for now, this eems like enough
    target.emit(.network, "Network.requestWillBeSent", .{
        .frameId = &id.toFrameId(frame_id),
        .requestId = &id.toRequestId(transfer),
        .loaderId = &id.toLoaderId(req.loader_id),
        .type = req.resource_type.string(),
        .documentURL = frame.url,
        .request = RequestWriter.init(arena, transfer, target.network_limits.post_data),
        .initiator = .{ .type = "other" },
        .redirectResponse = if (msg.redirect_response)
            ResponseWriter.init(arena, transfer)
        else
            null,
        .redirectHasExtraInfo = false, // TODO change after adding Network.requestWillBeSentExtraInfo
        .hasUserGesture = false,
        .timestamp = lp.datetime.floatTimestamp(.boot),
        .wallTime = lp.datetime.floatTimestamp(.real),
    });
}

pub fn httpResponseHeaderDone(arena: Allocator, target: *CDP.Target, msg: *const Notification.ResponseHeaderDone) !void {
    const transfer = msg.transfer;
    const req = &transfer.req;

    // We're missing a bunch of fields, but, for now, this seems like enough
    target.emit(.network, "Network.responseReceived", .{
        .frameId = &id.toFrameId(req.document_frame_id orelse req.frame_id),
        .requestId = &id.toRequestId(transfer),
        .loaderId = &id.toLoaderId(req.loader_id),
        .timestamp = lp.datetime.floatTimestamp(.boot),
        .type = req.resource_type.string(),
        .response = ResponseWriter.init(arena, msg.transfer),
        .hasExtraInfo = false, // TODO change after adding Network.responseReceivedExtraInfo
    });
}

pub fn httpRequestDone(target: *CDP.Target, msg: *const Notification.RequestDone) !void {
    target.emit(.network, "Network.loadingFinished", .{
        .requestId = &id.toRequestId(msg.transfer),
        .timestamp = lp.datetime.floatTimestamp(.boot),
        .encodedDataLength = msg.encoded_data_length,
    });
}

pub fn httpServedFromCache(target: *CDP.Target, msg: *const Notification.RequestServedFromCache) !void {
    const transfer = msg.transfer;

    target.emit(.network, "Network.requestServedFromCache", .{
        .requestId = &id.toRequestId(transfer),
    });
}

pub const RequestWriter = struct {
    arena: Allocator,
    transfer: *Transfer,
    max_post_data: usize,

    pub fn init(arena: Allocator, transfer: *Transfer, max_post_data: usize) RequestWriter {
        return .{
            .arena = arena,
            .transfer = transfer,
            .max_post_data = max_post_data,
        };
    }

    pub fn jsonStringify(self: *const RequestWriter, jws: anytype) !void {
        self._jsonStringify(jws) catch return error.WriteFailed;
    }

    fn _jsonStringify(self: *const RequestWriter, jws: anytype) !void {
        const transfer = self.transfer;
        const request = &transfer.req;

        // Like Chrome, url excludes the fragment and urlFragment carries it:
        // clients rebuild the full URL as url + urlFragment.
        const frag = URL.getHash(request.url);

        try jws.beginObject();
        {
            try jws.objectField("url");
            try jws.write(request.url[0 .. request.url.len - frag.len]);
        }

        if (frag.len > 0) {
            try jws.objectField("urlFragment");
            try jws.write(frag);
        }

        {
            try jws.objectField("method");
            try jws.write(@tagName(request.method));
        }

        {
            try jws.objectField("hasPostData");
            try jws.write(request.body != null);
        }

        if (request.body) |body| {
            if (body.len <= self.max_post_data) {
                try jws.objectField("postData");
                try jws.write(SafeString.wrap(body));

                // postDataEntries is the binary-safe representation
                // (postData is lossy for non-UTF-8 bodies).
                const encoder = std.base64.standard.Encoder;
                const encoded = try self.arena.alloc(u8, encoder.calcSize(body.len));
                try jws.objectField("postDataEntries");
                try jws.write(&[_]struct { bytes: []const u8 }{
                    .{ .bytes = encoder.encode(encoded, body) },
                });
            }
        }

        {
            try jws.objectField("initialPriority");
            try jws.write(initialPriority(request.resource_type));
        }

        {
            // TODO implement proper referrerPolicy
            try jws.objectField("referrerPolicy");
            try jws.write("unsafe-url");
        }

        {
            try jws.objectField("headers");
            try jws.beginObject();
            for (transfer.req_headers.items) |hdr| {
                try SafeString.writeObjectField(jws, hdr.name);
                try jws.write(SafeString.wrap(hdr.value));
            }
            if (try transfer.getCookieString(transfer.arena.allocator())) |cookies| {
                try jws.objectField("Cookie");
                try jws.write(cookies);
            }
            try jws.endObject();
        }
        try jws.endObject();
    }
};

const ResponseWriter = struct {
    arena: Allocator,
    transfer: *Transfer,

    fn init(arena: Allocator, transfer: *Transfer) ResponseWriter {
        return .{
            .arena = arena,
            .transfer = transfer,
        };
    }

    pub fn jsonStringify(self: *const ResponseWriter, jws: anytype) !void {
        self._jsonStringify(jws) catch return error.WriteFailed;
    }

    fn _jsonStringify(self: *const ResponseWriter, jws: anytype) !void {
        const transfer = self.transfer;
        const full_url: [:0]const u8 = if (transfer.res.header) |header|
            std.mem.span(header.url)
        else
            transfer.req.url;
        // The fragment is never part of a fetched resource's URL.
        const response_url = full_url[0 .. full_url.len - URL.getHash(full_url).len];

        try jws.beginObject();
        {
            try jws.objectField("url");
            try jws.write(response_url);
        }

        if (transfer.responseStatus()) |status| {
            try jws.objectField("status");
            try jws.write(status);

            try jws.objectField("statusText");
            // The server's own phrase, not a canonical one: Chrome reports the
            // wire, empty included.
            try jws.write(SafeString.wrap(transfer.statusText() orelse ""));
        }

        {
            const mime: Mime = blk: {
                if (transfer.contentType()) |ct| {
                    break :blk Mime.parse(ct) catch .unknown;
                }
                break :blk .unknown;
            };

            try jws.objectField("mimeType");
            try jws.write(mime.contentTypeString());
            try jws.objectField("charset");
            try jws.write(mime.charsetString());
        }

        {
            try jws.objectField("fromDiskCache");
            try jws.write(transfer._from_cache);
        }

        {
            try jws.objectField("connectionReused");
            try jws.write(transfer._conn_reused);
            try jws.objectField("connectionId");
            try jws.write(transfer._conn_id);
            // Bytes received so far, which is zero for a streaming response:
            // its headers are reported before any of the body is read.
            try jws.objectField("encodedDataLength");
            try jws.write(transfer._content_length);
            try jws.objectField("securityState");
            try jws.write(securityState(full_url));
        }

        {
            try jws.objectField("timing");
            try jws.write(.{
                // TODO: fix
                .requestTime = -1,
                .connectEnd = -1,
                .connectStart = -1,
                .dnsEnd = -1,
                .dnsStart = -1,
                .proxyEnd = -1,
                .proxyStart = -1,
                .receiveHeadersEnd = -1,
                .receiveHeadersStart = -1,
                .sendEnd = -1,
                .sendStart = -1,
                .sslEnd = -1,
                .sslStart = -1,
                // -1 is Chrome's "no service worker"; the push pair is 0 when
                // nothing was pushed, not -1.
                .workerStart = -1,
                .workerReady = -1,
                .workerFetchStart = -1,
                .workerRespondWithSettled = -1,
                .pushStart = 0,
                .pushEnd = 0,
            });
        }

        {
            // chromedp doesn't like having duplicate header names. It's pretty
            // common to get these from a server (e.g. for Cache-Control), but
            // Chrome joins these. So we have to too.
            const arena = self.arena;
            var map: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
            for (transfer.responseHeaders()) |hdr| {
                const gop = try map.getOrPut(arena, hdr.name);
                if (gop.found_existing) {
                    // yes, chrome joins multi-value headers with a \n
                    gop.value_ptr.* = try std.mem.join(arena, "\n", &.{ gop.value_ptr.*, hdr.value });
                } else {
                    gop.value_ptr.* = hdr.value;
                }
            }

            try jws.objectField("headers");
            try jws.beginObject();
            var map_it = map.iterator();
            while (map_it.next()) |entry| {
                try SafeString.writeObjectField(jws, entry.key_ptr.*);
                try jws.write(SafeString.wrap(entry.value_ptr.*));
            }
            try jws.endObject();
        }
        try jws.endObject();
    }
};

fn initialPriority(resource_type: HttpClient.Request.ResourceType) []const u8 {
    return switch (resource_type) {
        .document, .stylesheet, .download => "VeryHigh",
        .script, .worker, .xhr, .fetch, .eventsource => "High",
        .image, .audio, .video, .text_track => "Low",
        .beacon => "VeryLow",
    };
}

fn securityState(url: [:0]const u8) []const u8 {
    if (URL.isSecure(url)) {
        return "secure";
    }
    if (std.mem.startsWith(u8, url, "http:") or std.mem.startsWith(u8, url, "ws:")) {
        return "insecure";
    }
    return "unknown";
}

fn keyFromRequestId(request_id: []const u8) !CDP.Target.CapturedKey {
    if (request_id.len < 4) {
        return error.InvalidParams;
    }

    const key = std.fmt.parseInt(u32, request_id[4..], 10) catch return error.InvalidParams;

    return if (std.mem.startsWith(u8, request_id, "LID-"))
        .{ .id = key, .kind = .loader }
    else
        .{ .id = key, .kind = .request };
}

// Drives POST /echo_body (the response echoes the body, so its size is the
// request body's) to completion and returns the wire requestId.
// Navigates the target to cdp/dom1.html plus `query` from its first session.
// Returns the index of the first message received after the command.
// The Network events received on `session_id` from message `from` on, as
// "method requestId".
