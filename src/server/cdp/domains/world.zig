// Native flat CDP domain for WebWorldModel.
//
// Zero sessionId multiplexing, zero JS extraction injection, zero modes.
// Commands address live pages directly by target id (or default to the first
// live target). Every DOM node carries a stable u32 handle owned by
// Target.node_registry so actions hit the exact live DOM node and emit
// incremental World.delta events.

const std = @import("std");
const lp = @import("lightpanda");

const CDP = @import("../CDP.zig");
const id_gen = @import("../id.zig");
const NodeRegistry = @import("../../../NodeRegistry.zig");

const DOMNode = @import("../../../browser/webapi/Node.zig");
const Element = @import("../../../browser/webapi/Element.zig");
const Anchor = @import("../../../browser/webapi/element/html/Anchor.zig");
const Image = @import("../../../browser/webapi/element/html/Image.zig");
const TreeWalker = @import("../../../browser/webapi/TreeWalker.zig");
const Frame = @import("../../../browser/Frame.zig");
const URL = @import("../../../browser/URL.zig");
const color = @import("../../../browser/color.zig");
const HttpClient = @import("../../../network/HttpClient.zig");
const truncateUtf8 = @import("../../../string.zig").truncateUtf8;

const Allocator = std.mem.Allocator;

const default_vw: f64 = 1024.0;
const default_vh: f64 = 768.0;
const default_max_nodes: u32 = 192;
const default_wait_ms: u32 = 2200;
const default_max_media_bytes: usize = 1536 * 1024;

// Block SSRF targets (loopback, RFC1918, link-local, metadata, non-HTTP schemes).
fn isSafeRemoteUrl(raw_url: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, raw_url, "https://"))
        raw_url[8..]
    else if (std.mem.startsWith(u8, raw_url, "http://"))
        raw_url[7..]
    else
        return false;
    const host_port_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..host_port_end];
    if (authority.len == 0) return false;
    const host_start = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| at + 1 else 0;
    const hp = authority[host_start..];
    if (hp.len == 0) return false;

    // IPv6 literal in brackets
    if (hp[0] == '[') {
        const close = std.mem.indexOfScalar(u8, hp, ']') orelse return false;
        const v6 = hp[1..close];
        if (std.mem.eql(u8, v6, "::1") or std.mem.eql(u8, v6, "::") or
            std.mem.startsWith(u8, v6, "fe80:") or std.mem.startsWith(u8, v6, "FE80:") or
            std.mem.startsWith(u8, v6, "fc") or std.mem.startsWith(u8, v6, "fd") or
            std.mem.startsWith(u8, v6, "FC") or std.mem.startsWith(u8, v6, "FD") or
            containsIgnoreCase(v6, "127.") or containsIgnoreCase(v6, "169.254."))
        {
            return false;
        }
        return true;
    }

    const host_end = std.mem.indexOfScalar(u8, hp, ':') orelse hp.len;
    const host = hp[0..host_end];
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(host, "localhost") or
        std.ascii.endsWithIgnoreCase(host, ".localhost") or
        std.ascii.endsWithIgnoreCase(host, ".local") or
        std.ascii.endsWithIgnoreCase(host, ".internal"))
    {
        return false;
    }
    // Check IPv4 dotted quad for private/loopback/link-local ranges.
    var octets: [4]u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    var all_num = true;
    while (it.next()) |part| {
        if (count >= 4 or part.len == 0) {
            all_num = false;
            break;
        }
        octets[count] = std.fmt.parseInt(u8, part, 10) catch {
            all_num = false;
            break;
        };
        count += 1;
    }
    if (all_num and count == 4) {
        const a = octets[0];
        const b = octets[1];
        if (a == 0 or a == 10 or a == 127) return false;
        if (a == 169 and b == 254) return false;
        if (a == 172 and b >= 16 and b <= 31) return false;
        if (a == 192 and b == 168) return false;
        if (a == 100 and b >= 64 and b <= 127) return false;
    }
    return true;
}

// Per-target snapshot signature map for native World.delta diffing.
// Keyed by root frame_id so no session concept is needed anywhere.
const TargetHashes = std.AutoHashMapUnmanaged(NodeRegistry.Id, u64);
var snapshot_mutex: std.Io.Mutex = .init;
var snapshot_state: std.AutoHashMapUnmanaged(u32, TargetHashes) = .empty;

