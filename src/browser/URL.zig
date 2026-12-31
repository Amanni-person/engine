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

const U = @import("../sys/url.zig");

const Allocator = std.mem.Allocator;

const ResolveOptions = struct {
    /// null = don't encode, "UTF-8" = standard percent encoding,
    /// other charset = encode query string using that charset with NCR fallback.
    encoding: ?[]const u8 = null,
};

pub fn resolve(
    allocator: Allocator,
    base: [:0]const u8,
    source_path: anytype,
    options: ResolveOptions,
) ![:0]const u8 {
    const path = source_path;

    var err: i32 = 0;
    const href = if (options.encoding) |encoding|
        U.url_resolve_with_encoding(base.ptr, base.len, path.ptr, path.len, encoding.ptr, encoding.len, &err)
    else
        U.url_resolve_without_encoding(base.ptr, base.len, path.ptr, path.len, &err);

    if (err != 0) {
        return error.TypeError;
    }
    defer href.deinit();

    return allocator.dupeSentinel(u8, href.slice(), 0);
}

/// Resolves a user-provided "address bar" URL the way curl does. Bare host like
/// `lightpanda.io` has no scheme, so it can't be parsed as an absolute URL.
pub fn resolveNavigation(allocator: Allocator, url: []const u8, options: ResolveOptions) ![:0]const u8 {
    return resolve(allocator, "", url, options) catch |err| switch (err) {
        error.TypeError => {
            const with_scheme = try allocator.printSentinel("http://{s}", .{url}, 0);
            return resolve(allocator, "", with_scheme, options);
        },
        else => return err,
    };
}

/// A base parsed once, for resolving many URLs against it. Can be used to avoid
///  the  reparsing that `resolve` would do.
pub const Base = struct {
    url: *U.Url,
    encoding: []const u8,
    // The base's href without its fragment, owned by `url`.
    document: []const u8,

    /// Null when `base` doesn't parse.
    pub fn init(base: [:0]const u8, encoding: []const u8) ?Base {
        var err: i32 = 0;
        const url = U.url_parse(base.ptr, base.len, &err) orelse return null;
        var ptr: [*]const u8 = undefined;
        var len: usize = 0;
        U.url_to_string(url, &ptr, &len);
        const href = ptr[0..len];
        return .{
            .url = url,
            .encoding = encoding,
            .document = href[0 .. std.mem.findScalar(u8, href, '#') orelse len],
        };
    }

    pub fn deinit(self: Base) void {
        U.url_free(self.url);
    }

    pub fn resolve(self: Base, allocator: Allocator, path: []const u8) ![:0]const u8 {
        if (path.len > 0 and path[0] == '#') {
            // Some pages have _a lot_ of in-page links. These don't need a parser
            return self.withFragment(allocator, path[1..]);
        }

        var err: i32 = 0;
        const href = U.url_resolve_parsed_with_encoding(self.url, path.ptr, path.len, self.encoding.ptr, self.encoding.len, &err);
        if (err != 0) {
            return error.TypeError;
        }
        defer href.deinit();
        return allocator.dupeSentinel(u8, href.slice(), 0);
    }

    fn withFragment(self: Base, allocator: Allocator, raw: []const u8) ![:0]const u8 {
        const fragment = std.mem.trimEnd(u8, raw, &c0_or_space);
        var aw: std.Io.Writer.Allocating = try .initCapacity(allocator, self.document.len + fragment.len + 2);
        const w = &aw.writer;
        try w.writeAll(self.document);
        try w.writeByte('#');
        var start: usize = 0;
        for (fragment, 0..) |c, i| {
            const drop = c == '\t' or c == '\n' or c == '\r';
            const encode = switch (c) {
                0...0x20, '"', '<', '>', '`', 0x7F...0xFF => true,
                else => false,
            };
            if (!drop and !encode) {
                continue;
            }
            try w.writeAll(fragment[start..i]);
            if (!drop) {
                try w.print("%{X:0>2}", .{c});
            }
            start = i + 1;
        }
        try w.writeAll(fragment[start..]);
        return aw.toOwnedSliceSentinel(0);
    }

    const c0_or_space: [0x21]u8 = blk: {
        var chars: [0x21]u8 = undefined;
        for (&chars, 0..) |*c, i| c.* = i;
        break :blk chars;
    };
};

