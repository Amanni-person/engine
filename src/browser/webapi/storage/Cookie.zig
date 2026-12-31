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

const URL = @import("../../URL.zig");
const DateTime = @import("../../../datetime.zig").DateTime;
const Notification = @import("../../../Notification.zig");
const public_suffix_list = @import("../../../data/public_suffix_list.zig").lookup;
const repeat = @import("../../../string.zig").repeat;

const log = lp.log;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const Cookie = @This();

const max_cookie_size = 4 * 1024;
const max_cookie_header_size = 8 * 1024;

// Chrome's limits (net/cookies/cookie_monster.cc): past `max_*` cookies in
// the jar or for one site, `purge_*` are evicted.
const max_cookies = 3300;
const purge_cookies = 300;
const max_domain_cookies = 180;
const purge_domain_cookies = 30;

arena: ArenaAllocator,
name: []const u8,
value: []const u8,
domain: []const u8,
path: []const u8,
expires: ?f64,
secure: bool = false,
http_only: bool = false,
same_site: SameSite = .none,
// True when no SameSite was given, by the Set-Cookie header, the CDP
// driver or the cookie file: the cookie is Lax through the "Default"
// enforcement mode (RFC 6265bis 5.6.7.1), which makes it eligible for
// "Lax-allowing-unsafe", see appliesTo.
same_site_default: bool = false,
// Seconds since the epoch. Set by Jar.add, and inherited from the cookie it
// replaces, so a site re-setting a cookie on every response can't keep it
// "recently created" forever.
creation_time: u64 = 0,
// Seconds since the epoch. Set by Jar.add and updated by forRequest.
last_access_time: u64 = 0,

pub const SameSite = enum {
    strict,
    lax,
    none,

    // The SameSite a Set-Cookie attribute or a cookie file spells out:
    // Strict, Lax or None, case-insensitive (RFC 6265bis 5.6.7; the file
    // has both saveToFile's lowercase tags and CDP's casing). Anything
    // else, including no value at all, "unspecified" and the
    // chrome.cookies "no_restriction", is not a value: the cookie is
    // unspecified and Lax by default, see `same_site_default`. CDP takes
    // Chrome's exact spelling only, see `parseSameSite` in
    // server/cdp/domains/storage.zig.
    pub fn parse(value: ?[]const u8) ?SameSite {
        const raw = value orelse return null;
        if (std.ascii.eqlIgnoreCase(raw, "strict")) return .strict;
        if (std.ascii.eqlIgnoreCase(raw, "lax")) return .lax;
        if (std.ascii.eqlIgnoreCase(raw, "none")) return .none;
        return null;
    }
};

// How the request carrying the Cookie header reaches its target. Only a
// cross-site request cares; it's what unlocks SameSite=Lax cookies.
pub const RequestKind = enum(u2) {
    // A sub-resource (image, script, fetch...), a sub-frame's document, or
    // a non-HTTP retrieval (document.cookie).
    subresource,
    // A top-level navigation using a "safe" method (GET, HEAD, OPTIONS).
    navigation,
    // A top-level navigation using an unsafe method, e.g. a POSTed form.
    unsafe_navigation,
};

const lax_allowing_unsafe_max_age = 2 * 60;

pub fn deinit(self: *const Cookie) void {
    self.arena.deinit();
}

