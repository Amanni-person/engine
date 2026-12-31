// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)

// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>

// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.

// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.

// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

// The CDP-specific views over the NodeRegistry: DOM.performSearch state and
// the DOM.Node wire-format serializer.

const std = @import("std");
const lp = @import("lightpanda");

const id = @import("id.zig");
const DOMNode = @import("../../browser/webapi/Node.zig");
const Frame = @import("../../browser/Frame.zig");
const IFrame = @import("../../browser/webapi/element/html/IFrame.zig");
const NodeRegistry = @import("../../NodeRegistry.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

// Searches are a 3 step process:
// 1 - Dom.performSearch
// 2 - Dom.getSearchResults
// 3 - Dom.discardSearchResults
//
// For a given browser context, we can have multiple active searches. I.e.
// performSearch could be called multiple times without getSearchResults or
// discardSearchResults being called. We keep these active searches in the
// browser context's node_search_list, which is a SearchList. Since we don't
// expect many active searches (mostly just 1), a list is fine to scan through.
pub const Search = struct {
    name: []const u8,
    node_ids: []const NodeRegistry.Id,

    pub const List = struct {
        search_id: u16 = 0,
        registry: *NodeRegistry,
        arena: std.heap.ArenaAllocator,
        searches: std.ArrayList(Search) = .empty,

        pub fn init(allocator: Allocator, registry: *NodeRegistry) List {
            return .{
                .registry = registry,
                .arena = std.heap.ArenaAllocator.init(allocator),
            };
        }

        pub fn deinit(self: *List) void {
            self.arena.deinit();
        }

        pub fn reset(self: *List) void {
            self.search_id = 0;
            self.searches = .empty;
            _ = self.arena.reset(.{ .retain_with_limit = 4096 });
        }

        pub fn create(self: *List, nodes: []const *DOMNode) !Search {
            const search_id = self.search_id;
            defer self.search_id = search_id +% 1;

            const arena = self.arena.allocator();

            const name = switch (search_id) {
                0 => "0",
                1 => "1",
                2 => "2",
                3 => "3",
                4 => "4",
                5 => "5",
                6 => "6",
                7 => "7",
                8 => "8",
                9 => "9",
                else => try arena.print("{d}", .{search_id}),
            };

            var registry = self.registry;
            const node_ids = try arena.alloc(NodeRegistry.Id, nodes.len);
            for (nodes, node_ids) |node, *node_id| {
                node_id.* = (try registry.register(node)).id;
            }

            const search = Search{
                .name = name,
                .node_ids = node_ids,
            };
            try self.searches.append(arena, search);
            return search;
        }

        pub fn remove(self: *List, name: []const u8) void {
            for (self.searches.items, 0..) |search, i| {
                if (std.mem.eql(u8, name, search.name)) {
                    _ = self.searches.swapRemove(i);
                    return;
                }
            }
        }

        pub fn get(self: *const List, name: []const u8) ?Search {
            for (self.searches.items) |search| {
                if (std.mem.eql(u8, name, search.name)) {
                    return search;
                }
            }
            return null;
        }
    };
};

// Need a custom writer, because we can't just serialize the node as-is.
// Sometimes we want to serialize the node without children, sometimes with just
// its direct children, and sometimes the entire tree.
// (For now, we only support direct children)

pub const Writer = struct {
    depth: i32,
    exclude_root: bool,
    pierce: bool = false,
    root: *const NodeRegistry.Node,
    registry: *NodeRegistry,
    frame: *const Frame,

    pub const Opts = struct {
        depth: i32 = 0,
        exclude_root: bool = false,
        pierce: bool = false,
    };

    pub fn jsonStringify(self: *const Writer, w: anytype) error{WriteFailed}!void {
        if (self.exclude_root) {
            const child_depth = if (self.depth > 0) self.depth - 1 else self.depth;
            _ = self.writeChildren(self.root, child_depth, w) catch |err| {
                log.err(.cdp, "node writeChildren", .{ .err = err });
                return error.WriteFailed;
            };
        } else {
            self.writeNode(self.root, self.depth, w) catch |err| {
                // The only error our jsonStringify method can return is
                // @TypeOf(w).Error. In other words, our code can't return its own
                // error, we can only return a writer error. Kinda sucks.
                log.err(.cdp, "node writeNode stringify", .{ .err = err });
                return error.WriteFailed;
            };
        }
    }

    fn writeNode(self: *const Writer, node: *const NodeRegistry.Node, remaining_depth: i32, w: anytype) anyerror!void {
        const expand = remaining_depth != 0;
        const child_depth = if (remaining_depth > 0) remaining_depth - 1 else remaining_depth;

        try w.beginObject();
        try self.writeCommon(node, !expand, w);
        try self.writeShadowRoots(node, self.pierce and expand, remaining_depth, w);

        if (expand) {
            try w.objectField("children");
            const child_count = try self.writeChildren(node, child_depth, w);
            try w.objectField("childNodeCount");
            try w.write(child_count);
        }

        try w.endObject();
    }

    fn writeShadowRoots(self: *const Writer, node: *const NodeRegistry.Node, pierce: bool, remaining_depth: i32, w: anytype) anyerror!void {
        const el = node.dom.is(DOMNode.Element) orelse return;
        const shadow = el.hostedShadowRoot(self.frame) orelse return;
        const shadow_node = try self.registry.register(shadow.asNode());

        try w.objectField("shadowRoots");
        try w.beginArray();
        if (pierce) {
            try self.writeNode(shadow_node, remaining_depth, w);
        } else {
            try w.beginObject();
            try self.writeCommon(shadow_node, true, w);
            try w.endObject();
        }
        try w.endArray();
    }

    fn writeChildren(self: *const Writer, node: *const NodeRegistry.Node, remaining_depth: i32, w: anytype) anyerror!usize {
        var count: usize = 0;
        var it = node.dom.childrenIterator();

        var registry = self.registry;

        try w.beginArray();
        while (it.next()) |dom_child| {
            const child_node = try registry.register(dom_child);
            try self.writeNode(child_node, remaining_depth, w);
            count += 1;
        }
        try w.endArray();

        return count;
    }

    fn writeCommon(self: *const Writer, node: *const NodeRegistry.Node, include_child_count: bool, w: anytype) !void {
        try w.objectField("nodeId");
        try w.write(node.id);

        try w.objectField("backendNodeId");
        try w.write(node.id);

        const dom_node = node.dom;

        if (dom_node._parent) |dom_parent| {
            const parent_node = try self.registry.register(dom_parent);
            try w.objectField("parentId");
            try w.write(parent_node.id);
        }

        if (dom_node.is(DOMNode.Element)) |element| {
            if (element.hasAttributes()) {
                try w.objectField("attributes");
                try w.beginArray();
                for (element.attributeEntries()) |*attr| {
                    try w.write(attr.name());
                    try w.write(attr.value());
                }
                try w.endArray();
            }

            try w.objectField("localName");
            try w.write(element.getLocalName());

            // Chrome names the hosted frame on frame-owner elements and the own
            // frame on the document element; that's how clients pair an <iframe>
            // with its Page.frameAttached id.
            if (element.is(IFrame)) |iframe| {
                if (iframe.getContentDocument()) |document| {
                    if (document._frame) |child| {
                        try w.objectField("frameId");
                        try w.write(&id.toFrameId(child._frame_id));
                    }
                }
            } else if (dom_node._parent) |dom_parent| {
                if (dom_parent._type == .document) {
                    if (dom_parent.subtype(DOMNode.Document)._frame) |frame| {
                        try w.objectField("frameId");
                        try w.write(&id.toFrameId(frame._frame_id));
                    }
                }
            }
        } else {
            try w.objectField("localName");
            try w.write("");
        }

        try w.objectField("nodeType");
        try w.write(dom_node.getNodeType());

        try w.objectField("nodeName");
        var name_buf: [1024]u8 = undefined;
        var name_fba = std.heap.FixedBufferAllocator.init(&name_buf);
        try w.write(dom_node.getNodeName(name_fba.allocator()));

        try w.objectField("nodeValue");
        if (dom_node.getNodeValue()) |nv| {
            try w.write(nv.str());
        } else {
            try w.write("");
        }

        if (dom_node.is(DOMNode.ShadowRoot)) |shadow| {
            try w.objectField("shadowRootType");
            try w.write(@tagName(shadow._mode));
        }

        if (include_child_count) {
            try w.objectField("childNodeCount");
            try w.write(dom_node.getChildrenCount());
        }

        try w.objectField("documentURL");
        try w.write(null);

        try w.objectField("baseURL");
        try w.write(null);

        try w.objectField("xmlVersion");
        try w.write("");

        try w.objectField("compatibilityMode");
        try w.write("NoQuirksMode");

        try w.objectField("isScrollable");
        try w.write(false);
    }
};
