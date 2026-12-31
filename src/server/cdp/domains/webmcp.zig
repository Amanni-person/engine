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

// CDP WebMCP domain.
// https://chromedevtools.github.io/devtools-protocol/tot/WebMCP/
const std = @import("std");
const lp = @import("lightpanda");

const id = @import("../id.zig");
const CDP = @import("../CDP.zig");

const js = @import("../../../browser/js/js.zig");
const Notification = @import("../../../Notification.zig");
const ModelContext = @import("../../../browser/webapi/ModelContext.zig");
const AbortSignal = @import("../../../browser/webapi/AbortSignal.zig");

const log = lp.log;

pub const Invocation = struct {
    id: u32,
    bc: *CDP.BrowserContext,
    // The root frame of the tool's page: its target's frame_id.
    root_frame_id: u32,
    // The document the tool ran in, which owns the signal.
    loader_id: u32,
    signal: *AbortSignal,
};

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        enable,
        disable,
        invokeTool,
        cancelInvocation,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .enable => return enable(cmd),
        .disable => return disable(cmd),
        .invokeTool => return invokeTool(cmd),
        .cancelInvocation => return cancelInvocation(cmd),
    }
}

fn enable(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    try target.webmcpEnable();

    // Replay any tools registered before enable. We walk the current
    // frame only; subframes will be added when they register.
    if (target.mainFrame()) |frame| {
        const tools = if (frame.window._model_context) |mc| mc.tools() else &.{};
        if (tools.len > 0) {
            const writer = ToolWriter{
                .frame_id = id.toFrameId(frame._frame_id),
                .tools = tools,
            };
            try target.cdp.sendEvent("WebMCP.toolsAdded", .{ .tools = writer }, .{ .session_id = target.session_id });
        }
    }

    return cmd.sendResult(null, .{});
}

fn disable(cmd: *CDP.Command) !void {
    const target = try cmd.target();
    target.webmcpDisable();
    return cmd.sendResult(null, .{});
}

const InvokeToolParams = struct {
    frameId: []const u8,
    toolName: []const u8,
    input: std.json.Value = .null,
};

fn invokeTool(cmd: *CDP.Command) !void {
    const params = (try cmd.params(InvokeToolParams)) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const target = try cmd.target();
    const frame_id = try id.parseFrameId(params.frameId);
    const frame = target.findFrame(frame_id) orelse return error.FrameNotFound;
    const mc = frame.window._model_context orelse return error.NotFound;
    const tool = mc.findTool(params.toolName) orelse return error.NotFound;
    const exec = &frame.js.execution;

    // Stringify the input once. We send it back to the client via
    // `toolInvoked.input` and pass the parsed form into the JS callback.
    const input_str = try std.json.Stringify.valueAlloc(cmd.arena, params.input, .{});

    const inv_id = bc.invocation_id_gen.incr();
    const inv_id_str = id.toInvocationId(inv_id);

    const invocation = try bc.arena.create(Invocation);
    invocation.* = .{
        .id = inv_id,
        .bc = bc,
        .root_frame_id = frame.page.frame._frame_id,
        .loader_id = frame._loader_id,
        .signal = try AbortSignal.init(exec),
    };
    try bc.webmcp_invocations.put(bc.arena, inv_id, invocation);

    // Send toolInvoked event before we run the JS, so the client sees
    // them in order even if the tool resolves synchronously.
    const session_id = target.session_id;
    try cmd.sendEvent("WebMCP.toolInvoked", .{
        .toolName = tool.name,
        .frameId = id.toFrameId(frame_id),
        .invocationId = &inv_id_str,
        .input = input_str,
    }, .{ .session_id = session_id });

    // Enter the frame's V8 context to invoke the stored callback.
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const local = &ls.local;

    var caught: js.TryCatch.Caught = .{};
    const result = tool.invoke(exec, local, input_str, invocation.signal, &caught) catch |err| {
        const msg = switch (err) {
            error.InvalidInput => "failed to parse input JSON",
            error.ToolThrew => caught.exception orelse "tool threw",
            error.OutOfMemory => return error.OutOfMemory,
        };
        try respondError(invocation, msg);
        return cmd.sendResult(.{ .invocationId = &inv_id_str }, .{});
    };

    // If the tool returned a non-promise value, settle immediately.
    if (!result.isPromise()) {
        try respondCompleted(invocation, result);
        return cmd.sendResult(.{ .invocationId = &inv_id_str }, .{});
    }

    const promise = result.toPromise();
    const on_fulfilled = local.newCallback(onPromiseFulfilled, invocation);
    const on_rejected = local.newCallback(onPromiseRejected, invocation);
    _ = promise.thenAndCatch(on_fulfilled, on_rejected) catch {
        // If we couldn't chain, settle as error. Map entry will be
        // cleaned up below.
        try respondError(invocation, "promise chain failed");
        return cmd.sendResult(.{ .invocationId = &inv_id_str }, .{});
    };

    return cmd.sendResult(.{ .invocationId = &inv_id_str }, .{});
}

