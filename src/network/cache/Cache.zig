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

const Http = @import("../http.zig");

const SqliteCache = @import("SqliteCache.zig");

pub var noop: Cache = .{ .kind = .noop };

const log = lp.log;

/// A browser-wide cache for resources across the network.
/// This mostly conforms to RFC9111 with regards to caching behavior.
pub const Cache = @This();

kind: union(enum) {
    noop: void,
    sqlite: SqliteCache,
},
/// Act as a private cache (RFC 9111): store Set-Cookie responses (with it
/// stripped) and responses marked private or sent with Authorization.
private_cache: bool = false,

pub fn init(allocator: std.mem.Allocator, config: *const lp.Config) !Cache {
    const cache_path = config.httpCacheDir() orelse {
        return .{ .kind = .noop };
    };

    const sqlite = SqliteCache.init(
        allocator,
        .{ .path = cache_path },
        config.httpCacheEntryLimit(),
        config.experimentalFeatures().privatecache,
    ) catch |err| {
        log.err(.cache, "failed to init", .{
            .kind = "SqliteCache",
            .path = cache_path,
            .err = err,
        });
        return err;
    };

    return .{
        .kind = .{ .sqlite = sqlite },
        .private_cache = config.experimentalFeatures().privatecache,
    };
}

pub fn deinit(self: *Cache) void {
    return switch (self.kind) {
        .noop => {},
        inline else => |*c| c.deinit(),
    };
}

pub fn active(self: *Cache) ?*Cache {
    return switch (self.kind) {
        .noop => null,
        inline else => self,
    };
}

pub fn get(self: *Cache, arena: std.mem.Allocator, body_allocator: std.mem.Allocator, req: CacheGetRequest) !CacheGetResult {
    return switch (self.kind) {
        .noop => .miss,
        inline else => |*c| c.get(arena, body_allocator, req),
    };
}

/// Stores the response if it is cacheable; returns whether it did. The
/// candidate's names and values only need to outlive the call.
pub fn put(self: *Cache, arena: std.mem.Allocator, candidate: CacheCandidate, body: []const u8) !bool {
    switch (self.kind) {
        .noop => return false,
        inline else => |*c| {
            const req = try tryCache(arena, candidate, self.private_cache) orelse return false;
            log.debug(.cache, "put", .{ .put = req });
            try c.put(req, body);
            return true;
        },
    }
}

pub fn putScriptCache(self: *Cache, url: []const u8, body: []const u8, bytes: []const u8, muted: bool) !void {
    return switch (self.kind) {
        .noop => {},
        inline else => |*c| c.putScriptCache(url, body, bytes, muted),
    };
}

pub fn evict(self: *Cache, url: []const u8) void {
    return switch (self.kind) {
        .noop => {},
        inline else => |*c| c.evict(url),
    };
}

pub fn renew(self: *Cache, arena: std.mem.Allocator, req: RenewResponse) !void {
    switch (self.kind) {
        .noop => {},
        inline else => |*c| {
            // The 304's headers replace the stored ones, so its Set-Cookie
            // would be stored too.
            var renewed = req;
            renewed.headers = try withoutSetCookie(arena, req.headers);
            return c.renew(arena, renewed);
        },
    }
}

pub fn clear(self: *Cache) !void {
    return switch (self.kind) {
        .noop => {},
        inline else => |*c| c.clear(),
    };
}

pub fn maintenance(self: *Cache, now: u64) void {
    return switch (self.kind) {
        .noop => {},
        inline else => |*c| c.maintenance(now),
    };
}

/// RFC 9111 delta-seconds values larger than this are capped rather than
/// rejected (§1.2.2). Capping also keeps the value safely castable to i64
/// for freshness arithmetic and storage.
const max_delta_seconds: u64 = 2147483648;

fn parseDeltaSeconds(value: []const u8) ?u64 {
    const seconds = std.fmt.parseInt(u64, value, 10) catch |err| switch (err) {
        error.Overflow => return max_delta_seconds,
        error.InvalidCharacter => return null,
    };
    return @min(seconds, max_delta_seconds);
}

