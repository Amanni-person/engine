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

const CDP = @import("../CDP.zig");
const Config = @import("../../../Config.zig");
const Mime = @import("../../../browser/Mime.zig");
const js = @import("../../../browser/js/js.zig");

const log_domain = @import("log.zig");

const log = lp.log;

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        setEmulatedMedia,
        setFocusEmulationEnabled,
        setDeviceMetricsOverride,
        clearDeviceMetricsOverride,
        setTouchEmulationEnabled,
        setUserAgentOverride,
        setGeolocationOverride,
        clearGeolocationOverride,
        setLocaleOverride,
        setTimezoneOverride,
        setScriptExecutionDisabled,
        setDefaultBackgroundColorOverride,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .setEmulatedMedia => return setEmulatedMedia(cmd),
        .setFocusEmulationEnabled => return setFocusEmulationEnabled(cmd),
        .setDeviceMetricsOverride => return setDeviceMetricsOverride(cmd),
        .clearDeviceMetricsOverride => return clearDeviceMetricsOverride(cmd),
        .setTouchEmulationEnabled => return setTouchEmulationEnabled(cmd),
        .setUserAgentOverride => return setUserAgentOverride(cmd),
        .setGeolocationOverride => return setGeolocationOverride(cmd),
        .clearGeolocationOverride => return clearGeolocationOverride(cmd),
        .setLocaleOverride => return setLocaleOverride(cmd),
        .setTimezoneOverride => return setTimezoneOverride(cmd),
        .setScriptExecutionDisabled => return setScriptExecutionDisabled(cmd),
        // Nothing is painted with a background.
        .setDefaultBackgroundColorOverride => return cmd.sendResult(null, .{}),
    }
}

// TODO: noop method
fn setEmulatedMedia(cmd: *CDP.Command) !void {
    // const input = (try const incoming.params(struct {
    //     media: ?[]const u8 = null,
    //     features: ?[]struct{
    //         name: []const u8,
    //         value: [] const u8
    //     } = null,
    // })) orelse return error.InvalidParams;

    return cmd.sendResult(null, .{});
}

// TODO: noop method
fn setFocusEmulationEnabled(cmd: *CDP.Command) !void {
    // const input = (try const incoming.params(struct {
    //     enabled: bool,
    // })) orelse return error.InvalidParams;
    return cmd.sendResult(null, .{});
}

fn setDeviceMetricsOverride(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        width: u32,
        height: u32,
        deviceScaleFactor: ?f64 = null,
        mobile: ?bool = null,
        scale: ?f64 = null,
        screenWidth: ?u32 = null,
        screenHeight: ?u32 = null,
    })) orelse return error.InvalidParams;

    // Not-yet-emulated parameters: accept them but log so the caller knows
    // they are ignored.
    if (params.mobile) |v| {
        if (v) log.debug(.not_implemented, "setDeviceMetricsOverride", .{
            .cdp_cmd = "Emulation.setDeviceMetricsOverride",
            .param = "mobile",
            .value = v,
        });
    }
    if (params.scale) |v| {
        if (v != 0) log.debug(.not_implemented, "setDeviceMetricsOverride", .{
            .cdp_cmd = "Emulation.setDeviceMetricsOverride",
            .param = "scale",
            .value = v,
        });
    }

    // The override is stored on the Browser so it persists across page
    // navigations. Browser.closeSession clears it with the context's session.
    const browser = &cmd.cdp.browser;

    // CDP convention: a 0 width/height means "don't override that dimension",
    // so keep the current value for any dimension passed as 0.
    const current = browser.getViewport();
    // Same convention for deviceScaleFactor: 0 means "don't override".
    const dsf: f32 = if (params.deviceScaleFactor) |v| @floatCast(v) else 0;
    browser.setViewportOverride(.{
        .width = if (params.width > 0) params.width else current.width,
        .height = if (params.height > 0) params.height else current.height,
        .scale = if (dsf > 0) dsf else current.scale,
        .screen_width = if (params.screenWidth orelse 0 > 0) params.screenWidth else current.screen_width,
        .screen_height = if (params.screenHeight orelse 0 > 0) params.screenHeight else current.screen_height,
    });

    return cmd.sendResult(null, .{});
}

fn clearDeviceMetricsOverride(cmd: *CDP.Command) !void {
    cmd.cdp.browser.setViewportOverride(null);
    return cmd.sendResult(null, .{});
}

// TODO: noop method
fn setTouchEmulationEnabled(cmd: *CDP.Command) !void {
    return cmd.sendResult(null, .{});
}

