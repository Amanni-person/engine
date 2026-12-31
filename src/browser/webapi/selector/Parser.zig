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

const Node = @import("../Node.zig");
const Attribute = @import("../element/Attribute.zig");
const escape = @import("../../css/escape.zig");

const Selector = @import("Selector.zig");

const Part = Selector.Part;
const Segment = Selector.Segment;
const Combinator = Selector.Combinator;
const Allocator = std.mem.Allocator;

const Parser = @This();

input: []const u8,
/// How many functional pseudo-classes enclose `input`.
depth: u8 = 0,

/// This has to stay above `StyleManager.MAX_AT_RULE_NESTING`. Nested style
/// rule resolves to at least one `:is()` per level.
const max_depth: u8 = 64;

// need an explicit error set because the function is recursive
const ParseError = error{
    OutOfMemory,
    InvalidIDSelector,
    InvalidClassSelector,
    InvalidAttributeSelector,
    InvalidPseudoClass,
    InvalidNthPattern,
    UnknownPseudoClass,
    InvalidTagSelector,
    InvalidSelector,
    StringTooLarge,
};

// CSS Syntax preprocessing: normalize line endings (CRLF → LF, CR → LF)
// https://drafts.csswg.org/css-syntax/#input-preprocessing
fn preprocessInput(arena: Allocator, input: []const u8) ![]const u8 {
    var i = std.mem.findScalar(u8, input, '\r') orelse return input;

    var result = try std.ArrayList(u8).initCapacity(arena, input.len);
    result.appendSliceAssumeCapacity(input[0..i]);

    while (i < input.len) {
        const c = input[i];
        if (c == '\r') {
            result.appendAssumeCapacity('\n');
            i += 1;
            if (i < input.len and input[i] == '\n') {
                i += 1;
            }
        } else {
            result.appendAssumeCapacity(c);
            i += 1;
        }
    }

    return result.items;
}

/// The selectors of a list that can match an element. Given `a:hover, b` we
/// only get `b` back (the parser knows we don't support :hover, so it drops it)
/// This isn't an error, it's an optimization.
pub fn parseList(arena: Allocator, input: []const u8) ParseError![]const Selector.Selector {
    return parseSelectors(arena, input, false);
}

pub fn parseAll(arena: Allocator, input: []const u8) ParseError![]const Selector.Selector {
    return parseSelectors(arena, input, true);
}

fn parseSelectors(arena: Allocator, input: []const u8, keep_never_matching: bool) ParseError![]const Selector.Selector {
    // Preprocess input to normalize line endings
    const preprocessed = try preprocessInput(arena, input);

    var selectors: Scratch(Selector.Selector) = .{};

    var remaining = preprocessed;
    while (true) {
        const trimmed = std.mem.trimStart(u8, remaining, &std.ascii.whitespace);
        if (trimmed.len == 0) {
            // Either an empty selector or a dangling comma ("div,"): both are
            // parse errors per the selector-list grammar.
            return error.InvalidSelector;
        }

        var comma_pos: usize = trimmed.len;
        var depth: usize = 0;
        var in_quote: u8 = 0; // 0 = not in quotes, '"' or '\'' = in that quote type
        var i: usize = 0;
        while (i < trimmed.len) {
            const c = trimmed[i];
            if (in_quote != 0) {
                // Inside a quoted string
                if (c == '\\') {
                    // Skip escape sequence inside quotes
                    i += 1;
                    if (i < trimmed.len) i += 1;
                } else if (c == in_quote) {
                    // Closing quote
                    in_quote = 0;
                    i += 1;
                } else {
                    i += 1;
                }
                continue;
            }
            switch (c) {
                '\\' => {
                    // Skip escape sequence (backslash + next character)
                    i += 1;
                    if (i < trimmed.len) i += 1;
                },
                '"', '\'' => {
                    in_quote = c;
                    i += 1;
                },
                '(' => {
                    depth += 1;
                    i += 1;
                },
                ')' => {
                    if (depth > 0) depth -= 1;
                    i += 1;
                },
                ',' => {
                    if (depth == 0) {
                        comma_pos = i;
                        break;
                    }
                    i += 1;
                },
                else => {
                    i += 1;
                },
            }
        }

        const selector_input = std.mem.trimEnd(u8, trimmed[0..comma_pos], &std.ascii.whitespace);

        if (selector_input.len == 0) {
            // An empty segment between commas (",div") is a parse error.
            return error.InvalidSelector;
        }
        const selector = try parse(arena, selector_input);
        // Only here: an argument of :is(), :not() or :has() still counts
        // toward the specificity
        if (keep_never_matching or neverMatches(selector) == false) {
            try selectors.append(arena, selector);
        }

        if (comma_pos >= trimmed.len) break;
        remaining = trimmed[comma_pos + 1 ..];
    }

    return selectors.toSlice(arena);
}

fn parse(arena: Allocator, input: []const u8) ParseError!Selector.Selector {
    return parseAtDepth(arena, input, 0);
}

fn parseAtDepth(arena: Allocator, input: []const u8, depth: u8) ParseError!Selector.Selector {
    var parser = Parser{ .input = input, .depth = depth };
    const first = try parser.parseCompound(arena);

    var segments: Scratch(Segment) = .{};
    while (parser.skipSpaces()) {
        const combinator = parser.parseCombinator();
        if (segments.len == Selector.Selector.max_len) {
            return error.InvalidSelector;
        }
        try segments.append(arena, .init(combinator, try parser.parseCompound(arena)));
    }

    return .init(first, try segments.toSlice(arena));
}

// Small stack buffer to collect things without havnig to dynamically allocate
// and grow into an ArrayList (where the first growth is sized to the cache line).
// Most parts/segments only hold 1 or 2 values.
fn Scratch(comptime T: type) type {
    return struct {
        len: usize = 0,
        buf: [inline_len]T = undefined,
        // Used, and then holding every item, once buf is full
        overflow: std.ArrayList(T) = .empty,

        const Self = @This();
        const inline_len = 8;

        fn append(self: *Self, arena: Allocator, value: T) !void {
            if (self.len < inline_len) {
                self.buf[self.len] = value;
            } else {
                if (self.len == inline_len) {
                    try self.overflow.ensureTotalCapacity(arena, inline_len * 2);
                    self.overflow.appendSliceAssumeCapacity(&self.buf);
                }
                try self.overflow.append(arena, value);
            }
            self.len += 1;
        }

        fn toSlice(self: *const Self, arena: Allocator) ![]const T {
            if (self.len > inline_len) {
                return self.overflow.items;
            }
            return arena.dupe(T, self.buf[0..self.len]);
        }
    };
}