// There's https://datatracker.ietf.org/doc/html/rfc6265 but browsers are
// far less strict. I only found 2 cases where browsers will reject a cookie:
//   - a byte 0...31 and 127...255 anywhere in the cookie (the HTTP header
//     parser might take care of this already)
//   - any shenanigans with the domain attribute - it has to be the current
//     domain or one of higher order, excluding TLD.
// Anything else, will turn into a cookie.
// Single value? That's a cookie with an empty name and a value
// Key or Values with characters the RFC says aren't allowed? Allowed! (
//   (as long as the characters are 32...126)
// Invalid attributes? Ignored.
// Invalid attribute values? Ignore.
// Duplicate attributes - use the last valid
// Value-less attributes with a value? Ignore the value
pub fn parse(allocator: Allocator, url: [:0]const u8, str: []const u8) !Cookie {
    if (str.len > max_cookie_header_size) {
        return error.CookieHeaderSizeExceeded;
    }

    try validateCookieString(str);

    const cookie_name, const cookie_value, const rest = parseNameValue(str) catch {
        return error.InvalidNameValue;
    };

    if (cookie_name.len == 0 and (cookie_value.len == 0 or hasHiddenPrefix(cookie_value))) {
        return error.InvalidNameValue;
    }

    var scrap: [8]u8 = undefined;

    var path: ?[]const u8 = null;
    var domain: ?[]const u8 = null;
    var secure: ?bool = null;
    var max_age: ?i64 = null;
    var http_only: ?bool = null;
    var expires: ?[]const u8 = null;
    var same_site: ?Cookie.SameSite = null;

    var it = std.mem.splitScalar(u8, rest, ';');
    while (it.next()) |attribute| {
        const sep = std.mem.findScalarPos(u8, attribute, 0, '=') orelse attribute.len;
        const key_string = trim(attribute[0..sep]);

        if (key_string.len > scrap.len) {
            // not valid, ignore
            continue;
        }

        const key = std.meta.stringToEnum(enum {
            path,
            domain,
            secure,
            @"max-age",
            expires,
            httponly,
            samesite,
        }, std.ascii.lowerString(&scrap, key_string)) orelse continue;

        const value = if (sep == attribute.len) "" else trim(attribute[sep + 1 ..]);
        switch (key) {
            .path => path = value,
            .domain => domain = value,
            .secure => secure = true,
            .@"max-age" => max_age = std.fmt.parseInt(i64, value, 10) catch continue,
            .expires => expires = value,
            .httponly => http_only = true,
            .samesite => same_site = SameSite.parse(value) orelse continue,
        }
    }

    if (same_site == .none and secure == null) {
        return error.InsecureSameSite;
    }

    if (prefixOf(cookie_name)) |prefix| {
        const secure_origin = secure != null and URL.isPotentiallyTrustworthy(url);
        if (!prefix.allows(secure_origin, http_only orelse false, if (domain) |d| d.len > 0 else false, path orelse "")) {
            return error.InvalidPrefixedCookie;
        }
    }

    if (cookie_value.len > max_cookie_size) {
        return error.CookieSizeExceeded;
    }

    var arena = ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const owned_name = try aa.dupe(u8, cookie_name);
    const owned_value = try aa.dupe(u8, cookie_value);
    const owned_path = try parsePath(aa, url, path);
    const owned_domain = try parseDomain(aa, url, domain);

    var normalized_expires: ?f64 = null;
    if (max_age) |ma| {
        normalized_expires = @as(f64, @floatFromInt(lp.datetime.timestamp(.real))) + @as(f64, @floatFromInt(ma));
    } else {
        // max age takes priority over expires
        if (expires) |expires_| {
            var exp_dt = DateTime.parse(expires_, .rfc822) catch null;
            if (exp_dt == null) {
                const dashed = expires_.len > 11 and expires_[7] == '-' and expires_[11] == '-';
                const utc = std.ascii.endsWithIgnoreCase(expires_, " utc");
                if (dashed or utc) {
                    // Replace dashes and a "UTC" zone, and try again
                    const output = try aa.dupe(u8, expires_);
                    if (dashed) {
                        output[7] = ' ';
                        output[11] = ' ';
                    }
                    if (utc) {
                        @memcpy(output[output.len - 3 ..], "GMT");
                    }
                    exp_dt = DateTime.parse(output, .rfc822) catch null;
                }
            }
            if (exp_dt) |dt| {
                normalized_expires = @floatFromInt(dt.unix(.seconds));
            } else {
                // Algolia, for example, will call document.setCookie with
                // an expired value which is literally 'Invalid Date'
                // (it's trying to do something like: `new Date() + undefined`).
                log.debug(.frame, "cookie expires date", .{ .date = expires_ });
            }
        }
    }

    return .{
        .arena = arena,
        .name = owned_name,
        .value = owned_value,
        .path = owned_path,
        .same_site = same_site orelse .lax,
        .same_site_default = same_site == null,
        .secure = secure orelse false,
        .http_only = http_only orelse false,
        .domain = owned_domain,
        .expires = normalized_expires,
    };
}

pub const Fields = struct {
    name: []const u8,
    value: []const u8,
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    expires: ?f64 = null,
    secure: bool = false,
    http_only: bool = false,
    same_site: ?SameSite = null,
};

/// A cookie a protocol (CDP, BiDi, WebDriver) sets field by field rather than
/// through a Set-Cookie line, with the character and size checks of Chrome's
/// CanonicalCookie::CreateSanitizedCookie, which both its CDP and its BiDi go
/// through.
pub fn fromFields(allocator: Allocator, url: ?[:0]const u8, fields: Fields) error{ OutOfMemory, InvalidCookie, InvalidDomain }!Cookie {
    if ((fields.name.len == 0 and (fields.value.len == 0 or hasHiddenPrefix(fields.value))) or
        fields.name.len + fields.value.len > max_cookie_size or
        !isValidName(fields.name) or
        !isValidValue(fields.value))
    {
        return error.InvalidCookie;
    }
    if (fields.path) |path| {
        // Chrome URL-encodes any other control character in a path.
        if (std.mem.findAny(u8, path, ";\r\n\x00") != null or hasOuterWhitespace(path)) {
            return error.InvalidCookie;
        }
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    // Allocate before the struct literal copies `arena` into the result.
    const name = try a.dupe(u8, fields.name);
    const value = try a.dupe(u8, fields.value);
    const domain = parseDomain(a, url, fields.domain) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidDomain,
    };
    // Without a url there's nothing to encode: only the dupe can fail.
    const path = parsePath(a, null, fields.path) catch return error.OutOfMemory;

    if (prefixOf(fields.name)) |prefix| {
        if (!prefix.allows(fields.secure, fields.http_only, fields.domain != null, path)) {
            return error.InvalidCookie;
        }
    }

    return .{
        .arena = arena,
        .name = name,
        .value = value,
        .domain = domain,
        .path = path,
        .expires = fields.expires,
        .secure = fields.secure,
        .http_only = fields.http_only,
        .same_site = fields.same_site orelse .lax,
        .same_site_default = fields.same_site == null,
    };
}

