// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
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

const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const EventTarget = @import("../EventTarget.zig");
const MediaQuery = @import("../../css/MediaQuery.zig");
const MediaQueryListEvent = @import("../event/MediaQueryListEvent.zig");

const log = lp.log;

const MediaQueryList = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_frame: js.FrameHandle,
_media: []const u8,
// What listeners last observed; `change` fires when the viewport flips it.
_matches: bool,

// `handle` is the frame of the window that matchMedia() was called on. When
// it's gone, the list is allocated from the caller's `frame`.
pub fn init(query: []const u8, handle: js.FrameHandle, frame: *Frame) !*MediaQueryList {
    const target = handle.get();
    const owner = target orelse frame;
    const media = try owner.dupeString(query);
    const self = try owner._factory.eventTarget(MediaQueryList{
        ._proto = undefined,
        ._media = media,
        ._frame = handle,
        ._matches = if (target) |t| MediaQuery.matches(media, t.page.getViewport()) else false,
    });
    if (target) |t| {
        try t._media_query_lists.append(t.page_arena, self);
    }
    return self;
}

pub fn asEventTarget(self: *MediaQueryList) *EventTarget {
    return self._proto;
}

pub fn getMedia(self: *const MediaQueryList) []const u8 {
    return self._media;
}

/// Re-evaluates the stored query against the current viewport on every call
/// so the result stays in sync with viewport emulation. The viewport comes
/// from the page (overridable via Emulation.setDeviceMetricsOverride),
/// matching `Window.innerWidth` / `innerHeight`.
fn getMatches(self: *const MediaQueryList) bool {
    // A query of a document that is gone matches nothing.
    const frame = self._frame.get() orelse return false;
    return MediaQuery.matches(self._media, frame.page.getViewport());
}

pub fn viewportChanged(self: *MediaQueryList) void {
    const matches = self.getMatches();
    if (matches == self._matches) return;
    self._matches = matches;

    const frame = self._frame.get() orelse return;
    if (!frame.hasDirectListeners(self.asEventTarget(), "change")) return;
    self.dispatchChange(matches) catch |err| {
        log.debug(.browser, "matchMedia change", .{ .err = err, .media = self._media });
    };
}

fn dispatchChange(self: *MediaQueryList, matches: bool) !void {
    const frame = self._frame.get() orelse return;
    const event = try MediaQueryListEvent.initTrusted(comptime .wrap("change"), .{
        .matches = matches,
        .media = self._media,
    }, frame);
    try frame.dispatch(self.asEventTarget(), event.asEvent(), .{ .context = "MediaQueryList change" });
}

pub fn addListener(self: *MediaQueryList, cb_: ?js.Function, exec: *js.Execution) !void {
    const cb = cb_ orelse return;
    try self._proto.addEventListener("change", .{ .value = .{ .function = cb } }, null, exec);
}

pub fn removeListener(self: *MediaQueryList, cb_: ?js.Function, exec: *js.Execution) !void {
    const cb = cb_ orelse return;
    try self._proto.removeEventListener("change", .{ .value = .{ .function = cb } }, null, exec);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(MediaQueryList);

    pub const Meta = struct {
        pub const name = "MediaQueryList";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const media = bridge.accessor(MediaQueryList.getMedia, null, .{});
    pub const matches = bridge.accessor(MediaQueryList.getMatches, null, .{});
    pub const addListener = bridge.function(MediaQueryList.addListener, .{});
    pub const removeListener = bridge.function(MediaQueryList.removeListener, .{});
    pub const onchange = EventTarget.handlerAccessor(MediaQueryList, "change");
};
