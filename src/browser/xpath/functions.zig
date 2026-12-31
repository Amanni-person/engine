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

//! XPath 1.0 core function library — 25 functions covering the spec's
//! core function set. `position()` and `last()` live in
//! `Evaluator.evalFnCall` because they need the `(pos, size)` closure
//! that this module never sees.
//!
//! Args are pre-evaluated by the caller (`Evaluator.evalFnCall`). Eager
//! evaluation is fine here — short-circuit operators (`or`/`and`) are
//! binops, not function calls, so laziness isn't required. The
//! pre-evaluation contract also keeps functions.zig free of a circular
//! import on Evaluator.zig.
//!
//! Stubs per decision #3:
//!   - `lang(string)`         → always false
//!   - `namespace-uri(...)`   → always ""
//!   - `name`/`local-name`    → lowercased (HTML pragmatism)
//!
//! Allocations land in the caller's per-evaluation arena.

const std = @import("std");
const lp = @import("lightpanda");

const Node = @import("../webapi/Node.zig");

const result = @import("result.zig");

const Frame = lp.Frame;
const Element = Node.Element;
const Document = Node.Document;
const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    WriteFailed,
    StringTooLarge,
    UnknownFunction,
};

/// Dispatch a core-library function call. Returns `error.UnknownFunction`
/// if `name` doesn't match — the caller (Evaluator) handles
/// `position()` / `last()` inline before getting here, so this is the
/// last lookup stop.
pub fn call(
    arena: Allocator,
    name: []const u8,
    args: []const result.Result,
    ctx: *Node,
    frame: *Frame,
) Error!result.Result {
    // -- Node-set --
    if (eql(name, "count")) return .{ .number = countFn(args) };
    if (eql(name, "id")) return idFn(arena, args, ctx, frame);
    if (eql(name, "local-name")) return .{ .string = try localNameFn(arena, args, ctx) };
    if (eql(name, "name")) return .{ .string = try nameFn(arena, args, ctx) };
    if (eql(name, "namespace-uri")) return .{ .string = "" };

    // -- String --
    if (eql(name, "string")) return .{ .string = try stringFn(arena, args, ctx) };
    if (eql(name, "concat")) return .{ .string = try concatFn(arena, args) };
    if (eql(name, "starts-with")) return .{ .boolean = try startsWithFn(arena, args) };
    if (eql(name, "contains")) return .{ .boolean = try containsFn(arena, args) };
    if (eql(name, "substring-before")) return .{ .string = try substringBeforeFn(arena, args) };
    if (eql(name, "substring-after")) return .{ .string = try substringAfterFn(arena, args) };
    if (eql(name, "substring")) return .{ .string = try substringFn(arena, args) };
    if (eql(name, "string-length")) return .{ .number = try stringLengthFn(arena, args, ctx) };
    if (eql(name, "normalize-space")) return .{ .string = try normalizeSpaceFn(arena, args, ctx) };
    if (eql(name, "translate")) return .{ .string = try translateFn(arena, args) };

    // -- Boolean --
    if (eql(name, "boolean")) return .{ .boolean = if (args.len == 0) false else result.toBoolean(args[0]) };
    if (eql(name, "not")) return .{ .boolean = if (args.len == 0) true else !result.toBoolean(args[0]) };
    if (eql(name, "true")) return .{ .boolean = true };
    if (eql(name, "false")) return .{ .boolean = false };
    if (eql(name, "lang")) return .{ .boolean = false };

    // -- Number --
    if (eql(name, "number")) return .{ .number = try numberFn(arena, args, ctx) };
    if (eql(name, "sum")) return .{ .number = try sumFn(arena, args) };
    if (eql(name, "floor")) return .{ .number = if (args.len == 0) std.math.nan(f64) else std.math.floor(try result.toNumber(arena, args[0])) };
    if (eql(name, "ceiling")) return .{ .number = if (args.len == 0) std.math.nan(f64) else std.math.ceil(try result.toNumber(arena, args[0])) };
    if (eql(name, "round")) return .{ .number = if (args.len == 0) std.math.nan(f64) else roundHalfToPosInf(try result.toNumber(arena, args[0])) };

    return error.UnknownFunction;
}

inline fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ----- node-set fns -----

fn countFn(args: []const result.Result) f64 {
    if (args.len == 0 or args[0] != .node_set) return 0;
    return @floatFromInt(args[0].node_set.len);
}