pub const Prefix = struct {
    text: []const u8,
    http: bool = false,
    host: bool = false,

    /// Chrome's IsCookiePrefixValid. `secure` only when a Secure cookie could
    /// be set from where this one comes from.
    pub fn allows(self: Prefix, secure: bool, http_only: bool, has_domain: bool, path: []const u8) bool {
        return secure and
            (!self.http or http_only) and
            (!self.host or (!has_domain and std.mem.eql(u8, path, "/")));
    }
};

// Chrome's kPrefixes, matched in this order and case-insensitively, so that
// "__HoSt-" can't sidestep the rules.
// https://datatracker.ietf.org/doc/html/draft-ietf-httpbis-rfc6265bis#name-cookie-name-prefixes
const prefixes = [_]Prefix{
    .{ .text = "__Secure-" },
    .{ .text = "__Host-Http-", .http = true, .host = true },
    .{ .text = "__Http-", .http = true },
    .{ .text = "__Host-", .host = true },
};

pub fn prefixOf(name: []const u8) ?Prefix {
    for (prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(name, prefix.text)) {
            return prefix;
        }
    }
    return null;
}

/// Chrome's HasHiddenPrefixName: a nameless cookie's value would read as a
/// prefixed name in the Cookie header.
pub fn hasHiddenPrefix(value: []const u8) bool {
    return prefixOf(std.mem.trimStart(u8, value, " \t")) != null;
}

// Chrome's IsValidCookieName.
pub fn isValidName(name: []const u8) bool {
    return isValidField(name, ";=");
}

// Chrome's IsValidCookieValue.
pub fn isValidValue(value: []const u8) bool {
    return isValidField(value, ";");
}

// Chrome's IsValidCookieName/Value: no control character (tab included) and
// none of `separators`, but bytes above 0x7F are fine.
fn isValidField(field: []const u8, comptime separators: []const u8) bool {
    if (hasOuterWhitespace(field)) {
        return false;
    }
    for (field) |c| {
        if (std.ascii.isControl(c) or std.mem.findScalar(u8, separators, c) != null) {
            return false;
        }
    }
    return true;
}

// Chrome's ParseTokenString/ParseValueString trim it, and refuse a field
// that doesn't survive the parse unchanged.
fn hasOuterWhitespace(field: []const u8) bool {
    return std.mem.trim(u8, field, " \t").len != field.len;
}

const ValidateCookieError = error{ Empty, InvalidByteSequence };

/// Returns an error if cookie str length is 0
/// or contains characters outside of the ascii range 32...126.
/// Tab (0x09) is also allowed, matching browser behavior and WPT.
fn validateCookieString(str: []const u8) ValidateCookieError!void {
    if (str.len == 0) {
        return error.Empty;
    }

    const vec_size_suggestion = std.simd.suggestVectorLength(u8);
    var offset: usize = 0;

    // Fast path if possible.
    if (comptime vec_size_suggestion) |size| {
        while (str.len - offset >= size) : (offset += size) {
            const Vec = @Vector(size, u8);
            const tab: Vec = @splat(9);
            const space: Vec = @splat(32);
            const tilde: Vec = @splat(126);
            const chunk: Vec = str[offset..][0..size].*;

            // Invalid if (c < 32 AND c != 9) OR c > 126. Tab is the one
            // sub-space byte we allow through (per browser/WPT behavior).
            const is_invalid = ((chunk < space) & (chunk != tab)) | (chunk > tilde);

            // Got match.
            if (@reduce(.Or, is_invalid)) {
                return error.InvalidByteSequence;
            }
        }

        // Means str.len % size == 0; we also know str.len != 0.
        // Cookie is valid.
        if (offset == str.len) {
            return;
        }
    }

    // Either remaining slice or the original if fast path not taken.
    for (str[offset..]) |c| {
        if ((c < 32 and c != 9) or c > 126) {
            return error.InvalidByteSequence;
        }
    }
}

pub fn parsePath(arena: Allocator, url_: ?[:0]const u8, explicit_path: ?[]const u8) ![]const u8 {
    // path attribute value either begins with a '/' or we
    // ignore it and use the "default-path" algorithm
    if (explicit_path) |path| {
        if (path.len > 0 and path[0] == '/') {
            return try arena.dupe(u8, path);
        }
    }

    // default-path
    const url = url_ orelse return "/";
    const url_path = URL.getPathname(url);
    if (url_path.len == 0 or (url_path.len == 1 and url_path[0] == '/')) {
        return "/";
    }

    var owned_path: []const u8 = try percentEncode(arena, url_path, isPathChar);
    const last = std.mem.findScalarLast(u8, owned_path[1..], '/') orelse {
        return "/";
    };
    return try arena.dupe(u8, owned_path[0 .. last + 1]);
}

