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

const ClockCache = @import("../ClockCache.zig").ClockCache;

const log = lp.log;

const CompiledPattern = struct {
    pattern: []const u8,
    ty: enum {
        prefix, // "/admin/" - prefix match
        exact, // "/admin$" - exact match
        wildcard, // any pattern that contains *
    },

    fn compile(pattern: []const u8) CompiledPattern {
        if (pattern.len == 0) {
            return .{
                .pattern = pattern,
                .ty = .prefix,
            };
        }

        const is_wildcard = std.mem.findScalar(u8, pattern, '*') != null;

        if (is_wildcard) {
            return .{
                .pattern = pattern,
                .ty = .wildcard,
            };
        }

        const has_end_anchor = pattern[pattern.len - 1] == '$';
        return .{
            .pattern = pattern,
            .ty = if (has_end_anchor) .exact else .prefix,
        };
    }
};

const Rule = union(enum) {
    allow: CompiledPattern,
    disallow: CompiledPattern,

    fn allowRule(pattern: []const u8) Rule {
        return .{ .allow = CompiledPattern.compile(pattern) };
    }

    fn disallowRule(pattern: []const u8) Rule {
        return .{ .disallow = CompiledPattern.compile(pattern) };
    }
};

pub const Key = enum {
    @"user-agent",
    allow,
    disallow,
    @"content-signal",
};

/// A declared content-usage preference from a `Content-Signal:` robots.txt
/// directive (https://contentsignals.org), e.g. name="ai-train" value="no".
/// Advisory metadata surfaced to the agent — it never affects crawl gating.
pub const ContentSignal = struct {
    name: []const u8,
    value: []const u8,
};

/// https://www.rfc-editor.org/rfc/rfc9309.html
pub const Robots = @This();
pub const empty: Robots = .{ .rules = &.{}, .content_signals = &.{} };

pub const RobotStore = struct {
    //a cached robots.txt SHOULD NOT be used for more than 24h.
    const max_age_s = 24 * 60 * 60;

    const RobotsEntry = struct {
        result: Result,
        expires_at: u64,

        const Result = union(enum) {
            present: Robots,
            allowed,
            robots_unreachable,
        };
    };

    allocator: std.mem.Allocator,
    map: ClockCache(RobotsEntry),
    mutex: std.Io.Mutex = .init,

    pub fn init(allocator: std.mem.Allocator, capacity: u32) RobotStore {
        return .{
            .allocator = allocator,
            .map = .init(allocator, capacity),
        };
    }

    pub fn deinit(self: *RobotStore) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        for (self.map.entries()) |*entry| {
            self.freeEntry(&entry.value);
        }
        self.map.deinit();
    }

    fn freeEntry(self: *RobotStore, entry: *RobotsEntry) void {
        switch (entry.result) {
            .present => |*robots| robots.deinit(self.allocator),
            .allowed, .robots_unreachable => {},
        }
    }

    pub const Decision = enum { allowed, blocked, robots_unreachable };

    pub fn checkPath(self: *RobotStore, url: []const u8, path: []const u8) ?Decision {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        const entry = self.getLive(url) orelse return null;
        return switch (entry.result) {
            .allowed => .allowed,
            .robots_unreachable => .robots_unreachable,
            .present => |robots| if (robots.isAllowed(path)) .allowed else .blocked,
        };
    }

    pub fn robotsFromBytes(self: *RobotStore, user_agent: []const u8, bytes: []const u8) !Robots {
        return try Robots.fromBytes(self.allocator, user_agent, bytes);
    }

    pub fn put(self: *RobotStore, url: []const u8, robots: Robots) !void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        if (try self.insert(url, .{ .present = robots })) return;

        var discarded = robots;
        discarded.deinit(self.allocator);
    }

    pub fn getContentSignals(
        self: *RobotStore,
        allocator: std.mem.Allocator,
        url: []const u8,
    ) !?[]const ContentSignal {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        const entry = self.getLive(url) orelse return null;
        const signals = switch (entry.result) {
            .present => |robots| robots.content_signals,
            .allowed, .robots_unreachable => return null,
        };

        const out = try allocator.alloc(ContentSignal, signals.len);
        for (signals, 0..) |signal, i| {
            out[i] = .{
                .name = try allocator.dupe(u8, signal.name),
                .value = try allocator.dupe(u8, signal.value),
            };
        }
        return out;
    }

    /// This URL has no restrictions on crawling.
    pub fn putAllowed(self: *RobotStore, url: []const u8) !void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        _ = try self.insert(url, .allowed);
    }

    /// robots.txt could not be fetched or verified; crawling is denied.
    pub fn putUnreachable(self: *RobotStore, url: []const u8) !void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        _ = try self.insert(url, .robots_unreachable);
    }

    // Caller holds the mutex.
    fn getLive(self: *RobotStore, url: []const u8) ?*RobotsEntry {
        const entry = self.map.get(url) orelse return null;
        if (entry.expires_at > lp.datetime.timestamp(.real)) {
            return entry;
        }
        var expired = self.map.remove(url).?;
        self.freeEntry(&expired);
        return null;
    }

    fn insert(self: *RobotStore, url: []const u8, result: RobotsEntry.Result) !bool {
        const entry: RobotsEntry = .{
            .result = result,
            .expires_at = lp.datetime.timestamp(.real) + max_age_s,
        };
        switch (try self.map.insert(url, entry)) {
            .exists => return false,
            .inserted => |evicted| {
                if (evicted) |value| {
                    lp.metrics.robots_evictions.incr();
                    var e = value;
                    self.freeEntry(&e);
                }
                return true;
            },
        }
    }
};

