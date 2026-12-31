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

const AXNode = @import("../server/cdp/AXNode.zig");
const Element = @import("webapi/Element.zig");
const Node = @import("webapi/Node.zig");
const Frame = @import("Frame.zig");
const TreeWalker = @import("webapi/TreeWalker.zig");
const log = @import("../lightpanda.zig").log;

const Allocator = std.mem.Allocator;

pub const Link = struct {
    backendNodeId: ?u32 = null,
    node: *Node,
    text: ?[]const u8,
    href: []const u8,

    pub fn jsonStringify(self: *const Link, jw: anytype) !void {
        try jw.beginObject();
        if (self.backendNodeId) |id| {
            try jw.objectField("backendNodeId");
            try jw.write(id);
        }
        if (self.text) |t| {
            try jw.objectField("text");
            try jw.write(t);
        }
        try jw.objectField("href");
        try jw.write(self.href);
        try jw.endObject();
    }
};

/// Populate backendNodeId on each link by registering its node in the registry.
pub fn registerNodes(links: []Link, registry: anytype) !void {
    for (links) |*l| {
        const registered = try registry.register(l.node);
        l.backendNodeId = registered.id;
    }
}

/// Collect the visible links (anchor tags with an href) under `root`, one
/// entry per resolved href. `text` is the accessible name, the same one the
/// semantic tree reports for the node.
pub fn collectLinks(arena: Allocator, root: *Node, frame: *Frame) ![]Link {
    var links: std.StringArrayHashMapUnmanaged(Link) = .empty;
    var labels: Label.LabelByForIndex = .{};

    // The flat tree, as the semantic tree walks it: links in shadow roots count.
    var tw = TreeWalker.Flat.init(root, .{ .frame = frame });
    while (tw.next()) |node| {
        const anchor = node.is(Element.Html.Anchor) orelse continue;
        const el = anchor.asElement();
        if (!el.hasAttributeSafe(comptime .wrap("href")) or !el.isVisible(frame)) continue;

        const href = anchor.getHref(frame) catch |err| {
            log.debug(.app, "resolve href failed", .{ .err = err });
            continue;
        };
        if (href.len == 0) continue;

        const gop = try links.getOrPut(arena, href);
        if (gop.found_existing) {
            if (gop.value_ptr.text == null) gop.value_ptr.text = try AXNode.fromNode(node).getName(frame, arena, &labels);
            continue;
        }
        gop.value_ptr.* = .{
            .node = node,
            .text = try AXNode.fromNode(node).getName(frame, arena, &labels),
            .href = href,
        };
    }

    return links.values();
}

const Label = @import("webapi/element/html/Label.zig");
