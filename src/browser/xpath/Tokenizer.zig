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

//! XPath 1.0 expression tokenizer.
//!
//! HTML-pragmatic behavior: lenient whitespace, case-preserving names,
//! no escape processing in string literals (use the other quote type
//! to embed), unknown characters silently skipped.
//!
//! The tokenizer borrows from the input slice and never allocates.
//! `next()` always returns a token; `.eof` is terminal and idempotent.

const std = @import("std");

const Tokenizer = @This();

pub const Token = union(enum) {
    /// String literal: `'foo'` or `"foo"`. Quotes are stripped; escapes
    /// are not interpreted (the polyfill takes the raw substring).
    string: []const u8,

    /// Numeric literal: `123`, `1.5`, `.5`, `5.`. f64 matches the
    /// runtime number type.
    number: f64,

    /// Bare identifier — element/function/axis name, an `or`/`and`/
    /// `div`/`mod` keyword, or a namespace-prefixed name (`prefix:local`,
    /// `prefix:*`). The colon and optional wildcard are preserved
    /// verbatim so the parser can split.
    name: []const u8,

    slash, // `/`
    double_slash, // `//`
    dot, // `.`
    double_dot, // `..`
    at, // `@`
    lparen, // `(`
    rparen, // `)`
    lbracket, // `[`
    rbracket, // `]`
    comma, // `,`
    pipe, // `|`
    eq, // `=`
    neq, // `!=`
    lt, // `<`
    lte, // `<=`
    gt, // `>`
    gte, // `>=`
    plus, // `+`
    minus, // `-`
    star, // `*`
    dollar, // `$`
    double_colon, // `::`
    eof,
};

input: []const u8,
position: usize = 0,

fn isEof(self: *const Tokenizer) bool {
    return self.position >= self.input.len;
}

// True iff the input has at least `n` bytes left after the current one
// — i.e. `byteAt(n)` will not read past the end.
fn hasAtLeast(self: *const Tokenizer, n: usize) bool {
    return self.position + n < self.input.len;
}

fn byteAt(self: *const Tokenizer, offset: usize) u8 {
    return self.input[self.position + offset];
}

fn skipWhitespace(self: *Tokenizer) void {
    while (!self.isEof()) {
        switch (self.input[self.position]) {
            ' ', '\t', '\n', '\r' => self.position += 1,
            else => return,
        }
    }
}

fn isNameStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isNameContinue(c: u8) bool {
    return isNameStart(c) or std.ascii.isDigit(c) or c == '-' or c == '.';
}

fn consumeString(self: *Tokenizer, quote: u8) Token {
    self.position += 1; // opening quote
    const start = self.position;
    while (!self.isEof() and self.input[self.position] != quote) {
        self.position += 1;
    }
    const value = self.input[start..self.position];
    // Closing quote skipped; at EOF we just emit what we have (polyfill parity).
    if (!self.isEof()) self.position += 1;
    return .{ .string = value };
}

fn consumeNumber(self: *Tokenizer) Token {
    const start = self.position;
    while (!self.isEof() and std.ascii.isDigit(self.input[self.position])) {
        self.position += 1;
    }
    if (!self.isEof() and self.input[self.position] == '.') {
        self.position += 1;
        while (!self.isEof() and std.ascii.isDigit(self.input[self.position])) {
            self.position += 1;
        }
    }
    // Caller only enters consumeNumber on a digit or `.digit`, so the
    // slice is always `\d+(\.\d*)?` or `\.\d+` — both accepted by
    // parseFloat (verified against Zig 0.15.2).
    const value = std.fmt.parseFloat(f64, self.input[start..self.position]) catch unreachable;
    return .{ .number = value };
}

fn consumeName(self: *Tokenizer) Token {
    const start = self.position;
    while (!self.isEof() and isNameContinue(self.input[self.position])) {
        self.position += 1;
    }

    // Optional namespace prefix: `prefix:local` or `prefix:*`. A `::`
    // is the axis separator and belongs to the next token, so peek
    // for a single `:` not followed by another `:`.
    if (!self.isEof() and self.input[self.position] == ':' and
        (self.position + 1 >= self.input.len or self.input[self.position + 1] != ':'))
    {
        self.position += 1; // `:`
        if (!self.isEof() and self.input[self.position] == '*') {
            self.position += 1;
        } else {
            while (!self.isEof() and isNameContinue(self.input[self.position])) {
                self.position += 1;
            }
        }
    }

    return .{ .name = self.input[start..self.position] };
}

pub fn next(self: *Tokenizer) Token {
    while (true) {
        self.skipWhitespace();
        if (self.isEof()) return .eof;

        const c = self.byteAt(0);

        if (c == '"' or c == '\'') {
            return self.consumeString(c);
        }

        if (std.ascii.isDigit(c) or (c == '.' and self.hasAtLeast(1) and std.ascii.isDigit(self.byteAt(1)))) {
            return self.consumeNumber();
        }

        if (self.hasAtLeast(1)) {
            const c2 = self.byteAt(1);
            switch (c) {
                '/' => if (c2 == '/') {
                    self.position += 2;
                    return .double_slash;
                },
                ':' => if (c2 == ':') {
                    self.position += 2;
                    return .double_colon;
                },
                '!' => if (c2 == '=') {
                    self.position += 2;
                    return .neq;
                },
                '<' => if (c2 == '=') {
                    self.position += 2;
                    return .lte;
                },
                '>' => if (c2 == '=') {
                    self.position += 2;
                    return .gte;
                },
                '.' => if (c2 == '.') {
                    self.position += 2;
                    return .double_dot;
                },
                else => {},
            }
        }

        const single: ?Token = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '[' => .lbracket,
            ']' => .rbracket,
            ',' => .comma,
            '|' => .pipe,
            '=' => .eq,
            '<' => .lt,
            '>' => .gt,
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '$' => .dollar,
            '/' => .slash,
            '@' => .at,
            '.' => .dot,
            else => null,
        };
        if (single) |tok| {
            self.position += 1;
            return tok;
        }

        if (isNameStart(c)) {
            return self.consumeName();
        }

        // Polyfill parity (decision #2): unknown characters are
        // silently skipped, never an error.
        self.position += 1;
    }
}

const testing = std.testing;
