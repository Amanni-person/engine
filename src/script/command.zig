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

//! A parsed slash command: a tool call, a prompt-form tool command, a
//! `#`-comment, or an `LlmCommand` trigger (`/logout`). Multi-line `'''…'''`
//! blocks are assembled by the REPL before parse.

const std = @import("std");
const lp = @import("lightpanda");
const BrowserTool = lp.tools.Tool;
const Schema = @import("Schema.zig");

pub const ParseError = Schema.ParseError || error{
    NotASlashCommand,
};

const login_prompt_head =
    \\Sign in on the current page with the credentials below. Type each value
    \\exactly as written: they are $LP_* placeholders that the browser
    \\substitutes, so the secret never enters your context.
    \\
;

const login_prompt_tail =
    \\
    \\The login and acceptCookies tools need a decision model key (
++ lp.App.decision_env_hint ++
    \\) that is not set, so do this with fill, click and press. Handle any
    \\cookie banners or popups first, then submit the form by clicking its
    \\submit button or pressing Enter in a filled field.
;

const discover_login_prompt =
    \\Sign in on the current page using $LP_* placeholders: the browser
    \\substitutes them, so the secret never enters your context.
    \\
    \\Call getEnv with NO `name` argument first to see which LP_* variables
    \\are set (names only, values never included). Then pick:
    \\- Site-prefixed form (LP_<SITE>_<FIELD>) when the list shows one for
    \\  the current site — e.g. $LP_HN_USERNAME for news.ycombinator.com,
    \\  $LP_GH_TOKEN for github.com.
    \\- Otherwise fall back to the unprefixed $LP_USERNAME / $LP_PASSWORD
    \\  (or $LP_EMAIL) form.
    \\
++ login_prompt_tail;

const logout_prompt =
    \\Log out of the current site. Find the logout control — often a link or
    \\button labeled "Log out", "Logout", or "Sign out", possibly inside an
    \\account or user menu you must open first — and click it. Handle any
    \\confirmation prompt, then verify the logged-out state (e.g. a login link
    \\reappears).
;

const accept_cookies_prompt =
    \\Find and dismiss the cookie consent banner on the current page.
    \\Look for "Accept", "Accept All", "I agree", or similar buttons and click them.
    \\The acceptCookies tool needs a decision model key (
++ lp.App.decision_env_hint ++
    \\) that is not set, so click the button yourself.
;

/// The credentials the user gave, handed to the model as they were typed.
/// Null where a model must not take over: `decideOnly` promises nothing is
/// typed, and a literal password would put the secret in the model's context.
fn loginPrompt(arena: std.mem.Allocator, args: ?std.json.Value) error{OutOfMemory}!?[]const u8 {
    const fields = switch (args orelse return null) {
        .object => |object| object,
        else => return null,
    };
    if (fields.get("decideOnly")) |v| if (v == .bool and v.bool) return null;
    const password = placeholder(fields.get("password")) orelse return null;
    const username: ?[]const u8 = if (fields.get("username")) |v| switch (v) {
        .string => |name| name,
        else => return null,
    } else null;

    if (username) |user| {
        return try arena.print(login_prompt_head ++ "\nusername: {s}\npassword: {s}\n" ++ login_prompt_tail, .{ user, password });
    }
    return try arena.print(login_prompt_head ++ "\npassword: {s}\n(this page asks only for the password)\n" ++ login_prompt_tail, .{password});
}

const redacted = "[redacted]";

fn literalPassword(tc: Command.ToolCall) ?[]const u8 {
    if (tc.tool != .login) return null;
    const fields = switch (tc.args orelse return null) {
        .object => |object| object,
        else => return null,
    };
    const value = fields.get("password") orelse return null;
    if (value != .string or value.string.len == 0 or placeholder(value) != null) return null;
    return value.string;
}

