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

//! XPath 1.0 expression parser.
//!
//! Recursive descent over tokens pulled on demand (one token of
//! lookahead), producing an `ast.Expr` tree allocated on the caller's
//! arena. The AST borrows string/name slices from `input` and is valid
//! for as long as the arena and input outlive it.

const std = @import("std");

const Tokenizer = @import("Tokenizer.zig");
const ast = @import("ast.zig");

const Token = Tokenizer.Token;
const Allocator = std.mem.Allocator;

const Parser = @This();

pub const Error = error{
    OutOfMemory,
    UnexpectedToken,
    ExpectedNodeTest,
    ExpectedPrimaryExpr,
    MaxDepthExceeded,
};

/// Cap recursive descent to keep adversarial input (e.g. `(((((...)))))`,
/// `------5`) from blowing the stack. Real XPath expressions never come
/// close to this; browsers typically allow several hundred.
const max_depth: u16 = 64;

arena: Allocator,
tokenizer: Tokenizer,
current: Token,
next: Token,
depth: u16 = 0,

pub fn parse(arena: Allocator, input: []const u8) Error!*ast.Expr {
    var parser = Parser{
        .arena = arena,
        .tokenizer = .{ .input = input },
        .current = undefined,
        .next = undefined,
    };
    parser.current = parser.tokenizer.next();
    parser.next = parser.tokenizer.next();

    const expr = try parser.parseExpr();
    if (parser.peek() != .eof) return error.UnexpectedToken;
    return expr;
}

// --- token cursor helpers ---

fn peek(self: *const Parser) Token {
    return self.current;
}

fn peekNext(self: *const Parser) Token {
    return self.next;
}

fn advance(self: *Parser) Token {
    const current = self.current;
    self.current = self.next;
    self.next = self.tokenizer.next();
    return current;
}

fn at(self: *const Parser, tag: std.meta.Tag(Token)) bool {
    return self.peek() == tag;
}

fn match(self: *Parser, tag: std.meta.Tag(Token)) bool {
    if (self.at(tag)) {
        _ = self.advance();
        return true;
    }
    return false;
}

fn expect(self: *Parser, tag: std.meta.Tag(Token)) Error!Token {
    if (!self.at(tag)) return error.UnexpectedToken;
    return self.advance();
}

fn matchKeyword(self: *Parser, keyword: []const u8) bool {
    const tok = self.peek();
    if (tok == .name and std.mem.eql(u8, tok.name, keyword)) {
        _ = self.advance();
        return true;
    }
    return false;
}

fn makeExpr(self: *Parser, value: ast.Expr) Error!*ast.Expr {
    const expr = try self.arena.create(ast.Expr);
    expr.* = value;
    return expr;
}

fn makeBinop(self: *Parser, op: ast.BinOpKind, left: *ast.Expr, right: *ast.Expr) Error!*ast.Expr {
    return try self.makeExpr(.{ .binop = .{ .op = op, .left = left, .right = right } });
}

// --- operator-precedence chain ---
//
// Or → And → Equality → Relational → Additive → Mult → Unary → Union → Path

fn parseExpr(self: *Parser) Error!*ast.Expr {
    if (self.depth >= max_depth) return error.MaxDepthExceeded;
    self.depth += 1;
    defer self.depth -= 1;
    return self.parseOrExpr();
}

fn parseOrExpr(self: *Parser) Error!*ast.Expr {
    var left = try self.parseAndExpr();
    while (self.matchKeyword("or")) {
        const right = try self.parseAndExpr();
        left = try self.makeBinop(.or_, left, right);
    }
    return left;
}

fn parseAndExpr(self: *Parser) Error!*ast.Expr {
    var left = try self.parseEqualityExpr();
    while (self.matchKeyword("and")) {
        const right = try self.parseEqualityExpr();
        left = try self.makeBinop(.and_, left, right);
    }
    return left;
}

fn parseEqualityExpr(self: *Parser) Error!*ast.Expr {
    var left = try self.parseRelationalExpr();
    while (equalityOp(self.peek())) |op| {
        _ = self.advance();
        const right = try self.parseRelationalExpr();
        left = try self.makeBinop(op, left, right);
    }
    return left;
}

fn parseRelationalExpr(self: *Parser) Error!*ast.Expr {
    var left = try self.parseAdditiveExpr();
    while (relationalOp(self.peek())) |op| {
        _ = self.advance();
        const right = try self.parseAdditiveExpr();
        left = try self.makeBinop(op, left, right);
    }
    return left;
}

fn parseAdditiveExpr(self: *Parser) Error!*ast.Expr {
    var left = try self.parseMultExpr();
    while (additiveOp(self.peek())) |op| {
        _ = self.advance();
        const right = try self.parseMultExpr();
        left = try self.makeBinop(op, left, right);
    }
    return left;
}

