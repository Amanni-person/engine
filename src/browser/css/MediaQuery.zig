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

//! Media-query evaluator for inline `<style>` @media rules and
//! `window.matchMedia()`. Deliberately narrow scope: external
//! `<link rel="stylesheet">` fetch is not implemented and not in scope here.
//!
//! Spec subset (Media Queries Level 4 §3) sufficient for the responsive
//! patterns observed in agentic-AI / scraping targets:
//!   - Media types: `all`, `screen`, `print`, `speech`, `tv`
//!   - Features: `width` / `min-width` / `max-width`,
//!               `height` / `min-height` / `max-height`,
//!               `device-width` / `min-device-width` / `max-device-width`,
//!               `device-height` / `min-device-height` / `max-device-height`,
//!               `orientation` (portrait | landscape).
//!   - User preferences (Media Queries Level 5 §12), at the values of a
//!     browser with none set: `prefers-color-scheme` (light),
//!     `prefers-reduced-motion` and `prefers-contrast` (no-preference),
//!     `forced-colors` (none).
//!   - Devices: `pointer`, `hover`, `any-pointer`, `any-hover` (none: no
//!     pointing device), `color-gamut` (srgb), `dynamic-range` (standard).
//!   - Range form for `width` / `height` / `device-*`: `(width >= 600px)`,
//!     `(600px < width)`, `(400px <= width < 800px)`.
//!   - Length values: `px` and the other absolute units, `em` / `rem`
//!     (1em = 16px), `vw` / `vh`, and bare `0`.
//!     `calc()`, `min()`, `max()` and `clamp()` of those.
//!   - Operators: `,` (OR), `and`, `or`, `not`, `only`, and nested conditions.
//!
//! A query that ends up unknown (see Kleene) or doesn't match the grammar is
//! `false`. The remaining comma-separated branches are still evaluated
//! independently.
//!
//! See lightpanda-io/browser#2363 sibling and the surrounding discussion
//! around C10 (inline-only narrow scope, no external CSS fetch).

const std = @import("std");

const Viewport = @import("../Viewport.zig");
const units = @import("units.zig");

const range = @import("range.zig");
const Calc = @import("../StyleManager.zig").Calc;
const Tokenizer = @import("Tokenizer.zig");

/// Returns true if `query` matches the given viewport. Comma-separated
/// queries are evaluated independently and combined with OR.
pub fn matches(query: []const u8, viewport: Viewport) bool {
    if (hasUnterminatedComment(query)) {
        // Reject any input with an unbalanced `/* ...` before parsing. Every
        // downstream scanner is comment-aware but only on the assumption that
        // each comment is closed; an unterminated one would otherwise silently
        // swallow the rest of the input and could flip a partially-parsed query
        // to `true`.
        return false;
    }

    if (trimWsAndComments(query).len == 0) {
        // An empty media query list matches everything
        return true;
    }

    var it = ListIterator.init(query);
    while (it.next()) |piece| {
        if (matchesSingle(piece, viewport)) {
            return true;
        }
    }
    return false;
}

/// The queries of a comma-separated media query list
pub const ListIterator = struct {
    rest: []const u8,

    pub fn init(list: []const u8) ListIterator {
        return .{ .rest = list };
    }

    pub fn next(self: *ListIterator) ?[]const u8 {
        while (self.rest.len > 0) {
            const cut = nextTopLevelComma(self.rest);
            const piece = trimWsAndComments(self.rest[0..cut]);
            self.rest = if (cut == self.rest.len) "" else self.rest[cut + 1 ..];
            if (piece.len > 0) {
                return piece;
            }
        }
        return null;
    }
};

/// Returns true if `s` contains an opening `/*` without a matching `*/`.
/// Called once at the top of `matches`; lets every other scanner trust that
/// comments are balanced.
fn hasUnterminatedComment(s: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < s.len) {
        if (s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return true;
            i = close + 2;
            continue;
        }
        i += 1;
    }
    return false;
}

