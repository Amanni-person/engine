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

pub fn parseFrameId(input: []const u8) !u32 {
    if (input.len < 4) {
        return error.InvalidFrameId;
    }

    return std.fmt.parseInt(u32, input[4..], 10) catch error.InvalidFrameId;
}

pub fn toFrameId(id: u32) [14]u8 {
    var buf: [14]u8 = undefined;
    _ = std.mem.print(&buf, "FID-{d:0>10}", .{id}) catch unreachable;
    return buf;
}

pub fn toLoaderId(id: u32) [14]u8 {
    var buf: [14]u8 = undefined;
    _ = std.mem.print(&buf, "LID-{d:0>10}", .{id}) catch unreachable;
    return buf;
}

// requestId has special requirements. If it's the main document navigation,
// then it should match the loader id.
const Transfer = @import("../../network/HttpClient.zig").Transfer;
pub fn toRequestId(transfer: *const Transfer) [14]u8 {
    if (transfer.req.resource_type == .document) {
        return toLoaderId(transfer.req.loader_id);
    }

    var buf: [14]u8 = undefined;
    _ = std.mem.print(&buf, "REQ-{d:0>10}", .{transfer.id}) catch unreachable;
    return buf;
}

pub fn toInterceptId(id: u32) [14]u8 {
    var buf: [14]u8 = undefined;
    _ = std.mem.print(&buf, "INT-{d:0>10}", .{id}) catch unreachable;
    return buf;
}

pub fn toInvocationId(id: u32) [14]u8 {
    var buf: [14]u8 = undefined;
    _ = std.mem.print(&buf, "INV-{d:0>10}", .{id}) catch unreachable;
    return buf;
}

// Generates incrementing prefixed integers, i.e. CTX-1, CTX-2, CTX-3.
// Wraps to 0 on overflow.
// Many caveats for using this:
// - Not thread-safe.
// - Information leaking
// - The slice returned by next() is only valid:
//   - while incrementor is valid
//   - until the next call to next()
// On the positive, it's zero allocation
pub fn Incrementing(comptime T: type, comptime prefix: []const u8) type {
    // +1 for the '-' separator
    const NUMERIC_START = prefix.len + 1;
    const MAX_BYTES = NUMERIC_START + switch (T) {
        u8 => 3,
        u16 => 5,
        u32 => 10,
        u64 => 20,
        else => @compileError("Incrementing must be given an unsigned int type, got: " ++ @typeName(T)),
    };

    const buffer = blk: {
        var b: [MAX_BYTES]u8 = @splat(0);
        @memcpy(b[0..prefix.len], prefix);
        b[prefix.len] = '-';
        break :blk b;
    };

    const PrefixIntType = @Int(.unsigned, NUMERIC_START * 8);

    const PREFIX_INT_CODE: PrefixIntType = @bitCast(buffer[0..NUMERIC_START].*);

    return struct {
        counter: T = 0,
        buffer: [MAX_BYTES]u8 = buffer,

        const Self = @This();

        pub fn incr(self: *Self) T {
            const counter = self.counter;
            const n = counter +% 1;
            defer self.counter = n;

            return n;
        }

        pub fn next(self: *Self) []const u8 {
            const n = self.incr();
            const size = std.fmt.printInt(self.buffer[NUMERIC_START..], n, 10, .lower, .{});
            return self.buffer[0 .. NUMERIC_START + size];
        }

        // extracts the numeric portion from an ID
        pub fn parse(str: []const u8) !T {
            if (str.len <= NUMERIC_START) {
                return error.InvalidId;
            }

            if (@as(PrefixIntType, @bitCast(str[0..NUMERIC_START].*)) != PREFIX_INT_CODE) {
                return error.InvalidId;
            }

            return std.fmt.parseInt(T, str[NUMERIC_START..], 10) catch {
                return error.InvalidId;
            };
        }
    };
}
