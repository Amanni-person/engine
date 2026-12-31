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

// Deterministic DOM fallback only. This intentionally does not claim to shape
// scripts, apply kerning, or select fonts; a real shaping backend can replace
// this module without changing SVGTextContentElement.

/// A character's width, in em. Spaces, wide and zero-width characters have
/// their own (see advance).
pub const char_width: f64 = 0.6;

// Character counts and indices are UTF-16 code units, to match DOM string
// semantics: an astral codepoint is two addressable characters in browsers.
pub fn utf16Length(text: []const u8) u32 {
    var iterator = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    var result: u32 = 0;
    while (iterator.nextCodepoint()) |codepoint| {
        result += unitLength(codepoint);
    }
    return result;
}

fn unitLength(codepoint: u21) u32 {
    return if (codepoint >= 0x10000) 2 else 1;
}

pub fn width(text: []const u8, font_size: f64) f64 {
    return asciiWidth(text, font_size) orelse decodedWidth(text, font_size);
}

fn decodedWidth(text: []const u8, font_size: f64) f64 {
    var iterator = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    var result: f64 = 0;
    while (iterator.nextCodepoint()) |codepoint| result += advance(codepoint, font_size);
    return result;
}

pub fn substringWidth(text: []const u8, charnum: u32, nchars: u32, font_size: f64) !f64 {
    if (charnum >= utf16Length(text)) return error.IndexSizeError;
    const end = charnum +| nchars;

    // A glyph is measured whenever its unit range intersects the request, so
    // addressing either half of a surrogate pair yields the full glyph, like
    // Chrome does.
    var iterator = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    var unit: u32 = 0;
    var result: f64 = 0;
    while (iterator.nextCodepoint()) |codepoint| {
        const units = unitLength(codepoint);
        if (unit >= end) break;
        if (unit + units > charnum) result += advance(codepoint, font_size);
        unit += units;
    }
    return result;
}

/// Line height for `line-height: normal`, in em.
pub const LINE_HEIGHT = 1.2;

/// Glyph extents above and below the baseline, in em, as in a generic
/// sans-serif face.
pub const ASCENT = 0.8;
pub const DESCENT = 0.2;

pub const WhiteSpace = struct {
    wrap: bool = true, // Lines break between words to fit.
    collapse: bool = true, // run of spaces becomes one and is removed at edges
    newlines: bool = false, // A newline breaks the line.
};

/// The lines a run of text takes: as wide as the widest one.
pub const Lines = struct {
    width: f64 = 0,
    count: u32 = 0,

    pub fn height(self: Lines, font_size: f64) f64 {
        return @as(f64, @floatFromInt(self.count)) * font_size * LINE_HEIGHT;
    }
};

pub fn layout(text: []const u8, font_size: f64, line_width: f64, white_space: WhiteSpace) Lines {
    var wrap: LineWrap = .{ .line_width = line_width, .font_size = font_size, .white_space = white_space };
    wrap.add(text);
    return wrap.lines();
}