// Whether no element can match the selector: one of its compounds has a part
// List.matchesPart always fails.
fn neverMatches(selector: Selector.Selector) bool {
    if (compoundNeverMatches(selector.first())) {
        return true;
    }
    for (selector.segments()) |segment| {
        if (compoundNeverMatches(segment.compound())) {
            return true;
        }
    }
    return false;
}

fn compoundNeverMatches(compound: Selector.Compound) bool {
    for (compound.parts) |part| {
        switch (part) {
            .never => return true,
            .pseudo_class => |pseudo| switch (pseudo) {
                // Unsupported interaction states and history
                .active, .visited => return true,
                .host_matching => |argument| {
                    if (compoundNeverMatches(argument)) {
                        return true;
                    }
                },
                // One argument has to match. Not :not(): it matches when
                // its arguments don't.
                .is, .where, .has => |list| {
                    for (list) |argument| {
                        if (neverMatches(argument) == false) {
                            break;
                        }
                    } else {
                        return true;
                    }
                },
                else => {},
            },
            else => {},
        }
    }
    return false;
}

// Parts written with no whitespace between them ("div.a#b") form a compound.
fn parseCompound(self: *Parser, arena: Allocator) ParseError!Selector.Compound {
    _ = self.skipSpaces();
    var parts: Scratch(Part) = .{};
    while (true) {
        if (parts.len == Selector.Selector.max_len) {
            return error.InvalidSelector;
        }
        try parts.append(arena, try self.parsePart(arena));
        if (!isStartOfPart(self.peek())) break;
    }
    return .{ .parts = try parts.toSlice(arena) };
}

// Whitespace alone, already skipped by the caller, is a descendant combinator.
fn parseCombinator(self: *Parser) Combinator {
    const c: Combinator = switch (self.peek()) {
        '>' => .child,
        '+' => .next_sibling,
        '~' => .subsequent_sibling,
        else => return .descendant,
    };
    self.input = self.input[1..];
    return c;
}

// :has() arguments are relative selectors. Absolutize them at parse time by
// prepending a :scope anchor, e.g. ":has(~ .a .b)" is stored as
// ":scope ~ .a .b". Matching then reuses the regular segment walk, binding
// :scope to the element :has() is evaluated against.
// https://drafts.csswg.org/selectors-4/#absolutizing
const scope_anchor = [_]Part{.{ .pseudo_class = .scope }};

fn absolutize(arena: Allocator, selector: Selector.Selector, combinator: Combinator) !Selector.Selector {
    const following = selector.segments();
    if (following.len == Selector.Selector.max_len) {
        return error.InvalidSelector;
    }
    const segments = try arena.alloc(Segment, following.len + 1);
    segments[0] = .init(combinator, selector.first());
    @memcpy(segments[1..], following);

    return .init(.{ .parts = &scope_anchor }, segments);
}

fn parsePart(self: *Parser, arena: Allocator) !Part {
    return switch (self.peek()) {
        '#' => .{ .id = try self.id(arena) },
        '.' => blk: {
            const name = try self.class(arena);
            // An escaped separator (.a\20 b): no class has one in its name
            break :blk if (std.mem.findAny(u8, name, "\t\n\x0C\r ") != null) .never else .{ .class = name };
        },
        '*' => blk: {
            self.input = self.input[1..];
            break :blk .universal;
        },
        '[' => try self.attribute(arena),
        ':' => if (self.isPseudoElementStart()) blk: {
            try self.pseudoElement();
            break :blk .pseudo_element;
        } else .{ .pseudo_class = try self.pseudoClass(arena) },
        'a'...'z', 'A'...'Z', '_', '\\', 0x80...0xFF => blk: {
            // Use parseIdentifier for full escape support
            const tag_name = try self.parseIdentifier(arena, error.InvalidTagSelector);
            if (tag_name.len > 256) {
                return error.InvalidTagSelector;
            }
            var buf: [256]u8 = undefined;
            // Try to match as a known tag enum for optimization
            const lower = std.ascii.lowerString(&buf, tag_name);
            if (Node.Element.Tag.parseForMatch(lower)) |known_tag| {
                break :blk .{ .tag = known_tag };
            }
            // Store lowercased for fast comparison
            const lower_tag = try arena.dupe(u8, lower);
            break :blk .{ .tag_name = lower_tag };
        },
        else => error.InvalidSelector,
    };
}

fn isStartOfPart(c: u8) bool {
    return switch (c) {
        '#', '.', '*', '[', ':', 'a'...'z', 'A'...'Z', '_' => true,
        else => false,
    };
}

// Returns true if there's more input after trimming whitespace
fn skipSpaces(self: *Parser) bool {
    const trimmed = std.mem.trimStart(u8, self.input, &std.ascii.whitespace);
    self.input = trimmed;
    return trimmed.len > 0;
}

// Returns true if whitespace was actually removed
fn skipSpacesConsumed(self: *Parser) bool {
    const original_len = self.input.len;
    const trimmed = std.mem.trimStart(u8, self.input, &std.ascii.whitespace);
    self.input = trimmed;
    return trimmed.len < original_len;
}

fn peek(self: *const Parser) u8 {
    const input = self.input;
    if (input.len == 0) {
        return 0;
    }
    return input[0];
}

fn parseArgument(self: *Parser, arena: Allocator) ParseError!Selector.Selector {
    if (self.depth >= max_depth) {
        return error.InvalidSelector;
    }
    // One selector of a functional pseudo-class's argument list, up to its `,` or `)`.
    return parseAtDepth(arena, self.consumeUntilCommaOrParen(), self.depth + 1);
}