pub fn parseDomain(arena: Allocator, url_: ?[:0]const u8, explicit_domain: ?[]const u8) ![]const u8 {
    var encoded_host: ?[]const u8 = null;
    if (url_) |url| {
        const host = try percentEncode(arena, URL.getHostname(url), isHostChar);
        _ = toLower(host);
        encoded_host = host;
    }

    if (explicit_domain) |domain| {
        if (domain.len > 0) {
            const no_leading_dot = if (domain[0] == '.') domain[1..] else domain;

            var aw = try std.Io.Writer.Allocating.initCapacity(arena, no_leading_dot.len + 1);
            try aw.writer.writeByte('.');
            try std.Uri.Component.percentEncode(&aw.writer, no_leading_dot, isHostChar);
            const owned_domain = toLower(aw.written());

            if (isIpLiteral(owned_domain[1..]) or (encoded_host != null and isIpLiteral(encoded_host.?))) {
                const host = encoded_host orelse return owned_domain[1..];
                if (std.mem.eql(u8, host, owned_domain[1..])) {
                    return owned_domain[1..];
                }
                return error.InvalidDomain;
            }

            if (std.mem.findScalarPos(u8, owned_domain, 1, '.') == null and std.mem.eql(u8, "localhost", owned_domain[1..]) == false) {
                // can't set a cookie for a TLD
                return error.InvalidDomain;
            }

            if (public_suffix_list(owned_domain[1..])) {
                // we're targetting a domain on the public suffix list. Such a
                // cookie is only allowed on to do this for a host-only domain
                // in order to make sure cookies don't get passed to a different
                // subdomain
                const host = encoded_host orelse return owned_domain[1..];
                if (std.mem.eql(u8, host, owned_domain[1..])) {
                    return owned_domain[1..];
                }
                return error.InvalidDomain;
            }

            if (encoded_host) |host| {
                // The host must match the requested domain exactly or as a
                // proper subdomain. A raw suffix check would incorrectly
                // accept "attackerexample.com" as matching "example.com",
                // letting a lookalike origin overwrite cookies on the victim
                // domain. `owned_domain` always has a leading dot, so
                // endsWith against it enforces the label boundary.
                const exact_match = std.mem.eql(u8, host, owned_domain[1..]);
                const subdomain_match = std.mem.endsWith(u8, host, owned_domain);
                if (exact_match == false and subdomain_match == false) {
                    return error.InvalidDomain;
                }
            }

            return owned_domain;
        }
    }

    if (encoded_host) |host| {
        if (host.len > 0) return host;
    }
    return error.InvalidDomain;
}

fn isIpLiteral(host: []const u8) bool {
    _ = std.Io.net.IpAddress.parseLiteral(host) catch return false;
    return true;
}

pub fn percentEncode(arena: Allocator, part: []const u8, comptime isValidChar: fn (u8) bool) ![]u8 {
    var aw = try std.Io.Writer.Allocating.initCapacity(arena, part.len);
    try std.Uri.Component.percentEncode(&aw.writer, part, isValidChar);
    return aw.written(); // @memory retains memory used before growing
}

fn isHostChar(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=' => true,
        ':' => true,
        '[', ']' => true,
        else => false,
    };
}

fn isPathChar(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=' => true,
        '/', ':', '@' => true,
        else => false,
    };
}

fn parseNameValue(str: []const u8) !struct { []const u8, []const u8, []const u8 } {
    const key_value_end = std.mem.findScalarPos(u8, str, 0, ';') orelse str.len;
    const rest = if (key_value_end == str.len) "" else str[key_value_end + 1 ..];

    const sep = std.mem.findScalarPos(u8, str[0..key_value_end], 0, '=') orelse {
        const value = trim(str[0..key_value_end]);
        if (value.len == 0) {
            return error.Empty;
        }
        return .{ "", value, rest };
    };

    const name = trim(str[0..sep]);
    const value = trim(str[sep + 1 .. key_value_end]);
    return .{ name, value, rest };
}

/// True when `host` would be eligible to receive this cookie based on its
/// `Domain` attribute alone (no path, scheme, or SameSite checks). Leading
/// `.` in `Cookie.domain` extends the match to all subdomains, matching the
/// `Set-Cookie: Domain=` semantics.
pub fn matchesHost(self: *const Cookie, host: []const u8) bool {
    if (self.domain.len == 0) return false;
    if (self.domain[0] == '.') {
        const bare = self.domain[1..];
        if (std.ascii.eqlIgnoreCase(host, bare)) return true;
        if (host.len < self.domain.len) return false;
        return std.ascii.eqlIgnoreCase(host[host.len - self.domain.len ..], self.domain);
    }
    return std.ascii.eqlIgnoreCase(host, self.domain);
}

// RFC 6265bis 5.6.7.2 "Lax-allowing-unsafe": a cookie that never asked for
// Lax (it got it by default) still rides a cross-site top-level POST, as
// long as it was created recently. Compatibility mode for the login flows
// that POST back to the site from an identity provider: without it, the
// session cookie set right before the redirect is dropped on return.
inline fn isLaxAllowingUnsafe(self: *const Cookie, now: u64) bool {
    return self.same_site_default and now -| self.creation_time <= lax_allowing_unsafe_max_age;
}