fn hasName(names: []const []const u8, name: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn placeholder(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    if (v != .string or !std.mem.startsWith(u8, v.string, "$LP_")) return null;
    return v.string;
}

pub const Command = union(enum) {
    tool_call: ToolCall,
    llm: LlmCommand,
    prompt: Prompt,
    comment: void,

    /// Leading text for a `takesPrompt` tool (`/click the sign in button`).
    pub const Prompt = struct {
        tool: BrowserTool,
        text: []const u8,
        /// Pinned key=value beside the prompt.
        args: ?std.json.Value,
    };

    /// An LLM-driven command: `@tagName` is the wire-format slash name, and
    /// each value owns its `prompt()` (sent to the model) and `description()`
    /// (shown in `/help`) — mirroring how `tool_call` wraps `BrowserTool`.
    pub const LlmCommand = enum {
        logout,

        pub fn prompt(self: LlmCommand) []const u8 {
            return switch (self) {
                .logout => logout_prompt,
            };
        }

        pub fn description(self: LlmCommand) []const u8 {
            return switch (self) {
                .logout => "Log out of the current site",
            };
        }
    };

    pub const ToolCall = struct {
        tool: BrowserTool,
        args: ?std.json.Value,

        pub fn name(self: ToolCall) [:0]const u8 {
            return @tagName(self.tool);
        }

        /// The command as the model may see it: a `login` password typed
        /// as-is rather than as a `$LP_*` placeholder is masked, in the line
        /// and in the args alike. The line is rebuilt from the masked args
        /// rather than searched: as typed, the password can be escaped
        /// (`"pa\\"ss"`) and no longer match its parsed value.
        pub fn forModel(self: ToolCall, arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!struct { line: []const u8, args: ?std.json.Value } {
            if (literalPassword(self) == null) return .{ .line = line, .args = self.args };
            var fields = try self.args.?.object.clone(arena);
            try fields.put(arena, "password", .{ .string = redacted });
            const args: std.json.Value = .{ .object = fields };
            return .{
                .line = try arena.print("/{s} {f}", .{ self.name(), std.json.fmt(args, .{}) }),
                .args = args,
            };
        }

        fn schema(self: ToolCall) *const Schema {
            return &Schema.all()[@backingInt(self.tool)];
        }

        /// Skip the line when the recorded form would not round-trip:
        /// - an arg the replay requires (`Tool.replayRequires`) is missing;
        /// - the only locator is the ephemeral `backendNodeId`;
        /// - a string field can't be quoted unambiguously.
        fn isRecorded(self: ToolCall) bool {
            if (!self.tool.isRecorded()) return false;
            const s = self.schema();
            const required = self.tool.replayRequires();
            const args = self.args orelse return s.required.len == 0 and required.len == 0;
            if (args != .object) return required.len == 0;

            if (!args.object.contains("selector") and args.object.contains("backendNodeId")) return false;
            for (required) |field| {
                if (!args.object.contains(field)) return false;
            }

            const positional = s.isBarePositional(args.object);

            var it = args.object.iterator();
            while (it.next()) |entry| {
                if (s.skipForFormat(entry.key_ptr.*, entry.value_ptr.*)) continue;
                if (entry.value_ptr.* != .string) continue;
                const is_body = positional and std.mem.eql(u8, entry.key_ptr.*, s.required[0]);
                if (!Schema.quotableInline(entry.value_ptr.string, is_body)) return false;
            }
            return true;
        }
    };

    pub fn isRecorded(self: Command) bool {
        return switch (self) {
            .comment, .llm, .prompt => false,
            .tool_call => |tc| tc.isRecorded(),
        };
    }

    pub fn producesData(self: Command) bool {
        return switch (self) {
            .tool_call => |tc| tc.tool.producesData(),
            else => false,
        };
    }

    pub fn parse(arena: std.mem.Allocator, line: []const u8) ParseError!Command {
        return parseDiag(arena, line, null);
    }

    /// Same as `parse` but populates `diag` on `error.InvalidValue`.
    pub fn parseDiag(arena: std.mem.Allocator, line: []const u8, diag: ?*Schema.Diag) ParseError!Command {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (trimmed.len == 0) return .{ .comment = {} };
        if (trimmed[0] == '#') return .{ .comment = {} };
        if (trimmed[0] != '/') return error.NotASlashCommand;

        const split = Schema.splitNameRest(trimmed[1..]) orelse return error.MissingName;

        inline for (@typeInfo(LlmCommand).@"enum".field_names) |field_name| {
            if (std.ascii.eqlIgnoreCase(split.name, field_name)) {
                if (split.rest.len > 0) return error.MalformedKv;
                return .{ .llm = @field(LlmCommand, field_name) };
            }
        }

        const s = Schema.findByName(split.name) orelse return error.UnknownTool;
        if (s.tool == .login and split.rest.len == 0) {
            return .{ .tool_call = .{ .tool = .login, .args = null } };
        }
        if (Schema.takesPrompt(s.tool)) {
            if (try s.parsePrompt(arena, split.rest, diag)) |p| {
                return .{ .prompt = .{ .tool = s.tool, .text = p.prompt, .args = p.args } };
            }
        }
        const args = try s.parseValueDiag(arena, split.rest, diag);
        return .{ .tool_call = .{ .tool = s.tool, .args = args } };
    }

    /// JavaScript recorder format for `lightpanda run <script>.js`.
    /// Slash command parsing stays separate; this renders recorded browser
    /// primitives as blocking global function calls in the agent script
    /// runtime.
    pub fn formatJs(self: Command, arena: std.mem.Allocator, writer: *std.Io.Writer) (std.Io.Writer.Error || error{OutOfMemory})!void {
        switch (self) {
            .comment, .llm, .prompt => return,
            .tool_call => |tc| try formatJsToolCall(tc, arena, writer),
        }
    }

    /// How a model would drive a tool that asks the decision model instead,
    /// for the REPL to fall back to when there is no decision model key. Not `LlmCommand` values:
    /// the slash name has to reach the tool, and `parseDiag` resolves
    /// `LlmCommand` first.
    pub fn fallbackPrompt(arena: std.mem.Allocator, tc: ToolCall) error{OutOfMemory}!?[]const u8 {
        return switch (tc.tool) {
            .acceptCookies => accept_cookies_prompt,
            .login => loginPrompt(arena, tc.args),
            else => null,
        };
    }

    /// What bare `/login` stands for. `$LP_PASSWORD` is the documented
    /// convention, so it fills in without guessing; a site-prefixed name is
    /// never matched to the host, since a wrong match sends one site's
    /// password to another's form. Without the convention, a model can do
    /// that matching where there is no key, and the user names the variables
    /// where there is one.
    const BareLogin = union(enum) {
        args: std.json.Value,
        prompt: []const u8,
        usage: []const u8,
    };

    pub const bare_login_help =
        \\Bare /login uses $LP_PASSWORD with $LP_USERNAME (or $LP_EMAIL) when set.
        \\Otherwise, without 
    ++ lp.App.decision_env_hint ++
        \\ the model picks the LP_* variables for the
        \\site; with it, pass password=$LP_… username=$LP_….
    ;

    pub fn bareLogin(arena: std.mem.Allocator, lp_names: []const []const u8, has_key: bool) error{OutOfMemory}!BareLogin {
        if (hasName(lp_names, "LP_PASSWORD")) {
            var fields: std.json.ObjectMap = .empty;
            try fields.put(arena, "password", .{ .string = "$LP_PASSWORD" });
            for ([_][]const u8{ "LP_USERNAME", "LP_EMAIL" }) |name| {
                if (hasName(lp_names, name)) {
                    try fields.put(arena, "username", .{ .string = try arena.print("${s}", .{name}) });
                    break;
                }
            }
            return .{ .args = .{ .object = fields } };
        }
        if (!has_key) return .{ .prompt = discover_login_prompt };
        if (lp_names.len == 0) {
            return .{ .usage = "/login: no LP_* variables are set; set LP_USERNAME and LP_PASSWORD, or pass password=$LP_… username=$LP_…" };
        }
        return .{ .usage = try arena.print("/login: LP_PASSWORD is not set; pass password=$LP_… username=$LP_… (set: {s})", .{
            try std.mem.join(arena, ", ", lp_names),
        }) };
    }

    /// `arguments` must outlive the returned Command. Callers that hand the
    /// Command to anything past the args' arena lifetime (e.g. heal, which
    /// reuses cmds after `RunToolsResult.deinit`) must deep-copy the arguments
    /// into their own arena before calling this.
    pub fn fromToolCall(tool: BrowserTool, arguments: ?std.json.Value) Command {
        return .{ .tool_call = .{ .tool = tool, .args = arguments } };
    }
};

fn formatJsToolCall(tc: Command.ToolCall, arena: std.mem.Allocator, writer: *std.Io.Writer) (std.Io.Writer.Error || error{OutOfMemory})!void {
    const s = tc.schema();
    // The bare call only; the recorder adds the `page.` receiver and any `await`.
    const args_val = tc.args orelse {
        try writer.print("{s}();", .{s.tool_name});
        return;
    };

    try writer.print("{s}(", .{s.tool_name});
    if (args_val == .object) {
        const args = args_val.object;
        const positional = s.isBarePositional(args);
        if (positional) {
            try writeJsFieldValue(arena, writer, tc.tool, s.required[0], args.get(s.required[0]).?);
        } else {
            try writeJsToolObject(arena, writer, tc.tool, s, args);
        }
    } else {
        try writeJsValue(arena, writer, args_val, .{});
    }
    try writer.writeAll(");");
}

fn writeJsToolObject(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    tool: BrowserTool,
    schema: *const Schema,
    args: std.json.ObjectMap,
) (std.Io.Writer.Error || error{OutOfMemory})!void {
    try writer.writeAll("{ ");
    var any = false;
    for (schema.fields) |f| {
        const v = args.get(f.name) orelse continue;
        if (tool == .extract and std.mem.eql(u8, f.name, "save")) continue;
        if (f.skipForFormat(v)) continue;
        if (any) try writer.writeAll(", ");
        any = true;
        try writeJsObjectKey(writer, f.name);
        try writer.writeAll(": ");
        try writeJsFieldValue(arena, writer, tool, f.name, v);
    }
    try writer.writeAll(" }");
}

fn writeJsFieldValue(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    tool: BrowserTool,
    field: []const u8,
    value: std.json.Value,
) (std.Io.Writer.Error || error{OutOfMemory})!void {
    const json_source = (tool == .extract and std.mem.eql(u8, field, "schema")) or
        (tool == .classify and std.mem.eql(u8, field, "questions"));
    if (json_source and value == .string) {
        try writeJsonSource(arena, writer, value.string);
        return;
    }
    const prefer_template = (tool == .evaluate and std.mem.eql(u8, field, "script")) or
        (tool == .waitForScript and std.mem.eql(u8, field, "script"));
    try writeJsValue(arena, writer, value, .{ .prefer_template = prefer_template });
}

const JsValueOpts = struct {
    prefer_template: bool = false,
};

fn writeJsValue(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    value: std.json.Value,
    opts: JsValueOpts,
) (std.Io.Writer.Error || error{OutOfMemory})!void {
    switch (value) {
        .null => try writer.writeAll("null"),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .integer => |n| try writer.print("{d}", .{n}),
        .float => |n| try writer.print("{d}", .{n}),
        .number_string => |s| try writer.writeAll(s),
        .string => |str| {
            if (opts.prefer_template and canUseTemplateLiteral(str)) {
                try writer.writeByte('`');
                try writer.writeAll(str);
                try writer.writeByte('`');
            } else {
                try writeJsonString(writer, str);
            }
        },
        .array => |arr| {
            try writer.writeByte('[');
            for (arr.items, 0..) |item, i| {
                if (i > 0) try writer.writeAll(", ");
                try writeJsValue(arena, writer, item, .{});
            }
            try writer.writeByte(']');
        },
        .object => |obj| {
            try writer.writeAll("{ ");
            var it = obj.iterator();
            var any = false;
            while (it.next()) |entry| {
                if (any) try writer.writeAll(", ");
                any = true;
                try writeJsObjectKey(writer, entry.key_ptr.*);
                try writer.writeAll(": ");
                try writeJsValue(arena, writer, entry.value_ptr.*, .{});
            }
            try writer.writeAll(" }");
        },
    }
}

/// Anything that is not a JSON object or array stays a string literal.
fn writeJsonSource(
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    source: []const u8,
) (std.Io.Writer.Error || error{OutOfMemory})!void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, source, .{}) catch null;
    if (parsed) |value| switch (value) {
        .object, .array => return writeJsValue(arena, writer, value, .{}),
        else => {},
    };
    try writeJsValue(arena, writer, .{ .string = source }, .{ .prefer_template = std.mem.findScalar(u8, source, '\n') != null });
}

fn writeJsObjectKey(writer: *std.Io.Writer, key: []const u8) std.Io.Writer.Error!void {
    if (isJsIdentifier(key)) {
        try writer.writeAll(key);
    } else {
        try writeJsonString(writer, key);
    }
}

fn writeJsonString(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    std.json.Stringify.value(value, .{}, writer) catch return error.WriteFailed;
}

fn canUseTemplateLiteral(value: []const u8) bool {
    if (std.mem.findScalar(u8, value, '\n') == null) return false;
    if (std.mem.findScalar(u8, value, '`') != null) return false;
    if (std.mem.find(u8, value, "${") != null) return false;
    if (std.mem.findScalar(u8, value, '\\') != null) return false;
    if (std.mem.findScalar(u8, value, '\r') != null) return false;
    return true;
}

fn isJsIdentifier(value: []const u8) bool {
    if (value.len == 0) return false;
    if (!std.ascii.isAlphabetic(value[0]) and value[0] != '_' and value[0] != '$') return false;
    for (value[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '$') return false;
    }
    return true;
}

fn fallbackFor(arena: std.mem.Allocator, tool: BrowserTool, args: []const u8) !?[]const u8 {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{});
    return Command.fallbackPrompt(arena, .{ .tool = tool, .args = value });
}
