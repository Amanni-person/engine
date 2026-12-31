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

//! Cached, schema-extracted view of a single browser tool. Per-tool
//! semantics (record / heal / locator / data) live on `BrowserTool`.
//! `Schema.all()` is the lazy process-wide cache.

const std = @import("std");
const lp = @import("lightpanda");
const browser_tools = lp.tools;
const BrowserTool = browser_tools.Tool;
const string = @import("../string.zig");

const Schema = @This();

tool: BrowserTool,
tool_name: []const u8,
description: []const u8,
summary: []const u8,
required: []const []const u8,
/// Selector-first positional fields, shared by the marshaller and recorder so the
/// two can't drift. Empty for tools with no positional argument.
positional: []const []const u8,
fields: []const FieldEntry,
hints: []const HintSlot,
parameters: std.json.Value,

pub const FieldType = enum { string, integer, number, boolean, other };

pub const FieldEntry = struct {
    name: []const u8,
    field_type: FieldType,
    /// Used by `Command.format` to omit `checked=true` when emitting `/setChecked`.
    default_true: bool = false,
    /// Allowed values when the schema constrains the field with `enum`; empty
    /// otherwise. The REPL completer/hinter offers these as value suggestions.
    enum_values: []const []const u8 = &.{},
    /// The schema's per-parameter `description` string; empty when absent.
    description: []const u8 = "",

    /// `backendNodeId` is ephemeral, never replayable. Boolean fields
    /// matching the schema default are cosmetic noise.
    pub fn skipForFormat(self: FieldEntry, v: std.json.Value) bool {
        if (std.mem.eql(u8, self.name, "backendNodeId")) return true;
        return v == .bool and v.bool and self.default_true;
    }
};

/// REPL argument-syntax hint slot. `fragment` is pre-rendered as `<name>`
/// for required and `[name=…]` for optional.
const HintSlot = struct {
    name: []const u8,
    required: bool,
    fragment: []const u8,
};

/// Asserted at schema build time so adding a tool with more fields fails loud.
pub const max_hint_slots: usize = 16;

pub const ParseError = error{
    MissingName,
    UnknownTool,
    UnknownField,
    MissingRequired,
    DuplicateField,
    MalformedKv,
    PositionalNotAllowed,
    PositionalMustComeFirst,
    PromptMustComeFirst,
    UnterminatedQuote,
    UnsupportedEscape,
    InvalidValue,
    OutOfMemory,
};

pub const Split = struct {
    name: []const u8,
    rest: []const u8,
};

/// Populated by `parseValueDiag` on `InvalidValue` (field/type/value) and on
/// `UnknownField` (the key, in `bad_field`) so callers can surface it.
pub const Diag = struct {
    bad_field: []const u8 = "",
    expected_type: FieldType = .other,
    bad_value: []const u8 = "",
};

/// Selector-first positional order for a tool's script builtin — the source of
/// truth `marshalArgs` and the recorder both read.
pub fn positionalFor(tool: BrowserTool) []const []const u8 {
    return switch (tool) {
        .goto => &.{"url"},
        .evaluate, .waitForScript => &.{"script"},
        .waitForSelector, .click, .hover => &.{"selector"},
        .waitForState => &.{"state"},
        .fill, .selectOption => &.{ "selector", "value" },
        .setChecked => &.{ "selector", "checked" },
        .press => &.{ "selector", "key" },
        // Only the recorder reads this; the runtime marshals extract separately.
        .extract => &.{"schema"},
        .classify => &.{"questions"},
        else => &.{},
    };
}