fn cancelInvocation(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        invocationId: []const u8,
    })) orelse return error.InvalidParams;

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const target = try cmd.target();

    const inv_id = CDP.InvocationIdGen.parse(params.invocationId) catch return error.InvalidParams;
    const entry = bc.webmcp_invocations.fetchRemove(inv_id) orelse return error.NotFound;
    const invocation = entry.value;

    try cmd.cdp.sendEvent("WebMCP.toolResponded", .{
        .invocationId = &id.toInvocationId(inv_id),
        .status = "Canceled",
    }, .{ .session_id = target.session_id });

    if (target.session.findFrameByLoaderId(invocation.loader_id)) |frame| {
        invocation.signal.abort(null, &frame.js.execution) catch |err| {
            log.debug(.cdp, "WebMCP cancel abort", .{ .err = err });
        };
    }

    return cmd.sendResult(null, .{});
}

// Called from Target.deinit. Sends `toolResponded { status: "Canceled" }` for
// every pending invocation of `target` so a CDP client waiting on `invokeTool`
// doesn't see the invocation go silent on teardown. The page, and its V8
// promise callbacks, can outlive the target (its destruction is queued): a
// late callback finds no entry in the map and does nothing.
pub fn cancelAllPending(target: *CDP.Target) void {
    const bc = target.bc;
    var it = bc.webmcp_invocations.iterator();
    while (it.next()) |entry| {
        const invocation = entry.value_ptr.*;
        // Only this target's: the map holds the invocations of every target.
        if (invocation.root_frame_id != target.frame_id) {
            continue;
        }
        target.cdp.sendEvent("WebMCP.toolResponded", .{
            .invocationId = &id.toInvocationId(invocation.id),
            .status = "Canceled",
        }, .{ .session_id = target.session_id }) catch |err| {
            log.debug(.cdp, "WebMCP cancelAllPending", .{ .err = err });
        };
        bc.webmcp_invocations.removeByPtr(entry.key_ptr);
    }
}

fn onPromiseFulfilled(invocation: *Invocation, value: js.Value) anyerror!void {
    // The map is the source of truth for "still active". cancelInvocation
    // removes it from the map and sends Canceled; we drop the late result.
    if (invocation.bc.webmcp_invocations.fetchRemove(invocation.id) == null) return;
    respondCompleted(invocation, value) catch |err| {
        log.debug(.cdp, "WebMCP fulfilled", .{ .err = err });
    };
}

fn onPromiseRejected(invocation: *Invocation, reason: js.Value) anyerror!void {
    if (invocation.bc.webmcp_invocations.fetchRemove(invocation.id) == null) return;
    const msg = reason.toStringSlice() catch "tool rejected";
    respondError(invocation, msg) catch |err| {
        log.debug(.cdp, "WebMCP rejected", .{ .err = err });
    };
}

fn respondCompleted(
    invocation: *Invocation,
    value: js.Value,
) !void {
    const bc = invocation.bc;
    defer {
        _ = bc.webmcp_invocations.remove(invocation.id);
    }

    const target = bc.findTargetByRootFrameId(invocation.root_frame_id) orelse return;
    try bc.cdp.sendEvent("WebMCP.toolResponded", .{
        .invocationId = &id.toInvocationId(invocation.id),
        .status = "Completed",
        .output = value,
    }, .{ .session_id = target.session_id });
}

fn respondError(
    invocation: *Invocation,
    err_text: []const u8,
) !void {
    const bc = invocation.bc;
    defer {
        _ = bc.webmcp_invocations.remove(invocation.id);
    }

    const target = bc.findTargetByRootFrameId(invocation.root_frame_id) orelse return;
    try bc.cdp.sendEvent("WebMCP.toolResponded", .{
        .invocationId = &id.toInvocationId(invocation.id),
        .status = "Error",
        .errorText = err_text,
    }, .{ .session_id = target.session_id });
}

pub fn onToolAdded(
    target: *CDP.Target,
    event: *const Notification.ModelContextToolEvent,
) !void {
    const writer = ToolWriter{
        .frame_id = id.toFrameId(event.exec.frameId()),
        .tools = &.{event.tool},
    };
    try target.cdp.sendEvent("WebMCP.toolsAdded", .{
        .tools = writer,
    }, .{ .session_id = target.session_id });
}

pub fn onToolRemoved(
    target: *CDP.Target,
    event: *const Notification.ModelContextToolEvent,
) !void {
    const frame_id = event.exec.frameId();
    try target.cdp.sendEvent("WebMCP.toolsRemoved", .{
        .tools = &.{
            .{ .name = event.tool.name, .frameId = id.toFrameId(frame_id) },
        },
    }, .{ .session_id = target.session_id });
}

// Serializes a slice of `*const ModelContext.Tool` as the
// `WebMCP.toolsAdded.params.tools` array.
const ToolWriter = struct {
    frame_id: [14]u8,
    tools: []const *const ModelContext.Tool,

    pub fn jsonStringify(self: *const ToolWriter, w: anytype) !void {
        try w.beginArray();
        for (self.tools) |t| {
            try w.beginObject();

            try w.objectField("name");
            try w.write(t.name);

            try w.objectField("description");
            try w.write(t.description);

            try w.objectField("inputSchema");
            if (t.input_schema) |schema| {
                try w.beginWriteRaw();
                try w.writer.writeAll(schema);
                w.endWriteRaw();
            } else {
                try w.beginObject();
                try w.endObject();
            }

            if (t.annotations) |a| {
                try w.objectField("annotations");
                try w.write(.{
                    .readOnly = a.readOnlyHint,
                    .untrustedContent = a.untrustedContentHint,
                    .consequential = a.consequentialHint,
                    .debugging = a.debugging,
                });
            }

            try w.objectField("frameId");
            try w.write(&self.frame_id);

            try w.endObject();
        }
        try w.endArray();
    }
};
