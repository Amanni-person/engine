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

// Referrer Policy: https://www.w3.org/TR/referrer-policy/
const std = @import("std");
const URL = @import("URL.zig");
const repeat = @import("../string.zig").repeat;

const Allocator = std.mem.Allocator;

pub const Policy = enum {
    no_referrer,
    no_referrer_when_downgrade,
    origin,
    origin_when_cross_origin,
    same_origin,
    strict_origin,
    strict_origin_when_cross_origin,
    unsafe_url,

    pub const default: Policy = .strict_origin_when_cross_origin;
};

pub fn parse(value: []const u8) ?Policy {
    const map = std.StaticStringMapWithEql(Policy, staticStringMapEqlAsciiIgnoreCase).initComptime(.{
        .{ "no-referrer", Policy.no_referrer },
        .{ "no-referrer-when-downgrade", Policy.no_referrer_when_downgrade },
        .{ "origin", Policy.origin },
        .{ "origin-when-cross-origin", Policy.origin_when_cross_origin },
        .{ "same-origin", Policy.same_origin },
        .{ "strict-origin", Policy.strict_origin },
        .{ "strict-origin-when-cross-origin", Policy.strict_origin_when_cross_origin },
        .{ "unsafe-url", Policy.unsafe_url },
    });
    return map.get(value);
}

pub fn parseHeader(value: []const u8) ?Policy {
    var policy: ?Policy = null;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |token| {
        if (parse(std.mem.trim(u8, token, " \t"))) |p| {
            policy = p;
        }
    }
    return policy;
}

pub fn parseMeta(value: []const u8) ?Policy {
    if (parse(value)) |p| {
        return p;
    }
    // legacy values
    const map = std.StaticStringMapWithEql(Policy, staticStringMapEqlAsciiIgnoreCase).initComptime(.{
        .{ "never", Policy.no_referrer },
        .{ "always", Policy.unsafe_url },
        .{ "origin-when-crossorigin", Policy.origin_when_cross_origin },
        .{ "default", Policy.default },
    });
    return map.get(value);
}

// returns the value to send as the Referrer header based on the target_url
// and the given policy
pub fn compute(arena: Allocator, policy: Policy, referrer_url: [:0]const u8, target_url: [:0]const u8) !?[]const u8 {
    if (policy == .no_referrer) {
        return null;
    }

    const referrer_origin = (try URL.getOrigin(arena, referrer_url)) orelse {
        // blob:, data: ... don't set get a referrer
        return null;
    };

    const same_origin = blk: {
        const target_origin = (try URL.getOrigin(arena, target_url)) orelse break :blk false;
        break :blk std.ascii.eqlIgnoreCase(referrer_origin, target_origin);
    };
    const downgrade = URL.isSecure(referrer_url) and !URL.isSecure(target_url);

    const full = switch (policy) {
        .no_referrer => unreachable,
        .unsafe_url => true,
        .origin => false,
        .no_referrer_when_downgrade => if (downgrade) return null else true,
        .same_origin => if (same_origin) true else return null,
        .origin_when_cross_origin => same_origin,
        .strict_origin => if (downgrade) return null else false,
        .strict_origin_when_cross_origin => if (same_origin) true else if (downgrade) return null else false,
    };

    if (full) {
        // Serializing through origin + path + query strips credentials and
        // the fragment, and normalizes away default ports.
        const value = try arena.print("{s}{s}{s}", .{
            referrer_origin,
            URL.getPathname(referrer_url),
            URL.getSearch(referrer_url),
        });

        if (value.len <= 4096) {
            // spec limit, if it's more than this, we falllback to the origin
            return value;
        }
    }
    return try arena.print("{s}/", .{referrer_origin});
}

fn staticStringMapEqlAsciiIgnoreCase(a: []const u8, b: []const u8) bool {
    for (a, b) |a_c, b_c| {
        if (std.ascii.toLower(a_c) != std.ascii.toLower(b_c)) {
            return false;
        }
    }
    return true;
}
