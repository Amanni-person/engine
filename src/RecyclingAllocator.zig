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
//
// So an allocation is a plain allocation from the child (an arena), and a freed
// slot goes on the free list for its class, to be handed to the next
// allocation of that class. The free lists are only looked at once something
// has been freed. Nothing is ever returned to the child.

const std = @import("std");
const lp = @import("lightpanda");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const RecyclingAllocator = @This();

child_allocator: Allocator,

// Slots currently sitting on a free list. While 0, alloc skips the lookup.
free_slots: usize = 0,
free_lists: std.array_hash_map.Custom(Class, ?[*]u8, Class.Context, false) = .empty,

// Every slot can hold the free-list link. Alignments below usize's share a
// class, e.g. a 34-byte string and a 40-byte node recycle each other.
const Class = packed struct(u64) {
    alignment: Alignment,
    size: @Int(.unsigned, 64 - @bitSizeOf(Alignment)),

    fn of(len: usize, alignment: Alignment) Class {
        const class_alignment = Alignment.max(alignment, .of(usize));
        return .{
            .size = @intCast(class_alignment.forward(@max(len, @sizeOf(usize)))),
            .alignment = class_alignment,
        };
    }

    const Context = struct {
        pub fn hash(_: Context, class: Class) u32 {
            // A few dozen classes per page: a multiply spreads them well enough.
            return @truncate((@as(u64, @bitCast(class)) *% 0x9e3779b97f4a7c15) >> 32);
        }

        pub fn eql(_: Context, a: Class, b: Class, _: usize) bool {
            return a == b;
        }
    };
};

const Link = *align(1) ?[*]u8;

pub fn init(child_allocator: Allocator) RecyclingAllocator {
    return .{ .child_allocator = child_allocator };
}

pub fn allocator(self: *RecyclingAllocator) Allocator {
    return .{
        .ptr = self,
        .vtable = &.{
            .alloc = alloc,
            .free = free,
            .remap = Allocator.noRemap,
            .resize = Allocator.noResize,
        },
    };
}

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    const self: *RecyclingAllocator = @ptrCast(@alignCast(ctx));
    const class = Class.of(len, alignment);

    if (self.free_slots > 0) {
        if (self.free_lists.getPtr(class)) |head| {
            if (head.*) |slot| {
                head.* = @as(Link, @ptrCast(slot)).*;
                self.free_slots -= 1;
                return slot;
            }
        }
    }

    return self.child_allocator.rawAlloc(class.size, class.alignment, ret_addr);
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
    const self: *RecyclingAllocator = @ptrCast(@alignCast(ctx));
    const class = Class.of(memory.len, alignment);

    // On OOM the slot just isn't recycled; the child still owns it.
    const gop = self.free_lists.getOrPut(self.child_allocator, class) catch return;
    if (gop.found_existing == false) {
        gop.value_ptr.* = null;
    }

    const slot = memory.ptr;
    if (comptime lp.IS_DEBUG) {
        // Make a use-after-free read garbage rather than the old object.
        @memset(slot[0..class.size], undefined);
    }
    @as(Link, @ptrCast(slot)).* = gop.value_ptr.*;
    gop.value_ptr.* = slot;
    self.free_slots += 1;
}