/// Advance `i` past any whitespace and `/* ... */` comments. Assumes
/// comments are balanced (see `hasUnterminatedComment`); an unterminated
/// comment encountered defensively returns `s.len` so the caller breaks out.
fn skipWsAndComments(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) {
        if (std.ascii.isWhitespace(s[i])) {
            i += 1;
        } else if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return s.len;
            i = close + 2;
        } else break;
    }
    return i;
}

/// Strip leading and trailing whitespace and `/* ... */` comments from `s`.
/// Interior trivia is preserved; token-by-token scanners skip it as they go.
pub fn trimWsAndComments(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end) {
        if (std.ascii.isWhitespace(s[start])) {
            start += 1;
        } else if (start + 1 < end and s[start] == '/' and s[start + 1] == '*') {
            const close = std.mem.findPos(u8, s, start + 2, "*/") orelse return s[start..end];
            start = close + 2;
        } else break;
    }
    while (end > start) {
        if (std.ascii.isWhitespace(s[end - 1])) {
            end -= 1;
        } else if (end >= start + 2 and s[end - 1] == '/' and s[end - 2] == '*') {
            const open_rel = std.mem.findLast(u8, s[start .. end - 2], "/*") orelse return s[start..end];
            end = start + open_rel;
        } else break;
    }
    return s[start..end];
}

/// First occurrence of `needle` in `s` that is not inside a `/* ... */`
/// comment. Comments are assumed balanced (see `hasUnterminatedComment`).
fn indexOfScalarSkippingComments(s: []const u8, needle: u8) ?usize {
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return null;
            i = close + 2;
            continue;
        }
        if (s[i] == needle) return i;
        i += 1;
    }
    return null;
}

fn nextTopLevelComma(s: []const u8) usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return s.len;
            i = close + 2;
            continue;
        }
        switch (s[i]) {
            '(' => depth += 1,
            ')' => if (depth > 0) {
                depth -= 1;
            },
            ',' => if (depth == 0) return i,
            else => {},
        }
        i += 1;
    }
    return s.len;
}

fn matchesSingle(query: []const u8, viewport: Viewport) bool {
    var parser: Parser = .{ .s = query, .viewport = viewport };
    return parser.mediaQuery() == .true;
}

/// Whether `condition`, a `<media-condition>` (no media type), matches: null
/// when it isn't one. For `<img sizes>`, whose entries are skipped then.
pub fn matchesCondition(condition: []const u8, viewport: Viewport) ?bool {
    if (hasUnterminatedComment(condition)) {
        return null;
    }
    var parser: Parser = .{ .s = condition, .viewport = viewport };
    const result = parser.condition(true) orelse return null;
    if (parser.atEnd() == false) {
        return null;
    }
    return result == .true;
}

/// Media Queries 4's three values: an unknown feature or a value it doesn't
/// take is neither true nor false, and a query that ends up unknown is false.
const Kleene = enum {
    false,
    true,
    unknown,

    fn of(value: bool) Kleene {
        return if (value) .true else .false;
    }

    fn not(self: Kleene) Kleene {
        return switch (self) {
            .true => .false,
            .false => .true,
            .unknown => .unknown,
        };
    }

    fn @"and"(a: Kleene, b: Kleene) Kleene {
        if (a == .false or b == .false) return .false;
        if (a == .unknown or b == .unknown) return .unknown;
        return .true;
    }

    fn @"or"(a: Kleene, b: Kleene) Kleene {
        if (a == .true or b == .true) return .true;
        if (a == .unknown or b == .unknown) return .unknown;
        return .false;
    }
};

