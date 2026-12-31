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

const URL = @import("URL.zig");
const Frame = @import("Frame.zig");
const Session = @import("Session.zig");
const Selector = @import("webapi/selector/Selector.zig");
const RenderTree = @import("RenderTree.zig");
const StyleManager = @import("StyleManager.zig");

const Node = @import("webapi/Node.zig");
const Document = @import("webapi/Document.zig");
const Element = @import("webapi/Element.zig");
const Slot = @import("webapi/element/html/Slot.zig");

const LimitedWriter = @import("../LimitedWriter.zig");
const isAllWhitespace = @import("../string.zig").isAllWhitespace;
const repeat = @import("../string.zig").repeat;

pub const Opts = struct {
    max_bytes: ?u32 = null,
    with_frames: bool = false,
};

const max_frame_depth: u8 = 16;

const truncation_marker = LimitedWriter.truncation_marker;

const Error = error{ WriteFailed, OutOfMemory };

const State = struct {
    const ListType = enum { ordered, unordered };
    const ListState = struct {
        type: ListType,
        index: usize,
    };

    list_depth: usize = 0,
    list_stack: [32]ListState = undefined,
    pre_node: ?*Node = null,
    in_code: bool = false,
    // Nesting depth: a table inside a cell has no markdown form, so
    // only the outermost one writes rows.
    table_depth: usize = 0,
    table_row_index: usize = 0,
    table_col_count: usize = 0,
    // A block ended inside a table cell: what follows in the cell needs a
    // space, but a cell ending there doesn't.
    cell_gap: bool = false,
    last_char_was_newline: bool = true,
    after_list_marker: bool = false,
    after_heading_marker: bool = false,
    in_heading: bool = false,

    fn inTable(self: *const State) bool {
        return self.table_depth > 0;
    }

    fn inNestedTable(self: *const State) bool {
        return self.table_depth > 1;
    }
};

fn shouldAddSpacing(tag: Element.Tag) bool {
    return switch (tag) {
        .p, .h1, .h2, .h3, .h4, .h5, .h6, .blockquote, .pre, .table, .hr => true,
        else => false,
    };
}

fn getAnchorLabel(el: *Element) ?[]const u8 {
    return el.getAttributeInterned("aria-label") orelse el.getAttributeInterned("title");
}