rules: []const Rule,
content_signals: []const ContentSignal = &.{},

/// Result of parsing a robots.txt for one user-agent: the applicable crawl
/// rules plus any advisory `Content-Signal` preferences. The two are kept
/// distinct so content signals can never reach `isAllowed`.
const ParseResult = struct {
    rules: []Rule,
    content_signals: []ContentSignal,
};

const State = struct {
    entry: enum {
        not_in_entry,
        in_other_entry,
        in_our_entry,
        in_wildcard_entry,
    },
    has_rules: bool = false,
};

fn freeRulesInList(allocator: std.mem.Allocator, rules: []const Rule) void {
    for (rules) |rule| {
        switch (rule) {
            .allow => |compiled| allocator.free(compiled.pattern),
            .disallow => |compiled| allocator.free(compiled.pattern),
        }
    }
}

fn freeContentSignals(allocator: std.mem.Allocator, signals: []const ContentSignal) void {
    for (signals) |signal| {
        allocator.free(signal.name);
        allocator.free(signal.value);
    }
}

/// Parse a `Content-Signal:` value — a comma-separated list of `name=value`
/// pairs (e.g. `ai-train=no, search=yes`) — into the given list. Names and
/// values are lower-cased and owned by `allocator`.
fn appendContentSignals(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(ContentSignal),
    value: []const u8,
) !void {
    var iter = std.mem.splitScalar(u8, value, ',');
    while (iter.next()) |raw_pair| {
        const pair = std.mem.trim(u8, raw_pair, &std.ascii.whitespace);
        const eq = std.mem.findScalarPos(u8, pair, 0, '=') orelse continue;

        const name_raw = std.mem.trim(u8, pair[0..eq], &std.ascii.whitespace);
        const value_raw = std.mem.trim(u8, pair[eq + 1 ..], &std.ascii.whitespace);
        if (name_raw.len == 0) {
            continue;
        }

        const name = try std.ascii.allocLowerString(allocator, name_raw);
        errdefer allocator.free(name);

        const val = try std.ascii.allocLowerString(allocator, value_raw);
        errdefer allocator.free(val);

        try list.append(allocator, .{ .name = name, .value = val });
    }
}

