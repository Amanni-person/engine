// Copyright (C) 2023-2024  Lightpanda (Selecy SAS)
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

const id = @import("../id.zig");
const CDP = @import("../CDP.zig");
const SafeString = @import("../SafeString.zig");
const Notification = @import("../../../Notification.zig");
const Transfer = @import("../../../network/HttpClient.zig").Transfer;
const net_error = @import("../../net_error.zig");

const Allocator = std.mem.Allocator;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        enable,
        disable,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .enable => return enable(cmd),
        .disable => return disable(cmd),
    }
}

// The Log domain is per session, as in Chrome: entries go to the sessions
// that enabled it. Without a page target there is nothing to report.
fn enable(cmd: *CDP.Command) !void {
    if (cmd.attachedSession()) |attached| {
        try attached.target.logEnable(attached);
    }
    return cmd.sendResult(null, .{});
}

fn disable(cmd: *CDP.Command) !void {
    if (cmd.attachedSession()) |attached| {
        attached.target.logDisable(attached);
    }
    return cmd.sendResult(null, .{});
}

const Entry = struct {
    source: []const u8 = "network",
    level: []const u8 = "error",
    // The status text comes from the wire.
    text: SafeString,
    // Runtime.Timestamp: milliseconds since the epoch.
    timestamp: u64,
    url: []const u8,
    networkRequestId: []const u8,
};

fn send(target: *CDP.Target, session_id: []const u8, transfer: *const Transfer, text: []const u8, url: []const u8) !void {
    return target.cdp.sendEvent("Log.entryAdded", .{ .entry = Entry{
        .text = .wrap(text),
        .timestamp = lp.datetime.milliTimestamp(.real),
        .url = url,
        .networkRequestId = &id.toRequestId(transfer),
    } }, .{ .session_id = session_id });
}

pub fn sendWarning(cmd: *CDP.Command, text: []const u8) !void {
    const attached = cmd.attachedSession() orelse return;
    if (!attached.domains.contains(.log)) {
        return;
    }
    return cmd.sendEvent("Log.entryAdded", .{ .entry = .{
        .source = "other",
        .level = "warning",
        .text = text,
        .timestamp = lp.datetime.milliTimestamp(.real),
    } }, .{ .session_id = attached.id });
}

// A response with an error status, reported when it arrives, as Chrome's
// FrameConsole::ReportResourceResponseReceived does. That includes a
// document's: the error page the server sent is what the frame shows.
// The status text is the server's, empty when it sent none (HTTP/2).
pub fn httpResponseHeaderDone(arena: Allocator, target: *CDP.Target, session_id: []const u8, msg: *const Notification.ResponseHeaderDone) !void {
    const transfer = msg.transfer;
    if (transfer.req.internal) {
        return;
    }
    const status = transfer.responseStatus() orelse return;
    if (status < 400) {
        return;
    }
    const text = try std.fmt.allocPrint(
        arena,
        "Failed to load resource: the server responded with a status of {d} ({s})",
        .{ status, transfer.statusText() orelse "" },
    );
    const url = if (transfer.res.header) |header| std.mem.span(header.url) else transfer.req.url;
    return send(target, session_id, transfer, text, url);
}

// A request that failed, as Chrome's FrameConsole::DidFailLoading reports it.
pub fn httpRequestFail(arena: Allocator, target: *CDP.Target, session_id: []const u8, msg: *const Notification.RequestFail) !void {
    const transfer = msg.transfer;
    if (transfer.req.internal) {
        return;
    }
    // A navigation that fails shows an error page; Chrome logs nothing for it.
    if (transfer.req.resource_type == .document) {
        return;
    }
    // A completion callback that fails once the response was delivered is
    // not a load failure.
    if (transfer._outcome_delivered) {
        return;
    }
    if (isCancellation(msg.err)) {
        return;
    }
    const text = try std.fmt.allocPrint(arena, "Failed to load resource: {s}", .{net_error.netError(msg.err)});
    return send(target, session_id, transfer, text, transfer.req.url);
}

// Chrome logs nothing for net::ERR_ABORTED: a request stopped by the page,
// its consumer or the teardown of its frame. error.Abort is a consumer
// turning the response down (a script loader refusing an error status,
// already reported with its status).
fn isCancellation(err: anyerror) bool {
    return switch (err) {
        error.TransferCanceled,
        error.Abort,
        error.AbortedByCallback,
        error.AbortAuthChallenge,
        error.SyncWaitInterrupted,
        error.Shutdown,
        error.ClientDisconnect,
        error.ClientDisconnected,
        error.WaitDeadlineExceeded,
        => true,
        else => false,
    };
}

// The requestId Network.requestWillBeSent gave the request for `url`.
// Checks the one entry for `url` among `entries`: the sub-resources load in
// parallel, so the entries can come in any order.
