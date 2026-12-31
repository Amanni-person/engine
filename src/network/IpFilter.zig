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
const posix = std.posix;
const libcurl = @import("../sys/libcurl.zig");

const IpFilter = @This();

/// Binary representation for bitwise CIDR comparison.
const Ipv4Addr = [4]u8;
const Ipv6Addr = [16]u8;

const CidrV4 = struct {
    network: u32,
    mask: u32,

    fn fromPrefix(addr: Ipv4Addr, prefix_len: u6) CidrV4 {
        const network = std.mem.readInt(u32, &addr, .big);
        const mask: u32 = if (prefix_len == 0)
            0
        else if (prefix_len == 32)
            0xFFFFFFFF
        else
            ~(@as(u32, 0xFFFFFFFF) >> @intCast(prefix_len));
        return .{ .network = network, .mask = mask };
    }
};

const CidrV6 = struct {
    network_hi: u64,
    network_lo: u64,
    mask_hi: u64,
    mask_lo: u64,

    fn fromPrefix(addr: Ipv6Addr, prefix_len: u8) CidrV6 {
        const network_hi = std.mem.readInt(u64, addr[0..8], .big);
        const network_lo = std.mem.readInt(u64, addr[8..16], .big);
        var mask_hi: u64 = 0;
        var mask_lo: u64 = 0;
        if (prefix_len > 0) {
            if (prefix_len < 64) {
                mask_hi = ~(@as(u64, 0xFFFFFFFFFFFFFFFF) >> @intCast(prefix_len));
            } else if (prefix_len == 64) {
                mask_hi = 0xFFFFFFFFFFFFFFFF;
            } else if (prefix_len < 128) {
                mask_hi = 0xFFFFFFFFFFFFFFFF;
                mask_lo = ~(@as(u64, 0xFFFFFFFFFFFFFFFF) >> @intCast(prefix_len - 64));
            } else {
                // prefix_len == 128
                mask_hi = 0xFFFFFFFFFFFFFFFF;
                mask_lo = 0xFFFFFFFFFFFFFFFF;
            }
        }
        return .{ .network_hi = network_hi, .network_lo = network_lo, .mask_hi = mask_hi, .mask_lo = mask_lo };
    }
};

// IpFilter fields
block_private: bool,
cidrs: ?Cidrs,

// ── Comptime helpers ─────────────────────────────────────────────────────────

/// Comptime helper: parse dotted-decimal IPv4 to [4]u8.
fn parseIpv4Comptime(comptime s: []const u8) Ipv4Addr {
    var result: Ipv4Addr = undefined;
    var octet: u8 = 0;
    var octet_idx: usize = 0;
    for (s) |ch| {
        if (ch == '.') {
            result[octet_idx] = octet;
            octet_idx += 1;
            octet = 0;
        } else {
            octet = octet * 10 + (ch - '0');
        }
    }
    result[octet_idx] = octet;
    return result;
}

/// Comptime helper: build a CidrV4.
fn makeCidrV4(comptime addr: []const u8, comptime prefix: u6) CidrV4 {
    return CidrV4.fromPrefix(parseIpv4Comptime(addr), prefix);
}

/// Comptime helper: build a CidrV6 from a 16-byte literal array.
fn makeCidrV6(comptime bytes: Ipv6Addr, comptime prefix: u8) CidrV6 {
    return CidrV6.fromPrefix(bytes, prefix);
}

// ── Comptime CIDR range tables ───────────────────────────────────────────────

const PRIVATE_V4 = [_]CidrV4{
    makeCidrV4("127.0.0.0", 8), // localhost
    makeCidrV4("0.0.0.0", 8), // current network
    makeCidrV4("10.0.0.0", 8), // RFC1918
    makeCidrV4("172.16.0.0", 12), // RFC1918
    makeCidrV4("192.168.0.0", 16), // RFC1918
    makeCidrV4("169.254.0.0", 16), // link-local
    makeCidrV4("100.64.0.0", 10), // shared address space, RFC 6598
    makeCidrV4("192.0.0.0", 24), // IETF protocol assignments, RFC 6890
    makeCidrV4("198.18.0.0", 15), // benchmarking, RFC 2544
    makeCidrV4("224.0.0.0", 4), // multicast
    makeCidrV4("240.0.0.0", 4), // reserved, incl. 255.255.255.255 broadcast
};

