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

const std = @import("std");

const Allocator = std.mem.Allocator;

// WHATWG "domain to ASCII" lives in the rust-url FFI (src/rust/html5ever/url.rs),
// which uses the UTS#46-conformant `idna` crate — the same engine rust-url
// itself uses.
extern "c" fn lpurl_domain_to_ascii(
    host_ptr: [*]const u8,
    host_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
) i32;

extern "c" fn lpurl_free(ptr: ?[*]u8, len: usize) void;

/// True if `host` contains any non-ASCII byte and therefore needs IDNA
/// processing. Pure-ASCII hostnames are returned unchanged by `toAscii`,
/// so callers can use this as a fast path to skip the C call entirely.
pub fn needsAscii(host: []const u8) bool {
    for (host) |byte| {
        if (byte >= 0x80) {
            return true;
        }
    }
    return false;
}

/// Convert a UTF-8 hostname to its ASCII (Punycode) form per UTS#46
/// non-transitional processing — the algorithm WHATWG URL invokes as
/// "domain to ASCII". Returns an allocator-owned slice.
pub fn toAscii(allocator: Allocator, host: []const u8) ![]u8 {
    var out_len: usize = 0;
    var out_ptr: ?[*]u8 = null;
    if (lpurl_domain_to_ascii(host.ptr, host.len, &out_ptr, &out_len) != 0) {
        return error.Idna;
    }
    defer lpurl_free(out_ptr, out_len);
    return allocator.dupe(u8, out_ptr.?[0..out_len]);
}