// When a container's only text lives in inline `aria-hidden="true"` children
// (which RenderTree cuts to drop decorative icons), recover its accessible
// name from `aria-labelledby` or `aria-label` so real content like prices
// isn't lost.
fn ariaHiddenLabelFallback(el: *Element, frame: *Frame) Error!?[]const u8 {
    const labelledby = el.getAttributeSafe(.wrap("aria-labelledby"));
    const aria_label = el.getAttributeInterned("aria-label");
    if (labelledby == null and aria_label == null) return null;

    if (RenderTree.hasVisibleContent(el, frame)) return null;
    if (!RenderTree.hasAriaHiddenText(el, frame)) return null;

    if (labelledby) |ids| {
        var aw: std.Io.Writer.Allocating = .init(frame.local_arena);
        var it = std.mem.tokenizeAny(u8, ids, &std.ascii.whitespace);
        var piece: std.Io.Writer.Allocating = .init(frame.local_arena);
        while (it.next()) |id| {
            const target = Frame.getElementByIdFromNode(el.asNode(), id) orelse continue;
            piece.clearRetainingCapacity();
            target.getInnerText(&piece.writer, frame) catch |err| switch (err) {
                error.NotHtmlElement => continue,
                error.WriteFailed => return error.WriteFailed,
            };
            const trimmed = std.mem.trim(u8, piece.written(), &std.ascii.whitespace);
            if (trimmed.len == 0) continue;
            if (aw.written().len > 0) try aw.writer.writeByte(' ');
            try aw.writer.writeAll(trimmed);
        }
        if (aw.written().len > 0) return aw.written();
    }

    if (aria_label) |raw| {
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

/// The fence info string for a `<pre>`: the `language-*` (or `lang-*`) class
/// on the `<pre>` itself or on a `<code>` that is its first element child.
fn codeLanguage(pre: *Element) ?[]const u8 {
    if (classLanguage(pre)) |lang| return lang;
    const child = pre.firstElementChild() orelse return null;
    if (child.getTag() != .code) return null;
    return classLanguage(child);
}

fn classLanguage(el: *Element) ?[]const u8 {
    const class = el.getClassName() orelse return null;
    var it = std.mem.tokenizeAny(u8, class, &std.ascii.whitespace);
    while (it.next()) |token| {
        for ([_][]const u8{ "language-", "lang-" }) |prefix| {
            if (!std.mem.startsWith(u8, token, prefix)) continue;
            const lang = token[prefix.len..];
            // A backtick would end the fence's info string early.
            if (lang.len > 0 and std.mem.findScalar(u8, lang, '`') == null) return lang;
        }
    }
    return null;
}

/// CommonMark allows at most nine digits in a list marker.
const max_list_start = 999_999_999;

/// The number of an `<ol>`'s first item: its `start` attribute, or 1.
fn listStart(ol: *Element) usize {
    const start = ol.getAttributeSafe(comptime .wrap("start")) orelse return 1;
    const value = std.fmt.parseInt(u32, std.mem.trim(u8, start, &std.ascii.whitespace), 10) catch return 1;
    return @min(value, max_list_start);
}

/// The index of the `.` or `)` that ends an ordered list marker
fn orderedListMarker(word: []const u8) ?usize {
    if (word.len < 2 or word.len > 10) {
        return null;
    }
    const last = word.len - 1;
    if (word[last] != '.' and word[last] != ')') {
        return null;
    }
    for (word[0..last]) |c| {
        if (std.ascii.isDigit(c) == false) {
            return null;
        }
    }
    return last;
}

/// Whether text starting right after a `&` could read as an entity or
/// numeric character reference (`&amp;`, `&#38;`):
fn isEntity(text: []const u8, at_end: bool) bool {
    if (text.len == 0) {
        return at_end;
    }
    for (text, 0..) |c, i| {
        if (c == ';') {
            return i > 0;
        }
        if (std.ascii.isAlphanumeric(c) == false and c != '#') {
            return false;
        }
    }
    return false;
}

/// Whether every byte of text is `c`.
fn allOf(text: []const u8, c: u8) bool {
    for (text) |b| {
        if (b != c) {
            return false;
        }
    }
    return true;
}

fn isAsciiAlnum(c: ?u8) bool {
    const b = c orelse return false;
    return std.ascii.isAlphanumeric(b);
}

fn longestBacktickRun(text: []const u8) usize {
    var longest: usize = 0;
    var run: usize = 0;
    for (text) |c| {
        run = if (c == '`') run + 1 else 0;
        longest = @max(longest, run);
    }
    return longest;
}

/// Passes a blockquote's content on as it is written, with the `> ` marker on
/// every line. Newlines wait for the next text, so the ones at either end of
/// the quote are dropped.
const QuoteWriter = struct {
    parent: *std.Io.Writer,
    newlines: usize = 0,
    at_line_start: bool = true,
    has_text: bool = false,
    writer: std.Io.Writer,

    const vtable = std.Io.Writer.VTable{ .drain = drain };

    fn init(parent: *std.Io.Writer) QuoteWriter {
        return .{ .parent = parent, .writer = .{ .vtable = &vtable, .buffer = &.{} } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *QuoteWriter = @alignCast(@fieldParentPtr("writer", w));
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.consume(bytes);
            total += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            try self.consume(pattern);
            total += pattern.len;
        }
        return total;
    }

    fn consume(self: *QuoteWriter, bytes: []const u8) std.Io.Writer.Error!void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var first = true;
        while (lines.next()) |line| : (first = false) {
            if (!first and self.has_text) self.newlines += 1;
            if (line.len == 0) continue;
            if (self.newlines > 0) {
                try self.parent.writeByte('\n');
                for (1..self.newlines) |_| try self.parent.writeAll(">\n");
                self.newlines = 0;
                self.at_line_start = true;
            }
            if (self.at_line_start) try self.parent.writeAll("> ");
            try self.parent.writeAll(line);
            self.at_line_start = false;
            self.has_text = true;
        }
    }

    fn finish(self: *QuoteWriter) std.Io.Writer.Error!void {
        try self.parent.writeAll(if (self.has_text) "\n" else ">\n");
    }
};

// Iterative else large trees will stackoverflow
const Context = struct {
    state: State,
    writer: *std.Io.Writer,
    frame: *Frame,
    tree: RenderTree,
    stack: std.ArrayList(Open) = .empty,
    // Parsed once: a page can hold tens of thousands of links.
    base: ?URL.Base,
    with_frames: bool,
    frame_depth: u8,

    // Content still to render, followed by what closes the element.
    const Open = struct {
        iter: RenderTree.Slotted,
        epilogue: Epilogue,
    };

    // what follows after the children
    const Epilogue = union(enum) {
        none,
        // Ends the line outside a table without element-specific markers.
        block,
        element: Element.Tag,
        block_anchor: struct { href: []const u8, label: ?[]const u8 },
        inline_anchor: struct { href: []const u8, standalone: bool },
        inline_code: struct { ticks: usize, href: ?[]const u8 },
        blockquote: *QuoteWriter,
    };

    fn init(writer: *std.Io.Writer, state: RenderTree.State, frame: *Frame, with_frames: bool, frame_depth: u8) Context {
        return .{
            .state = .{},
            .writer = writer,
            .frame = frame,
            .tree = .{ .frame = frame, .state = state },
            .base = .init(frame.base(), frame.charset),
            .with_frames = with_frames,
            .frame_depth = frame_depth,
        };
    }

    fn deinit(self: *Context) void {
        self.stack.deinit(self.frame.local_arena);
        if (self.base) |base| base.deinit();
    }

    /// A table row has to stay on one line, so a space stands in for a
    /// line break.
    fn separate(self: *Context) !void {
        self.state.cell_gap = false;
        if (!self.state.last_char_was_newline) {
            try self.writer.writeByte(' ');
            self.state.last_char_was_newline = true;
        }
    }

    // Any space fills a gap left by a block that ended in a table cell.
    fn writeSpace(self: *Context) !void {
        self.state.cell_gap = false;
        try self.writer.writeByte(' ');
    }

    // Flex and grid items are separate boxes. Normally, a space keeps a row of
    // them on one line. However, in a code block each item gets its own line,
    // (just like innerText does).
    fn separateItem(self: *Context) !void {
        if (self.state.pre_node != null) {
            return self.ensureNewline();
        }
        return self.writeSpace();
    }

    fn ensureNewline(self: *Context) !void {
        if (!self.state.last_char_was_newline) {
            try self.writer.writeByte('\n');
            self.state.last_char_was_newline = true;
        }
    }

    fn resolveHref(self: *Context, raw: []const u8) []const u8 {
        const frame = self.frame;
        const base = self.base orelse {
            return URL.resolve(frame.local_arena, frame.base(), raw, .{ .encoding = frame.charset }) catch raw;
        };
        return base.resolve(frame.local_arena, raw) catch raw;
    }

    fn writeLinkTarget(self: *Context, href: []const u8) !void {
        try self.writer.writeAll("](");
        try self.writer.writeAll(href);
        try self.writer.writeByte(')');
    }

    fn render(self: *Context, node: *Node) Error!void {
        switch (node._type) {
            .document, .document_fragment => try self.open(.init(self.tree.children(node, false)), .none),
            else => {
                if (self.tree.classify(node, .{})) |child| {
                    try self.renderChild(child);
                }
            },
        }

        while (self.stack.items.len > 0) {
            // renderChild can grow the stack, so we can't re-use top on continue
            const top = &self.stack.items[self.stack.items.len - 1];
            if (top.iter.next()) |child| {
                try self.renderChild(child);
                continue;
            }
            try self.close(self.stack.pop().?.epilogue);
        }
    }

    fn open(self: *Context, iter: RenderTree.Slotted, epilogue: Epilogue) Error!void {
        return self.stack.append(self.frame.local_arena, .{ .iter = iter, .epilogue = epilogue });
    }

    fn openContent(self: *Context, el: *Element, boxed: bool, epilogue: Epilogue) Error!void {
        return self.open(.init(self.tree.content(el, boxed)), epilogue);
    }

    fn renderChild(self: *Context, child: RenderTree.Child) Error!void {
        switch (child.what) {
            .element => |display| {
                const el = child.node.subtype(Node.Element);
                if (!child.hidden and child.separated and !el.getTag().isBlock() and !self.state.last_char_was_newline) {
                    try self.separateItem();
                }
                try self.renderElement(el, display, child.hidden);
            },
            .text => |text| {
                if (child.hidden) return;
                if (child.separated and !self.state.last_char_was_newline) {
                    try self.separateItem();
                }
                try self.renderText(text);
            },
        }
    }

    // write the element's opening markers and push its contents
    fn renderElement(self: *Context, el: *Element, display: StyleManager.Display, hidden: bool) Error!void {
        const tag = el.getTag();
        const boxed = display == .flex or display == .grid;

        const has_visible = !hidden or switch (tag) {
            .hr => false,
            .tr => self.state.inTable() and RenderTree.hasVisibleContent(el, self.frame),
            else => shouldAddSpacing(tag) and RenderTree.hasVisibleContent(el, self.frame),
        };

        // Ensure block elements start on a new line
        if (tag.isBlock() and !self.state.inTable()) {
            try self.ensureNewline();
            if (shouldAddSpacing(tag) and has_visible) {
                try self.writer.writeByte('\n');
            }
        } else if (tag == .tr and !self.state.inNestedTable()) {
            if (has_visible) {
                try self.ensureNewline();
            }
        } else if (tag.isBlock() or tag == .li or tag == .dt or tag == .dd or
            (self.state.inNestedTable() and (tag == .tr or tag == .td or tag == .th)))
        {
            if (self.state.inTable()) {
                if (!hidden) try self.separate();
            } else {
                try self.ensureNewline();
            }
        } else if (self.state.cell_gap and !hidden) switch (tag) {
            // Inline markup that writes its own opening marker.
            .a, .b, .strong, .i, .em, .s, .del, .code, .img, .input => try self.separate(),
            else => {},
        };

        // Skip hidden containers with no visible descendants (and void <hr>)
        // so we don't walk their subtree a second time.
        if (hidden and !has_visible and (shouldAddSpacing(tag) or tag == .tr)) return;

        // Markdown syntax is literal inside a code span or fence, and omitted
        // on hidden inline elements (including <a>, matching links.zig /
        // hit-testing), while still descending for visible children.
        if (hidden or self.state.pre_node != null or self.state.in_code) {
            switch (tag) {
                .a, .b, .strong, .i, .em, .s, .del, .code => return self.openContent(el, boxed, .none),
                .img => {
                    if (hidden) return;
                    const alt = el.getAttributeInterned("alt") orelse return;
                    try self.writer.writeAll(alt);
                    self.state.last_char_was_newline = false;
                    return;
                },
                else => {},
            }
        }

        switch (tag) {
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                if (hidden) return self.openContent(el, boxed, .block);
                const level: usize = switch (tag) {
                    .h1 => 1,
                    .h2 => 2,
                    .h3 => 3,
                    .h4 => 4,
                    .h5 => 5,
                    else => 6,
                };
                try self.writer.splatByteAll('#', level);
                try self.writer.writeByte(' ');
                self.state.in_heading = true;
                self.state.after_heading_marker = true;
            },
            .ul => {
                if (self.state.list_depth < self.state.list_stack.len) {
                    self.state.list_stack[self.state.list_depth] = .{ .type = .unordered, .index = 0 };
                    self.state.list_depth += 1;
                }
            },
            .ol => {
                if (self.state.list_depth < self.state.list_stack.len) {
                    self.state.list_stack[self.state.list_depth] = .{ .type = .ordered, .index = listStart(el) };
                    self.state.list_depth += 1;
                }
            },
            .li => {
                if (hidden) {
                    if (self.state.list_depth > 0 and self.state.list_stack[self.state.list_depth - 1].type == .ordered) {
                        self.state.list_stack[self.state.list_depth - 1].index += 1;
                    }
                    return self.openContent(el, boxed, .block);
                }
                const indent = if (self.state.list_depth > 0) self.state.list_depth - 1 else 0;
                for (0..indent) |_| try self.writer.writeAll("  ");

                if (self.state.list_depth > 0 and self.state.list_stack[self.state.list_depth - 1].type == .ordered) {
                    const current_list = &self.state.list_stack[self.state.list_depth - 1];
                    try self.writer.print("{d}. ", .{current_list.index});
                    current_list.index += 1;
                } else {
                    try self.writer.writeAll("- ");
                }
                self.state.last_char_was_newline = false;
                self.state.after_list_marker = true;
            },
            .table => {
                self.state.table_depth += 1;
                if (!self.state.inNestedTable()) {
                    self.state.table_row_index = 0;
                    self.state.table_col_count = 0;
                }
            },
            .tr => {
                // A nested table's rows and cells stay inline in the outer cell.
                if (self.state.inNestedTable()) return self.openContent(el, boxed, .none);
                self.state.table_col_count = 0;
                try self.writer.writeByte('|');
            },
            .td, .th => {
                if (self.state.inNestedTable() or (hidden and !self.state.inTable())) {
                    return self.openContent(el, boxed, .none);
                }
                // The padding stands in for a line start, so the cell's
                // first item doesn't add a second space.
                self.state.last_char_was_newline = true;
                self.state.cell_gap = false;
                try self.writer.writeByte(' ');
            },
            .blockquote => if (!hidden) {
                // A table row has to stay on one line.
                if (self.state.inTable()) {
                    try self.writer.writeAll("> ");
                    self.state.last_char_was_newline = false;
                } else {
                    const quote = try self.frame.local_arena.create(QuoteWriter);
                    quote.* = .init(self.writer);
                    self.writer = &quote.writer;
                    self.state.last_char_was_newline = true;
                    return self.openContent(el, boxed, .{ .blockquote = quote });
                }
            },
            .pre => {
                try self.writer.writeAll("```");
                if (codeLanguage(el)) |lang| try self.writer.writeAll(lang);
                try self.writer.writeByte('\n');
                self.state.pre_node = el.asNode();
                self.state.last_char_was_newline = true;
            },
            .code => {
                // An empty span would read as a literal pair of backticks.
                const text = try RenderTree.codeText(self.frame.call_arena, el.asNode(), self.frame);
                if (isAllWhitespace(text)) {
                    return self.openContent(el, boxed, .none);
                }
                // A code span can't hold a link, so a link holding the whole
                // span is written around it instead.
                const href = if (RenderTree.soleHref(el.asNode(), self.frame)) |raw| self.resolveHref(raw) else null;
                if (href != null) try self.writer.writeByte('[');
                // Backslash escapes are literal inside a code span, so its
                // text is written as-is. The fence has to be longer than any
                // run of backticks in the text, and is padded with a space
                // (stripped by the reader) so a leading or trailing backtick
                // doesn't merge with it.
                const ticks = longestBacktickRun(text) + 1;
                try self.writer.splatByteAll('`', ticks);
                if (ticks > 1) try self.writer.writeByte(' ');
                self.state.in_code = true;
                self.state.last_char_was_newline = false;
                return self.openContent(el, boxed, .{ .inline_code = .{ .ticks = ticks, .href = href } });
            },
            .b, .strong => {
                try self.writer.writeAll("**");
                self.state.last_char_was_newline = false;
            },
            .i, .em => {
                try self.writer.writeAll("*");
                self.state.last_char_was_newline = false;
            },
            .s, .del => {
                try self.writer.writeAll("~~");
                self.state.last_char_was_newline = false;
            },
            .hr => {
                try self.writer.writeAll("---\n");
                self.state.last_char_was_newline = true;
                return;
            },
            .br => {
                if (hidden and self.state.last_char_was_newline) return;
                if (self.state.inTable()) {
                    try self.writeSpace();
                } else {
                    try self.writer.writeByte('\n');
                    self.state.last_char_was_newline = true;
                    self.state.after_heading_marker = false;
                }
                return;
            },
            .img => {
                try self.writer.writeAll("![");
                if (el.getAttributeInterned("alt")) |alt| {
                    // The text sits directly between `[` and `]`.
                    try self.escape(alt, .{ .at_start = true, .at_end = true });
                }
                try self.writer.writeAll("](");
                if (el.getAttributeInterned("src")) |src| {
                    try self.writer.writeAll(self.resolveHref(src));
                }
                try self.writer.writeAll(")");
                self.state.last_char_was_newline = false;
                return;
            },
            .a => {
                const frame = self.frame;
                // Without href, <a> is a placeholder, not a hyperlink.
                const href_raw = el.getAttributeInterned("href") orelse {
                    if (!RenderTree.isStandaloneAnchor(el, frame)) {
                        return self.openContent(el, boxed, .none);
                    }
                    try self.ensureNewline();
                    return self.openContent(el, boxed, .block);
                };

                const info = RenderTree.analyzeContent(el, frame);
                const label = getAnchorLabel(el);
                const href = self.resolveHref(href_raw);

                if (info.has_block) {
                    return self.openContent(el, boxed, .{ .block_anchor = .{
                        .href = href,
                        .label = label,
                    } });
                }

                const standalone = RenderTree.isStandaloneAnchor(el, frame);
                if (standalone) {
                    if (!self.state.last_char_was_newline) try self.writer.writeByte('\n');
                }
                try self.writer.writeByte('[');

                const epilogue: Epilogue = .{ .inline_anchor = .{ .href = href, .standalone = standalone } };
                if (info.has_visible) {
                    return self.openContent(el, boxed, epilogue);
                }
                try self.writer.writeAll(label orelse "");
                return self.close(epilogue);
            },
            .input => {
                if (hidden) return;
                const input = el.is(Element.Html.Input) orelse return;
                if (input._input_type == .checkbox) {
                    const checked = el.getAttributeInterned("checked") != null;
                    try self.writer.writeAll(if (checked) "[x] " else "[ ] ");
                    self.state.last_char_was_newline = false;
                }
                return;
            },
            .slot => return self.open(self.tree.slotted(el.as(Slot)), .none),
            .iframe => {
                // visibility: hidden on the iframe hides its whole document, whatever that sets.
                if (hidden) return;
                if (self.with_frames and self.frame_depth < max_frame_depth) {
                    if (el.is(Element.Html.IFrame)) |iframe| {
                        if (iframe.getContentDocument()) |doc| {
                            if (doc.asNode().ownerFrame(self.frame)) |child_frame| {
                                const in_table = self.state.inTable();
                                if (in_table) try self.separate() else try self.ensureNewline();
                                const child_state = try RenderTree.resolve(
                                    self.frame.call_arena,
                                    doc.asNode(),
                                    self.tree.state.strip,
                                    child_frame,
                                );
                                var child_ctx: Context = .init(self.writer, child_state, child_frame, true, self.frame_depth + 1);
                                defer child_ctx.deinit();
                                // A cell holds the frame as it holds any block: on the row's line.
                                if (in_table) child_ctx.state = self.state;
                                try child_ctx.render(child_state.root);
                                if (in_table) {
                                    self.state.last_char_was_newline = child_ctx.state.last_char_was_newline;
                                    self.state.cell_gap = !self.state.last_char_was_newline;
                                } else {
                                    try child_ctx.ensureNewline();
                                    self.state.last_char_was_newline = true;
                                }
                            }
                        }
                    }
                }
                return;
            },
            else => {
                if (!hidden) {
                    if (try ariaHiddenLabelFallback(el, self.frame)) |fallback| {
                        try self.renderText(fallback);
                        return self.close(.{ .element = tag });
                    }
                }
            },
        }

        return self.openContent(el, boxed, .{ .element = tag });
    }

    // Finish the element after renderElement has written the children
    fn close(self: *Context, epilogue: Epilogue) Error!void {
        const tag = switch (epilogue) {
            .none => return,
            .block => {
                if (!self.state.inTable()) try self.ensureNewline();
                return;
            },
            .element => |t| t,
            .block_anchor => |anchor| {
                try self.ensureNewline();
                try self.writer.writeByte('[');
                try self.writer.writeAll(anchor.label orelse anchor.href);
                try self.writeLinkTarget(anchor.href);
                try self.writer.writeByte('\n');
                return;
            },
            .inline_anchor => |anchor| {
                try self.writeLinkTarget(anchor.href);
                if (anchor.standalone) {
                    try self.writer.writeByte('\n');
                    self.state.last_char_was_newline = true;
                } else {
                    self.state.last_char_was_newline = false;
                }
                return;
            },
            .inline_code => |code| {
                if (code.ticks > 1) try self.writer.writeByte(' ');
                try self.writer.splatByteAll('`', code.ticks);
                if (code.href) |href| try self.writeLinkTarget(href);
                self.state.in_code = false;
                self.state.last_char_was_newline = false;
                return;
            },
            .blockquote => |quote| {
                try quote.finish();
                self.writer = quote.parent;
                self.state.last_char_was_newline = true;
                return;
            },
        };

        switch (tag) {
            .h1, .h2, .h3, .h4, .h5, .h6 => {
                // A heading without text never cleared it.
                self.state.in_heading = false;
                self.state.after_heading_marker = false;
            },
            .pre => {
                try self.ensureNewline();
                try self.writer.writeAll("```\n");
                self.state.pre_node = null;
            },
            .b, .strong => {
                try self.writer.writeAll("**");
                self.state.last_char_was_newline = false;
            },
            .i, .em => {
                try self.writer.writeAll("*");
                self.state.last_char_was_newline = false;
            },
            .s, .del => {
                try self.writer.writeAll("~~");
                self.state.last_char_was_newline = false;
            },
            .ul, .ol => {
                if (self.state.list_depth > 0) self.state.list_depth -= 1;
            },
            .table => {
                self.state.table_depth -= 1;
            },
            .tr => {
                try self.writer.writeByte('\n');
                if (self.state.table_row_index == 0) {
                    try self.writer.writeByte('|');
                    for (0..self.state.table_col_count) |_| {
                        try self.writer.writeAll("---|");
                    }
                    try self.writer.writeByte('\n');
                }
                self.state.table_row_index += 1;
                self.state.last_char_was_newline = true;
            },
            .td, .th => {
                try self.writer.writeAll(" |");
                self.state.cell_gap = false;
                self.state.table_col_count += 1;
                self.state.last_char_was_newline = false;
            },
            .dt, .dd => {
                if (!self.state.inTable()) try self.ensureNewline();
            },
            else => {},
        }

        if (tag.isBlock()) {
            if (self.state.inTable()) {
                self.state.cell_gap = !self.state.last_char_was_newline;
            } else {
                try self.ensureNewline();
            }
        }
    }

    fn renderText(self: *Context, text: []const u8) !void {
        if (text.len == 0) return;

        if (self.state.pre_node) |_| {
            try self.writer.writeAll(text);
            self.state.last_char_was_newline = text[text.len - 1] == '\n';
            return;
        }

        // Check for pure whitespace
        if (isAllWhitespace(text)) {
            if (!self.state.last_char_was_newline and !self.state.cell_gap) {
                try self.writer.writeByte(' ');
            }
            return;
        }
        if (self.state.cell_gap) try self.separate();

        // A table cell or a heading holds only inline content.
        const line_start = !self.state.inTable() and !self.state.after_heading_marker and
            (self.state.last_char_was_newline or self.state.after_list_marker);
        // Whether the text runs straight on from what was written before it.
        const leading = !self.state.last_char_was_newline and !std.ascii.isWhitespace(text[0]);
        const trailing_space = std.ascii.isWhitespace(text[text.len - 1]);

        // Collapse whitespace
        var it = std.mem.tokenizeAny(u8, text, " \t\n\r");
        var first = true;
        while (it.next()) |word| {
            if (!first or (!self.state.last_char_was_newline and std.ascii.isWhitespace(text[0]))) {
                try self.writer.writeByte(' ');
            }

            if (self.state.in_code) {
                try self.writeCode(word);
            } else {
                try self.escape(word, .{
                    .line_start = first and line_start,
                    .at_start = first and leading,
                    .at_end = !trailing_space and it.peek() == null,
                });
            }
            self.state.last_char_was_newline = false;
            self.state.after_list_marker = false;
            self.state.after_heading_marker = false;
            first = false;
        }

        // Handle trailing whitespace from the original text
        if (!first and !self.state.last_char_was_newline and std.ascii.isWhitespace(text[text.len - 1])) {
            try self.writer.writeByte(' ');
        }
    }

    // A GFM table splits a row into cells before it parses code spans, so
    // a `|` inside a code span in a table still has to be escaped.
    fn writeCode(self: *Context, text: []const u8) !void {
        if (!self.state.inTable()) return self.writer.writeAll(text);
        var start: usize = 0;
        for (text, 0..) |c, i| {
            if (c != '|') continue;
            if (i > start) try self.writer.writeAll(text[start..i]);
            try self.writer.writeAll("\\|");
            start = i + 1;
        }
        if (start < text.len) try self.writer.writeAll(text[start..]);
    }

    const EscapeOpts = struct {
        // The text starts a line or block, where `-`, `#`, `>`, `1.`, etc
        line_start: bool = false,
        // The text runs on directly from whatever was written before it
        at_start: bool = false,
        // The text is followed directly by whatever is written next
        at_end: bool = false,
    };

    // Escapes a character only where a CommonMark/GFM reader could take it
    // as syntax. A word's edges are whitespace, unless at_start or at_end.
    //
    // `!` is never escaped: it only matters before a `[`, which the text's
    // own `[` never is, being escaped. A link written right after a text
    // ending in `!` reads as an image; knowing one follows would mean
    // holding the `!` back across every write.
    fn escape(self: *Context, text: []const u8, opts: EscapeOpts) !void {
        if (text.len == 0) {
            return;
        }
        const list_marker = if (opts.line_start) orderedListMarker(text) else null;
        // A GFM table needs a delimiter row (`|---|`, `:--|`, `---`), made
        // only of these and starting with one of them.
        const delimiter_like = for (text) |c| {
            if (c != '|' and c != '-' and c != ':') {
                break false;
            }
        } else true;
        // A run of `*`, `_` or `~` with whitespace on both sides can neither
        // open nor close emphasis or strikethrough.
        const lone_run = !opts.line_start and !opts.at_start and !opts.at_end and allOf(text, text[0]);

        var start: usize = 0;
        for (text, 0..) |c, i| {
            const prev: ?u8 = if (i > 0) text[i - 1] else null;
            const next: ?u8 = if (i + 1 < text.len) text[i + 1] else null;
            const line_start = i == 0 and opts.line_start;
            const needed = switch (c) {
                '`', '[', ']' => true,
                '*', '~' => !lone_run,
                // Inside a word an underscore can't open or close emphasis.
                '_' => !lone_run and !(isAsciiAlnum(prev) and isAsciiAlnum(next)),
                // Before punctuation it would escape that, at the end it
                // could escape the markup written next.
                '\\' => if (next) |n| std.ascii.isPunctuation(n) else opts.at_end,
                // Raw HTML or an autolink.
                '<' => if (next) |n| std.ascii.isAlphabetic(n) or n == '/' or n == '!' or n == '?' else opts.at_end,
                '&' => isEntity(text[i + 1 ..], opts.at_end),
                '|' => self.state.inTable() or (line_start and delimiter_like),
                // List item, thematic break, setext underline, table.
                '-', ':' => line_start and delimiter_like,
                '+', '=' => line_start and allOf(text, c),
                // A heading's opening, or its closing sequence, which takes
                // any word of `#`s ending the heading.
                '#' => allOf(text, '#') and ((line_start and text.len <= 6) or self.state.in_heading),
                '>' => line_start,
                '.', ')' => list_marker == i,
                else => false,
            };
            if (needed == false) {
                continue;
            }
            if (i > start) {
                try self.writer.writeAll(text[start..i]);
            }
            try self.writer.writeByte('\\');
            try self.writer.writeByte(c);
            start = i + 1;
        }
        if (start < text.len) {
            try self.writer.writeAll(text[start..]);
        }
    }
};