fn idFn(arena: Allocator, args: []const result.Result, ctx: *Node, frame: *Frame) Error!result.Result {
    if (args.len == 0) return .{ .node_set = &.{} };

    // Polyfill: node-set arg → join `stringVal(n)` of each by ' '. Scalar
    // arg → `toStr`. Then split on whitespace and look up each token.
    const id_str: []const u8 = blk: {
        if (args[0] == .node_set) {
            var buf = std.Io.Writer.Allocating.init(arena);
            for (args[0].node_set, 0..) |n, i| {
                if (i > 0) try buf.writer.writeByte(' ');
                const sv = try result.stringValueOf(arena, n);
                try buf.writer.writeAll(sv);
            }
            break :blk buf.written();
        }
        break :blk try result.toString(arena, args[0]);
    };

    // `ctx.ownerDocument || ctx` — document nodes own themselves.
    const doc = ctx.ownerDocument(frame) orelse (ctx.is(Document) orelse return .{ .node_set = &.{} });

    var seen: std.AutoArrayHashMapUnmanaged(*Node, void) = .empty;
    var it = std.mem.tokenizeAny(u8, id_str, &std.ascii.whitespace);
    while (it.next()) |tok| {
        if (doc.getElementById(tok)) |el| {
            try seen.put(arena, el.asNode(), {});
        }
    }
    return .{ .node_set = seen.keys() };
}

fn localNameFn(arena: Allocator, args: []const result.Result, ctx: *Node) Error![]const u8 {
    const node = firstNodeOrCtx(args, ctx) orelse return "";
    // For Element, `getLocalName` returns a slice into `_tag_name`
    // (lowercase, namespace-prefix stripped) — lifetime exceeds the
    // per-evaluation arena, so we borrow instead of duping.
    if (node.is(Element)) |el| return el.getLocalName();
    return std.ascii.allocLowerString(arena, node.getNodeName(arena));
}

fn nameFn(arena: Allocator, args: []const result.Result, ctx: *Node) Error![]const u8 {
    const node = firstNodeOrCtx(args, ctx) orelse return "";
    // Diverges from `local-name` only on namespaced elements: `name`
    // keeps the prefix (`ns:foo`), `local-name` strips it (`foo`).
    if (node.is(Element)) |el| return el.getTagNameLower();
    return std.ascii.allocLowerString(arena, node.getNodeName(arena));
}

fn firstNodeOrCtx(args: []const result.Result, ctx: *Node) ?*Node {
    if (args.len == 0) return ctx;
    if (args[0] != .node_set) return null;
    if (args[0].node_set.len == 0) return null;
    return args[0].node_set[0];
}

// ----- string fns -----

fn stringFn(arena: Allocator, args: []const result.Result, ctx: *Node) Error![]const u8 {
    if (args.len == 0) return try result.stringValueOf(arena, ctx);
    return try result.toString(arena, args[0]);
}

fn concatFn(arena: Allocator, args: []const result.Result) Error![]const u8 {
    var buf = std.Io.Writer.Allocating.init(arena);
    for (args) |a| {
        const s = try result.toString(arena, a);
        try buf.writer.writeAll(s);
    }
    return buf.written();
}

fn startsWithFn(arena: Allocator, args: []const result.Result) Error!bool {
    if (args.len < 2) return false;
    const s1 = try result.toString(arena, args[0]);
    const s2 = try result.toString(arena, args[1]);
    return std.mem.startsWith(u8, s1, s2);
}

fn containsFn(arena: Allocator, args: []const result.Result) Error!bool {
    if (args.len < 2) return false;
    const s1 = try result.toString(arena, args[0]);
    const s2 = try result.toString(arena, args[1]);
    return std.mem.find(u8, s1, s2) != null;
}

fn substringBeforeFn(arena: Allocator, args: []const result.Result) Error![]const u8 {
    if (args.len < 2) return "";
    const s1 = try result.toString(arena, args[0]);
    const s2 = try result.toString(arena, args[1]);
    if (std.mem.find(u8, s1, s2)) |idx| {
        return s1[0..idx];
    }
    return "";
}

fn substringAfterFn(arena: Allocator, args: []const result.Result) Error![]const u8 {
    if (args.len < 2) return "";
    const s1 = try result.toString(arena, args[0]);
    const s2 = try result.toString(arena, args[1]);
    if (std.mem.find(u8, s1, s2)) |idx| {
        return s1[idx + s2.len ..];
    }
    return "";
}

