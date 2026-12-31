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

const Engine = @import("Engine.zig");
const repeat = @import("../../../../string.zig").repeat;

const Allocator = std.mem.Allocator;

const Manager = @This();

allocator: Allocator,
engines: std.StringHashMapUnmanaged(*Engine) = .empty,

pub fn init(allocator: Allocator) Manager {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Manager) void {
    var it = self.engines.iterator();
    while (it.next()) |kv| {
        kv.value_ptr.*.close();
        self.allocator.destroy(kv.value_ptr.*);
        self.allocator.free(kv.key_ptr.*);
    }
    self.engines.deinit(self.allocator);
}

// A js Context is being torn down (navigation, popup close, worker close):
// every engine must drop any gate participant whose callbacks would run in it.
// Must be called before that context's scheduler is reset or deinit'd.
pub fn detachContext(self: *Manager, ctx: *anyopaque) void {
    var it = self.engines.valueIterator();
    while (it.next()) |engine| {
        engine.*.detach(ctx);
    }
}

// Deletes the origin's databases, if it has any.
pub fn clearOrigin(self: *Manager, origin: []const u8) !void {
    const engine = self.engines.get(origin) orelse return;
    return engine.deleteAllDatabases();
}

// Gets or creates the engine for the given origin.
pub fn engineForOrigin(self: *Manager, origin: []const u8) !*Engine {
    const gop = try self.engines.getOrPut(self.allocator, origin);
    if (gop.found_existing) {
        return gop.value_ptr.*;
    }
    errdefer _ = self.engines.remove(origin);

    const engine = try self.allocator.create(Engine);
    errdefer self.allocator.destroy(engine);

    engine.* = try Engine.open(":memory:");
    errdefer engine.close();

    gop.key_ptr.* = try self.allocator.dupe(u8, origin);
    gop.value_ptr.* = engine;
    return engine;
}