pub fn canParse(url: []const u8, maybe_base: ?[]const u8) bool {
    if (maybe_base) |base| {
        return U.url_can_parse_with_base(base.ptr, base.len, url.ptr, url.len);
    }
    return U.url_can_parse(url.ptr, url.len);
}

/// Percent-encodes everything but the RFC 3986 unreserved characters
/// (A-Z a-z 0-9 - . _ ~), so raw data can be embedded as a query value.
pub fn percentEncodeComponent(allocator: Allocator, value: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(allocator, value.len);
    try std.Uri.Component.percentEncode(&aw.writer, value, isUnreserved);
    return aw.written();
}

fn isUnreserved(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

// https://html.spec.whatwg.org/multipage/urls-and-fetching.html#matches-about:blank
// The scheme is "about" and the path "blank"; the query and fragment can be
// anything, as in about:blank?foo#bar. The URL parser lowercases the scheme,
// but not the path.
pub fn isAboutBlank(url: []const u8) bool {
    const prefix = "about:blank";
    if (url.len < prefix.len) return false;
    if (!std.ascii.eqlIgnoreCase(url[0.."about:".len], "about:")) return false;
    if (!std.mem.eql(u8, url["about:".len..prefix.len], "blank")) return false;
    if (url.len == prefix.len) return true;
    return url[prefix.len] == '?' or url[prefix.len] == '#';
}

// For an unresolved URL, e.g. an attribute: the URL parser strips leading C0
// controls and spaces, and the scheme is case-insensitive.
pub fn isJavascriptUrl(url: []const u8) bool {
    var i: usize = 0;
    while (i < url.len and url[i] <= ' ') : (i += 1) {}
    return std.ascii.startsWithIgnoreCase(url[i..], "javascript:");
}

pub fn isFetchable(url: []const u8) bool {
    const protocol = getProtocol(url);
    inline for (.{ "about:", "blob:", "data:", "file:", "http:", "https:" }) |scheme| {
        if (std.ascii.eqlIgnoreCase(protocol, scheme)) {
            return true;
        }
    }
    return false;
}

pub fn isCompleteHTTPUrl(url: []const u8) bool {
    if (url.len < 3) { // Minimum is "x://"
        return false;
    }

    // very common case
    if (url[0] == '/') {
        return false;
    }

    // blob: and data: URLs are complete but don't follow scheme:// pattern
    if (std.mem.startsWith(u8, url, "blob:") or std.mem.startsWith(u8, url, "data:")) {
        return true;
    }

    // Check if there's a scheme (protocol) ending with ://
    const colon_pos = std.mem.findScalar(u8, url, ':') orelse return false;

    // Check if it's followed by //
    if (colon_pos + 2 >= url.len or url[colon_pos + 1] != '/' or url[colon_pos + 2] != '/') {
        return false;
    }

    // Validate that everything before the colon is a valid scheme
    // A scheme must start with a letter and contain only letters, digits, +, -, .
    if (colon_pos == 0) {
        return false;
    }

    const scheme = url[0..colon_pos];
    if (!std.ascii.isAlphabetic(scheme[0])) {
        return false;
    }

    for (scheme[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') {
            return false;
        }
    }

    return true;
}

pub fn getUsername(raw: [:0]const u8) []const u8 {
    const user_info = getUserInfo(raw) orelse return "";
    const pos = std.mem.findScalarPos(u8, user_info, 0, ':') orelse return user_info;
    return user_info[0..pos];
}

pub fn getPassword(raw: [:0]const u8) []const u8 {
    const user_info = getUserInfo(raw) orelse return "";
    const pos = std.mem.findScalarPos(u8, user_info, 0, ':') orelse return "";
    return user_info[pos + 1 ..];
}

pub fn getPathname(raw: [:0]const u8) []const u8 {
    const protocol_end = std.mem.find(u8, raw, "://");

    // Handle scheme:path URLs like about:blank (no "://")
    if (protocol_end == null) {
        const colon_pos = std.mem.findScalar(u8, raw, ':') orelse return "";
        const path = raw[colon_pos + 1 ..];
        const query_or_hash = std.mem.findAny(u8, path, "?#") orelse path.len;
        return path[0..query_or_hash];
    }

    const path_start = std.mem.findScalarPos(u8, raw, protocol_end.? + 3, '/') orelse raw.len;

    const query_or_hash_start = std.mem.findAnyPos(u8, raw, path_start, "?#") orelse raw.len;

    if (path_start >= query_or_hash_start) {
        return "/";
    }

    return raw[path_start..query_or_hash_start];
}

pub fn getProtocol(raw: []const u8) []const u8 {
    const pos = std.mem.findScalarPos(u8, raw, 0, ':') orelse return "";
    return raw[0 .. pos + 1];
}

pub fn isRemoteScheme(raw: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(raw, "http:") or std.ascii.startsWithIgnoreCase(raw, "https:");
}

pub fn isSecure(raw: []const u8) bool {
    return std.mem.startsWith(u8, raw, "https:") or std.mem.startsWith(u8, raw, "wss:");
}

/// Cryptographic scheme or loopback host. Browsers let such origins use
/// secure-only features (Secure cookies, prefixed cookie names) so that
/// plain-http local development behaves like production.
pub fn isPotentiallyTrustworthy(raw: []const u8) bool {
    return isSecure(raw) or isLoopbackHost(getHostname(raw));
}

/// Chromium's net::IsLocalhost. Takes a hostname as returned by
/// `getHostname`: no port, IPv6 literals still bracketed.
pub fn isLoopbackHost(hostname: []const u8) bool {
    const host = std.mem.trimEnd(u8, hostname, ".");
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.endsWithIgnoreCase(host, ".localhost")) {
        return true;
    }
    const address = std.Io.net.IpAddress.parseLiteral(host) catch return false;
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| std.mem.eql(u8, &ip6.bytes, &(@as([15]u8, @splat(0)) ++ [_]u8{1})),
    };
}