pub const MatchOpts = struct {
    // Whether the request's "site for cookies" is same-site with the target.
    same_site: bool,
    // An HTTP retrieval (Cookie header), as opposed to document.cookie.
    is_http: bool,
    kind: RequestKind = .subresource,
    // Seconds since the epoch. Only read for a cross-site unsafe navigation and `Jar.forRequest`.
    now: ?u64 = null,
};

pub fn appliesTo(self: *const Cookie, url: *const PreparedUri, opts: MatchOpts) bool {
    if (self.http_only and opts.is_http == false) {
        // http only cookies cannot be accessed from Javascript
        return false;
    }

    if (self.secure and !url.trustworthy) {
        return false;
    }

    if (opts.same_site == false) {
        // If we aren't on the "same site", then the cookie
        // can only be sent if cookie.same_site == .none, or if the
        // request is one the Lax exception covers.
        switch (self.same_site) {
            .strict => return false,
            .lax => switch (opts.kind) {
                .subresource => return false,
                .navigation => {},
                .unsafe_navigation => {
                    const now = opts.now orelse unreachable;
                    if (!self.isLaxAllowingUnsafe(now)) return false;
                },
            },
            .none => {},
        }
    }

    if (!self.matchesHost(url.host)) return false;

    return pathMatches(url.path, self.path);
}

// RFC 6265bis 5.1.4 path-match.
fn pathMatches(request_path: []const u8, cookie_path: []const u8) bool {
    if (std.mem.startsWith(u8, request_path, cookie_path) == false) {
        return false;
    }
    // The paths are equal, or the cookie path is a directory of the
    // request path: /doc/ matches /doc/*, /hello matches /hello/*.
    return request_path.len == cookie_path.len or
        cookie_path[cookie_path.len - 1] == '/' or
        request_path[cookie_path.len] == '/';
}

// RFC 6265bis "site for cookies" of a request's initiator.
pub const SiteForCookies = union(enum) {
    // Matches no site, used for a frame whose ancestor chain contains a cross-site document.
    none,
    // Same-site when the target host is same-site with this URL's host.
    url: [:0]const u8,
};