fn consumeUntilCommaOrParen(self: *Parser) []const u8 {
    const input = self.input;
    var depth: usize = 0;
    var i: usize = 0;

    while (i < input.len) : (i += 1) {
        const c = input[i];
        switch (c) {
            '(' => depth += 1,
            ')' => {
                if (depth == 0) break;
                depth -= 1;
            },
            ',' => {
                if (depth == 0) break;
            },
            else => {},
        }
    }

    const result = input[0..i];
    self.input = input[i..];
    return result;
}

const pseudo_elements = [_][]const u8{
    "after",         "backdrop",            "before",          "checkmark",
    "column",        "cue",                 "details-content", "file-selector-button",
    "first-letter",  "first-line",          "grammar-error",   "interest-button",
    "marker",        "permission-icon",     "picker-icon",     "placeholder",
    "scroll-marker", "scroll-marker-group", "search-text",     "select-listbox",
    "selection",     "spelling-error",      "target-text",     "view-transition",
};
const functional_pseudo_elements = [_][]const u8{
    "cue",                            "highlight",                  "part",
    "picker",                         "slotted",                    "view-transition-group",
    "view-transition-group-children", "view-transition-image-pair", "view-transition-new",
    "view-transition-old",
};
// Any other -webkit- name is an unknown, valid pseudo-element.
const webkit_pseudo_classes = [_][]const u8{
    "-webkit-any-link",        "-webkit-autofill",    "-webkit-drag",
    "-webkit-full-page-media", "-webkit-full-screen", "-webkit-full-screen-ancestor",
};
const legacy_pseudo_elements = [_][]const u8{ "before", "after", "first-line", "first-letter" };

fn isPseudoElementStart(self: *const Parser) bool {
    const input = self.input;
    if (std.mem.startsWith(u8, input, "::")) return true;
    if (self.peek() != ':') return false;
    const name = pseudoName(input[1..]);
    const rest = input[1 + name.len ..];
    return inList(name, &legacy_pseudo_elements) and !std.mem.startsWith(u8, rest, "(");
}

fn pseudoName(input: []const u8) []const u8 {
    var i: usize = 0;
    while (i < input.len and (std.ascii.isAlphanumeric(input[i]) or input[i] == '-' or input[i] == '_')) : (i += 1) {}
    return input[0..i];
}

fn inList(name: []const u8, list: []const []const u8) bool {
    for (list) |entry| {
        if (std.ascii.eqlIgnoreCase(name, entry)) return true;
    }
    return false;
}

fn pseudoElement(self: *Parser) !void {
    var current = try self.onePseudoElement();
    while (self.peek() == ':') {
        if (self.isPseudoElementStart()) {
            const next = try self.onePseudoElement();
            if (!current.allowsPseudoElement(next)) return error.InvalidSelector;
            current = next;
            continue;
        }
        self.input = self.input[1..];
        const name = pseudoName(self.input);
        self.input = self.input[name.len..];
        if (self.peek() == '(') {
            const args = try self.arguments();
            const forgiving = (std.ascii.eqlIgnoreCase(name, "is") or std.ascii.eqlIgnoreCase(name, "where")) and
                !current.is("column") and !current.is("slotted");
            if (!forgiving and (args.len == 0 or !current.allowsFunctionalPseudoClass(name))) {
                return error.InvalidSelector;
            }
        } else if (!current.allowsPseudoClass(name)) {
            return error.InvalidSelector;
        }
    }
    if (self.skipSpaces()) return error.InvalidSelector;
}

fn isUnknownWebkit(name: []const u8) bool {
    return name.len > "-webkit-".len and std.ascii.startsWithIgnoreCase(name, "-webkit-") and
        !inList(name, &webkit_pseudo_classes);
}

const tree_abiding_pseudo_elements = [_][]const u8{
    "after",                          "backdrop",                   "before",
    "checkmark",                      "details-content",            "file-selector-button",
    "interest-button",                "marker",                     "permission-icon",
    "picker",                         "picker-icon",                "placeholder",
    "select-listbox",                 "view-transition",            "view-transition-group",
    "view-transition-group-children", "view-transition-image-pair", "view-transition-new",
    "view-transition-old",
};
const element_backed_pseudo_elements = [_][]const u8{ "part", "details-content", "select-listbox", "permission-icon", "picker" };
const scrollbar_pseudo_elements = [_][]const u8{
    "-webkit-resizer",         "-webkit-scrollbar",       "-webkit-scrollbar-button",      "-webkit-scrollbar-corner",
    "-webkit-scrollbar-thumb", "-webkit-scrollbar-track", "-webkit-scrollbar-track-piece",
};
const user_action_pseudo_classes = [_][]const u8{ "active", "focus", "focus-visible", "focus-within", "hover" };
const scrollbar_pseudo_classes = [_][]const u8{
    "active",    "corner-present", "decrement",  "disabled", "double-button",
    "enabled",   "end",            "horizontal", "hover",    "increment",
    "no-button", "single-button",  "start",      "vertical", "window-inactive",
};
const after_part_pseudo_classes = webkit_pseudo_classes ++ [_][]const u8{
    "active",            "active-view-transition",
    "any-link",          "autofill",
    "checked",           "default",
    "defined",           "disabled",
    "enabled",           "focus",
    "focus-visible",     "focus-within",
    "fullscreen",        "future",
    "granted",           "hover",
    "in-range",          "indeterminate",
    "interest-source",   "interest-target",
    "invalid",           "link",
    "modal",             "open",
    "optional",          "out-of-range",
    "past",              "picture-in-picture",
    "placeholder-shown", "popover-open",
    "read-only",         "read-write",
    "required",          "target",
    "target-after",      "target-before",
    "target-current",    "unbounded",
    "user-invalid",      "user-valid",
    "valid",             "visited",
    "window-inactive",   "xr-overlay",
};
const after_part_functional_pseudo_classes = [_][]const u8{ "active-view-transition-type", "dir", "lang", "state" };