// After a complete unary expression, `*` is multiply; `div`/`mod` are
// operator-position keywords (tokenized as Name).
fn parseMultExpr(self: *Parser) Error!*ast.Expr {
    var left = try self.parseUnaryExpr();
    while (multOp(self.peek())) |op| {
        _ = self.advance();
        const right = try self.parseUnaryExpr();
        left = try self.makeBinop(op, left, right);
    }
    return left;
}

fn parseUnaryExpr(self: *Parser) Error!*ast.Expr {
    if (self.match(.minus)) {
        if (self.depth >= max_depth) return error.MaxDepthExceeded;
        self.depth += 1;
        defer self.depth -= 1;
        const operand = try self.parseUnaryExpr();
        return try self.makeExpr(.{ .neg = operand });
    }
    return self.parseUnionExpr();
}

fn parseUnionExpr(self: *Parser) Error!*ast.Expr {
    var left = try self.parsePathExpr();
    while (self.match(.pipe)) {
        const right = try self.parsePathExpr();
        left = try self.makeBinop(.union_, left, right);
    }
    return left;
}

// --- path expressions ---

fn parsePathExpr(self: *Parser) Error!*ast.Expr {
    const t = self.peek();

    if (t == .slash or t == .double_slash) {
        return self.parseAbsPath();
    }

    // Filter-vs-relative-path disambiguation: a primary expression
    // starts with `(`, string, number, `$`, or a `name(` where the
    // name is *not* a node-type test (`node`/`text`/`comment`/`processing-instruction`).
    const is_filter = switch (t) {
        .lparen, .string, .number, .dollar => true,
        .name => |name| self.peekNext() == .lparen and !isNodeTypeName(name),
        else => false,
    };

    if (is_filter) {
        var primary = try self.parsePrimaryExpr();
        while (self.match(.lbracket)) {
            const pred = try self.parseExpr();
            _ = try self.expect(.rbracket);
            primary = try self.makeExpr(.{ .filter = .{ .expr = primary, .predicate = pred } });
        }
        if (self.peek() == .slash or self.peek() == .double_slash) {
            const dsl = self.advance() == .double_slash;
            var steps: std.ArrayList(ast.Step) = .empty;
            if (dsl) try steps.append(self.arena, descendantOrSelfStep());
            try self.parseRelStepsInto(&steps);
            return try self.makeExpr(.{ .filter_path = .{
                .filter = primary,
                .steps = steps.items,
            } });
        }
        return primary;
    }

    return self.parseRelPath();
}

fn parseAbsPath(self: *Parser) Error!*ast.Expr {
    var steps: std.ArrayList(ast.Step) = .empty;
    if (self.match(.double_slash)) {
        try steps.append(self.arena, descendantOrSelfStep());
        try self.parseRelStepsInto(&steps);
    } else {
        _ = try self.expect(.slash);
        // `/` alone is the document root — no step required.
        if (self.canStartStep()) try self.parseRelStepsInto(&steps);
    }
    return try self.makeExpr(.{ .path = .{
        .absolute = true,
        .steps = steps.items,
    } });
}

fn parseRelPath(self: *Parser) Error!*ast.Expr {
    var steps: std.ArrayList(ast.Step) = .empty;
    try self.parseRelStepsInto(&steps);
    return try self.makeExpr(.{ .path = .{
        .absolute = false,
        .steps = steps.items,
    } });
}

fn parseRelStepsInto(self: *Parser, steps: *std.ArrayList(ast.Step)) Error!void {
    try steps.append(self.arena, try self.parseStep());
    while (self.peek() == .slash or self.peek() == .double_slash) {
        if (self.advance() == .double_slash) {
            try steps.append(self.arena, descendantOrSelfStep());
        }
        try steps.append(self.arena, try self.parseStep());
    }
}

fn canStartStep(self: *const Parser) bool {
    return switch (self.peek()) {
        .name, .star, .dot, .double_dot, .at => true,
        else => false,
    };
}

fn parseStep(self: *Parser) Error!ast.Step {
    // Abbreviated steps `.` and `..` carry no axis, node-test, or
    // predicates — predicates after `.` are a parse error per polyfill.
    if (self.match(.dot)) return abbreviatedStep(.self);
    if (self.match(.double_dot)) return abbreviatedStep(.parent);

    var axis: ast.Axis = .child;
    if (self.match(.at)) {
        axis = .attribute;
    } else if (self.peek() == .name and self.peekNext() == .double_colon) {
        const axis_name = self.advance().name;
        _ = self.advance(); // `::`
        axis = parseAxisName(axis_name);
    }

    const node_test = try self.parseNodeTest();

    var preds: std.ArrayList(*ast.Expr) = .empty;
    while (self.match(.lbracket)) {
        const pred = try self.parseExpr();
        _ = try self.expect(.rbracket);
        try preds.append(self.arena, pred);
    }

    return .{ .axis = axis, .node_test = node_test, .predicates = preds.items };
}