/// A text/markdown response is loaded as a text document, its body a single
/// `<pre>`. Converting that would fence the whole file, so the document's
/// text, which is the markdown the server sent, is written as-is.
fn markdownSource(node: *Node) ?*Node {
    const doc = node.is(Document) orelse return null;
    if (!std.mem.eql(u8, doc.getContentType(), "text/markdown")) return null;
    const root = doc.getDocumentElement() orelse return null;
    return root.asNode();
}

fn writeSource(source: *Node, max_bytes: ?u32, writer: *std.Io.Writer) !void {
    var lw = LimitedWriter.init(writer, max_bytes);
    source.getTextContent(&lw.writer) catch |err| {
        if (!lw.truncated) return err;
        try writer.writeAll(truncation_marker);
    };
}

/// The http(s) URL of the page's `<link rel="alternate" type="text/markdown">`:
/// the author's own markdown version of the page.
pub fn alternateUrl(arena: std.mem.Allocator, frame: *Frame) !?[:0]const u8 {
    const selector = "link[rel~=alternate i][type=\"text/markdown\" i][href]";
    const link = try Selector.querySelector(frame.document.asNode(), selector, frame) orelse return null;
    const href = link.getAttributeInterned("href") orelse return null;
    const url = URL.resolve(arena, frame.base(), href, .{ .encoding = frame.charset }) catch |err| switch (err) {
        error.TypeError => return null,
        else => return err,
    };
    if (!URL.isRemoteScheme(url)) return null;
    return url;
}