/// What the tool's page method returns to a script, as markdown for the
/// generated reference (`zig build docs`). Null for the tools a script can't
/// call. Exhaustive so a new scriptable tool has to document its return value.
pub fn scriptReturns(tool: BrowserTool) ?[]const u8 {
    // What `finalizeAction` appends to every action's status line.
    const page_state = ", then the resulting page's URL, HTTP status and title";
    return switch (tool) {
        .goto => "A promise of the page object it was called on. `page.status` is the HTTP status of the document the page holds, `null` when it has none",
        .download => "`saved <bytes> bytes (<content type>) to <absolute path>`",
        .screenshot => "`Saved <width>x<height> PNG to <path>`. A script must pass `path`; without it the call throws `` pass `path`: this client cannot display an inline image ``",
        .evaluate => "A promise of the script's value as a string, JSON-encoded when it is an object or array. Empty when `save` is set or an async script returns nothing",
        .extract => "An object or an array, shaped by the schema",
        .classify => "The category that fits, or an object keyed by question name",
        .click => "A status line starting `Clicked element (<target>)`, with a caveat when the element is disabled or hidden" ++ page_state,
        .fill => "A status line starting `Filled element (<target>) with \"<value>\"`" ++ page_state,
        .scroll => "A status line starting `Scrolled window to x: <x>, y: <y>`, or the same for an element or its scroll container" ++ page_state,
        .hover => "A status line starting `Hovered element (<target>)`" ++ page_state,
        .press => "A status line starting `Pressed key '<key>'`" ++ page_state,
        .selectOption => "A status line starting `Selected option '<value>' (<target>)`" ++ page_state,
        .setChecked => "A status line starting `Set element (<target>) to checked` or `to unchecked`" ++ page_state,
        .acceptCookies => "An object with `dismissed`, `verified` and `attempts`, plus `selectors`, `control`, `confidence`, `consentWall`, `consentWallAfter`, `candidates` and `reason` when set",
        .login => "An object with `submitted`, `loggedIn`, `pressedEnter` and `calls`, plus `usernameSelector`, `passwordSelector`, `submitSelector`, `nextSelector`, `candidates`, `loginWall`, `errorPage` and `reason` when set",
        .waitForSelector => "`Element found. backendNodeId: <id>`",
        .waitForScript => "`Script returned truthy.`",
        .waitForState => "`Page reached <state>.`",
        .callPageTool => "The tool's result as a string: the text of an MCP-style `content` array, otherwise the value as text, JSON-encoded when it is an object or array. When the tool navigates, a last line `(Navigated to <url>, HTTP <status>, title: <title>)` follows",
        .getCookies => "An array of cookie objects (`name`, `value`, `domain`, `path`, `expires`, `secure`, `httpOnly`, `sameSite`), empty when none match",
        .setCookies => "A status line `Set <n> of <total> cookies.`, then a `Refused <name> for <domain>: <reason>` line for each cookie not set",
        .getClipboard => "The text currently in the browser's clipboard, or empty string when nothing has been copied",
        .search, .markdown, .html, .links, .tree, .nodeDetails, .interactiveElements, .structuredData, .detectForms, .findElement, .consoleLogs, .getUrl, .getEnv, .popups, .pageTools => null,
    };
}

/// Slash form reads leading text as a prompt (fields are keyword-only).
pub fn takesPrompt(tool: BrowserTool) bool {
    return switch (tool) {
        .click, .fill, .hover, .selectOption, .setChecked, .extract, .evaluate => true,
        // A wait targets what is not on the page yet, so a prompt leaves the model nothing to pick from.
        .waitForSelector, .waitForScript, .waitForState => false,
        .goto, .search, .markdown, .html, .screenshot, .links, .tree, .nodeDetails, .interactiveElements, .structuredData, .detectForms, .scroll, .press, .findElement, .consoleLogs, .getUrl, .getCookies, .setCookies, .getClipboard, .getEnv, .popups, .download, .pageTools, .callPageTool, .classify, .acceptCookies, .login => false,
    };
}

pub fn findField(self: Schema, key: []const u8) ?FieldEntry {
    for (self.fields) |f| {
        if (std.ascii.eqlIgnoreCase(f.name, key)) return f;
    }
    return null;
}

/// Rename keys in `obj` to canonical casing. Unknown keys pass through;
/// keys that collide on the canonical form return `error.DuplicateField`.
fn normalizeKeys(self: Schema, arena: std.mem.Allocator, obj: *std.json.ObjectMap) !void {
    const Rename = struct { from: []const u8, to: []const u8 };
    var renames: std.ArrayList(Rename) = .empty;
    var it = obj.iterator();
    while (it.next()) |entry| {
        const field = self.findField(entry.key_ptr.*) orelse continue;
        if (!std.mem.eql(u8, field.name, entry.key_ptr.*)) {
            if (obj.contains(field.name)) return error.DuplicateField;
            for (renames.items) |r| {
                if (std.mem.eql(u8, r.to, field.name)) return error.DuplicateField;
            }
            try renames.append(arena, .{ .from = entry.key_ptr.*, .to = field.name });
        }
    }
    for (renames.items) |r| {
        const kv = obj.fetchSwapRemove(r.from) orelse continue;
        try obj.put(arena, r.to, kv.value);
    }
}