/// Whether `hostname` is `suffix` or one of its subdomains.
pub fn isSubdomainOf(hostname: []const u8, suffix: []const u8) bool {
    if (hostname.len == suffix.len) return std.mem.eql(u8, hostname, suffix);
    if (hostname.len < suffix.len + 1) return false;
    const at = hostname.len - suffix.len;
    return hostname[at - 1] == '.' and std.mem.eql(u8, hostname[at..], suffix);
}

pub fn getHostname(raw: []const u8) []const u8 {
    const host = getHost(raw);
    const port_sep = findPortSeparator(host) orelse return host;
    return host[0..port_sep];
}

// Like getHostname, but for an origin serialization ("scheme://host[:port]"),
// which is not necessarily sentinel-terminated. Used where the document's host
// must come from its (possibly inherited) origin rather than its URL — e.g. an
// about:blank iframe whose url stays "about:blank" but whose origin is the
// parent's.
pub fn getOriginHostname(origin: []const u8) []const u8 {
    const host = getHost(origin);
    const port_sep = findPortSeparator(host) orelse return host;
    return host[0..port_sep];
}

pub fn getPort(raw: []const u8) []const u8 {
    const host = getHost(raw);
    const port_sep = findPortSeparator(host) orelse return "";
    return host[port_sep + 1 ..];
}

