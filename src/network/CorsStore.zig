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

const ClockCache = @import("../ClockCache.zig").ClockCache;

const http = @import("http.zig");
const isSafelistedMethod = @import("CorsGate.zig").isSafelistedMethod;

const CorsStore = @This();

pub const Key = struct {
    origin: []const u8,
    target: []const u8,
    credentials: bool,

    /// Serializes into a single string suitable as a ClockCache key.
    fn build(self: Key, allocator: std.mem.Allocator) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);

        try buf.appendSlice(allocator, self.origin);
        try buf.append(allocator, 0);
        try buf.appendSlice(allocator, self.target);
        try buf.append(allocator, 0);
        try buf.append(allocator, @intFromBool(self.credentials));

        return buf.toOwnedSlice(allocator);
    }
};

pub const Entry = struct {
    methods_wildcard: bool,
    methods: std.EnumSet(http.Method),

    headers_wildcard: bool,
    headers: []const []const u8,

    expires_at: u64,

    fn unionHeaders(
        allocator: std.mem.Allocator,
        a: []const []const u8,
        b: []const []const u8,
    ) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (list.items) |s| allocator.free(s);
            list.deinit(allocator);
        }

        outerA: for (a) |s| {
            for (list.items) |existing| {
                if (std.ascii.eqlIgnoreCase(existing, s)) continue :outerA;
            }
            try list.append(allocator, try allocator.dupe(u8, s));
        }
        outerB: for (b) |s| {
            for (list.items) |existing| {
                if (std.ascii.eqlIgnoreCase(existing, s)) continue :outerB;
            }
            try list.append(allocator, try allocator.dupe(u8, s));
        }

        return list.toOwnedSlice(allocator);
    }

    fn merge(self: Entry, allocator: std.mem.Allocator, new: Entry) !Entry {
        return .{
            .methods_wildcard = self.methods_wildcard or new.methods_wildcard,
            .methods = self.methods.unionWith(new.methods),
            .headers_wildcard = self.headers_wildcard or new.headers_wildcard,
            .headers = try unionHeaders(allocator, self.headers, new.headers),
            .expires_at = @min(self.expires_at, new.expires_at),
        };
    }

    fn dupe(self: Entry, allocator: std.mem.Allocator) !Entry {
        var new_headers: std.ArrayList([]const u8) = try .initCapacity(allocator, self.headers.len);
        errdefer {
            for (new_headers.items) |hdr| allocator.free(hdr);
            new_headers.deinit(allocator);
        }

        for (self.headers) |hdr| {
            new_headers.appendAssumeCapacity(try allocator.dupe(u8, hdr));
        }

        return .{
            .methods_wildcard = self.methods_wildcard,
            .methods = self.methods,
            .headers_wildcard = self.headers_wildcard,
            .headers = new_headers.items,
            .expires_at = self.expires_at,
        };
    }

    pub fn deinit(self: Entry, allocator: std.mem.Allocator) void {
        for (self.headers) |h| allocator.free(h);
        allocator.free(self.headers);
    }
};

allocator: std.mem.Allocator,
map: ClockCache(Entry),
mutex: std.Io.Mutex = .init,

pub fn init(allocator: std.mem.Allocator, capacity: usize) CorsStore {
    return .{ .allocator = allocator, .map = .init(allocator, capacity) };
}

pub fn deinit(self: *CorsStore) void {
    self.mutex.lockUncancelable(lp.io);
    defer self.mutex.unlock(lp.io);

    for (self.map.entries()) |*entry| {
        entry.value.deinit(self.allocator);
    }
    self.map.deinit();
}

// Caller is expected to be holding mutex.
fn getWithExpiration(self: *CorsStore, cache_key: []const u8) ?*Entry {
    const entry = self.map.get(cache_key) orelse return null;

    if (entry.expires_at <= lp.datetime.milliTimestamp(.real)) {
        if (self.map.remove(cache_key)) |e| {
            e.deinit(self.allocator);
        }

        return null;
    }

    return entry;
}

fn matches(entry: Entry, method: http.Method, authored_headers: []const []const u8) bool {
    if (!isSafelistedMethod(method) and !entry.methods_wildcard and !entry.methods.contains(method)) {
        return false;
    }
    if (!entry.headers_wildcard) {
        for (authored_headers) |name| {
            var found = false;
            for (entry.headers) |allowed| {
                if (std.ascii.eqlIgnoreCase(allowed, name)) {
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
    }
    return true;
}

pub fn coversRequest(
    self: *CorsStore,
    allocator: std.mem.Allocator,
    key: Key,
    method: http.Method,
    authored_headers: []const []const u8,
) !bool {
    const primary_key = try key.build(allocator);
    defer allocator.free(primary_key);

    self.mutex.lockUncancelable(lp.io);
    defer self.mutex.unlock(lp.io);

    if (self.getWithExpiration(primary_key)) |entry| {
        if (matches(entry.*, method, authored_headers)) return true;
    }

    if (key.credentials) return false;

    const cred_key = try (Key{ .origin = key.origin, .target = key.target, .credentials = true }).build(allocator);
    defer allocator.free(cred_key);

    const entry = self.getWithExpiration(cred_key) orelse return false;
    return matches(entry.*, method, authored_headers);
}

/// Insert or merge a CORS grant for (origin, target). `entry` is not
/// consumed: `put` copies whatever it needs (via `dupe`/`merge`, which
/// always allocate their own copies) and never takes ownership of
/// `entry.headers` or its contents.
///
/// Callers remain responsible for
/// freeing `entry.headers` after this call, on both the insert and
/// the merge path.
pub fn put(self: *CorsStore, key: Key, entry: Entry) !void {
    const cache_key = try key.build(self.allocator);
    defer self.allocator.free(cache_key);

    self.mutex.lockUncancelable(lp.io);
    defer self.mutex.unlock(lp.io);

    if (self.getWithExpiration(cache_key)) |existing| {
        const merged = try existing.merge(self.allocator, entry);
        existing.deinit(self.allocator);
        existing.* = merged;
        return;
    }

    const owned_entry = try entry.dupe(self.allocator);
    errdefer owned_entry.deinit(self.allocator);

    switch (try self.map.insert(cache_key, owned_entry)) {
        .exists => unreachable,
        .inserted => |evicted| {
            if (evicted) |v| {
                var e = v;
                e.deinit(self.allocator);
            }
        },
    }
}

fn freeHeaders(allocator: std.mem.Allocator, headers: []const []const u8) void {
    for (headers) |h| allocator.free(h);
    allocator.free(headers);
}

// http://crbug.com/40168475
// https://github.com/whatwg/fetch/issues/1919
// https://github.com/servo/servo/pull/47600
