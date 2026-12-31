// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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

//! Streams an EasyList-syntax filter list, yielding one supported network
//! filter per `next` call. Lines we do not support are skipped.

const std = @import("std");

const NetworkFilter = @import("NetworkFilter.zig");

const Allocator = std.mem.Allocator;

const Parser = @This();

reader: *std.Io.Reader,
first_line: bool = true,
/// Rule-shaped lines that never became a filter: syntax outside our subset,
/// malformed rules, and lines too long to read. Blank lines and comments are
/// not rules, so they never count. The caller adds this to whatever it drops
/// afterwards, so that "skipped" means every rule the list has and we do not.
skipped: usize = 0,
cosmetic: usize = 0,

pub const Error = error{ OutOfMemory, ReadFailed };

/// One rule-shaped line. Dropped lines are surfaced rather than swallowed
/// because an `@@` rule we cannot read still tells the caller that something
/// on that hostname is not meant to be blocked.
pub const Item = union(enum) {
    filter: NetworkFilter,
    /// Already counted in `skipped` or `cosmetic`; the caller only inspects it.
    dropped: Dropped,
};

const Dropped = struct {
    line: []const u8,
    /// Why the filter parser refused it. Null when the line never reached it
    /// (AdGuard `$$` syntax).
    reason: ?NetworkFilter.ParseError,
};

pub fn init(reader: *std.Io.Reader) Parser {
    return .{ .reader = reader };
}

/// Returns the next rule-shaped line, or null at end of list. Allocations
/// come from `arena`; the result borrows from it and from the reader's
/// buffer, so it only stays valid until the following call.
pub fn next(self: *Parser, arena: Allocator) Error!?Item {
    while (try self.takeLine()) |raw_line| {
        var stripped: []const u8 = raw_line;
        if (self.first_line) {
            self.first_line = false;
            if (std.mem.startsWith(u8, stripped, "\xEF\xBB\xBF")) {
                stripped = stripped[3..];
            }
        }
        const line = std.mem.trim(u8, stripped, &std.ascii.whitespace);

        switch (LineClass.fromLine(line)) {
            .empty, .comment => {},
            .unsupported => {
                self.skipped += 1;
                return .{ .dropped = .{ .line = line, .reason = null } };
            },
            .network => {
                if (NetworkFilter.parse(arena, line)) |filter| {
                    return .{ .filter = filter };
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CosmeticFilter => {
                        self.cosmetic += 1;
                        return .{ .dropped = .{ .line = line, .reason = err } };
                    },
                    // Anything else is a line outside the supported subset
                    // or malformed; either way it is not ours to enforce.
                    else => {
                        self.skipped += 1;
                        return .{ .dropped = .{ .line = line, .reason = err } };
                    },
                }
            },
        }
    }
    return null;
}

/// `Io.Reader.takeDelimiter`, except that a line too long to fit the reader's
/// buffer is dropped instead of aborting the list. Nothing that long is a
/// filter we could support, and a single monster line should not cost us the
/// rest of the file.
fn takeLine(self: *Parser) error{ReadFailed}!?[]u8 {
    while (true) {
        if (self.reader.takeDelimiter('\n')) |line| {
            return line;
        } else |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
            error.StreamTooLong => {
                // Counted without knowing what it was: a line we cannot read
                // is a line we cannot rule out being a filter.
                self.skipped += 1;
                // takeDelimiter leaves the stream untouched on StreamTooLong,
                // so the oversized line still has to be stepped over.
                _ = self.reader.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    error.ReadFailed => return error.ReadFailed,
                    error.EndOfStream => return null,
                };
            },
        }
    }
}

const LineClass = enum {
    empty,
    comment,
    network,
    /// Recognized syntax we deliberately do not support (AdGuard HTML filtering `$$`).
    unsupported,

    /// Classifies one trimmed line. There is no cosmetic-separator scan.
    fn fromLine(line: []const u8) LineClass {
        if (line.len == 0) return .empty;

        switch (line[0]) {
            '!', '#' => return .comment,
            '[' => {
                if (std.ascii.startsWithIgnoreCase(line, "[adblock")) return .comment;
            },
            else => {},
        }

        if (line[0] == '|' or std.mem.startsWith(u8, line, "@@|")) return .network;
        if (std.mem.find(u8, line, "$$") != null) return .unsupported;
        return .network;
    }
};

/// The next item that is a filter, skipping over dropped lines.
fn nextFilter(parser: *Parser, arena: Allocator) !?NetworkFilter {
    while (try parser.next(arena)) |item| {
        switch (item) {
            .filter => |filter| return filter,
            .dropped => {},
        }
    }
    return null;
}