fn fieldType(self: Schema, key: []const u8) FieldType {
    if (self.findField(key)) |f| return f.field_type;
    return .other;
}

fn isFieldDefaultTrue(self: Schema, key: []const u8) bool {
    if (self.findField(key)) |f| return f.default_true;
    return false;
}

/// `backendNodeId` is ephemeral, never replayable. Boolean fields
/// matching the schema default are cosmetic noise.
pub fn skipForFormat(self: Schema, key: []const u8, v: std.json.Value) bool {
    if (self.findField(key)) |f| return f.skipForFormat(v);
    return std.mem.eql(u8, key, "backendNodeId");
}

fn visibleArgCount(self: Schema, args: std.json.ObjectMap) usize {
    var n: usize = 0;
    for (self.fields) |f| {
        const v = args.get(f.name) orelse continue;
        if (f.skipForFormat(v)) continue;
        n += 1;
    }
    return n;
}

/// True when a recorded call renders as bare `tool(value)` rather than the object
/// form: the lone required field is the tool's leading positional, the only visible
/// arg, and a string. False for press/fill/selectOption — their required field sits
/// behind `selector`, so they round-trip via the object form.
pub fn isBarePositional(self: Schema, args: std.json.ObjectMap) bool {
    if (self.required.len != 1 or self.positional.len == 0) return false;
    if (!std.mem.eql(u8, self.required[0], self.positional[0])) return false;
    if (self.visibleArgCount(args) != 1) return false;
    return switch (args.get(self.required[0]) orelse return false) {
        .string, .object, .array => true,
        else => false,
    };
}

/// The field a single leading positional binds to: the lone required field,
/// or — when nothing is required — the tool's only field (e.g. getEnv binds to
/// `name`). Null when there's no required field and more than one optional
/// field, since the target would be ambiguous (click's selector/backendNodeId).
/// Slash input only; the script form's positionals are `positional`.
pub fn leadingPositionalField(self: Schema) ?[]const u8 {
    if (takesPrompt(self.tool)) return null;
    if (self.required.len == 1) return self.required[0];
    if (self.required.len == 0 and self.fields.len == 1) return self.fields[0].name;
    return null;
}

/// Parse `rest` (args portion of a slash command) into a `std.json.Value`.
/// Returns null when the schema takes no args and `rest` is empty.
///
/// Argument-binding rules:
///   - Bare `{json}` payload returned as-is.
///   - Single leading positional binds to `required[0]` when there's
///     exactly one required. Otherwise positionals error.
///   - Everything else is `key=value` with type coercion.
pub fn parseValue(self: Schema, arena: std.mem.Allocator, rest: []const u8) ParseError!?std.json.Value {
    return self.parseValueDiag(arena, rest, null);
}

/// Same as `parseValue` but populates `diag` on `error.InvalidValue` so
/// callers can render a user-facing message like
/// "y: expected integer, got 'fast'".
pub fn parseValueDiag(self: Schema, arena: std.mem.Allocator, rest_raw: []const u8, diag: ?*Diag) ParseError!?std.json.Value {
    return self.parseArgs(arena, rest_raw, diag, true);
}

pub const PromptSplit = struct {
    prompt: []const u8,
    args: ?std.json.Value,
};

/// Null when there is no leading text (caller parses `rest` as ordinary args).
/// Required fields may be missing from `args`: the model supplies them.
pub fn parsePrompt(self: Schema, arena: std.mem.Allocator, rest_raw: []const u8, diag: ?*Diag) ParseError!?PromptSplit {
    std.debug.assert(takesPrompt(self.tool));
    const rest = std.mem.trim(u8, rest_raw, &std.ascii.whitespace);
    if (rest.len == 0 or rest[0] == '{') return null;

    var tail_start = rest.len;
    var i: usize = 0;
    while (i < rest.len) {
        if (std.ascii.isWhitespace(rest[i])) {
            i += 1;
            continue;
        }
        // A closed quote is prose even with `=` inside ("the item with id=5");
        // an unclosed one is an apostrophe ("'cause", "the user's menu").
        if (rest[i] == '\'' or rest[i] == '"') {
            if (std.mem.findScalarPos(u8, rest, i + 1, rest[i])) |close| {
                i = close + 1;
                continue;
            }
        }
        const end = std.mem.findAnyPos(u8, rest, i, &std.ascii.whitespace) orelse rest.len;
        if (looksLikeKv(rest[i..end])) {
            tail_start = i;
            break;
        }
        i = end;
    }

    const text = std.mem.trimEnd(u8, rest[0..tail_start], &std.ascii.whitespace);
    if (text.len == 0) return null;
    return .{
        .prompt = text,
        .args = try self.parseArgs(arena, rest[tail_start..], diag, false),
    };
}