// The grammar of Media Queries 4 §3: a null result is a query that doesn't
// match it (`not all`).
const Parser = struct {
    s: []const u8,
    i: usize = 0,
    viewport: Viewport,
    // Parentheses nest by recursion: cap them for the stack
    depth: u8 = 0,

    fn atEnd(self: *Parser) bool {
        self.i = skipWsAndComments(self.s, self.i);
        return self.i >= self.s.len;
    }

    // The ident at the cursor, not consumed
    fn peekWord(self: *Parser) ?[]const u8 {
        self.i = skipWsAndComments(self.s, self.i);
        var end = self.i;
        while (end < self.s.len and isIdentChar(self.s[end])) {
            end += 1;
        }
        if (end == self.i or (end < self.s.len and self.s[end] == '(')) {
            return null;
        }
        return self.s[self.i..end];
    }

    // `<media-condition>`, or `[not | only]? <media-type> [and
    // <media-condition-without-or>]?`
    fn mediaQuery(self: *Parser) ?Kleene {
        if (self.atEnd()) return null;
        const start = self.i;
        if (self.condition(true)) |result| {
            if (self.atEnd()) return result;
        }
        self.i = start;

        var negate = false;
        var word = self.peekWord() orelse return null;
        if (std.ascii.eqlIgnoreCase(word, "not") or std.ascii.eqlIgnoreCase(word, "only")) {
            negate = std.ascii.eqlIgnoreCase(word, "not");
            self.i += word.len;
            word = self.peekWord() orelse return null;
        }
        for ([_][]const u8{ "not", "only", "and", "or", "layer" }) |reserved| {
            if (std.ascii.eqlIgnoreCase(word, reserved)) return null;
        }
        self.i += word.len;
        // An unknown media type is valid and matches nothing
        var result: Kleene = .of(isScreen(word));
        if (self.atEnd() == false) {
            const joint = self.peekWord() orelse return null;
            if (std.ascii.eqlIgnoreCase(joint, "and") == false) return null;
            self.i += joint.len;
            result = result.@"and"(self.condition(false) orelse return null);
            if (self.atEnd() == false) return null;
        }
        return if (negate) result.not() else result;
    }

    // `not <media-in-parens>`, or `<media-in-parens>` joined by all `and`s or
    // all `or`s (`or` only where `allow_or`)
    fn condition(self: *Parser, allow_or: bool) ?Kleene {
        if (self.peekWord()) |word| {
            if (std.ascii.eqlIgnoreCase(word, "not") == false) return null;
            self.i += word.len;
            return (self.inParens() orelse return null).not();
        }
        var result = self.inParens() orelse return null;
        var joint: ?bool = null; // true for `or`
        while (true) {
            const before = self.i;
            const word = self.peekWord() orelse {
                self.i = before;
                return result;
            };
            const is_or = std.ascii.eqlIgnoreCase(word, "or");
            if (is_or == false and std.ascii.eqlIgnoreCase(word, "and") == false) {
                self.i = before;
                return result;
            }
            if (is_or and allow_or == false) return null;
            if (joint) |j| {
                if (j != is_or) return null;
            }
            joint = is_or;
            self.i += word.len;
            const next = self.inParens() orelse return null;
            result = if (is_or) result.@"or"(next) else result.@"and"(next);
        }
    }

    // `( <media-condition> )`, `( <media-feature> )`, or a
    // `<general-enclosed>` (unknown): any other block or function
    fn inParens(self: *Parser) ?Kleene {
        self.i = skipWsAndComments(self.s, self.i);
        if (self.i >= self.s.len) return null;
        const s = self.s;
        if (s[self.i] == '(') {
            if (self.depth == 32) return null;
            const end = findClosingParen(s, self.i) orelse return null;
            const inner = s[self.i + 1 .. end];
            self.i = end + 1;
            var nested: Parser = .{ .s = inner, .viewport = self.viewport, .depth = self.depth + 1 };
            if (nested.condition(true)) |result| {
                if (nested.atEnd()) return result;
            }
            if (hasUnmatchedBracket(inner)) {
                // Not even a <general-enclosed>: its <any-value> can't
                return null;
            }
            return evalFeature(inner, self.viewport);
        }
        var end = self.i;
        while (end < s.len and isIdentChar(s[end])) {
            end += 1;
        }
        if (end > self.i and end < s.len and s[end] == '(') {
            self.i = (findClosingParen(s, end) orelse return null) + 1;
            return .unknown;
        }
        return null;
    }
};