fn substringFn(arena: Allocator, args: []const result.Result) Error![]const u8 {
    if (args.len < 2) return "";
    const s = try result.toString(arena, args[0]);
    const start_raw = try result.toNumber(arena, args[1]);
    if (std.math.isNan(start_raw)) return "";
    const start = roundHalfToPosInf(start_raw);

    const s_len: f64 = @floatFromInt(s.len);
    if (args.len >= 3) {
        const len_raw = try result.toNumber(arena, args[2]);
        if (std.math.isNan(len_raw)) return "";
        const len = roundHalfToPosInf(len_raw);
        const sum = start - 1 + len;
        // -inf + inf is NaN, and NaN to integer is illegal behavior.
        if (std.math.isNan(sum)) return "";
        const si_f = @max(start - 1, 0);
        const ei_f = @min(sum, s_len);
        if (si_f >= ei_f) return "";
        const si: usize = @trunc(si_f);
        const ei: usize = @trunc(ei_f);
        return s[si..ei];
    }

    const si_f = @max(start - 1, 0);
    if (si_f >= s_len) return "";
    const si: usize = @trunc(si_f);
    return s[si..];
}

fn stringLengthFn(arena: Allocator, args: []const result.Result, ctx: *Node) Error!f64 {
    const s = if (args.len == 0)
        try result.stringValueOf(arena, ctx)
    else
        try result.toString(arena, args[0]);
    // Polyfill returns UTF-16 code units; we return UTF-8 bytes. They
    // agree on ASCII (the gem's 91-case battery is ASCII-only). See
    // .claude/skills/xpath-port/NOTES.md for the divergence rationale.
    return @floatFromInt(s.len);
}

fn normalizeSpaceFn(arena: Allocator, args: []const result.Result, ctx: *Node) Error![]const u8 {
    const s = if (args.len == 0)
        try result.stringValueOf(arena, ctx)
    else
        try result.toString(arena, args[0]);

    const trimmed = std.mem.trim(u8, s, &std.ascii.whitespace);
    if (trimmed.len == 0) return "";

    var buf = std.Io.Writer.Allocating.init(arena);
    var prev_space = false;
    for (trimmed) |c| {
        if (std.ascii.isWhitespace(c)) {
            if (!prev_space) try buf.writer.writeByte(' ');
            prev_space = true;
        } else {
            try buf.writer.writeByte(c);
            prev_space = false;
        }
    }
    return buf.written();
}

fn translateFn(arena: Allocator, args: []const result.Result) Error![]const u8 {
    if (args.len < 3) return "";
    const s = try result.toString(arena, args[0]);
    const from = try result.toString(arena, args[1]);
    const to = try result.toString(arena, args[2]);

    var buf = std.Io.Writer.Allocating.init(arena);
    for (s) |c| {
        if (std.mem.findScalar(u8, from, c)) |idx| {
            // Chars in `from` past `to.len` are deleted (no copy).
            if (idx < to.len) try buf.writer.writeByte(to[idx]);
        } else {
            try buf.writer.writeByte(c);
        }
    }
    return buf.written();
}

// ----- number fns -----

fn numberFn(arena: Allocator, args: []const result.Result, ctx: *Node) Error!f64 {
    if (args.len == 0) {
        const sv = try result.stringValueOf(arena, ctx);
        return result.stringToNumber(sv);
    }
    return try result.toNumber(arena, args[0]);
}

fn sumFn(arena: Allocator, args: []const result.Result) Error!f64 {
    if (args.len == 0 or args[0] != .node_set) return std.math.nan(f64);
    var total: f64 = 0;
    for (args[0].node_set) |n| {
        const sv = try result.stringValueOf(arena, n);
        total += result.stringToNumber(sv);
    }
    return total;
}

/// Round half toward positive infinity. Matches JS `Math.round` (the
/// polyfill calls it for both `round()` and `substring()`):
///   round(0.5)  =  1   round(-0.5)  =  0
///   round(1.5)  =  2   round(-1.5)  = -1
/// Diverges from Zig's `@round` (away from zero): `@round(-0.5) = -1`.
fn roundHalfToPosInf(n: f64) f64 {
    if (std.math.isNan(n) or !std.math.isFinite(n)) return n;
    return std.math.floor(n + 0.5);
}

// ---------------------------------------------------------------------
// Tests — pure-logic only. Functions that need a real DOM (id, name,
// local-name, string with element ctx, sum, count of node-set, etc.)
// are exercised via Phase 9 HTML fixtures in tests/xpath/.
// ---------------------------------------------------------------------

const testing = std.testing;
const Parser = @import("Parser.zig");
const Evaluator = @import("Evaluator.zig");

fn evalScalar(a: Allocator, src: []const u8) !result.Result {
    const expr = try Parser.parse(a, src);
    // Synthetic Frame/Node pointers — the public `evaluate` entry only
    // touches the Frame for path/axis evaluation. Pure-scalar expressions
    // (arithmetic, function calls returning scalars) never deref it.
    return Evaluator.evaluate(a, expr, @ptrFromInt(0x2000), @ptrFromInt(0x1000));
}
