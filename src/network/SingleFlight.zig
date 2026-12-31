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
const Transfer = @import("HttpClient.zig").Transfer;
const Allocator = std.mem.Allocator;

const SingleFlight = @This();

allocator: Allocator,
pending: std.StringHashMapUnmanaged(std.ArrayList(*Transfer)) = .empty,

pub fn init(allocator: Allocator) SingleFlight {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *SingleFlight) void {
    var it = self.pending.iterator();
    while (it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        entry.value_ptr.deinit(self.allocator);
    }
    self.pending.deinit(self.allocator);
}

const EnterResult = enum { initial, queued };

pub fn enter(self: *SingleFlight, key: []const u8, transfer: *Transfer, reason: Transfer.ParkedBy) !EnterResult {
    const gop = try self.pending.getOrPut(self.allocator, key);
    if (gop.found_existing) {
        const waiting = gop.value_ptr;
        try waiting.append(self.allocator, transfer);
        transfer.park(reason);
        return .queued;
    }
    errdefer _ = self.pending.remove(key);

    const owned_key = try self.allocator.dupe(u8, key);
    errdefer self.allocator.free(owned_key);

    var waiting: std.ArrayList(*Transfer) = .empty;
    errdefer waiting.deinit(self.allocator);
    try waiting.append(self.allocator, transfer);

    gop.key_ptr.* = owned_key;
    gop.value_ptr.* = waiting;

    transfer.park(reason);
    return .initial;
}

pub fn remove(self: *SingleFlight, transfer: *Transfer) void {
    var it = self.pending.valueIterator();
    while (it.next()) |waiting| {
        for (waiting.items, 0..) |t, i| {
            if (t == transfer) {
                _ = waiting.swapRemove(i);
                return;
            }
        }
    }
}

pub fn take(self: *SingleFlight, key: []const u8) ?std.ArrayList(*Transfer) {
    const entry = self.pending.fetchRemove(key) orelse return null;
    self.allocator.free(entry.key);
    return entry.value;
}

pub fn discard(self: *SingleFlight, key: []const u8) void {
    var entry = self.pending.fetchRemove(key) orelse return;
    self.allocator.free(entry.key);
    entry.value.deinit(self.allocator);
}

pub fn count(self: *SingleFlight) u32 {
    return self.pending.count();
}

const ArenaFactory = @import("../ArenaFactory.zig");
const HttpClient = @import("HttpClient.zig");
const lp = @import("lightpanda");

fn makeTestTransfer(arena: *lp.Arena, client: *HttpClient, id: u32) !*Transfer {
    const alloc = arena.allocator();
    const t = try alloc.create(Transfer);
    t.* = .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .document,
            .shutdown_callback = HttpClient.noopShutdown,
        },
        .client = client,
        .id = id,
        .start_time = 0,
    };
    return t;
}