fn parseNodeTest(self: *Parser) Error!ast.NodeTest {
    if (self.match(.star)) return .{ .name = "*" };
    if (self.peek() != .name) return error.ExpectedNodeTest;

    const name = self.peek().name;
    if (typeTestKind(name)) |type_test| {
        if (self.peekNext() == .lparen) {
            _ = self.advance(); // name
            _ = self.advance(); // `(`
            // `processing-instruction("target")` consumes the literal but ignores it (decision #3 stub).
            if (type_test == .processing_instruction and self.peek() == .string) {
                _ = self.advance();
            }
            _ = try self.expect(.rparen);
            return .{ .type_test = type_test };
        }
    }
    _ = self.advance();
    return .{ .name = name };
}

fn parsePrimaryExpr(self: *Parser) Error!*ast.Expr {
    switch (self.peek()) {
        .string => |s| {
            _ = self.advance();
            return try self.makeExpr(.{ .literal = s });
        },
        .number => |n| {
            _ = self.advance();
            return try self.makeExpr(.{ .number = n });
        },
        .dollar => {
            _ = self.advance();
            const name_tok = try self.expect(.name);
            return try self.makeExpr(.{ .var_ref = name_tok.name });
        },
        .lparen => {
            _ = self.advance();
            const e = try self.parseExpr();
            _ = try self.expect(.rparen);
            return e;
        },
        .name => |name| {
            _ = self.advance();
            _ = try self.expect(.lparen);
            var args: std.ArrayList(*ast.Expr) = .empty;
            if (self.peek() != .rparen) {
                try args.append(self.arena, try self.parseExpr());
                while (self.match(.comma)) {
                    try args.append(self.arena, try self.parseExpr());
                }
            }
            _ = try self.expect(.rparen);
            return try self.makeExpr(.{ .fn_call = .{ .name = name, .args = args.items } });
        },
        else => return error.ExpectedPrimaryExpr,
    }
}

// --- pure helpers ---

fn equalityOp(t: Token) ?ast.BinOpKind {
    return switch (t) {
        .eq => .eq,
        .neq => .neq,
        else => null,
    };
}

fn relationalOp(t: Token) ?ast.BinOpKind {
    return switch (t) {
        .lt => .lt,
        .gt => .gt,
        .lte => .lte,
        .gte => .gte,
        else => null,
    };
}

fn additiveOp(t: Token) ?ast.BinOpKind {
    return switch (t) {
        .plus => .add,
        .minus => .sub,
        else => null,
    };
}

fn multOp(t: Token) ?ast.BinOpKind {
    return switch (t) {
        .star => .mul,
        .name => |name| blk: {
            if (std.mem.eql(u8, name, "div")) break :blk .div;
            if (std.mem.eql(u8, name, "mod")) break :blk .mod;
            break :blk null;
        },
        else => null,
    };
}

fn descendantOrSelfStep() ast.Step {
    return .{
        .axis = .descendant_or_self,
        .node_test = .{ .type_test = .node },
        .predicates = &.{},
    };
}

fn abbreviatedStep(axis: ast.Axis) ast.Step {
    return .{
        .axis = axis,
        .node_test = .{ .type_test = .node },
        .predicates = &.{},
    };
}

fn isNodeTypeName(name: []const u8) bool {
    return typeTestKind(name) != null;
}

const type_test_lookup = std.StaticStringMap(ast.TypeTest).initComptime(.{
    .{ "node", .node },
    .{ "text", .text },
    .{ "comment", .comment },
    .{ "processing-instruction", .processing_instruction },
});

fn typeTestKind(name: []const u8) ?ast.TypeTest {
    return type_test_lookup.get(name);
}

const axis_lookup = std.StaticStringMap(ast.Axis).initComptime(.{
    .{ "child", .child },
    .{ "descendant", .descendant },
    .{ "descendant-or-self", .descendant_or_self },
    .{ "self", .self },
    .{ "parent", .parent },
    .{ "ancestor", .ancestor },
    .{ "ancestor-or-self", .ancestor_or_self },
    .{ "following-sibling", .following_sibling },
    .{ "preceding-sibling", .preceding_sibling },
    .{ "following", .following },
    .{ "preceding", .preceding },
    .{ "attribute", .attribute },
    .{ "namespace", .namespace },
});

fn parseAxisName(name: []const u8) ast.Axis {
    return axis_lookup.get(name) orelse .unknown;
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

const testing = std.testing;

fn parseFixture(input: []const u8) !struct { arena: std.heap.ArenaAllocator, expr: *ast.Expr } {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const expr = try parse(arena.allocator(), input);
    return .{ .arena = arena, .expr = expr };
}