/// Starts loading the page's markdown alternate in a new page of the same
/// session. Null when the page has no alternate, or failed itself: the
/// alternate of a 404 or a bot challenge page would hide the failure behind
/// its own 200.
pub fn openAlternate(arena: std.mem.Allocator, session: *Session, frame: *Frame) !?Session.PageHandle {
    if (frame._last_navigate_error != null or frame._bot_challenge != null) return null;
    if (frame._http_status) |status| {
        if (status >= 400) return null;
    }
    const url = try alternateUrl(arena, frame) orelse return null;
    const page = try session.createPage();
    page.navigate(url, .{ .reason = .address_bar, .kind = .{ .push = null } }) catch {
        page.close();
        return null;
    };
    return page;
}

/// Whether a loaded alternate can stand in for the page: a 2xx text/markdown
/// or text/plain response. The link already says the file is markdown, and
/// many servers send `.md` files as text/plain.
pub fn isAlternateLoaded(frame: *Frame) bool {
    if (frame._last_navigate_error != null) return false;
    const status = frame._http_status orelse return false;
    if (status < 200 or status >= 300) return false;
    const content_type = frame.document.getContentType();
    return std.mem.eql(u8, content_type, "text/markdown") or std.mem.eql(u8, content_type, "text/plain");
}

/// Writes an alternate that passed `isAlternateLoaded` as-is.
pub fn dumpAlternate(frame: *Frame, max_bytes: ?u32, writer: *std.Io.Writer) !void {
    const root = frame.document.getDocumentElement() orelse return;
    return writeSource(root.asNode(), max_bytes, writer);
}

