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

const CDP = @import("../CDP.zig");
const URL = @import("../../../browser/URL.zig");
const Cookie = @import("../../../browser/webapi/storage/storage.zig").Cookie;

const log = lp.log;
const Allocator = std.mem.Allocator;
const CookieJar = Cookie.Jar;
pub const PreparedUri = Cookie.PreparedUri;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        clearCookies,
        setCookies,
        getCookies,
        clearDataForOrigin,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .clearCookies => return clearCookies(cmd),
        .getCookies => return getCookies(cmd),
        .setCookies => return setCookies(cmd),
        .clearDataForOrigin => return clearDataForOrigin(cmd),
    }
}

const BrowserContextParam = struct { browserContextId: ?[]const u8 = null };

// Without a browserContextId, Storage commands act on the default context
// (Playwright's browser.contexts()[0], Puppeteer's browser.setCookie), which
// clients use before creating any page. Until something creates it, it has
// no cookies to get or clear.
fn clearCookies(cmd: *CDP.Command) !void {
    const params = (try cmd.params(BrowserContextParam)) orelse BrowserContextParam{};
    const bc = cmd.browser_context orelse {
        if (params.browserContextId != null) return error.BrowserContextNotLoaded;
        return cmd.sendResult(null, .{});
    };

    if (params.browserContextId) |browser_context_id| {
        if (std.mem.eql(u8, browser_context_id, bc.id) == false) {
            return error.UnknownBrowserContextId;
        }
    }

    bc.session.cookie_jar.clearRetainingCapacity();

    return cmd.sendResult(null, .{});
}

fn getCookies(cmd: *CDP.Command) !void {
    const params = (try cmd.params(BrowserContextParam)) orelse BrowserContextParam{};
    const bc = cmd.browser_context orelse {
        if (params.browserContextId != null) return error.BrowserContextNotLoaded;
        return cmd.sendResult(.{ .cookies = [_]ResCookie{} }, .{});
    };

    if (params.browserContextId) |browser_context_id| {
        if (std.mem.eql(u8, browser_context_id, bc.id) == false) {
            return error.UnknownBrowserContextId;
        }
    }
    bc.session.cookie_jar.removeExpired(null);
    const writer = CookieWriter{ .jar = &bc.session.cookie_jar };
    try cmd.sendResult(.{ .cookies = writer }, .{});
}

fn setCookies(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        cookies: []const CdpCookie,
        browserContextId: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    // Cookies set on the default context before any page create it, as
    // Target.createTarget does.
    const bc = cmd.browser_context orelse blk: {
        if (params.browserContextId != null) return error.BrowserContextNotLoaded;
        break :blk try cmd.createBrowserContext();
    };

    if (params.browserContextId) |browser_context_id| {
        if (std.mem.eql(u8, browser_context_id, bc.id) == false) {
            return error.UnknownBrowserContextId;
        }
    }

    _ = setCdpCookies(&bc.session.cookie_jar, params.cookies) catch |err| {
        _ = refusal(err) orelse return err;
        return cmd.sendError(-32602, "Invalid cookie fields", .{});
    };

    try cmd.sendResult(null, .{});
}

// The types Chrome's clearDataForOrigin accepts. Any other, including the rest
// of the protocol's StorageType, is ignored.
const StorageType = enum {
    all,
    cookies,
    local_storage,
    indexeddb,
    cache_storage,
    // Nothing is stored for these.
    file_systems,
    shader_cache,
    service_workers,
};

fn clearDataForOrigin(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        origin: []const u8,
        storageTypes: []const u8, // comma separated
    })) orelse return error.InvalidParams;

    var types: std.EnumSet(StorageType) = .empty;
    var it = std.mem.splitScalar(u8, params.storageTypes, ',');
    while (it.next()) |name| {
        const trimmed = std.mem.trim(u8, name, &std.ascii.whitespace);
        types.insert(std.meta.stringToEnum(StorageType, trimmed) orelse continue);
    }
    if (types.count() == 0) {
        return cmd.sendError(-32602, "No valid storage type specified", .{});
    }
    const all = types.contains(.all);

    // Any url of the origin will do. Chrome clears the data of every origin when
    // this isn't one; we'd rather refuse than wipe what wasn't asked for.
    const origin = try parseOrigin(cmd.arena, params.origin) orelse {
        return cmd.sendError(-32602, "Invalid origin", .{});
    };

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const session = bc.session;

    if (all or types.contains(.cookies)) {
        session.cookie_jar.removeWhere(URL.getOriginHostname(origin), isHostCookieOf);
    }
    if (all or types.contains(.local_storage)) {
        if (session.storage_shed.get(origin)) |bucket| {
            // Chrome's local_storage covers both.
            bucket.local.clear();
            bucket.session.clear();
        }
    }
    if (all or types.contains(.cache_storage)) {
        try session.cache_store.clearOrigin(origin);
    }
    if (all or types.contains(.indexeddb)) {
        try session.idb.clearOrigin(origin);
    }

    return cmd.sendResult(null, .{});
}