const CacheControl = struct {
    max_age: u64,
    must_revalidate: bool = false,
};

pub const ResponseDirectives = struct {
    no_store: bool = false,
    no_cache: bool = false,
    private: bool = false,
    public: bool = false,
    must_revalidate: bool = false,
    max_age: ?u64 = null,
    s_maxage: ?u64 = null,

    pub fn parse(value: []const u8) ResponseDirectives {
        var directives: ResponseDirectives = .{};

        var iter = std.mem.splitScalar(u8, value, ',');
        while (iter.next()) |part| {
            const directive = std.mem.trim(u8, part, &std.ascii.whitespace);

            // We only care about argument for max-age/s-maxage. For something like
            // `no-cache="set-cookie"` we ignore it and just treat it as "no-cache"
            // which is on the safe side.
            const name, const argument = if (std.mem.findScalar(u8, directive, '=')) |i|
                .{ directive[0..i], directive[i + 1 ..] }
            else
                .{ directive, "" };

            if (std.ascii.eqlIgnoreCase(name, "no-store")) {
                directives.no_store = true;
            } else if (std.ascii.eqlIgnoreCase(name, "no-cache")) {
                directives.no_cache = true;
            } else if (std.ascii.eqlIgnoreCase(name, "private")) {
                directives.private = true;
            } else if (std.ascii.eqlIgnoreCase(name, "public")) {
                directives.public = true;
            } else if (std.ascii.eqlIgnoreCase(name, "must-revalidate")) {
                directives.must_revalidate = true;
            } else if (std.ascii.eqlIgnoreCase(name, "max-age")) {
                directives.max_age = parseDeltaSeconds(argument);
            } else if (std.ascii.eqlIgnoreCase(name, "s-maxage")) {
                directives.s_maxage = parseDeltaSeconds(argument);
            }
        }

        return directives;
    }
};

pub const CacheGetRequest = struct {
    url: []const u8,
    timestamp: u64,
    request_headers: []const Http.Header,
};

pub const CachePutRequest = struct {
    url: [:0]const u8,
    content_type: []const u8,
    private: bool,

    status: u16,
    stored_at: u64,
    age_at_store: u64,

    cache_control: CacheControl,
    /// Response Headers
    headers: []const Http.Header,
    /// Request Headers, which the response's Vary may name.
    request_headers: []const Http.Header,

    // Validators for conditional requests.
    etag: ?[]const u8 = null,
    last_modified: ?[]const u8 = null,

    pub fn format(self: CachePutRequest, writer: *std.Io.Writer) !void {
        try writer.print("url={s} | status={d} | content_type={s} | max_age={d} | etag={s} | last-modified={s} | vary=[", .{
            self.url,
            self.status,
            self.content_type,
            self.cache_control.max_age,
            self.etag orelse "null",
            self.last_modified orelse "null",
        });

        // Logging all headers gets pretty verbose...
        // so we just log the Vary ones that matter for caching.

        var sep: []const u8 = "";
        for (self.headers) |hdr| {
            if (std.mem.eql(u8, hdr.name, "vary")) {
                try writer.print("{s}{s}", .{ sep, hdr.value });
                sep = ", ";
            }
        }
        try writer.print("]", .{});
    }
};

pub const RenewResponse = struct {
    url: []const u8,
    timestamp: u64,
    headers: []const Http.Header,
    /// Request Headers of the revalidation, which the merged Vary may name.
    request_headers: []const Http.Header,

    // What a revalidation response tells us about the cache entry (a null
    // value means: we were told nothing, keep what we have)
    pub const Directive = struct {
        timestamp: u64,
        age_at_store: u64,
        max_age: ?u64,
        must_revalidate: ?bool,
        content_type: ?[]const u8,
        etag: ?[]const u8,
        last_modified: ?[]const u8,
    };

    pub fn directive(self: RenewResponse) Directive {
        const response: ResponseHeaders = .parse(self.headers);
        const cache_control = explicitFreshness(self.timestamp, response.directives, response.expires, response.date);

        return .{
            .timestamp = self.timestamp,
            .age_at_store = if (response.age) |a| parseDeltaSeconds(a) orelse 0 else 0,
            .max_age = if (cache_control) |cc| cc.max_age else null,
            .must_revalidate = if (cache_control) |cc| cc.must_revalidate else null,
            .content_type = response.content_type,
            .etag = response.etag,
            .last_modified = response.last_modified,
        };
    }
};