pub fn dump(state: RenderTree.State, opts: Opts, writer: *std.Io.Writer, frame: *Frame) !void {
    const node = state.root;
    if (markdownSource(node)) |source| {
        return writeSource(source, opts.max_bytes, writer);
    }
    if (opts.max_bytes) |limit| {
        var lw = LimitedWriter.init(writer, limit);
        var ctx: Context = .init(&lw.writer, state, frame, opts.with_frames, 0);
        defer ctx.deinit();
        ctx.render(node) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.WriteFailed => {
                if (!lw.truncated) return err;
                try writer.writeAll(truncation_marker);
                return;
            },
        };
        if (!ctx.state.last_char_was_newline) {
            try writer.writeByte('\n');
        }
        return;
    }

    var ctx: Context = .init(writer, state, frame, opts.with_frames, 0);
    defer ctx.deinit();
    try ctx.render(node);
    if (!ctx.state.last_char_was_newline) {
        try writer.writeByte('\n');
    }
}

// Builds a shadow host <div>, populates its light DOM with `light` and its
// (open) shadow tree with `shadow`, then dumps the host. Declarative shadow DOM
// parsing isn't implemented, so the shadow tree is attached imperatively.
// End-to-end: a declarative shadow root (parsed via setHTMLUnsafe) is attached
// as a real shadow tree, and markdown's composed-tree piercing then renders it.