// Finds the colon separating host from port, handling IPv6 bracket notation.
// For IPv6 like "[::1]:8080", returns position of ":" after "]".
// For IPv6 like "[::1]" (no port), returns null.
// For regular hosts, returns position of last ":" if followed by digits.
fn findPortSeparator(host: []const u8) ?usize {
    if (host.len > 0 and host[0] == '[') {
        // IPv6: find closing bracket, port separator must be after it
        const bracket_end = std.mem.findScalar(u8, host, ']') orelse return null;
        if (bracket_end + 1 < host.len and host[bracket_end + 1] == ':') {
            return bracket_end + 1;
        }
        return null;
    }

    // Regular host: find last colon and verify it's followed by digits
    const pos = std.mem.findScalarLast(u8, host, ':') orelse return null;
    if (pos + 1 >= host.len) return null;

    for (host[pos + 1 ..]) |c| {
        if (c < '0' or c > '9') return null;
    }
    return pos;
}

pub fn getSearch(raw: [:0]const u8) []const u8 {
    const end = std.mem.findScalar(u8, raw, '#') orelse raw.len;
    const pos = std.mem.findScalar(u8, raw[0..end], '?') orelse return "";
    return raw[pos..end];
}

pub fn getHash(raw: [:0]const u8) []const u8 {
    const start = std.mem.findScalarPos(u8, raw, 0, '#') orelse return "";
    return raw[start..];
}

pub fn getOrigin(allocator: Allocator, raw: [:0]const u8) !?[]const u8 {
    const scheme_end = std.mem.find(u8, raw, "://") orelse return null;

    // Only HTTP and HTTPS schemes have origins
    const protocol = raw[0 .. scheme_end + 1];
    if (!std.mem.eql(u8, protocol, "http:") and !std.mem.eql(u8, protocol, "https:")) {
        return null;
    }

    const auth = parseAuthority(raw) orelse return null;
    const has_user_info = auth.has_user_info;
    const authority_end = auth.host_end;

    // Check for port in the host:port section
    const host_part = auth.getHost(raw);
    if (std.mem.findScalarLast(u8, host_part, ':')) |colon_pos_in_host| {
        const port = host_part[colon_pos_in_host + 1 ..];

        // Validate it's actually a port (all digits)
        for (port) |c| {
            if (c < '0' or c > '9') {
                // Not a port (probably IPv6)
                if (has_user_info) {
                    // Need to allocate to exclude user info
                    return try allocator.print("{s}//{s}", .{ raw[0 .. scheme_end + 1], host_part });
                }
                // Can return a slice
                return raw[0..authority_end];
            }
        }

        // Check if it's a default port that should be excluded from origin
        const is_default =
            (std.mem.eql(u8, protocol, "http:") and std.mem.eql(u8, port, "80")) or
            (std.mem.eql(u8, protocol, "https:") and std.mem.eql(u8, port, "443"));

        if (is_default or has_user_info) {
            // Need to allocate to build origin without default port and/or user info
            const hostname = host_part[0..colon_pos_in_host];
            if (is_default) {
                return try allocator.print("{s}//{s}", .{ protocol, hostname });
            } else {
                return try allocator.print("{s}//{s}", .{ protocol, host_part });
            }
        }
    } else if (has_user_info) {
        // No port, but has user info - need to allocate
        return try allocator.print("{s}//{s}", .{ raw[0 .. scheme_end + 1], host_part });
    }

    // Common case: no user info, no default port - return slice (zero allocation!)
    return raw[0..authority_end];
}

pub fn isSameOrigin(url: []const u8, origin: []const u8) bool {
    const url_proto = getProtocol(url);
    const origin_proto = getProtocol(origin);
    if (!std.mem.eql(u8, url_proto, origin_proto)) return false;
    if (!std.mem.eql(u8, getHostname(url), getHostname(origin))) return false;
    return std.mem.eql(u8, effectivePort(url_proto, getPort(url)), effectivePort(origin_proto, getPort(origin)));
}