fn parseArgs(self: Schema, arena: std.mem.Allocator, rest_raw: []const u8, diag: ?*Diag, require: bool) ParseError!?std.json.Value {
    const rest = std.mem.trim(u8, rest_raw, &std.ascii.whitespace);
    if (rest.len == 0) {
        if (require and self.required.len > 0) return error.MissingRequired;
        return null;
    }

    if (rest[0] == '{') {
        var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, rest, .{}) catch return error.MalformedKv;
        // Same validation the kv path applies: reject unknown keys and
        // fill default-true required fields when omitted.
        if (parsed != .object) return error.MalformedKv;
        try self.validateAndFillObject(arena, &parsed.object);
        return parsed;
    }

    const tokens = try tokenize(arena, rest);

    const leading_positional = tokens.len >= 1 and !looksLikeKv(tokens[0]);
    const positional_field = self.leadingPositionalField();
    if (leading_positional and positional_field == null) return error.PositionalNotAllowed;

    var list = try std.ArrayList(KvPair).initCapacity(arena, tokens.len + self.required.len);
    const kv_start: usize = if (leading_positional) 1 else 0;
    if (leading_positional) {
        list.appendAssumeCapacity(.{ .key = positional_field.?, .value = stripQuotes(tokens[0]) });
    }
    for (tokens[kv_start..]) |tok| {
        const eq = std.mem.findScalar(u8, tok, '=') orelse {
            // `/goto timeout=5000 https://…` — the value would have bound fine as a
            // leading positional, so point at the ordering instead of the
            // generic kv complaint.
            if (positional_field != null and !leading_positional) return error.PositionalMustComeFirst;
            // `/fill value=x the password field`, or prose after the fields.
            if (takesPrompt(self.tool)) return error.PromptMustComeFirst;
            return error.MalformedKv;
        };
        if (eq == 0 or eq == tok.len - 1) return error.MalformedKv;
        const key = tok[0..eq];
        // Reject typos like `checke=false` that would otherwise be silently
        // absorbed while the actual required field gets default-filled.
        const field = self.findField(key) orelse {
            if (diag) |d| d.bad_field = key;
            return error.UnknownField;
        };
        list.appendAssumeCapacity(.{ .key = field.name, .value = stripQuotes(tok[eq + 1 ..]) });
    }

    // Default-true booleans (e.g. setChecked.checked) so `/setChecked
    // selector='#a'` works without `checked=true`.
    required: for (self.required) |req| {
        for (list.items) |p| if (std.mem.eql(u8, p.key, req)) continue :required;
        // Prompt path: don't pin default-true fields (e.g. "uncheck …").
        if (!require) continue;
        if (!self.isFieldDefaultTrue(req)) return error.MissingRequired;
        list.appendAssumeCapacity(.{ .key = req, .value = "true" });
    }

    return try self.buildValue(arena, list.items, diag);
}

fn validateAndFillObject(self: Schema, arena: std.mem.Allocator, obj: *std.json.ObjectMap) ParseError!void {
    // Stricter than the LLM path: an unknown field is a user typo, not noise to drop.
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (self.findField(entry.key_ptr.*) == null) return error.UnknownField;
    }
    try self.normalizeKeys(arena, obj);
    for (self.required) |req| {
        if (obj.contains(req)) continue;
        if (!self.isFieldDefaultTrue(req)) return error.MissingRequired;
        try obj.put(arena, req, .{ .bool = true });
    }
}

const KvPair = struct {
    key: []const u8,
    value: []const u8,
};