// A `]` or `}` that closes nothing (`(])`), or a `[` or `{` left open
fn hasUnmatchedBracket(s: []const u8) bool {
    var square: usize = 0;
    var curly: usize = 0;
    for (s) |c| {
        switch (c) {
            '[' => square += 1,
            '{' => curly += 1,
            ']' => square = std.math.sub(usize, square, 1) catch return true,
            '}' => curly = std.math.sub(usize, curly, 1) catch return true,
            else => {},
        }
    }
    return square != 0 or curly != 0;
}

fn isScreen(media_type: []const u8) bool {
    return std.ascii.eqlIgnoreCase(media_type, "all") or std.ascii.eqlIgnoreCase(media_type, "screen");
}

fn findClosingParen(s: []const u8, open: usize) ?usize {
    std.debug.assert(s[open] == '(');
    var depth: usize = 1;
    var i = open + 1;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return null;
            i = close + 2;
            continue;
        }
        if (s[i] == '(') {
            depth += 1;
        } else if (s[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
        i += 1;
    }
    return null;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

// A feature we don't evaluate is false when it's one of the spec's (as when
// it has no value here), unknown when it's no feature at all
fn evalFeature(text: []const u8, viewport: Viewport) Kleene {
    const trimmed = trimWsAndComments(text);
    if (trimmed.len == 0) return .unknown;

    if (indexOfScalarSkippingComments(trimmed, ':')) |colon| {
        const name = trimWsAndComments(trimmed[0..colon]);
        const value = trimWsAndComments(trimmed[colon + 1 ..]);
        if (features.get(name) == null) {
            return if (isUnevaluatedFeature(name)) .false else .unknown;
        }
        return if (evalNameValue(name, value, viewport)) |matched| .of(matched) else .unknown;
    }

    for (trimmed) |c| {
        if (!isIdentChar(c)) {
            return if (evalRange(trimmed, viewport)) |matched| .of(matched) else .unknown;
        }
    }
    if (features.get(trimmed) == null) {
        return if (isUnevaluatedFeature(trimmed)) .false else .unknown;
    }
    return .of(evalBoolean(trimmed, viewport));
}

// Media Queries 4 and 5's other features, and the prefixed ones pages use
const unevaluated_features = std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{"aspect-ratio"},                 .{"color"},
    .{"color-index"},                  .{"device-aspect-ratio"},
    .{"device-posture"},               .{"display-mode"},
    .{"environment-blending"},         .{"grid"},
    .{"horizontal-viewport-segments"}, .{"inverted-colors"},
    .{"monochrome"},                   .{"navigation-controls"},
    .{"overflow-block"},               .{"overflow-inline"},
    .{"prefers-reduced-data"},         .{"prefers-reduced-transparency"},
    .{"resolution"},                   .{"scan"},
    .{"scripting"},                    .{"update"},
    .{"vertical-viewport-segments"},   .{"video-color-gamut"},
    .{"video-dynamic-range"},
});

fn isUnevaluatedFeature(name: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(name, "-webkit-")) {
        // -webkit-device-pixel-ratio and the like. Chrome knows no other prefix
        return true;
    }
    var bare = name;
    for ([_][]const u8{ "min-", "max-" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(bare, prefix)) {
            bare = bare[prefix.len..];
            break;
        }
    }
    return unevaluated_features.has(bare);
}

/// The range form of Media Queries 4: `(width >= 600px)`, `(600px < width)`
/// or `(400px <= width < 800px)`. Tailwind 4 emits its breakpoints this way.
fn evalRange(text: []const u8, viewport: Viewport) ?bool {
    var tokenizer: Tokenizer = .{ .input = text };
    const first = range.nextSignificant(&tokenizer) orelse return null;
    if (first == .ident) {
        const size = viewportSize(first.ident, viewport) orelse return null;
        const op = range.operator(&tokenizer) orelse return null;
        const px = lengthPx(range.nextSignificant(&tokenizer) orelse return null, viewport) orelse return null;
        if (range.nextSignificant(&tokenizer) != null) return null;
        return op.compare(size, px);
    }

    const left_px = lengthPx(first, viewport) orelse return null;
    const left_op = range.operator(&tokenizer) orelse return null;
    const name = range.nextSignificant(&tokenizer) orelse return null;
    if (name != .ident) return null;
    const size = viewportSize(name.ident, viewport) orelse return null;
    const left = left_op.flip().compare(size, left_px);
    var probe = tokenizer;
    if (range.nextSignificant(&probe) == null) {
        return left;
    }

    const right_op = range.operator(&tokenizer) orelse return null;
    if (left_op.chains(right_op) == false) return null;
    const right_px = lengthPx(range.nextSignificant(&tokenizer) orelse return null, viewport) orelse return null;
    if (range.nextSignificant(&tokenizer) != null) return null;
    return left and right_op.compare(size, right_px);
}