pub const Jar = struct {
    allocator: Allocator,
    // site => cookie list
    sites: std.StringArrayHashMapUnmanaged(std.ArrayList(Cookie)),
    // Cookies across all sites.
    len: usize,
    // Optional notifier for cookie change events. When set, `add` dispatches
    // `cookie_changed` after a real mutation. Session populates this; the
    // standalone test construction leaves it null.
    notification: ?*Notification = null,

    pub fn init(allocator: Allocator, notification: ?*Notification) Jar {
        return .{
            .len = 0,
            .sites = .empty,
            .allocator = allocator,
            .notification = notification,
        };
    }

    pub fn deinit(self: *Jar) void {
        self.freeSites();
        self.sites.deinit(self.allocator);
    }

    pub fn clearRetainingCapacity(self: *Jar) void {
        self.freeSites();
        self.sites.clearRetainingCapacity();
        self.len = 0;
    }

    fn freeSites(self: *Jar) void {
        var it = self.sites.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.items) |c| {
                c.deinit();
            }
            entry.value_ptr.deinit(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
    }

    /// The only cookies that can apply to `host` (lower case, as in
    /// PreparedUri): those of its site, in send order.
    pub fn siteCookies(self: *const Jar, host: []const u8) []Cookie {
        const group = self.sites.getPtr(siteKey(host)) orelse return &.{};
        return group.items;
    }

    /// Every cookie, site by site. The jar must not change while iterating.
    pub fn iterator(self: *const Jar) Iterator {
        return .{ .groups = self.sites.values() };
    }

    pub const Iterator = struct {
        group: usize = 0,
        index: usize = 0,
        groups: []std.ArrayList(Cookie),

        pub fn next(self: *Iterator) ?*Cookie {
            while (self.group < self.groups.len) {
                const items = self.groups[self.group].items;
                if (self.index < items.len) {
                    defer self.index += 1;
                    return &items[self.index];
                }
                self.group += 1;
                self.index = 0;
            }
            return null;
        }
    };

    /// Removes the cookies `matches` accepts, `context` being its first argument.
    pub fn removeWhere(self: *Jar, context: anytype, comptime matches: fn (@TypeOf(context), *const Cookie) bool) void {
        var g = self.sites.count();
        while (g > 0) {
            g -= 1;
            // Going backwards, a group is only dropped once its last cookie,
            // index 0, is removed, and only groups already visited shift.
            var i = self.sites.values()[g].items.len;
            while (i > 0) {
                i -= 1;
                if (matches(context, &self.sites.values()[g].items[i])) {
                    self.remove(g, i);
                }
            }
        }
    }

    pub fn add(
        self: *Jar,
        new_cookie: Cookie,
        request_time: u64,
        /// Checks if addition comes from HTTP request or JS context.
        comptime is_http: bool,
    ) !void {
        var cookie = new_cookie;
        cookie.creation_time = request_time;
        cookie.last_access_time = request_time;

        // `add` takes ownership of `cookie` unconditionally on entry.
        var stored = false;
        defer if (!stored) cookie.deinit();

        if (cookie.value.len > max_cookie_size) {
            return error.CookieSizeExceeded;
        }

        const is_expired = isCookieExpired(&cookie, request_time);
        const key = siteKey(cookie.domain);
        const site = self.sites.getIndex(key);

        if (site) |g| {
            const group = &self.sites.values()[g];
            for (group.items, 0..) |*c, i| {
                // We're only looking for the equal one.
                if (areCookiesEqual(&cookie, c) == false) {
                    continue;
                }

                // RFC 6265bis 5.7.2: a non-HTTP API (e.g. document.cookie) must
                // not replace an HttpOnly cookie.
                if (c.http_only and is_http == false) {
                    return;
                }

                if (is_expired) {
                    self.remove(g, i);
                } else {
                    // RFC 6265bis 5.7 step 23: the replacement keeps the
                    // creation time of the cookie it replaces.
                    cookie.creation_time = c.creation_time;
                    // Free the old cookie's arena before overwriting the slot;
                    // after the assignment, c points at the new cookie.
                    c.deinit();
                    group.items[i] = cookie;
                    stored = true;
                    self.dispatchChange(.changed, g, i);
                }
                return;
            }
        }

        if (!is_expired) {
            // Chrome's CookieMonster::GarbageCollect, before the insert so the
            // new cookie is never evicted: expired cookies go first, then the
            // least recently accessed (RFC 6265bis 5.7).
            if (site) |g| {
                if (self.sites.values()[g].items.len >= max_domain_cookies) {
                    self.removeExpiredAt(g, request_time);
                    self.evictSite(key);
                }
            }
            if (self.len >= max_cookies) {
                self.removeExpired(request_time);
                self.evictJar();
            }

            // Looked up after eviction, which can drop this site's group.
            const g = self.sites.getIndex(key) orelse blk: {
                const owned_key = try self.allocator.dupe(u8, key);
                errdefer self.allocator.free(owned_key);
                try self.sites.putNoClobber(self.allocator, owned_key, .empty);
                break :blk self.sites.count() - 1;
            };
            const group = &self.sites.values()[g];

            // keep it in send order: longest path then creation time.
            var pos = group.items.len;
            while (pos > 0 and sendsBefore(&cookie, &group.items[pos - 1])) {
                pos -= 1;
            }
            try group.insert(self.allocator, pos, cookie);
            stored = true;
            self.len += 1;
            self.dispatchChange(.changed, g, pos);
        }
    }

    /// Stores a cookie set by a response from `url`, or by a script of a
    /// document at `url`. RFC 6265bis 5.7: a non-secure origin can't set a
    /// Secure cookie, nor shadow or overwrite one.
    pub fn addFromUrl(
        self: *Jar,
        url: [:0]const u8,
        cookie: Cookie,
        request_time: u64,
        comptime is_http: bool,
    ) !void {
        if (!URL.isPotentiallyTrustworthy(url) and (cookie.secure or self.shadowsSecureCookie(&cookie, request_time))) {
            cookie.deinit();
            return;
        }
        return self.add(cookie, request_time, is_http);
    }

    // A Secure cookie with the same name, a domain that domain-matches
    // cookie's or the other way around (a leading `.` isn't compared), and
    // a path that cookie's path path-matches. An expired cookie is already
    // gone as far as the RFC is concerned, even if the jar still holds it.
    // Domains that domain-match are of the same site.
    fn shadowsSecureCookie(self: *const Jar, cookie: *const Cookie, now: u64) bool {
        const domain = std.mem.trimStart(u8, cookie.domain, ".");
        for (self.siteCookies(cookie.domain)) |*c| {
            if (isCookieExpired(c, now)) {
                continue;
            }
            const c_domain = std.mem.trimStart(u8, c.domain, ".");
            if (c.secure and
                std.mem.eql(u8, c.name, cookie.name) and
                (URL.isSubdomainOf(domain, c_domain) or URL.isSubdomainOf(c_domain, domain)) and
                pathMatches(cookie.path, c.path))
            {
                return true;
            }
        }
        return false;
    }

    // RFC 6265bis 5.7 and Chrome: non-Secure cookies go first, then the least
    // recently accessed.
    fn evictsBefore(a: *const Cookie, b: *const Cookie) bool {
        if (a.secure != b.secure) return b.secure;
        return a.last_access_time < b.last_access_time;
    }

    // Past `max_domain_cookies` for the site, evicts down to `purge_domain_cookies`
    // fewer, counting the one being added. Never empties the group.
    fn evictSite(self: *Jar, key: []const u8) void {
        const g = self.sites.getIndex(key) orelse return;
        const count = self.sites.values()[g].items.len;
        if (count < max_domain_cookies) return;
        for (max_domain_cookies - purge_domain_cookies - 1..count) |_| {
            const items = self.sites.values()[g].items;
            var oldest: usize = 0;
            for (items[1..], 1..) |*c, i| {
                if (evictsBefore(c, &items[oldest])) oldest = i;
            }
            self.remove(g, oldest);
        }
    }

    // The same, past `max_cookies` in the jar, across sites.
    fn evictJar(self: *Jar) void {
        const count = self.len;
        if (count < max_cookies) return;
        for (max_cookies - purge_cookies - 1..count) |_| {
            var oldest: ?struct { g: usize, i: usize } = null;
            for (self.sites.values(), 0..) |*group, g| {
                for (group.items, 0..) |*c, i| {
                    if (oldest) |o| {
                        if (!evictsBefore(c, &self.sites.values()[o.g].items[o.i])) continue;
                    }
                    oldest = .{ .g = g, .i = i };
                }
            }
            const o = oldest.?;
            self.remove(o.g, o.i);
        }
    }

    // Removes cookie `i` of group `g`, and the group once empty, which
    // shifts the groups after it.
    fn remove(self: *Jar, g: usize, i: usize) void {
        self.dispatchChange(.deleted, g, i);
        const group = &self.sites.values()[g];
        const c = &group.items[i];
        c.deinit();
        _ = group.orderedRemove(i);
        self.len -= 1;
        if (group.items.len == 0) {
            self.dropSite(g);
        }
    }

    fn dropSite(self: *Jar, g: usize) void {
        self.sites.values()[g].deinit(self.allocator);
        const key = self.sites.keys()[g];
        self.sites.orderedRemoveAt(g);
        self.allocator.free(key);
    }

    // Listeners run while the caller can be mid-loop over the jar, so they
    // must not change it synchronously. In safe builds, the locks turn a
    // change that would move the cookie or the groups into a panic.
    fn dispatchChange(
        self: *Jar,
        kind: Notification.CookieChanged.Kind,
        g: usize,
        i: usize,
    ) void {
        const notification = self.notification orelse return;
        const group = &self.sites.values()[g];
        self.sites.lockPointers();
        defer self.sites.unlockPointers();
        group.lockPointers();
        defer group.unlockPointers();

        const cookie = &group.items[i];
        notification.dispatch(.cookie_changed, &.{
            .kind = kind,
            .name = cookie.name,
            .value = cookie.value,
            .domain = cookie.domain,
            .path = cookie.path,
            .secure = cookie.secure,
            .http_only = cookie.http_only,
            .same_site = cookie.same_site,
        });
    }

    pub fn removeExpired(self: *Jar, request_time: ?u64) void {
        const time = request_time orelse lp.datetime.timestamp(.real);
        var g = self.sites.count();
        while (g > 0) {
            g -= 1;
            self.removeExpiredAt(g, time);
        }
    }

    // Can drop group `g`, shifting the groups after it.
    fn removeExpiredAt(self: *Jar, g: usize, now: u64) void {
        const group = &self.sites.values()[g];
        var i: usize = group.items.len;
        while (i > 0) {
            i -= 1;
            if (isCookieExpired(&group.items[i], now)) {
                group.orderedRemove(i).deinit();
                self.len -= 1;
            }
        }
        if (group.items.len == 0) {
            self.dropSite(g);
        }
    }

    const LookupOpts = struct {
        is_http: bool,
        request_time: ?u64 = null,
        // `subresource` is the most restrictive, a caller who forgets to set
        // it won't leak `SameSite=Lax` cookies.
        kind: RequestKind = .subresource,
        prefix: ?[]const u8 = null,
        origin_url: SiteForCookies,
    };
    pub fn forRequest(self: *Jar, target_url: [:0]const u8, writer: anytype, opts: LookupOpts) !void {
        const Writer = struct {
            writer: @TypeOf(writer),
            prefix: ?[]const u8,
            first: bool = true,

            fn write(w: *@This(), cookie: *const Cookie) !void {
                if (w.first) {
                    if (w.prefix) |prefix| {
                        try w.writer.writeAll(prefix);
                    }
                    w.first = false;
                } else {
                    try w.writer.writeAll("; ");
                }
                try writeCookie(cookie, w.writer);
            }
        };
        var w: Writer = .{ .writer = writer, .prefix = opts.prefix };
        return self.forEachForRequest(target_url, opts, &w, Writer.write);
    }

    // Calls `f` with each cookie a request to `target_url` sends, in the
    // order they go in the Cookie header. `opts.prefix` is ignored.
    pub fn forEachForRequest(
        self: *Jar,
        target_url: [:0]const u8,
        opts: LookupOpts,
        ctx: anytype,
        comptime f: fn (@TypeOf(ctx), *const Cookie) anyerror!void,
    ) !void {
        const target = PreparedUri.init(target_url);
        const same_site = areSameSite(opts.origin_url, target.host);
        const now = opts.request_time orelse lp.datetime.timestamp(.real);

        const key = siteKey(target.host);
        if (self.sites.getIndex(key)) |g| {
            self.removeExpiredAt(g, now);
        }

        for (self.siteCookies(target.host)) |*cookie| {
            const applies = cookie.appliesTo(&target, .{
                .same_site = same_site,
                .is_http = opts.is_http,
                .kind = opts.kind,
                .now = now,
            });
            if (!applies) {
                continue;
            }
            cookie.last_access_time = now;
            try f(ctx, cookie);
        }
    }

    fn sendsBefore(a: *const Cookie, b: *const Cookie) bool {
        if (a.path.len != b.path.len) {
            return a.path.len > b.path.len;
        }
        return a.creation_time < b.creation_time;
    }

    pub fn populateFromResponse(self: *Jar, url: [:0]const u8, set_cookie: []const u8) !void {
        return self.populateFromResponseInContext(url, set_cookie, true);
    }

    // `same_site` is true when the response is to a same-site request or a
    // top-level navigation.
    pub fn populateFromResponseInContext(self: *Jar, url: [:0]const u8, set_cookie: []const u8, same_site: bool) !void {
        const c = Cookie.parse(self.allocator, url, set_cookie) catch |err| {
            log.debug(.frame, "cookie parse failed", .{ .raw = set_cookie, .err = err });
            return;
        };

        if (same_site == false and c.same_site != .none) {
            // Cookies that aren't on the same site must have SameSite=None
            log.debug(.frame, "cross-site cookie ignored", .{ .name = c.name, .same_site = c.same_site });
            c.deinit();
            return;
        }

        const now = lp.datetime.timestamp(.real);
        try self.addFromUrl(url, c, now, true);
    }

    fn writeCookie(cookie: *const Cookie, writer: anytype) !void {
        if (cookie.name.len > 0) {
            try writer.writeAll(cookie.name);
            try writer.writeByte('=');
        }
        if (cookie.value.len > 0) {
            try writer.writeAll(cookie.value);
        }
    }
};