pub const NodeRecord = struct {
    handle: NodeRegistry.Id,
    tag: []const u8,
    text: []const u8,
    inter: bool,
    href: ?[]const u8 = null,
    src: ?[]const u8 = null,
    alt: ?[]const u8 = null,
    input_val: ?[]const u8 = null,
    depth: u16 = 0,
    media_w: u32 = 0,
    media_h: u32 = 0,
    box: [4]f64 = .{ 0.0, 0.0, 0.0, 0.0 },
    hasBox: bool = false,
    fg_lum: f64 = 0.08,
    bg_lum: f64 = 0.98,
    font_px: f64 = 14.0,
    is_bold: f64 = 0.0,
    is_mono: f64 = 0.0,
    sig: u64 = 0,
};

pub fn processMessage(cmd: *CDP.Command) !void {
    const action = std.meta.stringToEnum(enum {
        version,
        nav,
        targets,
        close,
        snapshot,
        act,
        media,
    }, cmd.input.action) orelse return error.UnknownMethod;

    switch (action) {
        .version => return version(cmd),
        .nav => return nav(cmd),
        .targets => return listTargets(cmd),
        .close => return closeTarget(cmd),
        .snapshot => return snapshot(cmd),
        .act => return act(cmd),
        .media => return media(cmd),
    }
}

fn version(cmd: *CDP.Command) !void {
    return cmd.sendResult(.{
        .engine = "world-engine",
        .version = lp.build_config.version,
    }, .{});
}

fn ensureContext(cmd: *CDP.Command) !*CDP.BrowserContext {
    return cmd.browser_context orelse cmd.createBrowserContext() catch |err| switch (err) {
        error.AlreadyExists => &(cmd.cdp.browser_context.?),
        else => return err,
    };
}

fn resolveTarget(bc: *CDP.BrowserContext, target_id: ?[]const u8) !*CDP.Target {
    if (target_id) |tid| {
        if (tid.len > 0) {
            return bc.findTarget(tid) orelse error.UnknownTargetId;
        }
    }
    if (bc.targets.items.len > 0) return bc.targets.items[0];
    return error.TargetNotLoaded;
}

fn targetIdString(arena: Allocator, target: *CDP.Target) ![]const u8 {
    if (target.target_id) |*tid| {
        return try arena.dupe(u8, tid);
    }
    if (target.frame_id) |fid| {
        const buf = id_gen.toFrameId(fid);
        return try arena.dupe(u8, &buf);
    }
    return "";
}

fn nav(cmd: *CDP.Command) !void {
    const Params = struct {
        target: ?[]const u8 = null,
        url: [:0]const u8,
        waitMs: ?u32 = null,
    };
    const params = (try cmd.params(Params)) orelse return error.InvalidParams;
    if (!isSafeRemoteUrl(params.url)) return error.InvalidParams;
    const bc = try ensureContext(cmd);

    const target: *CDP.Target = blk: {
        if (params.target) |tid| {
            if (tid.len > 0 and !std.mem.eql(u8, tid, "new")) {
                if (bc.findTarget(tid)) |existing| break :blk existing;
            }
        }
        if (bc.targets.items.len >= CDP.Target.max_targets) {
            return error.TooManyTargets;
        }
        const page = try bc.session.createPage();
        const created = bc.findTargetByRootFrameId(page.frame_id) orelse return error.TargetNotLoaded;
        created.target_id = id_gen.toFrameId(page.frame_id);
        break :blk created;
    };

    const frame = target.mainFrame() orelse return error.FrameNotLoaded;
    const encoded_url = try URL.resolveNavigation(cmd.arena, params.url, .{});
    try frame.navigate(encoded_url, .{ .reason = .address_bar, .kind = .{ .push = null } });

    const wait_ms = params.waitMs orelse default_wait_ms;
    var runner = target.session.runner(.{});
    _ = runner.waitForFrameResult(frame._frame_id, wait_ms, .{ .until = .load }) catch {};

    const cur_frame = target.mainFrame() orelse frame;
    const scroll_h = docScrollHeight(cur_frame, default_vh);
    const tid = try targetIdString(cmd.arena, target);
    return cmd.sendResult(.{
        .target = tid,
        .url = cur_frame.url,
        .title = target.getTitle() orelse "",
        .status = cur_frame._http_status,
        .scrollH = scroll_h,
    }, .{});
}