fn viewportSize(name: []const u8, viewport: Viewport) ?f64 {
    return switch (features.get(name) orelse return null) {
        .width => @floatFromInt(viewport.width),
        .height => @floatFromInt(viewport.height),
        else => null,
    };
}

const Feature = enum {
    width,
    min_width,
    max_width,
    height,
    min_height,
    max_height,
    orientation,
    prefers_color_scheme,
    prefers_reduced_motion,
    prefers_contrast,
    pointer,
    hover,
    forced_colors,
    color_gamut,
    dynamic_range,
};

// The deprecated `device-*` features map onto their viewport counterparts.
// `device-width` is the width of the output device; we have no separate
// screen geometry, and `window.screen.width` already reports the viewport
// (see webapi/Screen.zig), so both stay consistent.
const features = std.StaticStringMapWithEql(Feature, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "width", .width },
    .{ "device-width", .width },
    .{ "min-width", .min_width },
    .{ "min-device-width", .min_width },
    .{ "max-width", .max_width },
    .{ "max-device-width", .max_width },
    .{ "height", .height },
    .{ "device-height", .height },
    .{ "min-height", .min_height },
    .{ "min-device-height", .min_height },
    .{ "max-height", .max_height },
    .{ "max-device-height", .max_height },
    .{ "orientation", .orientation },
    .{ "prefers-color-scheme", .prefers_color_scheme },
    .{ "prefers-reduced-motion", .prefers_reduced_motion },
    .{ "prefers-contrast", .prefers_contrast },
    // No pointing device, so `any-*` is the same as the primary one.
    .{ "pointer", .pointer },
    .{ "any-pointer", .pointer },
    .{ "hover", .hover },
    .{ "any-hover", .hover },
    .{ "forced-colors", .forced_colors },
    .{ "color-gamut", .color_gamut },
    .{ "dynamic-range", .dynamic_range },
});

// User preferences report the values of a browser whose user has set none,
// as Chrome does by default.
fn evalNameValue(name: []const u8, value: []const u8, viewport: Viewport) ?bool {
    const width: f64 = @floatFromInt(viewport.width);
    const height: f64 = @floatFromInt(viewport.height);
    return switch (features.get(name) orelse return null) {
        .width => width == (parseLengthPx(value, viewport) orelse return null),
        .min_width => width >= (parseLengthPx(value, viewport) orelse return null),
        .max_width => width <= (parseLengthPx(value, viewport) orelse return null),
        .height => height == (parseLengthPx(value, viewport) orelse return null),
        .min_height => height >= (parseLengthPx(value, viewport) orelse return null),
        .max_height => height <= (parseLengthPx(value, viewport) orelse return null),
        .orientation => {
            if (std.ascii.eqlIgnoreCase(value, "landscape")) return viewport.width >= viewport.height;
            if (std.ascii.eqlIgnoreCase(value, "portrait")) return viewport.height > viewport.width;
            return null;
        },
        .prefers_color_scheme => keyword(value, &.{ "light", "dark" }) orelse null,
        .prefers_reduced_motion => keyword(value, &.{ "no-preference", "reduce" }) orelse null,
        .prefers_contrast => keyword(value, &.{ "no-preference", "more", "less", "custom" }) orelse null,
        .pointer => keyword(value, &.{ "none", "coarse", "fine" }) orelse null,
        .hover => keyword(value, &.{ "none", "hover" }) orelse null,
        .forced_colors => keyword(value, &.{ "none", "active" }) orelse null,
        .color_gamut => keyword(value, &.{ "srgb", "p3", "rec2020" }) orelse null,
        .dynamic_range => keyword(value, &.{ "standard", "high" }) orelse null,
    };
}