const PseudoElement = struct {
    name: []const u8,
    functional: bool,

    fn is(self: PseudoElement, name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(self.name, name);
    }

    fn isElementBacked(self: PseudoElement) bool {
        return inList(self.name, &element_backed_pseudo_elements);
    }

    fn allowsPseudoElement(self: PseudoElement, next: PseudoElement) bool {
        if (self.isElementBacked()) return !next.is("part") and !next.is("slotted") and !(next.is("cue") and next.functional);
        if (self.is("slotted")) return inList(next.name, &tree_abiding_pseudo_elements);
        if (self.is("before") or self.is("after")) return next.is("marker");
        if (self.is("column")) return next.is("scroll-marker");
        return false;
    }

    fn allowsFunctionalPseudoClass(self: PseudoElement, name: []const u8) bool {
        return self.isElementBacked() and inList(name, &after_part_functional_pseudo_classes);
    }

    fn allowsPseudoClass(self: PseudoElement, name: []const u8) bool {
        if (self.isElementBacked()) return inList(name, &after_part_pseudo_classes);
        if (inList(self.name, &scrollbar_pseudo_elements)) return inList(name, &scrollbar_pseudo_classes);
        if (self.is("file-selector-button") or (self.is("cue") and !self.functional) or isUnknownWebkit(self.name)) {
            return inList(name, &user_action_pseudo_classes);
        }
        if (self.is("selection")) return std.ascii.eqlIgnoreCase(name, "window-inactive");
        if (std.ascii.startsWithIgnoreCase(self.name, "view-transition-")) {
            return std.ascii.eqlIgnoreCase(name, "only-child");
        }
        if (self.is("search-text")) return std.ascii.eqlIgnoreCase(name, "current");
        if (self.is("scroll-marker")) {
            return inList(name, &user_action_pseudo_classes) or inList(name, &.{ "target-current", "target-before", "target-after" });
        }
        if (self.is("scroll-marker-group")) return inList(name, &.{ "hover", "focus-within" });
        return false;
    }
};

fn arguments(self: *Parser) ![]const u8 {
    const input = self.input[1..];
    var depth: usize = 0;
    for (input, 0..) |c, i| switch (c) {
        '(' => depth += 1,
        ')' => {
            if (depth == 0) {
                self.input = input[i + 1 ..];
                return std.mem.trim(u8, input[0..i], &std.ascii.whitespace);
            }
            depth -= 1;
        },
        else => {},
    };
    return error.InvalidSelector;
}

fn onePseudoElement(self: *Parser) !PseudoElement {
    const double = std.mem.startsWith(u8, self.input, "::");
    self.input = self.input[if (double) 2 else 1..];
    const name = pseudoName(self.input);
    self.input = self.input[name.len..];

    if (!double) {
        return .{ .name = name, .functional = false };
    }
    if (self.peek() == '(') {
        if (!inList(name, &functional_pseudo_elements)) return error.InvalidSelector;
        const args = try self.arguments();
        if (args.len == 0) return error.InvalidSelector;
        if (std.ascii.eqlIgnoreCase(name, "picker") and !std.ascii.eqlIgnoreCase(args, "select")) {
            return error.InvalidSelector;
        }
        return .{ .name = name, .functional = true };
    }
    if (!inList(name, &pseudo_elements) and !isUnknownWebkit(name)) {
        return error.InvalidSelector;
    }
    return .{ .name = name, .functional = false };
}