fn listTargets(cmd: *CDP.Command) !void {
    const bc = cmd.browser_context orelse {
        return cmd.sendResult(.{ .targets = &[_]struct {}{} }, .{});
    };
    const Item = struct { target: []const u8, url: []const u8, title: []const u8 };
    var out: std.ArrayList(Item) = .empty;
    for (bc.targets.items) |t| {
        const tid = try targetIdString(cmd.arena, t);
        try out.append(cmd.arena, .{
            .target = tid,
            .url = t.getURL() orelse "",
            .title = t.getTitle() orelse "",
        });
    }
    return cmd.sendResult(.{ .targets = out.items }, .{});
}

fn closeTarget(cmd: *CDP.Command) !void {
    const Params = struct { target: []const u8 };
    const params = (try cmd.params(Params)) orelse return error.InvalidParams;
    const bc = cmd.browser_context orelse return error.TargetNotLoaded;
    const target = bc.findTarget(params.target) orelse return error.UnknownTargetId;
    if (target.frame_id) |fid| {
        clearSnapshotState(cmd.cdp.allocator, fid);
    }
    try bc.closeTarget(target);
    return cmd.sendResult(.{ .ok = true }, .{});
}

fn snapshot(cmd: *CDP.Command) !void {
    const Params = struct {
        target: ?[]const u8 = null,
        maxNodes: ?u32 = null,
        vw: ?f64 = null,
        vh: ?f64 = null,
    };
    const params = (try cmd.params(Params)) orelse Params{};
    const bc = cmd.browser_context orelse return error.TargetNotLoaded;
    const target = try resolveTarget(bc, params.target);
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    const max_nodes = params.maxNodes orelse default_max_nodes;
    const vw = params.vw orelse default_vw;
    const vh = params.vh orelse default_vh;

    const extracted = try extractNodes(cmd.arena, target, frame, max_nodes, vw, vh);
    if (frame._frame_id != 0) {
        try storeSnapshotHashes(cmd.cdp.allocator, frame._frame_id, extracted.nodes);
    }
    const tid = try targetIdString(cmd.arena, target);
    const title = target.getTitle() orelse "";
    const scroll_h = docScrollHeight(frame, vh);

    return cmd.sendResult(.{
        .target = tid,
        .url = frame.url,
        .title = title,
        .summary = extracted.summary,
        .scrollH = scroll_h,
        .nodes = extracted.nodes,
    }, .{});
}

fn act(cmd: *CDP.Command) !void {
    const Params = struct {
        target: ?[]const u8 = null,
        handle: ?NodeRegistry.Id = null,
        kind: enum { click, fill, press, scroll },
        value: ?[]const u8 = null,
        x: ?i32 = null,
        y: ?i32 = null,
        maxNodes: ?u32 = null,
        vw: ?f64 = null,
        vh: ?f64 = null,
    };
    const params = (try cmd.params(Params)) orelse return error.InvalidParams;
    const bc = cmd.browser_context orelse return error.TargetNotLoaded;
    const target = try resolveTarget(bc, params.target);
    const frame = target.mainFrame() orelse return error.FrameNotLoaded;

    switch (params.kind) {
        .click => {
            const h = params.handle orelse return error.InvalidParams;
            const entry = target.node_registry.lookup_by_id.get(h) orelse return error.InvalidNodeId;
            try lp.actions.click(entry.dom, frame);
        },
        .fill => {
            const h = params.handle orelse return error.InvalidParams;
            const val = params.value orelse return error.InvalidParams;
            const entry = target.node_registry.lookup_by_id.get(h) orelse return error.InvalidNodeId;
            try lp.actions.fill(entry.dom, val, frame);
        },
        .press => {
            const val = params.value orelse return error.InvalidParams;
            const dom_opt: ?*DOMNode = if (params.handle) |h|
                if (target.node_registry.lookup_by_id.get(h)) |entry| entry.dom else null
            else
                null;
            try lp.actions.press(dom_opt, val, frame);
        },
        .scroll => {
            const dom_opt: ?*DOMNode = if (params.handle) |h|
                if (target.node_registry.lookup_by_id.get(h)) |entry| entry.dom else null
            else
                null;
            _ = try lp.actions.scroll(dom_opt, params.x, params.y, frame);
        },
    }

    // Settle microtasks / JS mutations / navigations briefly.
    const settle_frame = target.mainFrame() orelse frame;
    var runner = target.session.runner(.{});
    _ = runner.waitForFrameResult(settle_frame._frame_id, 600, .{ .until = .load }) catch {};

    const cur_frame = target.mainFrame() orelse settle_frame;
    const max_nodes = params.maxNodes orelse default_max_nodes;
    const vw = params.vw orelse default_vw;
    const vh = params.vh orelse default_vh;
    const extracted = try extractNodes(cmd.arena, target, cur_frame, max_nodes, vw, vh);
    const delta = try computeAndStoreDelta(cmd.cdp.allocator, cmd.arena, cur_frame._frame_id, extracted.nodes);

    const tid = try targetIdString(cmd.arena, target);
    const title = target.getTitle() orelse "";
    const scroll_h = docScrollHeight(cur_frame, vh);

    // Push flat World.delta event without any sessionId.
    cmd.sendEvent("World.delta", .{
        .target = tid,
        .url = cur_frame.url,
        .title = title,
        .scrollH = scroll_h,
        .added = delta.added,
        .updated = delta.updated,
        .removed = delta.removed,
    }, .{}) catch {};

    return cmd.sendResult(.{
        .ok = true,
        .target = tid,
        .url = cur_frame.url,
        .title = title,
        .scrollH = scroll_h,
        .summary = extracted.summary,
        .nodes = extracted.nodes,
        .delta = delta,
    }, .{});
}