fn isCookieExpired(cookie: *const Cookie, now: u64) bool {
    const ce = cookie.expires orelse return false;
    return ce <= @as(f64, @floatFromInt(now));
}

fn areCookiesEqual(a: *const Cookie, b: *const Cookie) bool {
    if (std.mem.eql(u8, a.name, b.name) == false) {
        return false;
    }
    if (std.mem.eql(u8, a.domain, b.domain) == false) {
        return false;
    }
    if (std.mem.eql(u8, a.path, b.path) == false) {
        return false;
    }
    return true;
}

pub fn areSameSite(origin_url: SiteForCookies, target_host: []const u8) bool {
    return switch (origin_url) {
        .none => false,
        .url => |url| areHostsSameSite(URL.getHostname(url), target_host),
    };
}

pub fn areHostsSameSite(target_host: []const u8, origin_host: []const u8) bool {
    // Common case.
    if (std.mem.eql(u8, target_host, origin_host)) {
        return true;
    }
    return std.mem.eql(u8, findSecondLevelDomain(target_host), findSecondLevelDomain(origin_host));
}

// The site of a cookie domain or a host: its registrable domain, like
// Chrome's CookieMonster key. A cookie only applies to hosts with its key.
fn siteKey(domain: []const u8) []const u8 {
    const host = if (domain.len > 0 and domain[0] == '.') domain[1..] else domain;
    // findSecondLevelDomain keeps a single label as is, and Domain=localhost
    // is the one single-label domain parseDomain accepts.
    if (std.mem.endsWith(u8, host, ".localhost")) return "localhost";
    return findSecondLevelDomain(host);
}