fn buildValue(self: Schema, arena: std.mem.Allocator, pairs: []const KvPair, diag: ?*Diag) ParseError!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.ensureTotalCapacity(arena, pairs.len);
    for (pairs) |p| {
        const v = try self.coerce(arena, p.key, p.value, diag);
        const gop = try obj.getOrPut(arena, p.key);
        if (gop.found_existing) return error.DuplicateField;
        gop.value_ptr.* = v;
    }
    return .{ .object = obj };
}

fn coerce(self: Schema, arena: std.mem.Allocator, key: []const u8, value: []const u8, diag: ?*Diag) ParseError!std.json.Value {
    const ft = self.fieldType(key);
    switch (ft) {
        .integer => {
            if (std.fmt.parseInt(i64, value, 10)) |n| return .{ .integer = n } else |_| {
                if (diag) |d| d.* = .{ .bad_field = key, .expected_type = ft, .bad_value = value };
                return error.InvalidValue;
            }
        },
        .number => {
            if (std.fmt.parseFloat(f64, value)) |n| return .{ .float = n } else |_| {
                if (diag) |d| d.* = .{ .bad_field = key, .expected_type = ft, .bad_value = value };
                return error.InvalidValue;
            }
        },
        .boolean => {
            if (std.mem.eql(u8, value, "true")) return .{ .bool = true };
            if (std.mem.eql(u8, value, "false")) return .{ .bool = false };
            if (diag) |d| d.* = .{ .bad_field = key, .expected_type = ft, .bad_value = value };
            return error.InvalidValue;
        },
        else => {},
    }
    return .{ .string = try arena.dupe(u8, value) };
}

/// Split a slash-command body into `<name> <rest>`. Null on empty input.
pub fn splitNameRest(input: []const u8) ?Split {
    const trimmed = std.mem.trim(u8, input, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    const name_end = std.mem.findAny(u8, trimmed, &std.ascii.whitespace) orelse trimmed.len;
    return .{
        .name = trimmed[0..name_end],
        .rest = std.mem.trimStart(u8, trimmed[name_end..], &std.ascii.whitespace),
    };
}

/// Parse input as a slash command, rejecting leading whitespace or spaces after '/'.
pub fn parseSlashCommand(input: []const u8) ?Split {
    if (input.len < 2 or input[0] != '/' or std.ascii.isWhitespace(input[1])) return null;
    return splitNameRest(input[1..]);
}

fn find(schemas: []const Schema, name: []const u8) ?*const Schema {
    if (std.meta.stringToEnum(BrowserTool, name)) |tool| {
        const idx = @backingInt(tool);
        if (idx < schemas.len) return &schemas[idx];
    }
    for (schemas) |*s| {
        if (std.ascii.eqlIgnoreCase(s.tool_name, name)) return s;
    }
    return null;
}

pub fn findByName(name: []const u8) ?*const Schema {
    return find(all(), name);
}

/// Lazy process-wide cache, keyed by `@backingInt(BrowserTool)`.
/// Panics on init failure — `tool_defs` is comptime-constant, so any
/// parse/build error is a build-time bug.
pub fn all() []const Schema {
    global_once.call();
    return global_storage[0..browser_tools.tool_defs.len];
}

var global_storage: [browser_tools.tool_defs.len]Schema = undefined;
var global_arena: std.heap.ArenaAllocator = undefined;
var global_once = lp.once(initGlobal);

fn initGlobal() void {
    global_arena = .init(std.heap.page_allocator);
    const a = global_arena.allocator();
    for (browser_tools.tool_defs, 0..) |td, i| {
        const tool: BrowserTool = @fromBackingInt(@intCast(i));
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, td.input_schema, .{}) catch |err| {
            std.debug.panic("failed to parse schema for tool '{s}': {s}", .{ @tagName(tool), @errorName(err) });
        };
        global_storage[i] = buildOne(a, tool, td, parsed) catch |err| {
            std.debug.panic("failed to build schema for tool '{s}': {s}", .{ @tagName(tool), @errorName(err) });
        };
    }
}