fn media(cmd: *CDP.Command) !void {
    const Params = struct {
        url: [:0]const u8,
        maxBytes: ?u32 = null,
    };
    const params = (try cmd.params(Params)) orelse return error.InvalidParams;
    if (!isSafeRemoteUrl(params.url)) return error.InvalidParams;
    const max_bytes: usize = if (params.maxBytes) |m| @intCast(m) else default_max_media_bytes;

    const transfer = try cmd.cdp.browser.http_client.newRequest(.{
        .method = .GET,
        .url = params.url,
        .origin = null,
        .credentials_mode = .omit,
        .request_mode = .no_cors,
        .resource_type = .image,
        .shutdown_callback = HttpClient.noopShutdown,
    }, null);
    var resp = try transfer.submitSync(.{});
    defer resp.deinit();

    const raw = resp.body.items();
    if (resp.status >= 400 or raw.len == 0 or raw.len > max_bytes) {
        return cmd.sendResult(.{
            .url = params.url,
            .status = resp.status,
            .mime = resp.content_type orelse "",
            .b64 = "",
        }, .{});
    }

    const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
    const enc_buf = try cmd.arena.alloc(u8, enc_len);
    _ = std.base64.standard.Encoder.encode(enc_buf, raw);

    return cmd.sendResult(.{
        .url = params.url,
        .status = resp.status,
        .mime = resp.content_type orelse "application/octet-stream",
        .b64 = enc_buf,
    }, .{});
}

// === Native DOM extraction & delta diffing ===

const ExtractResult = struct {
    nodes: []NodeRecord,
    summary: []const u8,
};

const DeltaResult = struct {
    added: []NodeRecord,
    updated: []NodeRecord,
    removed: []NodeRegistry.Id,
};

fn docScrollHeight(frame: *Frame, vh: f64) i64 {
    if (frame.document.getDocumentElement()) |de| {
        const sh = de.getScrollHeight(frame);
        if (sh > vh) return @intFromFloat(sh);
    }
    return @intFromFloat(vh);
}

fn shouldSkipTag(tag: []const u8) bool {
    const skip = [_][]const u8{ "script", "style", "noscript", "svg", "meta", "link", "head", "template" };
    for (skip) |s| {
        if (std.ascii.eqlIgnoreCase(tag, s)) return true;
    }
    return false;
}