fn parseRulesWithUserAgent(
    allocator: std.mem.Allocator,
    user_agent: []const u8,
    raw_bytes: []const u8,
) !ParseResult {
    var rules: std.ArrayList(Rule) = .empty;
    defer rules.deinit(allocator);

    var wildcard_rules: std.ArrayList(Rule) = .empty;
    defer wildcard_rules.deinit(allocator);

    var content_signals: std.ArrayList(ContentSignal) = .empty;
    defer content_signals.deinit(allocator);

    var wildcard_content_signals: std.ArrayList(ContentSignal) = .empty;
    defer wildcard_content_signals.deinit(allocator);

    var saw_our_agent = false;
    var state: State = .{ .entry = .not_in_entry, .has_rules = false };

    const product_token = productToken(user_agent);

    // https://en.wikipedia.org/wiki/Byte_order_mark
    const UTF8_BOM: []const u8 = &.{ 0xEF, 0xBB, 0xBF };

    // Strip UTF8 BOM
    const bytes = if (std.mem.startsWith(u8, raw_bytes, UTF8_BOM))
        raw_bytes[3..]
    else
        raw_bytes;

    var iter = std.mem.splitScalar(u8, bytes, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);

        // Skip all comment lines.
        if (std.mem.startsWith(u8, trimmed, "#")) continue;

        // Remove end of line comment.
        const true_line = if (std.mem.findScalar(u8, trimmed, '#')) |pos|
            std.mem.trimEnd(u8, trimmed[0..pos], &std.ascii.whitespace)
        else
            trimmed;

        if (true_line.len == 0) continue;

        const colon_idx = std.mem.findScalar(u8, true_line, ':') orelse {
            log.debug(.browser, "robots line missing colon", .{ .line = line });
            continue;
        };
        const key_str = try std.ascii.allocLowerString(allocator, true_line[0..colon_idx]);
        defer allocator.free(key_str);

        const key = std.meta.stringToEnum(Key, key_str) orelse continue;
        const value = std.mem.trim(u8, true_line[colon_idx + 1 ..], &std.ascii.whitespace);

        switch (key) {
            .@"user-agent" => {
                if (state.has_rules) {
                    state = .{ .entry = .not_in_entry, .has_rules = false };
                }

                switch (state.entry) {
                    .in_other_entry => {
                        if (std.ascii.eqlIgnoreCase(product_token, productToken(value))) {
                            state.entry = .in_our_entry;
                        } else if (std.mem.eql(u8, "*", value)) {
                            state.entry = .in_wildcard_entry;
                        }
                    },
                    .in_our_entry => {},
                    .in_wildcard_entry => {
                        if (std.ascii.eqlIgnoreCase(product_token, productToken(value))) {
                            state.entry = .in_our_entry;
                        }
                    },
                    .not_in_entry => {
                        if (std.ascii.eqlIgnoreCase(product_token, productToken(value))) {
                            state.entry = .in_our_entry;
                        } else if (std.mem.eql(u8, "*", value)) {
                            state.entry = .in_wildcard_entry;
                        } else {
                            state.entry = .in_other_entry;
                        }
                    },
                }

                if (state.entry == .in_our_entry) {
                    saw_our_agent = true;
                }
            },
            .allow => {
                defer state.has_rules = true;

                switch (state.entry) {
                    .in_our_entry => {
                        const duped_value = try allocator.dupe(u8, value);
                        errdefer allocator.free(duped_value);
                        try rules.append(allocator, Rule.allowRule(duped_value));
                    },
                    .in_other_entry => {},
                    .in_wildcard_entry => {
                        const duped_value = try allocator.dupe(u8, value);
                        errdefer allocator.free(duped_value);
                        try wildcard_rules.append(allocator, Rule.allowRule(duped_value));
                    },
                    .not_in_entry => {
                        log.debug(.browser, "robots unexpected rule", .{ .rule = "allow" });
                        continue;
                    },
                }
            },
            .disallow => {
                defer state.has_rules = true;

                switch (state.entry) {
                    .in_our_entry => {
                        if (value.len == 0) continue;

                        const duped_value = try allocator.dupe(u8, value);
                        errdefer allocator.free(duped_value);
                        try rules.append(allocator, Rule.disallowRule(duped_value));
                    },
                    .in_other_entry => {},
                    .in_wildcard_entry => {
                        if (value.len == 0) continue;

                        const duped_value = try allocator.dupe(u8, value);
                        errdefer allocator.free(duped_value);
                        try wildcard_rules.append(allocator, Rule.disallowRule(duped_value));
                    },
                    .not_in_entry => {
                        log.debug(.browser, "robots unexpected rule", .{ .rule = "disallow" });
                        continue;
                    },
                }
            },
            .@"content-signal" => {
                // A group member like allow/disallow, so it sets has_rules
                // (a following `User-agent:` opens a new group), but it is
                // captured into a separate list and never reaches isAllowed.
                defer state.has_rules = true;

                switch (state.entry) {
                    .in_our_entry => try appendContentSignals(allocator, &content_signals, value),
                    .in_wildcard_entry => try appendContentSignals(allocator, &wildcard_content_signals, value),
                    .in_other_entry, .not_in_entry => {},
                }
            },
        }
    }

    // If any group named our specific User-Agent, it wins, even if it's empty.
    // Wildcard fallback only applies if there's no match.
    const out_rules = if (saw_our_agent) blk: {
        freeRulesInList(allocator, wildcard_rules.items);
        break :blk try rules.toOwnedSlice(allocator);
    } else blk: {
        freeRulesInList(allocator, rules.items);
        break :blk try wildcard_rules.toOwnedSlice(allocator);
    };
    errdefer {
        freeRulesInList(allocator, out_rules);
        allocator.free(out_rules);
    }

    // Content signals follow the same specific-else-wildcard precedence,
    // chosen independently of the rule selection above.
    const out_signals = if (content_signals.items.len > 0) blk: {
        freeContentSignals(allocator, wildcard_content_signals.items);
        break :blk try content_signals.toOwnedSlice(allocator);
    } else blk: {
        freeContentSignals(allocator, content_signals.items);
        break :blk try wildcard_content_signals.toOwnedSlice(allocator);
    };

    return .{ .rules = out_rules, .content_signals = out_signals };
}