fn findSecondLevelDomain(host: []const u8) []const u8 {
    // An IP address is its own site, not one per last two octets.
    if (isIpLiteral(host)) return host;
    var i = std.mem.findScalarLast(u8, host, '.') orelse return host;
    while (true) {
        i = std.mem.findScalarLast(u8, host[0..i], '.') orelse return host;
        const strip = i + 1;
        if (public_suffix_list(host[strip..]) == false) {
            return host[strip..];
        }
    }
}

pub const PreparedUri = struct {
    host: []const u8, // Percent encoded, lower case
    path: []const u8, // Percent encoded
    trustworthy: bool, // May receive Secure cookies

    // init assumes url lifetime exceeds preparedUri one.
    pub fn init(url: [:0]const u8) PreparedUri {
        const host = URL.getHostname(url);
        return .{
            .host = host,
            .path = URL.getPathname(url),
            .trustworthy = URL.isSecure(url) or URL.isLoopbackHost(host),
        };
    }
};

fn trim(str: []const u8) []const u8 {
    return std.mem.trim(u8, str, &std.ascii.whitespace);
}

fn trimLeft(str: []const u8) []const u8 {
    return std.mem.trimStart(u8, str, &std.ascii.whitespace);
}

fn trimRight(str: []const u8) []const u8 {
    return std.mem.trimEnd(u8, str, &std.ascii.whitespace);
}

fn toLower(str: []u8) []u8 {
    for (str, 0..) |c, i| {
        str[i] = std.ascii.toLower(c);
    }
    return str;
}

const test_url = "http://lightpanda.io/";
fn jarHas(jar: *const Jar, name: []const u8) bool {
    var it = jar.iterator();
    while (it.next()) |c| {
        if (std.mem.eql(u8, c.name, name)) return true;
    }
    return false;
}

fn nthCookie(jar: *const Jar, n: usize) *Cookie {
    var it = jar.iterator();
    for (0..n) |_| _ = it.next();
    return it.next().?;
}

const ExpectedCookie = struct {
    name: []const u8,
    value: []const u8,
    path: []const u8,
    domain: []const u8,
    expires: ?f64 = null,
    secure: bool = false,
    http_only: bool = false,
    same_site: Cookie.SameSite = .lax,
};
