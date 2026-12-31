// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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

//! Matching of a filter's URL pattern, once the type, party and `$domain=`
//! constraints have already passed. Everything here works on a lowercased,
//! fragment-stripped URL; `$match-case` only survives on /regex/ filters,
//! which never reach this file.

const std = @import("std");

const NetworkFilter = @import("NetworkFilter.zig");

/// The URL a request is matched against, with its hostname located once so
/// every filter can reuse the offsets.
pub const Url = struct {
    /// Lowercased, fragment stripped: what patterns, stored lowercased, walk.
    text: []const u8,
    /// Fragment stripped, case kept: what a regex reads, since `$match-case`
    /// is only meaningful on the original.
    raw: []const u8,
    host_start: u32,
    host_end: u32,

    pub fn hostname(self: Url) []const u8 {
        return self.text[self.host_start..self.host_end];
    }

    /// Locates the hostname inside `url`: after "scheme://", up to the port,
    /// path, query or end. Offsets, not a slice, because the matcher needs to
    /// resume the pattern right where the hostname stops.
    pub fn init(url: []const u8, raw: []const u8) Url {
        var start: usize = 0;
        if (std.mem.find(u8, url, "://")) |scheme| start = scheme + 3;

        var end = url.len;
        for (url[start..], start..) |c, i| {
            switch (c) {
                '/', '?', '#' => {
                    end = i;
                    break;
                },
                else => {},
            }
        }

        // "user:password@host"
        if (std.mem.findScalarLast(u8, url[start..end], '@')) |at| {
            start += at + 1;
        }

        // A ':' before the path is a port, unless we are inside an IPv6
        // literal's brackets.
        const host = url[start..end];
        var host_end = end;
        if (host.len > 0 and host[0] == '[') {
            if (std.mem.findScalar(u8, host, ']')) |close| {
                host_end = start + close + 1;
            }
        } else if (std.mem.findScalar(u8, host, ':')) |colon| {
            host_end = start + colon;
        }

        return .{
            .text = url,
            .raw = raw,
            .host_start = @intCast(start),
            .host_end = @intCast(host_end),
        };
    }
};

/// Whether `filter`'s pattern matches `url`. Only the pattern: the caller has
/// already decided the filter applies to this request.
pub fn matches(filter: *const NetworkFilter, url: Url) bool {
    switch (filter.kind) {
        // Option-only filters ("$script,domain=x") match any URL.
        .any => return true,
        // uBO tests the raw URL; the case-insensitive flag is on the pattern.
        .regex => return filter.regex.?.matches(url.raw),
        .hostname, .plain, .wildcard => {},
    }

    if (filter.hostname.len != 0) {
        var from: usize = 0;
        while (hostAnchor(url, filter.hostname, from)) |at| {
            if (filter.kind == .hostname) {
                const boundary = at == url.host_end or url.text[at] == '.' or
                    filter.hostname[filter.hostname.len - 1] == '.';
                if (boundary) {
                    if (!filter.require_separator) return true;
                    if (at == url.text.len) return true;
                    // `||host^|` pins the separator to the end of the URL.
                    if (isSeparator(url.text[at]) and
                        (!filter.right_anchor or at + 1 == url.text.len))
                    {
                        return true;
                    }
                }
            } else if (matchFrom(filter, url.text, at, filter.right_anchor)) {
                return true;
            }
            // The label this attempt started on cannot match again.
            from = at - filter.hostname.len - url.host_start + 1;
        }
        return false;
    }

    if (filter.hostname_anchor) {
        var i: usize = url.host_start;
        while (true) {
            if (matchFrom(filter, url.text, i, filter.right_anchor)) return true;
            const dot = std.mem.findScalarPos(u8, url.text[0..url.host_end], i, '.') orelse
                return false;
            i = dot + 1;
        }
    }

    if (filter.left_anchor) {
        return matchFrom(filter, url.text, 0, filter.right_anchor);
    }
    if (filter.kind == .plain) {
        if (filter.right_anchor) return std.mem.endsWith(u8, url.text, filter.pattern);
        return std.mem.find(u8, url.text, filter.pattern) != null;
    }

    var i: usize = 0;
    while (i <= url.text.len) : (i += 1) {
        if (matchFrom(filter, url.text, i, filter.right_anchor)) return true;
    }
    return false;
}

/// Finds `needle` starting on a label boundary of the request hostname at or
/// after `from` (an offset into the hostname), and returns the offset just
/// past it in the whole URL.
fn hostAnchor(url: Url, needle: []const u8, from: usize) ?usize {
    const host = url.hostname();
    var p = from;
    while (p <= host.len) {
        if (p == 0 or host[p - 1] == '.') {
            if (std.mem.startsWith(u8, host[p..], needle)) {
                return url.host_start + p + needle.len;
            }
        }
        const dot = std.mem.findScalarPos(u8, host, p, '.') orelse return null;
        p = dot + 1;
    }
    return null;
}

/// Matches the pattern starting exactly at `start`. `anchor_end` additionally
/// requires it to run to the end of the URL.
fn matchFrom(filter: *const NetworkFilter, url: []const u8, start: usize, anchor_end: bool) bool {
    if (filter.kind == .plain) {
        // No '*' and no '^': a byte comparison is the whole job.
        if (start + filter.pattern.len > url.len) return false;
        if (!std.mem.startsWith(u8, url[start..], filter.pattern)) return false;
        return !anchor_end or start + filter.pattern.len == url.len;
    }

    var it = std.mem.splitScalar(u8, filter.pattern, '*');
    var pos = matchSegment(it.first(), url, start) orelse return false;
    var pending = it.next();
    while (pending) |segment| {
        const following = it.next();
        if (following == null and anchor_end) {
            return matchSegmentAtEnd(segment, url, pos);
        }
        pos = findSegment(segment, url, pos) orelse return false;
        pending = following;
    }
    return !anchor_end or pos == url.len;
}

/// Matches one wildcard-free segment at `pos`, returning where it ends.
fn matchSegment(segment: []const u8, url: []const u8, pos: usize) ?usize {
    var i = pos;
    for (segment, 0..) |c, si| {
        if (i == url.len) {
            // A '^' at the very end of the pattern also matches the end of
            // the URL, consuming nothing.
            return if (c == '^' and si == segment.len - 1) i else null;
        }
        if (c == '^') {
            if (!isSeparator(url[i])) return null;
        } else if (url[i] != c) {
            return null;
        }
        i += 1;
    }
    return i;
}

/// Leftmost occurrence of `segment` at or after `from`; no backtracking, the
/// same simplification uBO and adblock-rust make.
fn findSegment(segment: []const u8, url: []const u8, from: usize) ?usize {
    var i = from;
    while (i <= url.len) : (i += 1) {
        if (matchSegment(segment, url, i)) |end| return end;
    }
    return null;
}

fn matchSegmentAtEnd(segment: []const u8, url: []const u8, from: usize) bool {
    var i = from;
    while (i <= url.len) : (i += 1) {
        if (matchSegment(segment, url, i)) |end| {
            if (end == url.len) return true;
        }
    }
    return false;
}

/// uBO's separator class: everything that cannot appear in a hostname or an unescaped path word.
fn isSeparator(c: u8) bool {
    if (std.ascii.isAlphanumeric(c)) return false;
    return switch (c) {
        '_', '%', '.', '-' => false,
        else => true,
    };
}

fn testMatch(arena: std.mem.Allocator, line: []const u8, url: []const u8) !bool {
    const filter = try NetworkFilter.parse(arena, line);
    return matches(&filter, .init(url, url));
}
