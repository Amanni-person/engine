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

const Arena = @import("Arena.zig");
const ArenaAllocator = @import("ArenaAllocator.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

const ArenaFactory = @This();

allocator: Allocator,

// Debug only: every arena acquired and not yet released. Catches a double
// release (the entry is freed on release, so a flag on it can't) and reports
// leaks at deinit.
_live: if (lp.IS_DEBUG) std.AutoHashMapUnmanaged(*Arena, void) else void = if (lp.IS_DEBUG) .empty else {},
_mutex: if (lp.IS_DEBUG) std.Io.Mutex else void = if (lp.IS_DEBUG) .init else {},

pub fn init(allocator: Allocator) ArenaFactory {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *ArenaFactory) void {
    if (lp.IS_DEBUG) {
        var it = self._live.keyIterator();
        while (it.next()) |entry| {
            log.err(.bug, "Arena leak", .{ .name = entry.*.debug });
        }
        if (self._live.count() > 0) {
            @panic("ArenaFactory: leaked arenas detected");
        }
        self._live.deinit(self.allocator);
    }
}

pub fn acquire(self: *ArenaFactory, debug: []const u8) !*Arena {
    return self._acquire(null, debug);
}

// An arena that, once its owner's last native reference is gone, is kept alive
// by nothing but a V8 finalizer. These are the only arenas worth telling v8 about.
pub fn acquirePinned(self: *ArenaFactory, account: *Arena.Account, debug: []const u8) !*Arena {
    return self._acquire(account, debug);
}

fn _acquire(self: *ArenaFactory, account: ?*Arena.Account, debug: []const u8) !*Arena {
    const entry = try self.allocator.create(Arena);
    errdefer self.allocator.destroy(entry);

    entry.* = .{
        .factory = self,
        .bytes = 0,
        .account = account,
        .reported = 0,
        .debug = debug,
        ._arena = undefined,
    };
    // Routed through the entry so it sees every node the arena takes and gives
    // back. entry is heap-allocated, so this pointer is stable.
    entry._arena = ArenaAllocator.init(entry.backing());

    if (lp.IS_DEBUG) {
        self._mutex.lockUncancelable(lp.io);
        defer self._mutex.unlock(lp.io);
        try self._live.putNoClobber(self.allocator, entry, {});
    }

    lp.metrics.arena_inflight.incr();
    return entry;
}

// Prefer Arena.release().
pub fn release(self: *ArenaFactory, entry: *Arena) void {
    if (lp.IS_DEBUG) {
        self._mutex.lockUncancelable(lp.io);
        defer self._mutex.unlock(lp.io);
        if (!self._live.remove(entry)) {
            // Better to crash here, with the stack that re-released, than in
            // some random code after a double free.
            @panic("ArenaFactory: double release or release of untracked arena");
        }
    }

    lp.metrics.arena_inflight.decr();

    entry.unpin();
    entry._arena.deinit();
    self.allocator.destroy(entry);
}

const testing = std.testing;