const CachedData = union(enum) {
    // Allocated with the `body_allocator` given to `get`.
    buffer: []u8,

    pub fn deinit(self: CachedData, body_allocator: std.mem.Allocator) void {
        switch (self) {
            .buffer => |buf| body_allocator.free(buf),
        }
    }

    pub fn format(self: CachedData, writer: *std.Io.Writer) !void {
        switch (self) {
            .buffer => |buf| try writer.print("buffer({d} bytes)", .{buf.len}),
        }
    }
};

pub const CacheGetResult = union(enum) {
    // Fresh / Usable as is.
    hit: CachedResponse,
    /// Stale but has proper revalidators. Caller should make a conditional request and then
    /// renew or put depending on Response.
    revalidate: CachedResponse,
    /// Cache Miss.
    miss,
    /// Stale entry with no revalidators. Must call `evict()` and should be treated as a miss.
    stale,
};

pub const CachedResponse = struct {
    status: u16,
    content_type: []const u8,
    etag: ?[]const u8,
    last_modified: ?[]const u8,
    headers: []const Http.Header,
    script_cache: ?[]const u8 = null,
    // The `muted` the script_cache bytes were compiled with. See
    // HttpClient.ScriptCache.muted.
    script_cache_muted: bool = false,
    data: CachedData,

    pub fn format(self: *const CachedResponse, writer: *std.Io.Writer) !void {
        try writer.print("status={d} | content_type={s} | etag={s} | last-modified={s} | ", .{
            self.status,
            self.content_type,
            self.etag orelse "null",
            self.last_modified orelse "null",
        });
        try self.data.format(writer);
    }
};

// Cache-related headers (for storing a new one and/or renewing)
const ResponseHeaders = struct {
    directives: ResponseDirectives = .{},
    content_type: ?[]const u8 = null,
    date: ?[]const u8 = null,
    expires: ?[]const u8 = null,
    vary: ?[]const u8 = null,
    age: ?[]const u8 = null,
    etag: ?[]const u8 = null,
    last_modified: ?[]const u8 = null,
    has_set_cookie: bool = false,

    fn parse(headers: []const Http.Header) ResponseHeaders {
        var self: ResponseHeaders = .{};

        for (headers) |h| {
            switch (h.name.len) {
                3 => if (std.mem.eql(u8, h.name, "age")) {
                    self.age = h.value;
                },
                4 => {
                    if (std.mem.eql(u8, h.name, "date")) {
                        self.date = h.value;
                    } else if (std.mem.eql(u8, h.name, "etag")) {
                        self.etag = h.value;
                    } else if (std.mem.eql(u8, h.name, "vary")) {
                        self.vary = h.value;
                    }
                },
                7 => if (std.mem.eql(u8, h.name, "expires")) {
                    self.expires = h.value;
                },
                10 => if (std.mem.eql(u8, h.name, "set-cookie")) {
                    self.has_set_cookie = true;
                },
                12 => if (std.mem.eql(u8, h.name, "content-type")) {
                    self.content_type = h.value;
                },
                13 => {
                    if (std.mem.eql(u8, h.name, "cache-control")) {
                        self.directives = .parse(h.value);
                    } else if (std.mem.eql(u8, h.name, "last-modified")) {
                        self.last_modified = h.value;
                    }
                },
                else => {},
            }
        }

        return self;
    }
};

pub const CacheCandidate = struct {
    timestamp: u64,
    url: [:0]const u8,
    status: u16,
    content_type: ?[]const u8, // from ResponseHead, can be truncated
    headers: []const Http.Header,
    request_headers: []const Http.Header, // needed for vary headers
};