fn pseudoClass(self: *Parser, arena: Allocator) !Selector.PseudoClass {
    if (comptime lp.IS_DEBUG) {
        // Should have been verified by caller
        std.debug.assert(self.peek() == ':');
    }

    self.input = self.input[1..];

    const name = pseudoName(self.input);
    if (name.len == 0) {
        return error.InvalidPseudoClass;
    }
    self.input = self.input[name.len..];

    const next = self.peek();

    // Check for functional pseudo-classes like :nth-child(2n+1) or :not(...)
    if (next == '(') {
        self.input = self.input[1..]; // Skip '('

        if (std.mem.eql(u8, name, "nth-child")) {
            const pattern = try self.parseNthPattern();
            const of = try self.parseNthOf(arena);
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            if (of) |selectors| return .{ .nth_child_of = .{ .pattern = pattern, .selectors = selectors } };
            return .{ .nth_child = pattern };
        }

        if (std.mem.eql(u8, name, "nth-last-child")) {
            const pattern = try self.parseNthPattern();
            const of = try self.parseNthOf(arena);
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            if (of) |selectors| return .{ .nth_last_child_of = .{ .pattern = pattern, .selectors = selectors } };
            return .{ .nth_last_child = pattern };
        }

        if (std.mem.eql(u8, name, "nth-of-type")) {
            const pattern = try self.parseNthPattern();
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            return .{ .nth_of_type = pattern };
        }

        if (std.mem.eql(u8, name, "nth-last-of-type")) {
            const pattern = try self.parseNthPattern();
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            return .{ .nth_last_of_type = pattern };
        }

        if (std.mem.eql(u8, name, "not")) {
            // CSS Level 4: :not() can contain a full selector list (comma-separated selectors)
            // e.g., :not(div, .class, #id > span)
            var selectors: Scratch(Selector.Selector) = .{};

            _ = self.skipSpaces();

            // Parse comma-separated selectors
            while (true) {
                if (self.peek() == ')') break;
                if (self.peek() == 0) return error.InvalidPseudoClass;

                // Parse a full selector (with potential combinators and compounds)
                const selector = try self.parseArgument(arena);
                if (selector.hasPseudoElement()) return error.InvalidPseudoClass;
                try selectors.append(arena, selector);

                _ = self.skipSpaces();
                if (self.peek() == ',') {
                    self.input = self.input[1..]; // Skip comma
                    _ = self.skipSpaces();
                    continue;
                }
                break;
            }

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..]; // Skip ')'

            if (selectors.len == 0) return error.InvalidPseudoClass;
            return .{ .not = try selectors.toSlice(arena) };
        }

        if (std.mem.eql(u8, name, "host")) {
            // :host(<compound-selector>)
            _ = self.skipSpaces();
            const selector = try self.parseArgument(arena);
            if (selector.segments().len != 0 or selector.hasPseudoElement()) {
                return error.InvalidPseudoClass;
            }
            _ = self.skipSpaces();
            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];
            return .{ .host_matching = selector.first() };
        }

        if (std.mem.eql(u8, name, "is")) {
            var selectors: Scratch(Selector.Selector) = .{};

            _ = self.skipSpaces();
            while (true) {
                if (self.peek() == ')') break;
                if (self.peek() == 0) return error.InvalidPseudoClass;

                const selector = try self.parseArgument(arena);
                // Invalid here, so the forgiving list drops it.
                if (!selector.hasPseudoElement()) try selectors.append(arena, selector);

                _ = self.skipSpaces();
                if (self.peek() == ',') {
                    self.input = self.input[1..];
                    _ = self.skipSpaces();
                    continue;
                }
                break;
            }

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];

            // Empty :is() is valid per spec - matches nothing
            return .{ .is = try selectors.toSlice(arena) };
        }

        if (std.mem.eql(u8, name, "where")) {
            var selectors: Scratch(Selector.Selector) = .{};

            _ = self.skipSpaces();
            while (true) {
                if (self.peek() == ')') break;
                if (self.peek() == 0) return error.InvalidPseudoClass;

                const selector = try self.parseArgument(arena);
                if (!selector.hasPseudoElement()) try selectors.append(arena, selector);

                _ = self.skipSpaces();
                if (self.peek() == ',') {
                    self.input = self.input[1..];
                    _ = self.skipSpaces();
                    continue;
                }
                break;
            }

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];

            // Empty :where() is valid per spec - matches nothing
            return .{ .where = try selectors.toSlice(arena) };
        }

        if (std.mem.eql(u8, name, "has")) {
            var selectors: Scratch(Selector.Selector) = .{};

            _ = self.skipSpaces();
            while (true) {
                if (self.peek() == ')') break;
                if (self.peek() == 0) return error.InvalidPseudoClass;

                // :has() takes a <relative-selector-list>: each argument may
                // start with an explicit combinator (":has(> div)", ":has(~ p)")
                // and is anchored at the element being matched, with an implied
                // descendant combinator when none is written.
                // https://drafts.csswg.org/selectors-4/#relational
                const combinator = self.parseCombinator();

                const selector = try self.parseArgument(arena);
                if (selector.hasPseudoElement()) return error.InvalidPseudoClass;
                try selectors.append(arena, try absolutize(arena, selector, combinator));

                _ = self.skipSpaces();
                if (self.peek() == ',') {
                    self.input = self.input[1..];
                    _ = self.skipSpaces();
                    continue;
                }
                break;
            }

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];

            if (selectors.len == 0) return error.InvalidPseudoClass;
            return .{ .has = try selectors.toSlice(arena) };
        }

        if (std.mem.eql(u8, name, "lang")) {
            _ = self.skipSpaces();
            const lang_start = self.input;
            var lang_i: usize = 0;
            while (lang_i < lang_start.len and lang_start[lang_i] != ')') : (lang_i += 1) {}
            if (lang_i == 0 or self.peek() == 0) return error.InvalidPseudoClass;

            const lang = try arena.dupe(u8, std.mem.trim(u8, lang_start[0..lang_i], &std.ascii.whitespace));
            self.input = lang_start[lang_i..];

            if (self.peek() != ')') return error.InvalidPseudoClass;
            self.input = self.input[1..];

            return .{ .lang = lang };
        }

        return error.UnknownPseudoClass;
    }

    switch (name.len) {
        4 => switch (@as(u32, @bitCast(name[0..4].*))) {
            asUint("root") => return .root,
            asUint("link") => return .link,
            asUint("host") => return .host,
            else => {},
        },
        5 => switch (@as(u40, @bitCast(name[0..5].*))) {
            asUint("modal") => return .modal,
            asUint("hover") => return .hover,
            asUint("focus") => return .focus,
            asUint("scope") => return .scope,
            asUint("empty") => return .empty,
            asUint("valid") => return .valid,
            else => {},
        },
        6 => switch (@as(u48, @bitCast(name[0..6].*))) {
            asUint("active") => return .active,
            asUint("target") => return .target,
            else => {},
        },
        7 => switch (@as(u56, @bitCast(name[0..7].*))) {
            asUint("checked") => return .checked,
            asUint("visited") => return .visited,
            asUint("enabled") => return .enabled,
            asUint("invalid") => return .invalid,
            asUint("default") => return .default,
            asUint("defined") => return .defined,
            else => {},
        },
        8 => switch (@as(u64, @bitCast(name[0..8].*))) {
            asUint("disabled") => return .disabled,
            asUint("required") => return .required,
            asUint("optional") => return .optional,
            asUint("any-link") => return .any_link,
            asUint("in-range") => return .in_range,
            else => {},
        },
        9 => switch (@as(u72, @bitCast(name[0..9].*))) {
            asUint("read-only") => return .read_only,
            else => {},
        },
        10 => switch (@as(u80, @bitCast(name[0..10].*))) {
            asUint("only-child") => return .only_child,
            asUint("last-child") => return .last_child,
            asUint("read-write") => return .read_write,
            else => {},
        },
        11 => switch (@as(u88, @bitCast(name[0..11].*))) {
            asUint("first-child") => return .first_child,
            else => {},
        },
        12 => switch (@as(u96, @bitCast(name[0..12].*))) {
            asUint("only-of-type") => return .only_of_type,
            asUint("last-of-type") => return .last_of_type,
            asUint("focus-within") => return .focus_within,
            asUint("out-of-range") => return .out_of_range,
            asUint("popover-open") => return .popover_open,
            else => {},
        },
        13 => switch (@as(u104, @bitCast(name[0..13].*))) {
            asUint("first-of-type") => return .first_of_type,
            asUint("focus-visible") => return .focus_visible,
            asUint("indeterminate") => return .indeterminate,
            else => {},
        },
        17 => switch (@as(u136, @bitCast(name[0..17].*))) {
            asUint("placeholder-shown") => return .placeholder_shown,
            else => {},
        },
        else => {},
    }

    return error.UnknownPseudoClass;
}

