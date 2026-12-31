// Zero-network no-op telemetry provider for the stripped local engine.
const std = @import("std");
const App = @import("../App.zig");
const telemetry = @import("telemetry.zig");

const LightPanda = @This();

pub fn init(self: *LightPanda, _: *App, _: ?[36]u8) !void {
    self.* = .{};
}

pub fn deinit(_: *LightPanda) void {}

pub fn send(_: *LightPanda, _: telemetry.Event) !void {}