// https://url.spec.whatwg.org/#special-scheme
// Schemes are lowercase, without the ":".
pub const special_schemes = [_][]const u8{ "http", "https", "ws", "wss", "ftp", "file" };

pub fn isSpecialScheme(scheme: []const u8) bool {
    for (special_schemes) |s| {
        if (std.mem.eql(u8, s, scheme)) {
            return true;
        }
    }
    return false;
}

const default_ports = std.StaticStringMap([]const u8).initComptime(.{
    .{ "http", "80" },
    .{ "https", "443" },
    .{ "ws", "80" },
    .{ "wss", "443" },
    .{ "ftp", "21" },
});

// https://url.spec.whatwg.org/#default-port
pub fn defaultPort(scheme: []const u8) ?[]const u8 {
    return default_ports.get(scheme);
}

fn effectivePort(protocol: []const u8, port: []const u8) []const u8 {
    if (port.len > 0) return port;
    if (std.mem.eql(u8, protocol, "https:")) return "443";
    if (std.mem.eql(u8, protocol, "http:")) return "80";
    return "";
}

fn getUserInfo(raw: [:0]const u8) ?[]const u8 {
    const auth = parseAuthority(raw) orelse return null;
    if (!auth.has_user_info) return null;

    // User info is from authority_start to host_start - 1 (excluding the @)
    const scheme_end = std.mem.find(u8, raw, "://").?;
    const authority_start = scheme_end + 3;
    return raw[authority_start .. auth.host_start - 1];
}

pub fn getHost(raw: []const u8) []const u8 {
    const auth = parseAuthority(raw) orelse return "";
    return auth.getHost(raw);
}

// Returns true if these two URLs point to the same document.
pub fn eqlDocument(first: [:0]const u8, second: [:0]const u8) bool {
    // First '#' signifies the start of the fragment.
    const first_hash_index = std.mem.findScalar(u8, first, '#') orelse first.len;
    const second_hash_index = std.mem.findScalar(u8, second, '#') orelse second.len;
    return std.mem.eql(u8, first[0..first_hash_index], second[0..second_hash_index]);
}

// The URL component setters (HTMLHyperlinkElementUtils) go through rust-url,
// like the URL object, so a value it rejects leaves `current` unchanged.
fn applySetter(current: [:0]const u8, allocator: Allocator, setter: anytype, args: anytype) ![:0]const u8 {
    var err: i32 = 0;
    const url = U.url_parse(current.ptr, current.len, &err) orelse return current;
    defer U.url_free(url);

    _ = @call(.auto, setter, .{url} ++ args);

    var out: [*]const u8 = undefined;
    var len: usize = 0;
    U.url_to_string(url, &out, &len);
    return allocator.dupeSentinel(u8, out[0..len], 0);
}

pub fn setProtocol(current: [:0]const u8, value: []const u8, allocator: Allocator) ![:0]const u8 {
    return applySetter(current, allocator, U.url_set_scheme, .{ value.ptr, value.len });
}

pub fn setHost(current: [:0]const u8, value: []const u8, allocator: Allocator) ![:0]const u8 {
    return applySetter(current, allocator, U.url_set_host, .{ value.ptr, value.len });
}

pub fn setHostname(current: [:0]const u8, value: []const u8, allocator: Allocator) ![:0]const u8 {
    return applySetter(current, allocator, U.url_set_hostname, .{ value.ptr, value.len });
}

pub fn setPort(current: [:0]const u8, value: []const u8, allocator: Allocator) ![:0]const u8 {
    return applySetter(current, allocator, U.url_set_port, .{ value.ptr, value.len });
}

pub fn setPathname(current: [:0]const u8, value: []const u8, allocator: Allocator) ![:0]const u8 {
    return applySetter(current, allocator, U.url_set_path, .{ value.ptr, value.len });
}