fn explicitFreshness(timestamp: u64, directives: ResponseDirectives, expires_: ?[]const u8, date: ?[]const u8) ?CacheControl {
    if (directives.no_cache) {
        // Storable, but every use has to revalidate first.
        return .{ .max_age = directives.max_age orelse 0, .must_revalidate = true };
    }

    // The value Chrome/Firefox would use...
    const lifetime = directives.max_age orelse expiresLifetime(timestamp, expires_, date);

    // ... but our store is shared across session, so we also behave like a
    // shared cache, a shared cache that the user can't purge (like their own CDN)
    // So, we'll consider s-maxage, but it can only shorten the value
    const max_age = lifetime orelse directives.s_maxage orelse return null;
    return .{ .max_age = @min(max_age, directives.s_maxage orelse max_age) };
}

fn expiresLifetime(timestamp: u64, expires_: ?[]const u8, date: ?[]const u8) ?u64 {
    const expires = expires_ orelse return null;

    // an unparsable value is considered expired
    const expires_at = parseHttpDate(expires) orelse return 0;
    const sent_at = if (date) |d| parseHttpDate(d) orelse @as(i64, @intCast(timestamp)) else @as(i64, @intCast(timestamp));
    if (expires_at <= sent_at) {
        return 0;
    }
    return @min(@as(u64, @intCast(expires_at - sent_at)), max_delta_seconds);
}

fn tryCache(arena: std.mem.Allocator, candidate: CacheCandidate, private_cache: bool) !?CachePutRequest {
    const url = candidate.url;
    const status = candidate.status;
    const response: ResponseHeaders = .parse(candidate.headers);

    if (status == 206 or status == 401 or status == 407 or (status >= 300 and status < 400)) {
        // TODO
        // Could be cached, but HttpClient doesn't handle this correctly, it
        // just writes the response instead of actually processing it.
        log.debug(.cache, "no store", .{ .url = url, .code = status, .reason = "status" });
        return null;
    }

    var private: bool = false;

    if (response.has_set_cookie) {
        if (private_cache) {
            private = true;
        } else {
            log.debug(.cache, "no store", .{ .url = url, .reason = "has_cookies" });
            return null;
        }
    }

    // RFC 9111 §3.5: a shared cache may store a response to a request that
    // had an Authorization header only if the response is marked public,
    // s-maxage, or must-revalidate. Lookups for such requests are otherwise
    // unrestricted; an origin answering per-user sends Vary: Authorization.
    const request_has_authorization = for (candidate.request_headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) break true;
    } else false;

    if (request_has_authorization) {
        if (private_cache) {
            private = true;
        } else {
            const d = response.directives;
            if (!(d.public or d.s_maxage != null or d.must_revalidate)) {
                log.debug(.cache, "no store", .{ .url = url, .reason = "has_authorization" });
                return null;
            }
        }
    }

    if (response.vary) |v| if (std.mem.eql(u8, v, "*")) {
        log.debug(.cache, "no store", .{ .url = url, .vary = v, .reason = "vary" });
        return null;
    };

    const cc: CacheControl = blk: {
        const directives = response.directives;
        // "private" bars shared cache, which is how our caching works - tied
        // to the app while the cookie jar is on the Session.
        if (directives.no_store) {
            break :blk null;
        }

        if (directives.private) {
            if (private_cache) {
                private = true;
            } else {
                break :blk null;
            }
        }

        const timestamp = candidate.timestamp;
        if (explicitFreshness(timestamp, directives, response.expires, response.date)) |cc| {
            if (cc.max_age == 0 and !cc.must_revalidate) {
                // Already stale on arrival, with nothing to revalidate it against.
                break :blk null;
            }
            break :blk cc;
        }

        if (!heuristicallyCacheable(status) and !directives.public) {
            // Need a cacheable status and a public cache to use heuristic caching
            break :blk null;
        }
        // also need a last_modified
        const last_modified = response.last_modified orelse break :blk null;
        const lifetime = heuristicLifetime(last_modified, timestamp);
        break :blk if (lifetime == 0) null else CacheControl{ .max_age = lifetime };
    } orelse {
        log.debug(.cache, "no store", .{
            .url = url,
            .reason = "not fresh",
            .expires = response.expires orelse "null",
            .last_modified = response.last_modified orelse "null",
        });
        return null;
    };

    // get() treats must_revalidate as always-expired, so without validators
    // the entry could never be served, only purged.
    if (cc.must_revalidate and response.etag == null and response.last_modified == null) {
        log.debug(.cache, "no store", .{ .url = url, .reason = "must_revalidate without validators" });
        return null;
    }

    return .{
        .url = try arena.dupeSentinel(u8, url, 0),
        .content_type = if (candidate.content_type) |ct| try arena.dupe(u8, ct) else "application/octet-stream",
        .private = if (private_cache) private else false,
        .status = status,
        .stored_at = candidate.timestamp,
        .age_at_store = if (response.age) |a| parseDeltaSeconds(a) orelse 0 else 0,
        .cache_control = cc,
        .headers = if (private_cache) try withoutSetCookie(arena, candidate.headers) else candidate.headers,
        .request_headers = candidate.request_headers,
        .etag = if (response.etag) |e| try arena.dupe(u8, e) else null,
        .last_modified = if (response.last_modified) |lm| try arena.dupe(u8, lm) else null,
    };
}

