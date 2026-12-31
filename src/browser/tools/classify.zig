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

//! The `classify` tool's end of `zenai.decisions.json`: the page presets a
//! caller can name instead of wording a question, and what an empty questions
//! object means. The question shapes themselves, and the answers coming back
//! as JSON, are zenai's.

const std = @import("std");
const lp = @import("../../lightpanda.zig");
const zenai = @import("zenai");
const decisions = @import("decisions.zig");

const json = zenai.decisions.json;

/// A preset can be named by key alone; an empty object asks every one of them.
/// `presets` adds every preset the questions do not already ask, so a caller
/// deciding whether a page is worth reading skips a second round trip for its
/// own questions.
fn prepareQuestions(
    arena: std.mem.Allocator,
    questions: std.json.Value,
    presets: bool,
) json.PrepareError!json.Prepared {
    const prepared: json.Prepared = json.prepareQuestions(arena, questions, .{
        .vocabulary = decisions.presetDescription,
        .category_instructions = "What kind of page is this?",
    }) catch |err| switch (err) {
        error.EmptyObject => .{ .questions = try decisions.allPresetQuestions(arena), .kind = .questions_object },
        else => return err,
    };
    if (!presets) return prepared;
    return json.addQuestions(arena, prepared, try decisions.allPresetQuestions(arena));
}

pub fn exec(arena: std.mem.Allocator, session: *lp.Session, registry: *NodeRegistry, arguments: ?std.json.Value) ToolError!ToolResult {
    const Params = struct {
        questions: std.json.Value,
        selector: ?[]const u8 = null,
        presets: bool = false,
    };
    const args = try parseArgs(Params, arena, arguments);
    const page = try requireFrame(session);

    const node = try resolveScope(session, registry, page, args.selector, null);
    const prepared = prepareQuestions(arena, args.questions, args.presets) catch |err| switch (err) {
        error.OutOfMemory => return ToolError.OutOfMemory,
        else => return .{ .text = try arena.print("classify: invalid questions: {s}", .{@errorName(err)}), .is_error = true },
    };

    var response = switch (try askPage(arena, session, registry, .{
        .tool = .classify,
        .questions = prepared.questions,
        .node = node,
    })) {
        .failed => |result| return result,
        .ok => |ok| ok,
    };
    defer response.deinit();

    const formatted = zenai.decisions.json.formatAnswers(arena, response.value, prepared) catch |err| return internalUnlessOom(err);

    return .{ .text = formatted };
}

const tools = @import("../tools.zig");
const ToolError = tools.ToolError;
const ToolResult = tools.ToolResult;
const parseArgs = tools.parseArgs;
const requireFrame = tools.requireFrame;
const resolveScope = tools.resolveScope;
const NodeRegistry = lp.NodeRegistry;
const askPage = decisions.askPage;
const internalUnlessOom = decisions.internalUnlessOom;