fn parseOrigin(arena: Allocator, raw: []const u8) !?[]const u8 {
    const url = URL.resolve(arena, "", raw, .{}) catch |err| switch (err) {
        error.TypeError => return null,
        else => return err,
    };
    return URL.getOrigin(arena, url);
}

// As in Chrome, an origin only owns the host-only cookies of its host, whatever
// the scheme and port. One with a Domain attribute (a leading dot here) stays,
// even when the domain is that host.
fn isHostCookieOf(host: []const u8, cookie: *const Cookie) bool {
    return std.mem.eql(u8, cookie.domain, host);
}

const CookieSourceScheme = enum {
    Unset,
    NonSecure,
    Secure,
};

pub const CookiePartitionKey = struct {
    topLevelSite: []const u8,
    hasCrossSiteAncestor: bool,
};

pub const CdpCookie = struct {
    name: []const u8,
    value: []const u8,
    url: ?[:0]const u8 = null,
    domain: ?[]const u8 = null,
    path: ?[:0]const u8 = null,
    secure: ?bool = null, // default: https://www.rfc-editor.org/rfc/rfc6265#section-5.3
    httpOnly: bool = false, // default: https://www.rfc-editor.org/rfc/rfc6265#section-5.3
    sameSite: ?[]const u8 = null, // Strict, Lax or None; anything else is unspecified, see parseSameSite
    expires: ?f64 = null, // -1? says google
    // Accepted and ignored, like Chrome's sameParty: the jar keeps no
    // priority, source scheme or port.
    priority: ?[]const u8 = null,
    sourceScheme: ?CookieSourceScheme = null,
    sourcePort: ?i32 = null,
    partitionKey: ?CookiePartitionKey = null,
};

/// The message of Chrome's -32602 for a cookie Network.setCookie refuses;
/// Network.setCookies and Storage.setCookies only say "Invalid cookie fields".
pub fn refusal(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidCookie => "Sanitizing cookie failed",
        error.MissingUrlOrDomain => "At least one of the url or domain needs to be specified",
        error.InsecureSourceScheme => "Secure attribute cannot be set for a cookie with an insecure source scheme",
        error.InvalidSourcePort => "Invalid source port",
        else => null,
    };
}

/// Network.setCookie, Network.setCookies and Storage.setCookies. Every
/// cookie is built before any is added: an entry `buildCdpCookie` refuses
/// in the middle of a batch leaves the jar untouched, as Chrome's
/// SetCookies does. `Jar.add`'s own checks can still stop a batch part-way.
/// Returns how many cookies were stored.
pub fn setCdpCookies(cookie_jar: *CookieJar, params: []const CdpCookie) !usize {
    var cookies = try std.ArrayList(Cookie).initCapacity(cookie_jar.allocator, params.len);
    defer cookies.deinit(cookie_jar.allocator);

    // A cookie handed to `Jar.add` is its to free, stored or not; the ones
    // we still hold when something fails are ours.
    var added: usize = 0;
    errdefer for (cookies.items[added..]) |*cookie| cookie.deinit();

    for (params) |param| {
        cookies.appendAssumeCapacity(try buildCdpCookie(cookie_jar.allocator, param));
    }

    const now = lp.datetime.timestamp(.real);
    var stored: usize = 0;
    for (cookies.items) |cookie| {
        added += 1;
        if (cookie.same_site == .none and !cookie.secure) {
            // Chrome's store refuses SameSite=None without Secure, as
            // `Cookie.parse` does for a Set-Cookie.
            cookie.deinit();
            continue;
        }
        try cookie_jar.add(cookie, now, true);
        stored += 1;
    }
    return stored;
}

fn buildCdpCookie(allocator: Allocator, param: CdpCookie) !Cookie {
    // Silently ignore partitionKey since we don't support partitioned cookies (CHIPS).
    // This allows Puppeteer's frame.setCookie() to work, which may send cookies with
    // partitionKey as part of its cookie-setting workflow.
    if (param.partitionKey != null) {
        log.debug(.not_implemented, "partition key", .{ .src = "buildCdpCookie" });
    }
    // Chrome's MakeCookieFromProtocolValues: an https url makes the cookie
    // Secure whatever `secure` says, and a `domain` overrides the url's host.
    // Only a domain with a leading dot is a Domain attribute; without one,
    // the cookie is host-only on that host.
    const url = param.url orelse "";
    const domain = param.domain orelse "";
    const secure = (param.secure orelse false) or URL.isSecure(url);
    const dotted = std.mem.startsWith(u8, domain, ".");
    const host = if (domain.len > 0)
        domain[@intFromBool(dotted)..]
    else if (url.len > 0)
        URL.getHostname(url)
    else
        return error.MissingUrlOrDomain;
    if (secure and param.sourceScheme == .NonSecure) {
        return error.InsecureSourceScheme;
    }
    if (param.sourcePort) |port| {
        if (port != -1 and (port < 1 or port > 65535)) {
            return error.InvalidSourcePort;
        }
    }

    const cookie_url = try std.fmt.allocPrintSentinel(allocator, "{s}://{s}/", .{ if (secure) "https" else "http", host }, 0);
    defer allocator.free(cookie_url);

    return Cookie.fromFields(allocator, cookie_url, .{
        .name = param.name,
        .value = param.value,
        .domain = if (dotted) domain else null,
        .path = param.path,
        // As Chrome's MakeCookieFromProtocolValues, a negative expires is a session cookie.
        .expires = if (param.expires) |e| (if (e < 0) null else e) else null,
        .secure = secure,
        .http_only = param.httpOnly,
        .same_site = parseSameSite(param.sameSite),
    }) catch |err| switch (err) {
        // Chrome refuses a cookie for a bad domain like any other bad field.
        error.InvalidDomain => error.InvalidCookie,
        else => |e| e,
    };
}