// Parses the optional "of S" part of :nth-child() and :nth-last-child()
fn parseNthOf(self: *Parser, arena: Allocator) !?[]const Selector.Selector {
    // "of" needs whitespace before it; parseNthPattern may already have skipped it
    const spaced = std.ascii.isWhitespace((self.input.ptr - 1)[0]);
    if (!self.skipSpacesConsumed() and !spaced) {
        return null;
    }
    const input = self.input;
    if (input.len < 3 or !std.ascii.eqlIgnoreCase(input[0..2], "of")) {
        return null;
    }
    // "of" followed by a name character is a longer identifier, not the keyword
    const c = input[2];
    if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '\\' or c >= 0x80) {
        return null;
    }
    self.input = input[2..];
    _ = self.skipSpaces();

    var selectors: Scratch(Selector.Selector) = .{};
    while (true) {
        if (self.peek() == ')' or self.peek() == 0) return error.InvalidPseudoClass;

        const selector = try self.parseArgument(arena);
        if (selector.hasPseudoElement()) return error.InvalidPseudoClass;
        try selectors.append(arena, selector);

        _ = self.skipSpaces();
        if (self.peek() != ',') break;
        self.input = self.input[1..];
        _ = self.skipSpaces();
    }
    return try selectors.toSlice(arena);
}

fn parseNthPattern(self: *Parser) !Selector.NthPattern {
    _ = self.skipSpaces();

    const start = self.input;

    // Check for special keywords
    if (std.mem.startsWith(u8, start, "odd")) {
        self.input = start[3..];
        return .{ .a = 2, .b = 1 };
    }

    if (std.mem.startsWith(u8, start, "even")) {
        self.input = start[4..];
        return .{ .a = 2, .b = 0 };
    }

    // Parse An+B notation
    var a: i32 = 0;
    var b: i32 = 0;
    var has_n = false;

    // Try to parse coefficient 'a'
    var p = self.peek();
    const sign_a: i32 = if (p == '-') blk: {
        self.input = self.input[1..];
        break :blk -1;
    } else if (p == '+') blk: {
        self.input = self.input[1..];
        break :blk 1;
    } else 1;

    p = self.peek();
    if (p == 'n' or p == 'N') {
        // Just 'n' means a=1
        a = sign_a;
        has_n = true;
        self.input = self.input[1..];
    } else {
        // Parse numeric coefficient
        if (self.nthDigits()) |num| {
            p = self.peek();
            if (p == 'n' or p == 'N') {
                a = nthInteger(sign_a, num);
                has_n = true;
                self.input = self.input[1..];
            } else {
                // Just a number, no 'n', so this is 'b'
                b = nthInteger(sign_a, num);
                return .{ .a = 0, .b = b };
            }
        } else if (sign_a != 1) {
            // We had a sign but no number and no 'n'
            return error.InvalidNthPattern;
        }
    }

    if (!has_n) {
        return error.InvalidNthPattern;
    }

    // Parse offset 'b'
    var spaced = self.skipSpacesConsumed();
    p = self.peek();
    if (p == '+' or p == '-') {
        const sign_b: i32 = if (p == '-') -1 else 1;
        self.input = self.input[1..];
        if (self.skipSpacesConsumed()) {
            spaced = true;
        }

        const num = self.nthDigits() orelse return error.InvalidNthPattern;

        // "n-123" written without a space is a single <ident-token> so they
        // aren't clamped. A selector is invalid when they don't fit an i32.
        if (sign_b == -1 and !spaced and num > -std.math.minInt(i32)) {
            return error.InvalidNthPattern;
        }

        b = nthInteger(sign_b, num);
    }

    return .{ .a = a, .b = b };
}

// Consumes a run of ASCII digits in saturating fashion, null if there's none.
fn nthDigits(self: *Parser) ?u32 {
    const input = self.input;
    var num: u32 = 0;
    var i: usize = 0;
    while (i < input.len and std.ascii.isDigit(input[i])) : (i += 1) {
        num = num *| 10 +| (input[i] - '0');
    }
    if (i == 0) {
        return null;
    }
    self.input = input[i..];
    return num;
}

// A CSS <integer> beyond the i32 range is clamped to it, as in Blink.
fn nthInteger(sign: i32, magnitude: u32) i32 {
    return std.math.lossyCast(i32, @as(i64, sign) * magnitude);
}

pub fn id(self: *Parser, arena: Allocator) ![]const u8 {
    if (comptime lp.IS_DEBUG) {
        // should have been verified by caller
        std.debug.assert(self.peek() == '#');
    }

    self.input = self.input[1..]; // Skip '#'
    return self.parseIdentifier(arena, error.InvalidIDSelector);
}

fn class(self: *Parser, arena: Allocator) ![]const u8 {
    if (comptime lp.IS_DEBUG) {
        // should have been verified by caller
        std.debug.assert(self.peek() == '.');
    }

    self.input = self.input[1..]; // Skip '.'
    return self.parseIdentifier(arena, error.InvalidClassSelector);
}

// Parse a CSS identifier (used by id and class selectors)
fn parseIdentifier(self: *Parser, arena: Allocator, err: ParseError) ParseError![]const u8 {
    const input = self.input;

    if (input.len == 0) {
        @branchHint(.cold);
        return err;
    }

    var i: usize = 0;
    const first = input[0];

    if (first == '\\' or first == 0) {
        // First char needs special processing - go straight to slow path
    } else if (first >= 0x80 or std.ascii.isAlphabetic(first) or first == '_') {
        // Valid first char
        i = 1;
    } else if (first == '-') {
        // Dash must be followed by dash, letter, underscore, escape, or non-ASCII
        if (input.len < 2) {
            @branchHint(.cold);
            return err;
        }
        const second = input[1];
        if (second == '-' or second == '\\' or std.ascii.isAlphabetic(second) or second == '_' or second >= 0x80) {
            i = 1; // First char validated, start scanning from position 1
        } else {
            @branchHint(.cold);
            return err;
        }
    } else {
        @branchHint(.cold);
        return err;
    }

    // Fast scan remaining characters (no escapes/nulls)
    while (i < input.len) {
        const b = input[i];

        if (b == '\\' or b == 0) {
            // Stop at escape or null - need slow path
            break;
        }

        // Check if valid identifier character
        switch (b) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            0x80...0xFF => {},
            ' ', '\t', '\n', '\r', '.', '#', '>', '+', '~', '[', ':', ')', ']' => break,
            else => {
                @branchHint(.cold);
                return err;
            },
        }
        i += 1;
    }

    // Fast path: no escapes/nulls found
    if (i == input.len or (i > 0 and input[i] != '\\' and input[i] != 0)) {
        if (i == 0) {
            @branchHint(.cold);
            return err;
        }
        self.input = input[i..];
        return input[0..i];
    }

    // Slow path: has escapes or nulls
    return self.consumeEscapedIdentTail(arena, i, err);
}