fn buildOne(arena: std.mem.Allocator, tool: BrowserTool, td: BrowserTool.Definition, parsed: std.json.Value) !Schema {
    var info: Schema = .{
        .tool = tool,
        .tool_name = @tagName(tool),
        .description = td.description,
        .summary = td.summary,
        .required = &.{},
        .positional = positionalFor(tool),
        .fields = &.{},
        .hints = &.{},
        .parameters = parsed,
    };

    if (parsed != .object) return info;

    if (parsed.object.get("required")) |req| {
        info.required = try jsonStringArray(arena, req);
    }

    if (parsed.object.get("properties")) |props| {
        if (props == .object) {
            const map = props.object;
            const fields = try arena.alloc(FieldEntry, map.count());
            var it = map.iterator();
            for (fields) |*f| {
                const entry = it.next().?;
                f.* = .{
                    .name = entry.key_ptr.*,
                    .field_type = fieldTypeOf(entry.value_ptr.*),
                    .default_true = booleanDefaultTrue(entry.value_ptr.*),
                    .enum_values = try enumValuesOf(arena, entry.value_ptr.*),
                    .description = descriptionOf(entry.value_ptr.*),
                };
            }
            info.fields = fields;
        }
    }

    info.hints = try buildHints(arena, info.required, info.fields, info.leadingPositionalField());
    std.debug.assert(info.hints.len <= max_hint_slots);

    return info;
}

fn buildHints(arena: std.mem.Allocator, required: []const []const u8, fields: []const FieldEntry, positional: ?[]const u8) ![]const HintSlot {
    if (fields.len == 0 and required.len == 0) return &.{};
    var optional_count: usize = 0;
    for (fields) |f| {
        if (!string.isOneOf(f.name, required)) optional_count += 1;
    }
    const out = try arena.alloc(HintSlot, required.len + optional_count);
    var idx: usize = 0;
    defer std.debug.assert(idx == out.len);
    for (required) |name| {
        out[idx] = .{
            .name = name,
            .required = true,
            .fragment = if (positional != null and std.mem.eql(u8, name, positional.?)) try arena.print("<{s}>", .{name}) else try arena.print("{s}=…", .{name}),
        };
        idx += 1;
    }
    for (fields) |f| {
        if (string.isOneOf(f.name, required)) continue;
        out[idx] = .{
            .name = f.name,
            .required = false,
            .fragment = try arena.print("[{s}=…]", .{f.name}),
        };
        idx += 1;
    }
    return out;
}

fn fieldTypeOf(value: std.json.Value) FieldType {
    if (value != .object) return .other;
    const ty = value.object.get("type") orelse return .other;
    if (ty != .string) return .other;
    return std.meta.stringToEnum(FieldType, ty.string) orelse .other;
}

fn booleanDefaultTrue(value: std.json.Value) bool {
    if (value != .object) return false;
    const d = value.object.get("default") orelse return false;
    return d == .bool and d.bool;
}

fn descriptionOf(value: std.json.Value) []const u8 {
    if (value != .object) return "";
    const d = value.object.get("description") orelse return "";
    if (d != .string) return "";
    return d.string;
}

fn enumValuesOf(arena: std.mem.Allocator, value: std.json.Value) ![]const []const u8 {
    if (value != .object) return &.{};
    return jsonStringArray(arena, value.object.get("enum") orelse return &.{});
}

/// Collect a JSON array's string items into an arena-owned slice. Non-string
/// items are skipped; a non-array yields an empty slice.
fn jsonStringArray(arena: std.mem.Allocator, value: std.json.Value) ![]const []const u8 {
    if (value != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    try out.ensureTotalCapacityPrecise(arena, value.array.items.len);
    for (value.array.items) |item| {
        if (item != .string) continue;
        out.appendAssumeCapacity(item.string);
    }
    return out.toOwnedSlice(arena);
}

/// Tokenize on whitespace. `"…"` and `'…'` (single or triple) are kept
/// whole; quote stripping happens later. Tokens may contain `=`.
fn tokenize(arena: std.mem.Allocator, input: []const u8) ParseError![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < input.len) {
        while (i < input.len and std.ascii.isWhitespace(input[i])) i += 1;
        if (i >= input.len) break;

        const tok_start = i;
        while (i < input.len and !std.ascii.isWhitespace(input[i])) : (i += 1) {
            const ch = input[i];
            if (ch == '"' or ch == '\'') {
                const is_triple = i + 2 < input.len and input[i + 1] == ch and input[i + 2] == ch;
                if (is_triple) {
                    const triple_delim = input[i .. i + 3];
                    const close = std.mem.findPos(u8, input, i + 3, triple_delim) orelse return error.UnterminatedQuote;
                    i = close + 2;
                } else {
                    // Odd run of `\` before the closer = escape attempt; even = literal.
                    var j = i + 1;
                    var pending_bs: usize = 0;
                    while (j < input.len) : (j += 1) {
                        if (input[j] == '\\') {
                            pending_bs += 1;
                            continue;
                        }
                        if (input[j] == ch) {
                            if (pending_bs % 2 == 1) return error.UnsupportedEscape;
                            break;
                        }
                        pending_bs = 0;
                    } else return error.UnterminatedQuote;
                    i = j;
                }
            }
        }
        try out.append(arena, input[tok_start..i]);
    }

    return try out.toOwnedSlice(arena);
}