pub fn setSearch(current: [:0]const u8, value: []const u8, allocator: Allocator) ![:0]const u8 {
    if (value.len == 0) {
        return applySetter(current, allocator, U.url_set_query_to_null, .{});
    }
    const query = if (value[0] == '?') value[1..] else value;
    return applySetter(current, allocator, U.url_set_query, .{ query.ptr, query.len });
}

pub fn setHash(current: [:0]const u8, value: []const u8, allocator: Allocator) ![:0]const u8 {
    if (value.len == 0) {
        return applySetter(current, allocator, U.url_set_fragment_to_null, .{});
    }
    const fragment = if (value[0] == '#') value[1..] else value;
    return applySetter(current, allocator, U.url_set_fragment, .{ fragment.ptr, fragment.len });
}

pub fn setUsername(current: [:0]const u8, value: []const u8, allocator: Allocator) ![:0]const u8 {
    return applySetter(current, allocator, U.url_set_username, .{ value.ptr, value.len });
}

pub fn setPassword(current: [:0]const u8, value: []const u8, allocator: Allocator) ![:0]const u8 {
    return applySetter(current, allocator, U.url_set_password, .{ value.ptr, value.len });
}

/// Replaces the query of `url` with `query` and keeps its fragment.
pub fn setQuery(arena: Allocator, url: []const u8, query: []const u8) ![:0]const u8 {
    const hash_start = std.mem.findScalar(u8, url, '#') orelse url.len;
    const query_start = std.mem.findScalar(u8, url[0..hash_start], '?') orelse hash_start;
    return arena.printSentinel("{s}?{s}{s}", .{ url[0..query_start], query, url[hash_start..] }, 0);
}

pub fn getRobotsUrl(arena: Allocator, url: [:0]const u8) ![:0]const u8 {
    const origin = try getOrigin(arena, url) orelse return error.NoOrigin;
    return try arena.printSentinel(
        "{s}/robots.txt",
        .{origin},
        0,
    );
}

pub fn unescape(arena: Allocator, input: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, input, '%') == null) {
        return input;
    }

    var result = try std.ArrayList(u8).initCapacity(arena, input.len);

    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            const hex = input[i + 1 .. i + 3];
            const byte = std.fmt.parseInt(u8, hex, 16) catch {
                result.appendAssumeCapacity(input[i]);
                i += 1;
                continue;
            };
            result.appendAssumeCapacity(byte);
            i += 3;
        } else {
            result.appendAssumeCapacity(input[i]);
            i += 1;
        }
    }

    return result.items;
}

pub fn stripFragment(url: []const u8) []const u8 {
    return url[0 .. std.mem.findScalar(u8, url, '#') orelse url.len];
}

const AuthorityInfo = struct {
    host_start: usize,
    host_end: usize,
    has_user_info: bool,

    fn getHost(self: AuthorityInfo, raw: []const u8) []const u8 {
        return raw[self.host_start..self.host_end];
    }
};

// Parses the authority component of a URL, correctly handling userinfo.
// Returns null if the URL doesn't have a valid scheme (no "://").
// SECURITY: Only looks for @ within the authority portion (before /?#)
// to prevent path-based @ injection attacks.
fn parseAuthority(raw: []const u8) ?AuthorityInfo {
    const scheme_end = std.mem.find(u8, raw, "://") orelse return null;
    const authority_start = scheme_end + 3;

    // Find end of authority FIRST (start of path/query/fragment,
    // a NUL/CR/LF/TAB, or end of string).
    const authority_end = if (std.mem.findAny(u8, raw[authority_start..], "/?#\x00\r\n\t")) |end|
        authority_start + end
    else
        raw.len;

    // Only look for @ within the authority portion, not in path/query/fragment
    const authority_portion = raw[authority_start..authority_end];
    if (std.mem.find(u8, authority_portion, "@")) |pos| {
        return .{
            .host_start = authority_start + pos + 1,
            .host_end = authority_end,
            .has_user_info = true,
        };
    }

    return .{
        .host_start = authority_start,
        .host_end = authority_end,
        .has_user_info = false,
    };
}