// Chrome's MakeCookieFromProtocolValues takes CDP's exact Strict, Lax or
// None. Anything else, "lax" included, or no value leaves the cookie
// unspecified: Lax by default with the Lax-allowing-unsafe window, like a
// Set-Cookie without the attribute (`Cookie.parse`, which, unlike CDP, is
// case-insensitive).
fn parseSameSite(value: ?[]const u8) ?Cookie.SameSite {
    const same_site = std.meta.stringToEnum(enum { Strict, Lax, None }, value orelse return null) orelse return null;
    return switch (same_site) {
        .Strict => .strict,
        .Lax => .lax,
        .None => .none,
    };
}

pub const CookieWriter = struct {
    jar: *const Cookie.Jar,
    urls: ?[]const PreparedUri = null,

    pub fn jsonStringify(self: *const CookieWriter, w: anytype) !void {
        self.writeCookies(w) catch |err| {
            // The only error our jsonStringify method can return is @TypeOf(w).Error.
            log.err(.cdp, "json stringify", .{ .err = err });
            return error.WriteFailed;
        };
    }

    fn writeCookies(self: CookieWriter, w: anytype) !void {
        try w.beginArray();
        var it = self.jar.iterator();
        if (self.urls) |urls| {
            while (it.next()) |cookie| {
                for (urls) |*url| {
                    if (cookie.appliesTo(url, .{ .same_site = true, .is_http = true, .kind = .navigation })) { // TBD same_site, should we compare to the pages url?
                        try writeCookie(cookie, w);
                        break;
                    }
                }
            }
        } else {
            while (it.next()) |cookie| {
                try writeCookie(cookie, w);
            }
        }
        try w.endArray();
    }
};
fn writeCookie(cookie: *const Cookie, w: anytype) !void {
    try w.beginObject();
    {
        try w.objectField("name");
        try w.write(cookie.name);

        try w.objectField("value");
        try w.write(cookie.value);

        try w.objectField("domain");
        try w.write(cookie.domain); // Should we hide a leading dot?

        try w.objectField("path");
        try w.write(cookie.path);

        try w.objectField("expires");
        try w.write(cookie.expires orelse -1);

        try w.objectField("size");
        try w.write(cookie.name.len + cookie.value.len);

        try w.objectField("httpOnly");
        try w.write(cookie.http_only);

        try w.objectField("secure");
        try w.write(cookie.secure);

        try w.objectField("session");
        try w.write(cookie.expires == null);

        // Chrome's BuildCookie reports an explicit Strict/Lax/None only; a
        // cookie that is Lax by default has no sameSite.
        if (!cookie.same_site_default) {
            try w.objectField("sameSite");
            switch (cookie.same_site) {
                .none => try w.write("None"),
                .lax => try w.write("Lax"),
                .strict => try w.write("Strict"),
            }
        }

        // Required by Network.Cookie in CDP (and strict decoders like
        // chromiumoxide). The jar keeps no priority, source scheme or port, so
        // emit Chrome's default priority and unspecified scheme and port.
        try w.objectField("priority");
        try w.write("Medium");

        try w.objectField("sourceScheme");
        try w.write("Unset");

        try w.objectField("sourcePort");
        try w.write(-1);
    }
    try w.endObject();
}

const js = @import("../../../browser/js/js.zig");
const Frame = @import("../../../browser/Frame.zig");

const test_origin = "http://127.0.0.1:9582";

fn evalJs(frame: *Frame, script: [:0]const u8) !bool {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    return (try ls.local.compileAndRun(script, null)).isTrue();
}

// Runs the page's tasks until `script` is true.
pub const ResCookie = struct {
    name: []const u8,
    value: []const u8,
    domain: []const u8,
    path: []const u8 = "/",
    expires: f64 = -1,
    size: usize = 0,
    httpOnly: bool = false,
    secure: bool = false,
    sameSite: ?[]const u8 = null,
    priority: []const u8 = "Medium",
    sourceScheme: CookieSourceScheme = .Unset,
    sourcePort: i32 = -1,
};