fn fromBytes(allocator: std.mem.Allocator, user_agent: []const u8, bytes: []const u8) !Robots {
    const parsed = try parseRulesWithUserAgent(allocator, user_agent, bytes);
    const rules = parsed.rules;

    // sort by order once.
    std.mem.sort(Rule, rules, {}, struct {
        fn lessThan(_: void, a: Rule, b: Rule) bool {
            const a_len = switch (a) {
                .allow => |p| p.pattern.len,
                .disallow => |p| p.pattern.len,
            };

            const b_len = switch (b) {
                .allow => |p| p.pattern.len,
                .disallow => |p| p.pattern.len,
            };

            // Sort by length first.
            if (a_len != b_len) {
                return a_len > b_len;
            }

            // Otherwise, allow should beat disallow.
            const a_is_allow = switch (a) {
                .allow => true,
                .disallow => false,
            };
            const b_is_allow = switch (b) {
                .allow => true,
                .disallow => false,
            };

            return a_is_allow and !b_is_allow;
        }
    }.lessThan);

    return .{ .rules = rules, .content_signals = parsed.content_signals };
}

pub fn deinit(self: *Robots, allocator: std.mem.Allocator) void {
    freeRulesInList(allocator, self.rules);
    allocator.free(self.rules);
    freeContentSignals(allocator, self.content_signals);
    allocator.free(self.content_signals);
}

/// There are rules for how the pattern in robots.txt should be matched.
///
/// * should match 0 or more of any character.
/// $ should signify the end of a path, making it exact.
/// otherwise, it is a prefix path.
fn matchPattern(compiled: CompiledPattern, path: []const u8) bool {
    switch (compiled.ty) {
        .prefix => return std.mem.startsWith(u8, path, compiled.pattern),
        .exact => {
            const pattern = compiled.pattern;
            return std.mem.eql(u8, path, pattern[0 .. pattern.len - 1]);
        },
        .wildcard => {
            const pattern = compiled.pattern;
            const exact_match = pattern[pattern.len - 1] == '$';
            const inner_pattern = if (exact_match) pattern[0 .. pattern.len - 1] else pattern;
            return matchInnerPattern(inner_pattern, path, exact_match);
        },
    }
}

fn matchInnerPattern(pattern: []const u8, path: []const u8, exact_match: bool) bool {
    var pattern_idx: usize = 0;
    var path_idx: usize = 0;

    var star_pattern_idx: ?usize = null;
    var star_path_idx: ?usize = null;

    while (pattern_idx < pattern.len or path_idx < path.len) {
        // 1: If pattern is consumed and we are doing prefix match, we matched.
        if (pattern_idx >= pattern.len and !exact_match) {
            return true;
        }

        // 2: Current character is a wildcard
        if (pattern_idx < pattern.len and pattern[pattern_idx] == '*') {
            star_pattern_idx = pattern_idx;
            star_path_idx = path_idx;
            pattern_idx += 1;
            continue;
        }

        // 3: Characters match, advance both heads.
        if (pattern_idx < pattern.len and path_idx < path.len and pattern[pattern_idx] == path[path_idx]) {
            pattern_idx += 1;
            path_idx += 1;
            continue;
        }

        // 4: we have a previous wildcard, backtrack and try matching more.
        if (star_pattern_idx) |star_p_idx| {
            // if we have exhausted the path,
            // we know we haven't matched.
            if (star_path_idx.? > path.len) {
                return false;
            }

            pattern_idx = star_p_idx + 1;
            path_idx = star_path_idx.?;
            star_path_idx.? += 1;
            continue;
        }

        // Fallthrough: No match and no backtracking.
        return false;
    }

    // Handle trailing widlcards that can match 0 characters.
    while (pattern_idx < pattern.len and pattern[pattern_idx] == '*') {
        pattern_idx += 1;
    }

    if (exact_match) {
        // Both must be fully consumed.
        return pattern_idx == pattern.len and path_idx == path.len;
    }

    // For prefix match, pattern must be completed.
    return pattern_idx == pattern.len;
}

pub fn isAllowed(self: *const Robots, path: []const u8) bool {
    for (self.rules) |rule| {
        switch (rule) {
            .allow => |compiled| if (matchPattern(compiled, path)) return true,
            .disallow => |compiled| if (matchPattern(compiled, path)) return false,
        }
    }

    return true;
}

/// RFC 9309-ish product token. So if our UA is Lightpanda/1.0, we'll match
/// "Lightpanda". Also allos digits, since those are also common used
fn productToken(user_agent: []const u8) []const u8 {
    for (user_agent, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c) == false and c != '-' and c != '_') {
            return user_agent[0..i];
        }
    }
    return user_agent;
}

fn testMatch(pattern: []const u8, path: []const u8) bool {
    comptime if (!lp.IS_TEST) unreachable;

    return matchPattern(CompiledPattern.compile(pattern), path);
}