pub const LineWrap = struct {
    line_width: f64,
    font_size: f64,
    white_space: WhiteSpace = .{},
    done: Lines = .{},
    x: f64 = 0, // Width used on the current line
    space: f64 = 0, // Spaces due before the next word
    open: bool = false, // The current line has something on it
    has_word: bool = false, // The current line has a word on it
    in_word: bool = false, // The last text added ended mid-word, so the next piece continues it

    pub fn add(self: *LineWrap, text: []const u8) void {
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '\n' and self.white_space.newlines) {
                self.endLine();
                i += 1;
                continue;
            }
            const is_space = std.ascii.isWhitespace(text[i]);
            var end = i + 1;
            while (end < text.len and std.ascii.isWhitespace(text[end]) == is_space and text[end] != '\n') {
                end += 1;
            }
            if (is_space) {
                self.addSpace(text[i..end]);
            } else {
                self.addWord(text[i..end]);
            }
            i = end;
        }
    }

    pub fn lines(self: LineWrap) Lines {
        var copy = self;
        if (copy.open) {
            copy.endLine();
        }
        return copy.done;
    }

    pub fn height(self: LineWrap) f64 {
        return self.lines().height(self.font_size);
    }

    /// height, in whole pixels like scroll offsets
    pub fn wrappedHeight(self: LineWrap) f64 {
        return @ceil(self.height());
    }

    fn addSpace(self: *LineWrap, run: []const u8) void {
        self.in_word = false;
        if (self.white_space.collapse == false) {
            self.space += width(run, self.font_size);
            self.open = true;
        } else if (self.has_word) {
            self.space = advance(' ', self.font_size);
        }
    }

    fn addWord(self: *LineWrap, word: []const u8) void {
        const w = width(word, self.font_size);
        if (self.in_word) {
            // No break inside a word
            self.x += w;
        } else if (self.white_space.wrap and self.has_word and self.x + self.space + w > self.line_width) {
            // Spaces at the break hang off the end of the line
            self.space = 0;
            self.endLine();
            self.x = w;
        } else {
            self.x += self.space + w;
        }
        self.space = 0;
        self.open = true;
        self.has_word = true;
        self.in_word = true;
    }

    fn endLine(self: *LineWrap) void {
        if (self.white_space.collapse == false) {
            self.x += self.space;
        }
        self.done.count += 1;
        self.done.width = @max(self.done.width, self.x);
        self.x = 0;
        self.space = 0;
        self.open = false;
        self.has_word = false;
        self.in_word = false;
    }
};

// width without decoding, for text that is all ASCII (most of it): the same
// advances, added in the same order, so the same sum to the bit. Null when
// some byte isn't ASCII.
fn asciiWidth(text: []const u8, font_size: f64) ?f64 {
    const glyph = font_size * char_width;
    const space = font_size * 0.33;
    const tab = font_size * 1.32;
    var result: f64 = 0;
    for (text) |byte| {
        result += switch (byte) {
            0x80...0xff => return null,
            '\n', '\r' => 0,
            '\t' => tab,
            else => if (std.ascii.isWhitespace(byte)) space else glyph,
        };
    }
    return result;
}

fn advance(codepoint: u21, font_size: f64) f64 {
    if (isZeroWidth(codepoint)) return 0;
    if (codepoint == '\n' or codepoint == '\r') return 0;
    if (codepoint == '\t') return font_size * 1.32;
    if (std.ascii.isWhitespace(@intCast(@min(codepoint, 0x7f)))) return font_size * 0.33;
    if (isWide(codepoint)) return font_size;
    return font_size * char_width;
}

fn isZeroWidth(codepoint: u21) bool {
    return codepoint == 0x200c or codepoint == 0x200d or
        (codepoint >= 0x0300 and codepoint <= 0x036f) or
        (codepoint >= 0x1ab0 and codepoint <= 0x1aff) or
        (codepoint >= 0x1dc0 and codepoint <= 0x1dff) or
        (codepoint >= 0x20d0 and codepoint <= 0x20ff) or
        (codepoint >= 0xfe00 and codepoint <= 0xfe0f) or
        (codepoint >= 0xfe20 and codepoint <= 0xfe2f) or
        (codepoint >= 0xe0100 and codepoint <= 0xe01ef);
}

fn isWide(codepoint: u21) bool {
    return (codepoint >= 0x1100 and codepoint <= 0x115f) or
        codepoint == 0x2329 or codepoint == 0x232a or
        (codepoint >= 0x2e80 and codepoint <= 0xa4cf) or
        (codepoint >= 0xac00 and codepoint <= 0xd7a3) or
        (codepoint >= 0xf900 and codepoint <= 0xfaff) or
        (codepoint >= 0xfe10 and codepoint <= 0xfe19) or
        (codepoint >= 0xfe30 and codepoint <= 0xfe6f) or
        (codepoint >= 0xff00 and codepoint <= 0xff60) or
        (codepoint >= 0xffe0 and codepoint <= 0xffe6) or
        (codepoint >= 0x1f000 and codepoint <= 0x1faff) or
        (codepoint >= 0x20000 and codepoint <= 0x3fffd);
}