// Whether value is the first of a feature's keywords (the one it has here),
// null when it's none of them
fn keyword(value: []const u8, keywords: []const []const u8) ?bool {
    for (keywords, 0..) |k, i| {
        if (std.ascii.eqlIgnoreCase(value, k)) return i == 0;
    }
    return null;
}

fn evalBoolean(name: []const u8, viewport: Viewport) bool {
    return switch (features.get(name) orelse return false) {
        .width => viewport.width > 0,
        .height => viewport.height > 0,
        .orientation, .prefers_color_scheme, .color_gamut, .dynamic_range => true,
        // `no-preference` and `none` are the false values of these features in
        // a boolean context (Media Queries 5).
        .prefers_reduced_motion, .prefers_contrast, .forced_colors, .pointer, .hover => false,
        // A range prefix needs a value.
        .min_width, .max_width, .min_height, .max_height => false,
    };
}

/// Parse a `<length>`: a single dimension or zero number token, or a calc(),
/// min(), max() or clamp().
/// A negative one is valid, as in Chrome: `(min-width: -1px)` matches.
/// Returns null on any other form.
fn parseLengthPx(value: []const u8, viewport: Viewport) ?f64 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    if (Calc.isCalc(trimmed)) {
        return calcPx(trimmed, viewport);
    }
    var tokenizer: Tokenizer = .{ .input = trimmed };
    const px = lengthPx(tokenizer.next() orelse return null, viewport) orelse return null;
    if (tokenizer.next() != null) return null;
    return px;
}

// A calc() of lengths; percentages have nothing to resolve against
fn calcPx(value: []const u8, viewport: Viewport) ?f64 {
    var parser: Calc.Parser = .{ .tokenizer = .{ .input = value } };
    const calc = parser.calc() orelse return null;
    if (parser.nextToken() != null) return null;
    const t = calc.terms;
    if (t[@backingInt(Calc.Term.percent)] != 0) return null;
    const px = t[@backingInt(Calc.Term.px)] +
        t[@backingInt(Calc.Term.vw)] * @as(f64, @floatFromInt(viewport.width)) / 100 +
        t[@backingInt(Calc.Term.vh)] * @as(f64, @floatFromInt(viewport.height)) / 100 +
        (t[@backingInt(Calc.Term.em)] + t[@backingInt(Calc.Term.rem)]) * 16;
    if (calc.number and px != 0) return null;
    return if (std.math.isFinite(px)) px else null;
}

// Viewport units resolve against the viewport (Media Queries 4 §1.3),
// font-relative ones against the initial font size.
fn lengthPx(token: Tokenizer.Token, viewport: Viewport) ?f64 {
    return switch (token) {
        .number => |n| if (n.value == 0) 0 else null,
        .dimension => |d| {
            const v: f64 = d.value;
            const unit = units.lookup(d.unit) orelse return null;
            return switch (unit) {
                .em, .rem => v * 16,
                .ex, .rex => v * 8,
                .ch, .rch => v * 16 * units.ch_factor,
                .vw => v * @as(f64, @floatFromInt(viewport.width)) / 100,
                .vh => v * @as(f64, @floatFromInt(viewport.height)) / 100,
                .vmin => v * @as(f64, @floatFromInt(@min(viewport.width, viewport.height))) / 100,
                .vmax => v * @as(f64, @floatFromInt(@max(viewport.width, viewport.height))) / 100,
                else => v * (units.absoluteLengthFactor(unit) orelse return null),
            };
        },
        else => null,
    };
}

const testing = std.testing;

fn nestedQuery(comptime depth: usize) []const u8 {
    const open: [depth]u8 = @splat('(');
    const close: [depth]u8 = @splat(')');
    return open ++ "min-width: 0" ++ close;
}