// Returns `headers` itself when it has no Set-Cookie.
fn withoutSetCookie(arena: std.mem.Allocator, headers: []const Http.Header) ![]const Http.Header {
    for (headers) |h| {
        if (std.mem.eql(u8, h.name, "set-cookie")) {
            break;
        }
    } else {
        // doesn't have a set-cookie
        return headers;
    }

    var kept: std.ArrayList(Http.Header) = try .initCapacity(arena, headers.len - 1);
    for (headers) |h| {
        // the index we found above could be just the first of many
        if (std.mem.eql(u8, h.name, "set-cookie") == false) {
            kept.appendAssumeCapacity(h);
        }
    }
    return kept.items;
}

fn heuristicallyCacheable(status: u16) bool {
    return switch (status) {
        // tryCache discards 206 and redirects, so skip them early here
        200, 203, 204, 404, 405, 410, 414, 501 => true,
        else => false,
    };
}

/// RFC 9111 §4.2.2 suggests 10% of the interval since Last-Modified. The cap
/// keeps a document that has not changed in years from being held forever.
fn heuristicLifetime(last_modified: []const u8, now: u64) u64 {
    const modified_at = parseHttpDate(last_modified) orelse return 0;
    const now_seconds: i64 = @intCast(now);
    if (modified_at >= now_seconds) {
        return 0;
    }
    const heuristic_max_age: u64 = 86400;
    return @min(@as(u64, @intCast(now_seconds - modified_at)) / 10, heuristic_max_age);
}

fn parseHttpDate(value: []const u8) ?i64 {
    const date_time = lp.datetime.DateTime.parse(value, .rfc822) catch return null;
    return date_time.unix(.seconds);
}

// 2026-09-21T07:00:00Z, so that the HTTP-dates below land on either side of it.
const test_now: u64 = 1789974000;

/// Spells a response out as the header list `tryCache` reads it from.
const TestResponse = struct {
    status: u16 = 200,
    cache_control: ?[]const u8 = null,
    expires: ?[]const u8 = null,
    date: ?[]const u8 = null,
    etag: ?[]const u8 = null,
    last_modified: ?[]const u8 = null,
    set_cookie: ?[]const u8 = null,
    set_cookie_mode: bool = false,

    fn run(self: TestResponse, arena: std.mem.Allocator) !?CachePutRequest {
        var headers: std.ArrayList(Http.Header) = .empty;
        inline for (.{
            .{ "cache-control", self.cache_control },
            .{ "expires", self.expires },
            .{ "date", self.date },
            .{ "etag", self.etag },
            .{ "last-modified", self.last_modified },
            .{ "set-cookie", self.set_cookie },
        }) |field| {
            if (field[1]) |value| {
                try headers.append(arena, .{ .name = field[0], .value = value });
            }
        }

        return tryCache(arena, .{
            .timestamp = test_now,
            .url = "https://example.com",
            .status = self.status,
            .content_type = "text/html",
            .headers = headers.items,
            .request_headers = &.{},
        }, self.set_cookie_mode);
    }
};
