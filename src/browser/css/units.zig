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

//! Shared lexing and conversion for CSS/SVG dimension values: one suffix
//! table and one set of absolute-length factors. Consumers (svg/Length,
//! svg/Angle, webapi/CSS, StyleManager's font-size resolution) map the
//! result onto their own domain, rejecting units that don't apply.
//!
//! css/MediaQuery keeps its own tokenizing on purpose (MQ4 is fail-closed and
//! deliberately more restrictive than this lenient attribute-value lexer)
//! but shares the unit table.

const std = @import("std");

const text_measure = @import("../text_measure.zig");

/// A ch in em: the width layout gives a "0", so 10 digits fit in 10ch
pub const ch_factor = text_measure.char_width;

pub const Unit = enum {
    none, // bare number, no suffix
    percentage,
    em,
    rem,
    ex,
    rex,
    ch,
    rch,
    px,
    cm,
    mm,
    in,
    pt,
    pc,
    vh,
    vw,
    vmin,
    vmax,
    deg,
    rad,
    grad,
    turn,
};

pub const Parsed = struct {
    value: f64,
    unit: Unit,
};

const WHITESPACE = " \t\r\n\x0c";

// Longer suffixes first: "5grad" must not match the "rad" entry, nor "2rem"
// the "em" one.
const suffixes = [_]struct { []const u8, Unit }{
    // Before "in": "10vmin" ends in it too
    .{ "svmin", .vmin },
    .{ "lvmin", .vmin },
    .{ "dvmin", .vmin },
    .{ "svmax", .vmax },
    .{ "lvmax", .vmax },
    .{ "dvmax", .vmax },
    .{ "vmin", .vmin },
    .{ "vmax", .vmax },
    .{ "turn", .turn },
    .{ "grad", .grad },
    .{ "deg", .deg },
    .{ "rad", .rad },
    .{ "%", .percentage },
    .{ "rem", .rem },
    .{ "rex", .rex },
    .{ "rch", .rch },
    .{ "em", .em },
    .{ "ex", .ex },
    .{ "ch", .ch },
    .{ "px", .px },
    .{ "cm", .cm },
    .{ "mm", .mm },
    .{ "in", .in },
    .{ "pt", .pt },
    .{ "pc", .pc },
    // With no retractable browser chrome, the small, large and dynamic
    // viewports are all the default one. Block and inline (vb, vi) are its
    // height and width: text runs left to right, top to bottom.
    .{ "svh", .vh },
    .{ "lvh", .vh },
    .{ "dvh", .vh },
    .{ "svw", .vw },
    .{ "lvw", .vw },
    .{ "dvw", .vw },
    .{ "svb", .vh },
    .{ "lvb", .vh },
    .{ "dvb", .vh },
    .{ "svi", .vw },
    .{ "lvi", .vw },
    .{ "dvi", .vw },
    .{ "vh", .vh },
    .{ "vw", .vw },
    .{ "vb", .vh },
    .{ "vi", .vw },
};

/// The unit a suffix names (`px`, `rem`, `%`...), any case.
pub fn lookup(sfx: []const u8) ?Unit {
    for (suffixes) |entry| {
        if (std.ascii.eqlIgnoreCase(sfx, entry[0])) {
            return entry[1];
        }
    }
    return null;
}

pub fn parse(input: []const u8) error{SyntaxError}!Parsed {
    const value = std.mem.trim(u8, input, WHITESPACE);
    if (value.len == 0) {
        return error.SyntaxError;
    }

    for (suffixes) |entry| {
        const sfx, const unit = entry;
        if (value.len <= sfx.len) {
            continue;
        }
        if (!std.ascii.eqlIgnoreCase(value[value.len - sfx.len ..], sfx)) {
            continue;
        }
        const number = std.mem.trim(u8, value[0 .. value.len - sfx.len], WHITESPACE);
        return .{ .value = try parseNumber(number), .unit = unit };
    }
    return .{ .value = try parseNumber(value), .unit = .none };
}

fn parseNumber(value: []const u8) !f64 {
    const number = std.fmt.parseFloat(f64, value) catch return error.SyntaxError;
    if (!std.math.isFinite(number)) {
        return error.SyntaxError;
    }
    return number;
}

/// CSS pixels per unit for the absolute length units (CSS Values §6.2,
/// 96px per inch). Null for relative and angle units, which need context.
pub fn absoluteLengthFactor(unit: Unit) ?f64 {
    return switch (unit) {
        .none, .px => 1,
        .cm => 96.0 / 2.54,
        .mm => 96.0 / 25.4,
        .in => 96,
        .pt => 96.0 / 72.0,
        .pc => 16,
        else => null,
    };
}

pub fn suffix(unit: Unit) []const u8 {
    return switch (unit) {
        .none => "",
        .percentage => "%",
        else => @tagName(unit),
    };
}