// Decode the tail of an <ident-token> that contains escape sequences or null.
// The caller is expecteed to have already done a "fast path" scan, and
// `prefix_len` is the part of `self.input` that needs to this "slow path" for
// decoding
fn consumeEscapedIdentTail(self: *Parser, arena: Allocator, prefix_len: usize, err: ParseError) ![]const u8 {
    const input = self.input;

    var result = try std.ArrayList(u8).initCapacity(arena, input.len);
    result.appendSliceAssumeCapacity(input[0..prefix_len]);

    var j = prefix_len;
    while (j < input.len) {
        const b = input[j];

        if (b == '\\') {
            if (j + 1 < input.len) switch (input[j + 1]) {
                // Not a valid escape: the ident ends before the backslash.
                // https://drafts.csswg.org/css-syntax/#starts-with-a-valid-escape
                '\n', '\r', '\x0C' => break,
                else => {},
            };
            j += 1;
            j += try appendEscape(&result, arena, input[j..]);
            continue;
        }

        if (b == 0) {
            try result.appendSlice(arena, "\u{FFFD}");
            j += 1;
            continue;
        }

        switch (b) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            0x80...0xFF => {},
            else => break,
        }
        try result.append(arena, b);
        j += 1;
    }

    if (result.items.len == 0) {
        @branchHint(.cold);
        return err;
    }

    self.input = input[j..];
    return result.items;
}

fn tag(self: *Parser) ![]const u8 {
    var input = self.input;

    // First character: must be letter, underscore, or non-ASCII (>= 0x80)
    // Can also be hyphen if not followed by digit or another hyphen
    const first = input[0];
    if (first == '-') {
        if (input.len < 2) {
            @branchHint(.cold);
            return error.InvalidTagSelector;
        }
        const second = input[1];
        if (second == '-' or std.ascii.isDigit(second)) {
            @branchHint(.cold);
            return error.InvalidTagSelector;
        }
    } else if (!std.ascii.isAlphabetic(first) and first != '_' and first < 0x80) {
        @branchHint(.cold);
        return error.InvalidTagSelector;
    }

    var i: usize = 1;
    for (input[1..]) |b| {
        switch (b) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            0x80...0xFF => {}, // non-ASCII characters
            ' ', '\t', '\n', '\r' => break,
            // Stop at selector delimiters
            '.', '#', '>', '+', '~', '[', ':', ')', ']' => break,
            else => {
                @branchHint(.cold);
                return error.InvalidTagSelector;
            },
        }
        i += 1;
    }

    self.input = input[i..];
    return input[0..i];
}

fn attribute(self: *Parser, arena: Allocator) !Selector.Part {
    if (comptime lp.IS_DEBUG) {
        // should have been verified by caller
        std.debug.assert(self.peek() == '[');
    }

    self.input = self.input[1..];
    _ = self.skipSpaces();

    // Optional namespace component: `*|name` (any namespace) or `|name`
    // (no namespace). Attributes are stored by qualified name and almost
    // never namespaced, so both forms match by name.
    if (self.peek() == '*' and self.input.len > 1 and self.input[1] == '|') {
        self.input = self.input[2..];
    } else if (self.peek() == '|' and self.input.len > 1 and self.input[1] != '=') {
        self.input = self.input[1..];
    }

    // Kept as-written in original_name for the case-sensitive match on
    // foreign elements; like the rest of the AST, it borrows the input.
    const attr_name = try self.attributeName(arena);

    // Normalize the name to lowercase for fast matching (consistent with Attribute.normalizeNameForLookup)
    const name = if (Attribute.needsLowerCasing(attr_name))
        try Attribute.normalizeNameForLookupAlloc(arena, .wrap(attr_name))
    else
        lp.String.wrap(attr_name);

    _ = self.skipSpaces();

    // Unexpected EOF closes all open constructs per CSS Syntax, so a
    // dangling `[foo` is a valid presence selector.
    if (self.peek() == ']' or self.peek() == 0) {
        if (self.peek() == ']') {
            self.input = self.input[1..];
        }
        const attr = try arena.create(Selector.Attribute);
        attr.* = .{
            .name = name,
            .matcher = .presence,
            .original_name = .wrap(attr_name),
            .value_case = .sensitive,
        };
        return .{ .attribute = attr };
    }

    const matcher_type = try self.attributeMatcher();
    _ = self.skipSpaces();

    const value = try self.attributeValue(arena);
    _ = self.skipSpaces();

    // Parse optional case-sensitivity flag
    var value_case: Selector.AttributeValueCase = if (case_insensitive_html_attributes.has(name.str())) .html_legacy else .sensitive;
    if (std.ascii.toLower(self.peek()) == 'i') {
        self.input = self.input[1..];
        value_case = .insensitive;
        _ = self.skipSpaces();
    } else if (std.ascii.toLower(self.peek()) == 's') {
        // 's' flag means case-sensitive (explicit)
        self.input = self.input[1..];
        value_case = .sensitive;
        _ = self.skipSpaces();
    }

    // As above, EOF stands in for the closing bracket ([align="center").
    if (self.peek() == ']') {
        self.input = self.input[1..];
    } else if (self.peek() != 0) {
        return error.InvalidAttributeSelector;
    }

    const never = switch (matcher_type) {
        .starts_with, .ends_with, .substring => value.len == 0,
        .word => value.len == 0 or std.mem.findAny(u8, value, &std.ascii.whitespace) != null,
        .exact, .prefix_dash, .presence => false,
    };
    if (never) {
        return .never;
    }

    const matcher: Selector.AttributeMatcher = switch (matcher_type) {
        .exact => .{ .exact = value },
        .word => .{ .word = value },
        .prefix_dash => .{ .prefix_dash = value },
        .starts_with => .{ .starts_with = value },
        .ends_with => .{ .ends_with = value },
        .substring => .{ .substring = value },
        .presence => unreachable,
    };

    const attr = try arena.create(Selector.Attribute);
    attr.* = .{
        .name = name,
        .matcher = matcher,
        .original_name = .wrap(attr_name),
        .value_case = value_case,
    };
    return .{ .attribute = attr };
}