fn stripQuotes(raw: []const u8) []const u8 {
    if (raw.len >= 6) {
        if (std.mem.startsWith(u8, raw, "'''") and std.mem.endsWith(u8, raw, "'''")) {
            return raw[3 .. raw.len - 3];
        }
        if (std.mem.startsWith(u8, raw, "\"\"\"") and std.mem.endsWith(u8, raw, "\"\"\"")) {
            return raw[3 .. raw.len - 3];
        }
    }
    if (raw.len >= 2) {
        const first = raw[0];
        const last = raw[raw.len - 1];
        if ((first == '\'' and last == '\'') or (first == '"' and last == '"')) {
            return raw[1 .. raw.len - 1];
        }
    }
    return raw;
}

/// True for unquoted `<identifier>=<value>` tokens. Quoted positionals
/// and URLs containing `=` fall through.
fn looksLikeKv(tok: []const u8) bool {
    if (tok.len == 0) return false;
    if (tok[0] == '\'' or tok[0] == '"') return false;
    const end = std.mem.findAny(u8, tok, "'\"") orelse tok.len;
    const eq = std.mem.findScalar(u8, tok[0..end], '=') orelse return false;
    if (eq == 0) return false;
    if (!std.ascii.isAlphabetic(tok[0]) and tok[0] != '_') return false;
    for (tok[1..eq]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// True when `input` opens a `'''` or `"""` block that hasn't been closed
/// yet. The REPL hinter/completer call this to silence arg ghost-text once
/// the user is typing inside a multi-line body.
pub fn hasUnclosedTripleQuote(input: []const u8) bool {
    var i: usize = 0;
    var open: ?u8 = null;
    while (i + 3 <= input.len) {
        const c0 = input[i];
        if ((c0 == '\'' or c0 == '"') and input[i + 1] == c0 and input[i + 2] == c0) {
            if (open) |q| {
                if (q == c0) open = null;
            } else {
                open = c0;
            }
            i += 3;
            continue;
        }
        i += 1;
    }
    return open != null;
}

/// End of the quoted run opening at `input[start]`, for the REPL's slash-arg
/// highlighting: recognizes this grammar's `'''…'''` triple delimiter
/// alongside plain quotes, mirroring `tokenize`'s quoting. Escapes are not
/// honored (`tokenize` rejects them); an unterminated run extends to the end.
pub fn quotedSpanEnd(input: []const u8, start: usize) usize {
    const ch = input[start];
    if (start + 2 < input.len and input[start + 1] == ch and input[start + 2] == ch) {
        const close = std.mem.findPos(u8, input, start + 3, input[start .. start + 3]) orelse
            return input.len;
        return close + 3;
    }
    const close = std.mem.findScalarPos(u8, input, start + 1, ch) orelse return input.len;
    return close + 1;
}

/// `body=true`: string is emitted as a `'''…'''` block (newlines OK).
/// `body=false`: single-line kv quoting (no newlines representable).
pub fn quotableInline(s: []const u8, body: bool) bool {
    const has_triple_single = std.mem.find(u8, s, "'''") != null;
    const has_triple_double = std.mem.find(u8, s, "\"\"\"") != null;
    if (body) return !(has_triple_single and has_triple_double);
    if (std.mem.findScalar(u8, s, '\n') != null) return false;
    const has_single = std.mem.findScalar(u8, s, '\'') != null;
    const has_double = std.mem.findScalar(u8, s, '"') != null;
    if (has_single and has_double) return !(has_triple_single and has_triple_double);
    return true;
}
