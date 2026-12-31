// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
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

// "data: URL processor" — https://fetch.spec.whatwg.org/#data-url-processor.
// The single home for data: parsing: the HttpClient synthetic-scheme path and
// ScriptManager (<script src="data:...">) both go through here.

const std = @import("std");
const URL = @import("URL.zig");
const Mime = @import("Mime.zig");
const base64 = @import("webapi/encoding/base64.zig");

const Allocator = std.mem.Allocator;

pub const Parsed = struct {
    body: []const u8,
    content_type: []const u8,
};

pub fn parse(arena: Allocator, url: []const u8) !Parsed {
    if (std.mem.startsWith(u8, url, "data:") == false) {
        return error.InvalidDataUrl;
    }

    // The fragment is not part of the data.
    const after = url["data:".len .. std.mem.findScalar(u8, url, '#') orelse url.len];

    const comma = std.mem.findScalarPos(u8, after, 0, ',') orelse return error.InvalidDataUrl;
    var meta = std.mem.trim(u8, after[0..comma], ascii_whitespace);
    const encoded_body = after[comma + 1 ..];

    // A trailing ";" + optional spaces + "base64" selects base64 decoding.
    const is_base64 = blk: {
        if (meta.len < "base64".len) break :blk false;
        const tail = meta[meta.len - "base64".len ..];
        if (!std.ascii.eqlIgnoreCase(tail, "base64")) break :blk false;
        const head = std.mem.trimEnd(u8, meta[0 .. meta.len - "base64".len], " ");
        if (head.len == 0 or head[head.len - 1] != ';') break :blk false;
        meta = head[0 .. head.len - 1];
        break :blk true;
    };

    // e.g. "data:;charset=utf-8,x" -> "text/plain;charset=utf-8"
    const mime_type = if (std.mem.startsWith(u8, meta, ";")) try arena.print("text/plain{s}", .{meta}) else meta;
    var content_type = try Mime.serialize(arena, mime_type);
    if (content_type.len == 0) {
        content_type = "text/plain;charset=US-ASCII";
    }

    const body_text = try URL.unescape(arena, encoded_body);
    const body = if (is_base64) try base64Decode(arena, body_text) else body_text;

    return .{ .content_type = content_type, .body = body };
}

// https://infra.spec.whatwg.org/#ascii-whitespace (unlike std.ascii.whitespace, no VT)
const ascii_whitespace = "\t\n\x0c\r ";

fn base64Decode(arena: Allocator, input: []const u8) ![]const u8 {
    // Forgiving-base64 decode — https://infra.spec.whatwg.org/#forgiving-base64-decode.
    // Shared with atob via the encoding helper; remap to this module's error name.
    return base64.decode(arena, .{ .raw = input }) catch return error.InvalidBase64;
}