const PRIVATE_V6 = [_]CidrV6{
    // ::/128 — IPv6 Unspecified
    makeCidrV6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 128),
    // ::1/128 — IPv6 localhost
    makeCidrV6(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, 128),
    // fe80::/10 — link-local
    makeCidrV6(.{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 10),
    // fc00::/7 — ULA
    makeCidrV6(.{ 0xfc, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 7),
    // fec0::/10 — site-local, deprecated by RFC 3879
    makeCidrV6(.{ 0xfe, 0xc0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 10),
    // 64:ff9b:1::/48 — local-use NAT64, RFC 8215. Blocked whole: the IPv4
    // offset depends on the network's prefix length (RFC 6052).
    makeCidrV6(.{ 0, 0x64, 0xff, 0x9b, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 48),
};

// ── Runtime IP parsing ───────────────────────────────────────────────────────

/// Parse dotted-decimal IPv4 string to 4-byte array. Returns null on parse failure.
fn parseIpv4(str: []const u8) ?Ipv4Addr {
    var addr: Ipv4Addr = undefined;
    var it = std.mem.splitScalar(u8, str, '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 4) return null;
        addr[i] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (i != 4) return null;
    return addr;
}

/// Parse IPv6 string to 16-byte array. Handles compressed notation.
/// Strips zone ID (e.g. "fe80::1%eth0" -> "fe80::1").
/// Returns null on parse failure.
fn parseIpv6(str: []const u8) ?Ipv6Addr {
    // Strip zone ID
    const clean = if (std.mem.findScalar(u8, str, '%')) |idx| str[0..idx] else str;
    const parsed = std.Io.net.IpAddress.parseIp6(clean, 0) catch return null;
    return parsed.ip6.bytes;
}

// ── CIDR matching ────────────────────────────────────────────────────────────

/// Detect IPv4-mapped IPv6 address (::ffff:x.x.x.x).
/// Returns the embedded IPv4 address if detected, null otherwise.
fn isIpv4Mapped(addr: Ipv6Addr) ?Ipv4Addr {
    // IPv4-mapped prefix: 10 zero bytes + 2 0xFF bytes
    const prefix = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (!std.mem.eql(u8, addr[0..12], &prefix)) return null;
    return addr[12..16].*;
}

/// Return the IPv4 address embedded in a NAT64 well-known-prefix address
/// (64:ff9b::/96, RFC 6052).
fn nat64Ipv4(addr: Ipv6Addr) ?Ipv4Addr {
    const nat64_prefix = [12]u8{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 };
    if (std.mem.eql(u8, addr[0..12], &nat64_prefix)) return addr[12..16].*;
    return null;
}

/// Check if IPv4 address falls within a CIDR range.
fn matchesCidrV4(addr: Ipv4Addr, cidr: CidrV4) bool {
    const addr_int = std.mem.readInt(u32, &addr, .big);
    return (addr_int ^ cidr.network) & cidr.mask == 0;
}

/// Check if IPv6 address falls within a CIDR range.
fn matchesCidrV6(addr: Ipv6Addr, cidr: CidrV6) bool {
    const addr_hi = std.mem.readInt(u64, addr[0..8], .big);
    const addr_lo = std.mem.readInt(u64, addr[8..16], .big);
    return ((addr_hi ^ cidr.network_hi) & cidr.mask_hi == 0) and
        ((addr_lo ^ cidr.network_lo) & cidr.mask_lo == 0);
}

// ── Public API ───────────────────────────────────────────────────────────────

pub const Cidrs = struct {
    v4: []CidrV4,
    v6: []CidrV6,
    allow_v4: []CidrV4,
    allow_v6: []CidrV6,

    pub fn deinit(self: Cidrs, allocator: std.mem.Allocator) void {
        allocator.free(self.v4);
        allocator.free(self.v6);
        allocator.free(self.allow_v4);
        allocator.free(self.allow_v6);
    }
};

/// Parse a comma-separated list of CIDR strings (e.g. "10.0.0.0/8,2001:db8::/32")
/// into a Cidrs struct. Entries prefixed with '-' are added to the allow list
/// (e.g. "-10.0.0.42/32" exempts that IP from blocking).
/// Caller owns the returned Cidrs and must free them via Cidrs.deinit.
/// Returns error.InvalidCidr on any malformed entry.
pub fn parseCidrList(
    allocator: std.mem.Allocator,
    cidr_str: []const u8,
) !Cidrs {
    var v4_list: std.ArrayList(CidrV4) = .empty;
    errdefer v4_list.deinit(allocator);
    var v6_list: std.ArrayList(CidrV6) = .empty;
    errdefer v6_list.deinit(allocator);
    var allow_v4_list: std.ArrayList(CidrV4) = .empty;
    errdefer allow_v4_list.deinit(allocator);
    var allow_v6_list: std.ArrayList(CidrV6) = .empty;
    errdefer allow_v6_list.deinit(allocator);

    var it = std.mem.splitScalar(u8, cidr_str, ',');
    while (it.next()) |entry| {
        const trimmed = std.mem.trim(u8, entry, " \t");
        if (trimmed.len == 0) continue;

        const is_allow = trimmed[0] == '-';
        const cidr_part = if (is_allow) trimmed[1..] else trimmed;

        const slash = std.mem.findScalar(u8, cidr_part, '/') orelse return error.InvalidCidr;
        const addr_str = cidr_part[0..slash];
        const prefix_str = cidr_part[slash + 1 ..];

        if (parseIpv4(addr_str)) |v4| {
            const prefix = std.fmt.parseInt(u8, prefix_str, 10) catch return error.InvalidCidr;
            if (prefix > 32) return error.InvalidCidr;
            const cidr = CidrV4.fromPrefix(v4, @intCast(prefix));
            if (is_allow) {
                try allow_v4_list.append(allocator, cidr);
            } else {
                try v4_list.append(allocator, cidr);
            }
        } else if (parseIpv6(addr_str)) |v6| {
            const prefix = std.fmt.parseInt(u8, prefix_str, 10) catch return error.InvalidCidr;
            if (prefix > 128) return error.InvalidCidr;
            const cidr = CidrV6.fromPrefix(v6, prefix);
            if (is_allow) {
                try allow_v6_list.append(allocator, cidr);
            } else {
                try v6_list.append(allocator, cidr);
            }
        } else {
            return error.InvalidCidr;
        }
    }

    const v4 = try v4_list.toOwnedSlice(allocator);
    errdefer allocator.free(v4);
    const v6 = try v6_list.toOwnedSlice(allocator);
    errdefer allocator.free(v6);
    const allow_v4 = try allow_v4_list.toOwnedSlice(allocator);
    errdefer allocator.free(allow_v4);
    const allow_v6 = try allow_v6_list.toOwnedSlice(allocator);
    return .{ .v4 = v4, .v6 = v6, .allow_v4 = allow_v4, .allow_v6 = allow_v6 };
}

// Create a IpFilter. Set block_private to block outbound requests to RFC1918,
// localhost, link-local, ULA and other special-purpose ranges. Pass parsed CIDRs for additional
// custom block/allow ranges; the filter takes ownership of the Cidrs and will
// free them on deinit.
pub fn init(
    block_private: bool,
    cidrs: ?Cidrs,
) IpFilter {
    return .{
        .block_private = block_private,
        .cidrs = cidrs,
    };
}

pub fn deinit(self: IpFilter, allocator: std.mem.Allocator) void {
    if (self.cidrs) |c| {
        c.deinit(allocator);
    }
}

fn isBlockedV4(self: *const IpFilter, addr: Ipv4Addr) bool {
    if (self.cidrs) |c| {
        for (c.allow_v4) |cidr| {
            if (matchesCidrV4(addr, cidr)) {
                return false;
            }
        }
        for (c.v4) |cidr| {
            if (matchesCidrV4(addr, cidr)) {
                return true;
            }
        }
    }

    if (self.block_private) {
        for (PRIVATE_V4) |cidr| {
            if (matchesCidrV4(addr, cidr)) {
                return true;
            }
        }
    }

    return false;
}

fn isBlockedV6(self: *const IpFilter, addr: Ipv6Addr) bool {
    // NAT64 traffic is delivered to the embedded IPv4 address.
    if (nat64Ipv4(addr)) |v4| {
        if (self.isBlockedV4(v4)) return true;
    }

    if (self.cidrs) |c| {
        for (c.allow_v6) |cidr| {
            if (matchesCidrV6(addr, cidr)) {
                return false;
            }
        }
        for (c.v6) |cidr| {
            if (matchesCidrV6(addr, cidr)) {
                return true;
            }
        }
    }

    if (self.block_private) {
        for (PRIVATE_V6) |cidr| {
            if (matchesCidrV6(addr, cidr)) {
                return true;
            }
        }
    }
    return false;
}

/// Check if an address from curl's opensocket callback should be blocked.
/// Extracts the IP directly from the sockaddr structure; no string parsing needed.
/// Fail-closed: unknown address family -> true (blocked).
pub fn isBlockedSockaddr(self: *const IpFilter, sa: *const libcurl.CurlSockAddr) bool {
    switch (sa.family) {
        posix.AF.INET => {
            const sin: *const posix.sockaddr.in = @ptrCast(&sa.addr);
            // sin.addr is in network byte order (big-endian); convert to host bytes
            const bytes: [4]u8 = @bitCast(sin.addr);
            return self.isBlockedV4(bytes);
        },
        posix.AF.INET6 => {
            const sin6: *const posix.sockaddr.in6 = @ptrCast(&sa.addr);
            const addr: Ipv6Addr = sin6.addr;
            if (isIpv4Mapped(addr)) |v4| return self.isBlockedV4(v4);
            return self.isBlockedV6(addr);
        },
        else => return true, // unknown family -> fail-closed
    }
}

/// Test-only convenience: parse an IP string and check against the filter.
/// Test inputs must be valid IPs; unreachable on parse failure.
fn testBlocked(self: *const IpFilter, ip: []const u8) bool {
    if (parseIpv4(ip)) |v4| return self.isBlockedV4(v4);
    if (parseIpv6(ip)) |v6| {
        if (isIpv4Mapped(v6)) |v4| return self.isBlockedV4(v4);
        return self.isBlockedV6(v6);
    }
    unreachable;
}