// Attributes whose values match ASCII case-insensitively on HTML elements
// unless the selector has an `s` flag.
// https://html.spec.whatwg.org/multipage/semantics-other.html#case-sensitivity-of-selectors
const case_insensitive_html_attributes = std.StaticStringMap(void).initComptime(.{
    .{ "accept", {} },
    .{ "accept-charset", {} },
    .{ "align", {} },
    .{ "alink", {} },
    .{ "axis", {} },
    .{ "bgcolor", {} },
    .{ "charset", {} },
    .{ "checked", {} },
    .{ "clear", {} },
    .{ "codetype", {} },
    .{ "color", {} },
    .{ "compact", {} },
    .{ "declare", {} },
    .{ "defer", {} },
    .{ "dir", {} },
    .{ "direction", {} },
    .{ "disabled", {} },
    .{ "enctype", {} },
    .{ "face", {} },
    .{ "frame", {} },
    .{ "hreflang", {} },
    .{ "http-equiv", {} },
    .{ "lang", {} },
    .{ "language", {} },
    .{ "link", {} },
    .{ "media", {} },
    .{ "method", {} },
    .{ "multiple", {} },
    .{ "nohref", {} },
    .{ "noresize", {} },
    .{ "noshade", {} },
    .{ "nowrap", {} },
    .{ "readonly", {} },
    .{ "rel", {} },
    .{ "rev", {} },
    .{ "rules", {} },
    .{ "scope", {} },
    .{ "scrolling", {} },
    .{ "selected", {} },
    .{ "shape", {} },
    .{ "target", {} },
    .{ "text", {} },
    .{ "type", {} },
    .{ "valign", {} },
    .{ "valuetype", {} },
    .{ "vlink", {} },
});

fn attributeName(self: *Parser, arena: Allocator) ![]const u8 {
    const input = self.input;
    if (input.len == 0) {
        return error.InvalidAttributeSelector;
    }

    const first = input[0];
    if (first != '\\' and first != 0 and !std.ascii.isAlphabetic(first) and first != '_' and first < 0x80) {
        return error.InvalidAttributeSelector;
    }

    // Fast scan until we hit a character that needs special handling
    var i: usize = if (first == '\\' or first == 0) 0 else 1;
    while (i < input.len) : (i += 1) {
        switch (input[i]) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            0x80...0xFF => {},
            else => break,
        }
    }

    if (i == input.len or (input[i] != '\\' and input[i] != 0)) {
        // Fast path fully completed (no escapes/nulls in the name)
        if (i == 0) {
            @branchHint(.cold);
            return error.InvalidAttributeSelector;
        }
        self.input = input[i..];
        return input[0..i];
    }

    // Slow path: decode escape sequences (and null -> U+FFFD).
    return self.consumeEscapedIdentTail(arena, i, error.InvalidAttributeSelector);
}

fn attributeMatcher(self: *Parser) !std.meta.FieldEnum(Selector.AttributeMatcher) {
    const input = self.input;
    if (input.len < 2) {
        return error.InvalidAttributeSelector;
    }

    if (input[0] == '=') {
        self.input = input[1..];
        return .exact;
    }

    self.input = input[2..];
    return switch (@as(u16, @bitCast(input[0..2].*))) {
        asUint("~=") => .word,
        asUint("|=") => .prefix_dash,
        asUint("^=") => .starts_with,
        asUint("$=") => .ends_with,
        asUint("*=") => .substring,
        else => return error.InvalidAttributeSelector,
    };
}

fn attributeValue(self: *Parser, arena: Allocator) ![]const u8 {
    const input = self.input;
    if (input.len == 0) {
        return error.InvalidAttributeSelector;
    }

    const quote = input[0];
    if (quote == '"' or quote == '\'') {
        // Walk the string respecting backslash escapes per CSS Syntax Level 3 §4.3.5.
        // Decode \\ \" \' and \<hex digits>, treat \<newline> as a line continuation,
        // and stop at the matching unescaped closing quote.
        // https://drafts.csswg.org/css-syntax/#consume-string-token
        var result = try std.ArrayList(u8).initCapacity(arena, input.len);
        var i: usize = 1;
        while (i < input.len and input[i] != quote) {
            const b = input[i];
            if (b == '\\') {
                if (i + 1 >= input.len) {
                    // Backslash at EOF inside a string is a parse error per spec;
                    // surface it as a missing closing quote.
                    return error.InvalidAttributeSelector;
                }
                const newline = escape.newlineLen(input[i + 1 ..]);
                if (newline > 0) {
                    // Escaped newline inside a string is a line continuation: drop both.
                    i += 1 + newline;
                    continue;
                }
                i += 1 + try appendEscape(&result, arena, input[i + 1 ..]);
                continue;
            }
            if (b == '\n') {
                // Bare newline terminates a string token (parse error).
                return error.InvalidAttributeSelector;
            }
            try result.append(arena, b);
            i += 1;
        }
        if (i >= input.len) return error.InvalidAttributeSelector;
        self.input = input[i + 1 ..];
        return result.items;
    }

    // An unquoted value is an <ident-token>: [x=1] and [x=-1] are invalid.
    return self.parseIdentifier(arena, error.InvalidAttributeSelector);
}

fn asUint(comptime string: anytype) @Int(
    .unsigned,
    @bitSizeOf(@TypeOf(string.*)) - 8, // (- 8) to exclude sentinel 0
) {
    const byteLength = @sizeOf(@TypeOf(string.*)) - 1;
    const expectedType = *const [byteLength:0]u8;
    if (@TypeOf(string) != expectedType) {
        @compileError("expected : " ++ @typeName(expectedType) ++ ", got: " ++ @typeName(@TypeOf(string)));
    }

    return @bitCast(@as(*const [byteLength]u8, string).*);
}

/// Appends the code point of the escape `input` starts with, right after its
/// backslash. Returns how many bytes of `input` the escape spans.
fn appendEscape(result: *std.ArrayList(u8), arena: Allocator, input: []const u8) !usize {
    const decoded = escape.decode(input);
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(decoded.codepoint, &buf) catch unreachable;
    try result.appendSlice(arena, buf[0..len]);
    return decoded.len;
}