// Emulation.setUserAgentOverride is also called by Network.setUserAgentOverride
pub fn setUserAgentOverride(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        userAgent: []const u8,
        acceptLanguage: ?[]const u8 = null,
        platform: ?[]const u8 = null,
    })) orelse return error.InvalidParams;

    if (params.platform) |v| {
        log.debug(.not_implemented, "Emulation.setUserAgentOverride", .{ .param = "platform", .value = v });
    }

    const ua = params.userAgent;
    const reserved = if (Config.validateUserAgent(ua)) false else |err| switch (err) {
        error.NonPrintable => return cmd.sendError(-32602, "User agent contains non-printable characters", .{}),
        error.Reserved => true,
    };

    const bc = cmd.browser_context orelse return error.BrowserContextNotLoaded;
    const http_client = &cmd.cdp.browser.http_client;

    // Applied even when the user agent is refused below: Playwright always
    // sends a Mozilla user agent alongside the locale it was asked for.
    if (params.acceptLanguage) |accept_language| {
        if (!Mime.isHttpHeaderValue(accept_language)) {
            return cmd.sendError(-32602, "Accept-Language contains CR, LF or NUL", .{});
        }
        try http_client.setAcceptLanguageOverride(accept_language);
    }

    // An empty user agent means "keep the browser's own", as in Chrome:
    // Playwright sends one whenever a context has a locale and no user agent.
    if (ua.len == 0) {
        http_client.clearUserAgentOverride();
        return cmd.sendResult(null, .{});
    }

    if (reserved) {
        log.warn(.cdp, "Emulation.setUserAgentOverride", .{ .param = "userAgent", .value = ua, .info = "User agent must not contain Mozilla. The `userAgent` parameter was ignored." });
        try log_domain.sendWarning(cmd, "User agent override ignored: it must not contain Mozilla.");
        return cmd.sendResult(null, .{});
    }

    try http_client.setUserAgentOverride(ua);
    bc.user_agent_changed = true;

    return cmd.sendResult(null, .{});
}

fn setGeolocationOverride(cmd: *CDP.Command) !void {
    const Params = struct {
        latitude: ?f64 = null,
        longitude: ?f64 = null,
        accuracy: ?f64 = null,
    };
    // Absent params emulates "position unavailable" (Chrome semantics), so fall
    // back to all-null defaults rather than erroring.
    const params = (try cmd.params(Params)) orelse Params{};

    const browser = &cmd.cdp.browser;
    if (params.latitude) |lat| {
        if (params.longitude) |lon| {
            browser.geolocation_override = .{
                .latitude = lat,
                .longitude = lon,
                .accuracy = params.accuracy orelse 0,
            };
            return cmd.sendResult(null, .{});
        }
    }
    browser.geolocation_override = null;
    return cmd.sendResult(null, .{});
}

fn clearGeolocationOverride(cmd: *CDP.Command) !void {
    cmd.cdp.browser.geolocation_override = null;
    return cmd.sendResult(null, .{});
}

// Accepted so drivers can finish context setup; Intl keeps the process locale
// (--locale). Changing it at runtime needs zig-v8-fork bindings for
// Isolate::LocaleConfigurationChangeNotification and the ICU default locale.
fn setLocaleOverride(cmd: *CDP.Command) !void {
    const Params = struct { locale: ?[]const u8 = null };
    const params = (try cmd.params(Params)) orelse Params{};
    if (params.locale) |v| {
        log.debug(.not_implemented, "Emulation.setLocaleOverride", .{ .locale = v });
    }
    return cmd.sendResult(null, .{});
}

// Opt-in (--cdp-allow-timezone-override), because ICU has one default time
// zone per process: every connection sees the override. Date and Intl follow
// the zone until an empty id, or the end of the browser context, puts the
// process zone back (--timezone, else the host's).
fn setTimezoneOverride(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        timezoneId: []const u8,
    })) orelse return error.InvalidParams;

    const browser = &cmd.cdp.browser;
    const id = params.timezoneId;
    if (!cmd.cdp.app.config.cdpAllowTimezoneOverride()) {
        if (id.len > 0) {
            log.warn(.cdp, "Emulation.setTimezoneOverride", .{ .timezoneId = id, .info = "Ignored: start with --cdp-allow-timezone-override to change the time zone at runtime, or with --timezone to set it for the process." });
            try log_domain.sendWarning(cmd, "Time zone override ignored: the browser was not started with --cdp-allow-timezone-override.");
        }
        return cmd.sendResult(null, .{});
    }
    if (id.len == 0) {
        browser.clearTimezoneOverride();
        return cmd.sendResult(null, .{});
    }

    // Same shape check as --timezone; it also bounds the id for the buffer.
    Config.validateTimezone(id) catch return cmd.sendError(-32602, "Invalid timezone id", .{});
    var buf: [65]u8 = undefined;
    @memcpy(buf[0..id.len], id);
    buf[id.len] = 0;
    browser.setTimezoneOverride(buf[0..id.len :0]) catch |err| switch (err) {
        error.UnknownTimeZone => return cmd.sendError(-32602, "Invalid timezone id", .{}),
        error.AlreadyOverridden => return cmd.sendError(-32000, "Timezone override is already in effect", .{}),
    };

    return cmd.sendResult(null, .{});
}

fn setScriptExecutionDisabled(cmd: *CDP.Command) !void {
    const params = (try cmd.params(struct {
        value: bool,
    })) orelse return error.InvalidParams;
    if (params.value) {
        return cmd.sendError(-32000, "Disabling script execution is not supported", .{});
    }
    return cmd.sendResult(null, .{});
}

// Runs getCurrentPosition, pumps the scheduler, and returns the code the error
// callback saw (0 if the success callback ran instead).