fn normalizeTag(tag: []const u8, is_inter: bool) []const u8 {
    if (std.ascii.eqlIgnoreCase(tag, "img")) return "img";
    if (std.ascii.eqlIgnoreCase(tag, "h1")) return "h1";
    if (std.ascii.eqlIgnoreCase(tag, "h2")) return "h2";
    if (std.ascii.eqlIgnoreCase(tag, "h3") or std.ascii.eqlIgnoreCase(tag, "h4")) return "h3";
    if (std.ascii.eqlIgnoreCase(tag, "button")) return "button";
    if (std.ascii.eqlIgnoreCase(tag, "input") or std.ascii.eqlIgnoreCase(tag, "textarea") or std.ascii.eqlIgnoreCase(tag, "select")) return "input";
    if (std.ascii.eqlIgnoreCase(tag, "a")) return "a";
    if (std.ascii.eqlIgnoreCase(tag, "p")) return "p";
    if (std.ascii.eqlIgnoreCase(tag, "li")) return "li";
    if (std.ascii.eqlIgnoreCase(tag, "td") or std.ascii.eqlIgnoreCase(tag, "th")) return "td";
    if (is_inter) return "button";
    return "other";
}

fn cleanWhitespace(arena: Allocator, input: []const u8, max_bytes: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var prev_space = true;
    for (input) |c| {
        const is_ws = c == ' ' or c == '\n' or c == '\r' or c == '\t';
        if (is_ws) {
            if (!prev_space and out.items.len < max_bytes) {
                try out.append(arena, ' ');
                prev_space = true;
            }
        } else {
            if (out.items.len >= max_bytes) break;
            try out.append(arena, c);
            prev_space = false;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    const valid = if (std.unicode.utf8ValidateSlice(out.items)) out.items else "";
    return truncateUtf8(valid, max_bytes);
}

fn rgbaLum(c: color.RGBA) f64 {
    return (0.2126 * @as(f64, @floatFromInt(c.r)) +
        0.7152 * @as(f64, @floatFromInt(c.g)) +
        0.0722 * @as(f64, @floatFromInt(c.b))) / 255.0;
}

const StyleHint = struct { fg: f64, bg: f64, font_px: f64, bold: f64, mono: f64 };

fn readStyleHint(el: *Element, frame: *Frame) StyleHint {
    var res: StyleHint = .{ .fg = 0.08, .bg = 0.98, .font_px = 14.0, .bold = 0.0, .mono = 0.0 };
    const cs = frame.window.getComputedStyle(el, null, frame) catch return res;
    const decl = cs.asCSSStyleDeclaration();
    const fg_str = decl.getPropertyValue("color", frame);
    if (fg_str.len > 0) {
        if (color.RGBA.parse(fg_str)) |rgba| {
            if (rgba.a > 0) res.fg = rgbaLum(rgba);
        } else |_| {}
    }
    const bg_str = decl.getPropertyValue("background-color", frame);
    if (bg_str.len > 0) {
        if (color.RGBA.parse(bg_str)) |rgba| {
            if (rgba.a > 12) res.bg = rgbaLum(rgba);
        } else |_| {}
    }
    const fs_str = decl.getPropertyValue("font-size", frame);
    if (fs_str.len > 2 and std.mem.endsWith(u8, fs_str, "px")) {
        if (std.fmt.parseFloat(f64, fs_str[0 .. fs_str.len - 2])) |px| {
            res.font_px = std.math.clamp(px, 8.0, 48.0);
        } else |_| {}
    }
    const fw_str = decl.getPropertyValue("font-weight", frame);
    if (std.mem.eql(u8, fw_str, "bold") or std.mem.eql(u8, fw_str, "bolder")) {
        res.bold = 1.0;
    } else if (fw_str.len > 0) {
        if (std.fmt.parseInt(u32, fw_str, 10)) |w| {
            if (w >= 600) res.bold = 1.0;
        } else |_| {}
    }
    const ff_str = decl.getPropertyValue("font-family", frame);
    if (containsIgnoreCase(ff_str, "mono") or containsIgnoreCase(ff_str, "courier")) {
        res.mono = 1.0;
    }
    return res;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn getAttr(arena: Allocator, el: *const Element, name: []const u8, frame: *Frame) ?[]const u8 {
    const s = el.getAttribute(lp.String.wrap(name), frame) catch return null;
    if (s) |v| {
        const raw = v.str();
        if (raw.len == 0) return null;
        return arena.dupe(u8, raw) catch null;
    }
    return null;
}

fn isInteractiveElement(arena: Allocator, el: *Element, raw_tag: []const u8, frame: *Frame) bool {
    if (std.ascii.eqlIgnoreCase(raw_tag, "a") and getAttr(arena, el, "href", frame) != null) return true;
    if (std.ascii.eqlIgnoreCase(raw_tag, "button") or
        std.ascii.eqlIgnoreCase(raw_tag, "input") or
        std.ascii.eqlIgnoreCase(raw_tag, "textarea") or
        std.ascii.eqlIgnoreCase(raw_tag, "select")) return true;
    if (getAttr(arena, el, "onclick", frame) != null or getAttr(arena, el, "contenteditable", frame) != null) return true;
    if (getAttr(arena, el, "role", frame)) |role| {
        if (std.ascii.eqlIgnoreCase(role, "button") or
            std.ascii.eqlIgnoreCase(role, "link") or
            std.ascii.eqlIgnoreCase(role, "tab") or
            std.ascii.eqlIgnoreCase(role, "menuitem")) return true;
    }
    return false;
}

fn hashRecord(rec: *const NodeRecord) u64 {
    var h = std.hash.Wyhash.init(0x574f524c44);
    h.update(rec.tag);
    h.update(rec.text);
    if (rec.href) |v| h.update(v);
    if (rec.src) |v| h.update(v);
    h.update(if (rec.inter) "1" else "0");
    return h.final();
}

fn nodeDepth(dom_node: *DOMNode) u16 {
    var d: u16 = 0;
    var cur = dom_node.parent();
    while (cur) |p| {
        d += 1;
        if (d >= 32) break;
        cur = p.parent();
    }
    return d;
}

fn extractNodes(
    arena: Allocator,
    target: *CDP.Target,
    frame: *Frame,
    max_nodes: u32,
    vw: f64,
    vh: f64,
) !ExtractResult {
    const root_node: *DOMNode = if (frame.document.getBody()) |b| b.asNode() else frame.document.asNode();
    var primary_nodes: std.ArrayList(NodeRecord) = .empty;
    var secondary_nodes: std.ArrayList(NodeRecord) = .empty;
    var summary_buf: std.ArrayList(u8) = .empty;
    var seen_href: std.StringHashMapUnmanaged(void) = .empty;
    var seen_src: std.StringHashMapUnmanaged(void) = .empty;
    var seen_text: std.StringHashMapUnmanaged(void) = .empty;

    var tw = TreeWalker.Flat.init(root_node, .{ .frame = frame });
    var scanned: u32 = 0;
    const max_scan: u32 = 6000;

    while (tw.next()) |dom_node| {
        if (primary_nodes.items.len >= max_nodes and secondary_nodes.items.len >= max_nodes) break;
        if (scanned >= max_scan) break;
        scanned += 1;
        const el = dom_node.is(Element) orelse continue;
        const raw_tag = el.getTagNameLower();
        if (shouldSkipTag(raw_tag)) continue;
        if (!el.isVisible(frame)) continue;

        const is_img = std.ascii.eqlIgnoreCase(raw_tag, "img");
        const is_inter = isInteractiveElement(arena, el, raw_tag, frame);

        if (is_img) {
            const img = el.is(Element.Html.Image) orelse continue;
            const src_raw = img.getSrc(frame) catch "";
            if (src_raw.len == 0 or seen_src.contains(src_raw)) continue;
            if (std.mem.startsWith(u8, src_raw, "data:")) continue;
            if (containsIgnoreCase(src_raw, ".svg")) continue;
            const src_dup = try arena.dupe(u8, src_raw);
            try seen_src.put(arena, src_dup, {});

            const rect = el.boundingClientRectValues(frame);
            const mw: u32 = if (img._natural_width > 0) img._natural_width else if (rect.width > 1) @intFromFloat(rect.width) else 0;
            const mh: u32 = if (img._natural_height > 0) img._natural_height else if (rect.height > 1) @intFromFloat(rect.height) else 0;
            if (mw > 0 and mh > 0 and (mw < 48 or mh < 48)) continue;
            const alt_raw = getAttr(arena, el, "alt", frame) orelse "";
            const alt = try cleanWhitespace(arena, alt_raw, 120);
            const has_box = rect.width > 16.0 and rect.height > 16.0 and rect.x >= -2.0 and rect.x < vw;
            if (has_box and (rect.y / vh) > 8.0) continue;
            const box: [4]f64 = if (has_box) .{
                (rect.x + rect.width * 0.5) / vw,
                (rect.y + rect.height * 0.5) / vh,
                rect.width / vw,
                rect.height / vh,
            } else .{ 0.0, 0.0, 0.0, 0.0 };

            const reg = try target.node_registry.register(dom_node);
            var rec: NodeRecord = .{
                .handle = reg.id,
                .tag = "img",
                .text = alt,
                .inter = false,
                .src = src_dup,
                .alt = alt,
                .media_w = mw,
                .media_h = mh,
                .box = box,
                .hasBox = has_box,
            };
            rec.sig = hashRecord(&rec);
            if (primary_nodes.items.len < max_nodes) {
                try primary_nodes.append(arena, rec);
            }
            continue;
        }

        // Skip hidden/checkbox/radio toggle inputs that carry no readable UI label.
        if (std.ascii.eqlIgnoreCase(raw_tag, "input")) {
            if (getAttr(arena, el, "type", frame)) |it| {
                if (std.ascii.eqlIgnoreCase(it, "hidden") or
                    std.ascii.eqlIgnoreCase(it, "checkbox") or
                    std.ascii.eqlIgnoreCase(it, "radio")) continue;
            }
        }

        const is_heading = std.ascii.eqlIgnoreCase(raw_tag, "h1") or
            std.ascii.eqlIgnoreCase(raw_tag, "h2") or
            std.ascii.eqlIgnoreCase(raw_tag, "h3");
        const is_para = std.ascii.eqlIgnoreCase(raw_tag, "p");
        const is_content_tag = is_heading or is_para or
            std.ascii.eqlIgnoreCase(raw_tag, "li") or
            std.ascii.eqlIgnoreCase(raw_tag, "td") or
            std.ascii.eqlIgnoreCase(raw_tag, "th") or
            std.ascii.eqlIgnoreCase(raw_tag, "pre") or
            std.ascii.eqlIgnoreCase(raw_tag, "code") or
            is_inter;
        if (!is_content_tag) continue;

        const text_limit: usize = if (is_para or std.ascii.eqlIgnoreCase(raw_tag, "pre") or std.ascii.eqlIgnoreCase(raw_tag, "li"))
            1600
        else
            240;
        var input_val_out: ?[]const u8 = null;
        const text_raw = blk: {
            if (std.ascii.eqlIgnoreCase(raw_tag, "input") or std.ascii.eqlIgnoreCase(raw_tag, "textarea")) {
                if (getAttr(arena, el, "value", frame)) |v| {
                    input_val_out = try cleanWhitespace(arena, v, 240);
                }
                break :blk getAttr(arena, el, "placeholder", frame) orelse getAttr(arena, el, "aria-label", frame) orelse input_val_out orelse "";
            }
            var tw_txt = std.Io.Writer.Allocating.init(arena);
            defer tw_txt.deinit();
            dom_node.getTextContent(&tw_txt.writer) catch break :blk "";
            break :blk try arena.dupe(u8, tw_txt.written());
        };
        const text = try cleanWhitespace(arena, text_raw, text_limit);
        if (text.len < 2 and !std.ascii.eqlIgnoreCase(raw_tag, "input") and !std.ascii.eqlIgnoreCase(raw_tag, "textarea")) continue;
        if (text.len > 0 and seen_text.contains(text)) continue;

        var href_out: ?[]const u8 = null;
        if (el.is(Anchor)) |a| {
            const h = a.getHref(frame) catch "";
            if (h.len > 0 and (std.mem.startsWith(u8, h, "http://") or std.mem.startsWith(u8, h, "https://"))) {
                const clean_h = if (std.mem.indexOfScalar(u8, h, '#')) |pos| h[0..pos] else h;
                if (seen_href.contains(clean_h)) continue;
                const hdup = try arena.dupe(u8, clean_h);
                try seen_href.put(arena, hdup, {});
                href_out = hdup;
            }
        }

        const rect = el.boundingClientRectValues(frame);
        const has_box = rect.width > 1.0 and rect.height > 1.0 and rect.x >= -2.0 and rect.x < vw;
        if (has_box and (rect.y / vh) > 8.0) continue;
        const box: [4]f64 = if (has_box) .{
            (rect.x + rect.width * 0.5) / vw,
            (rect.y + rect.height * 0.5) / vh,
            rect.width / vw,
            rect.height / vh,
        } else .{ 0.0, 0.0, 0.0, 0.0 };

        if (text.len > 0) try seen_text.put(arena, text, {});
        const st = readStyleHint(el, frame);
        const reg = try target.node_registry.register(dom_node);
        const depth_val = nodeDepth(dom_node);
        var rec: NodeRecord = .{
            .handle = reg.id,
            .tag = normalizeTag(raw_tag, is_inter),
            .text = text,
            .inter = is_inter,
            .href = href_out,
            .input_val = input_val_out,
            .depth = depth_val,
            .box = box,
            .hasBox = has_box,
            .fg_lum = st.fg,
            .bg_lum = st.bg,
            .font_px = st.font_px,
            .is_bold = st.bold,
            .is_mono = st.mono,
        };
        rec.sig = hashRecord(&rec);

        const is_primary = is_heading or (is_para and text.len >= 24);
        if (is_primary and primary_nodes.items.len < max_nodes) {
            try primary_nodes.append(arena, rec);
        } else if (secondary_nodes.items.len < max_nodes) {
            try secondary_nodes.append(arena, rec);
        }

        if (summary_buf.items.len < 400 and is_para and text.len >= 24) {
            if (summary_buf.items.len > 0) try summary_buf.append(arena, ' ');
            const remain = 400 - summary_buf.items.len;
            const take = @min(text.len, remain);
            try summary_buf.appendSlice(arena, truncateUtf8(text, take));
        }
    }

    // Merge primary (headings, paragraphs, raster media) + secondary (links/controls) up to max_nodes.
    var nodes: std.ArrayList(NodeRecord) = .empty;
    for (primary_nodes.items) |n| {
        if (nodes.items.len >= max_nodes) break;
        try nodes.append(arena, n);
    }
    for (secondary_nodes.items) |n| {
        if (nodes.items.len >= max_nodes) break;
        try nodes.append(arena, n);
    }

    const summary = if (summary_buf.items.len > 0)
        summary_buf.items
    else
        (target.getTitle() orelse frame.url);
    return .{ .nodes = nodes.items, .summary = summary };
}

fn clearSnapshotState(allocator: Allocator, frame_id: u32) void {
    snapshot_mutex.lockUncancelable(lp.io);
    defer snapshot_mutex.unlock(lp.io);
    if (snapshot_state.fetchRemove(frame_id)) |kv| {
        var map = kv.value;
        map.deinit(allocator);
    }
}

fn storeSnapshotHashes(allocator: Allocator, frame_id: u32, nodes: []const NodeRecord) !void {
    snapshot_mutex.lockUncancelable(lp.io);
    defer snapshot_mutex.unlock(lp.io);
    const gop = try snapshot_state.getOrPut(allocator, frame_id);
    if (!gop.found_existing) gop.value_ptr.* = .{};
    gop.value_ptr.clearRetainingCapacity();
    for (nodes) |n| {
        try gop.value_ptr.put(allocator, n.handle, n.sig);
    }
}

fn computeAndStoreDelta(allocator: Allocator, arena: Allocator, frame_id: u32, nodes: []const NodeRecord) !DeltaResult {
    snapshot_mutex.lockUncancelable(lp.io);
    defer snapshot_mutex.unlock(lp.io);

    const gop = try snapshot_state.getOrPut(allocator, frame_id);
    if (!gop.found_existing) gop.value_ptr.* = .{};
    var prev = gop.value_ptr;

    var added: std.ArrayList(NodeRecord) = .empty;
    var updated: std.ArrayList(NodeRecord) = .empty;
    var removed: std.ArrayList(NodeRegistry.Id) = .empty;
    var cur_ids: std.AutoHashMapUnmanaged(NodeRegistry.Id, void) = .empty;

    for (nodes) |n| {
        try cur_ids.put(arena, n.handle, {});
        if (prev.get(n.handle)) |old_sig| {
            if (old_sig != n.sig) try updated.append(arena, n);
        } else {
            try added.append(arena, n);
        }
    }
    var it = prev.keyIterator();
    while (it.next()) |k| {
        if (!cur_ids.contains(k.*)) try removed.append(arena, k.*);
    }

    prev.clearRetainingCapacity();
    for (nodes) |n| {
        try prev.put(allocator, n.handle, n.sig);
    }
    return .{
        .added = added.items,
        .updated = updated.items,
        .removed = removed.items,
    };
}
