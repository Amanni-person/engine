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

const std = @import("std");
const lp = @import("lightpanda");
const Allocator = std.mem.Allocator;

const log = lp.log;
const App = lp.App;
const Config = lp.Config;
const SigHandler = @import("Sighandler.zig");
pub const panic = lp.crash_handler.panic;

pub const std_options: std.Options = .{
    .signal_stack_size = null,
};

pub fn main(init: std.process.Init) !void {
    // allocator
    // - in Debug mode we use the SafeAllocator to detect memory leaks
    // - in Release mode we use the c allocator (mimalloc on musl)
    var gpa_instance: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{ .stack_trace_frames = 10 });
    const gpa = if (lp.IS_DEBUG) gpa_instance.allocator() else lp.malloc_tuning.allocator;

    defer if (lp.IS_DEBUG) {
        if (gpa_instance.deinit() != 0) std.process.exit(1);
    };

    // arena for main-specific allocations
    var main_arena_instance = std.heap.ArenaAllocator.init(gpa);
    const main_arena = main_arena_instance.allocator();
    defer main_arena_instance.deinit();

    run(gpa, main_arena, init.minimal.args) catch |err| {
        if (err == error.UserCancelled) std.process.exit(130);
        // error.AgentFailed: the agent thread reported the failure in-context.
        // error.PageFailed: fetch already logged every failing url.
        // lp.Agent.UserError: a user-facing message was already printed.
        if (err == error.PageFailed) std.process.exit(1);
        // curl's code for --fail on an HTTP error, also already reported per url.
        if (err == error.HttpError) std.process.exit(22);
        log.fatal(.app, "exit", .{ .err = err });
        std.process.exit(1);
    };
}

fn run(allocator: Allocator, main_arena: Allocator, proc_args: std.process.Args) !void {
    lp.core_dump.disableIfRequested();
    lp.malloc_tuning.apply();
    lp.crash_handler.attachSignalHandlers();

    const args = Config.parseArgs(main_arena, proc_args) catch |err| switch (err) {
        // Already logged where they were found.
        error.UnknownCommand,
        error.UnknownOption,
        error.InvalidArgument,
        error.MissingArgument,
        => std.process.exit(1),
        else => return err,
    };
    defer args.deinit(main_arena);

    switch (args.mode) {
        .help => |tag| return args.printUsageAndExit(main_arena, tag, true),
        .version => |opts| {
            if (opts.check) {
                try lp.checkVersion(allocator, &args);
            } else {
                var stdout = std.Io.File.stdout().writerStreaming(lp.io, &.{});
                try stdout.interface.print("{s}\n", .{lp.build_config.version});
            }
            return std.process.cleanExit(lp.io);
        },
        else => {},
    }

    // must be installed before any other threads
    const sighandler = try main_arena.create(SigHandler);
    sighandler.* = .{ .arena = main_arena };
    try sighandler.install();

    // _app is global to handle graceful shutdown.
    var app = try App.init(allocator, &args);
    defer app.deinit();

    app.telemetry.record(.{ .run = {} });

    logConfigTips(app.config);

    defer if (app.config.dumpMetricsOnExit()) {
        var writer = std.Io.File.stdout().writerStreaming(lp.io, &.{});
        lp.metrics.write(&writer.interface);
    };

    switch (args.mode) {
        .serve => |opts| {
            log.debug(.app, "startup", .{ .mode = "serve", .snapshot = app.snapshot.fromEmbedded() });
            const address: lp.Server.Address = if (opts.unix_socket) |path| .{ .unix = path } else .{
                .ip = std.Io.net.IpAddress.parse(args.serveHost(), args.port()) catch |err| {
                    log.fatal(.app, "invalid server address", .{ .err = err, .host = args.serveHost(), .port = args.port() });
                    return args.printUsageAndExit(main_arena, .serve, false);
                },
            };

            var server = lp.Server.init(app, address) catch |err| {
                if (err != error.AddressInUse) {
                    log.fatal(.app, "server run error", .{ .err = err });
                } else switch (address) {
                    .ip => log.fatal(.app, "address already in use", .{
                        .host = args.serveHost(),
                        .port = args.port(),
                        .hint = "Another process is already listening on this address. " ++
                            "Stop the other process or use --port to choose a different port.",
                    }),
                    .unix => |path| log.fatal(.app, "address already in use", .{
                        .path = path,
                        .hint = "The path already exists. If no other process is listening on it, delete it.",
                    }),
                }
                return err;
            };
            defer server.deinit();

            try sighandler.on(lp.Server.shutdown, .{server});

            server.run();
        },
        .fetch => |opts| {
            const urls = opts.url.items;

            // Plain (non-JSON) dump writes one document to stdout with no
            // framing, so it can't disambiguate more than one page.
            if (urls.len == 1) {
                log.debug(.app, "startup", .{
                    .mode = "fetch",
                    .dump_mode = opts.dump,
                    .url = urls[0],
                    .snapshot = app.snapshot.fromEmbedded(),
                });
            } else {
                if (opts.json == false) {
                    log.fatal(.app, "multiple URLs require --json", .{});
                    return error.InvalidArgument;
                }
                log.debug(.app, "startup", .{
                    .mode = "fetch",
                    .dump_mode = opts.dump,
                    .url_count = urls.len,
                    .snapshot = app.snapshot.fromEmbedded(),
                });
            }

            if (opts.dump == null and opts.dump_selector != null) {
                log.fatal(.app, "--dump-selector needs --dump", .{});
                return error.InvalidArgument;
            }
            if (opts.dump == null and opts.dump_max_bytes != null) {
                log.fatal(.app, "--dump-max-bytes needs --dump", .{});
                return error.InvalidArgument;
            }
            if (opts.dump_max_bytes != null and opts.dump != .html and opts.dump != .markdown) {
                log.fatal(.app, "--dump-max-bytes needs text", .{ .dump = opts.dump, .allowed = "html, markdown" });
                return error.InvalidArgument;
            }
            if (opts.markdown_alternate and opts.dump != .markdown) {
                log.fatal(.app, "invalid --markdown-alternate", .{ .needs = "--dump markdown" });
                return error.InvalidArgument;
            }
            if (opts.markdown_alternate and opts.dump_selector != null) {
                log.fatal(.app, "invalid --markdown-alternate", .{ .conflicts_with = "--dump-selector" });
                return error.InvalidArgument;
            }

            var fetch_opts = lp.FetchOpts{
                .wait_ms = opts.wait_ms,
                .wait_until = opts.wait_until,
                .wait_script = opts.wait_script,
                .inject_script = opts.inject_script,
                .wait_selector = opts.wait_selector,
                .dump_mode = opts.dump,
                .png_mode = opts.png_mode,
                .selector = opts.dump_selector,
                .fail_on_http_error = opts.fail_on_http_error,
                .markdown_alternate = opts.markdown_alternate,
                .dump = .{
                    .strip = opts.strip_mode,
                    .with_base = opts.with_base,
                    .with_frames = opts.with_frames,
                    .max_bytes = opts.dump_max_bytes,
                },
                .json = opts.json,
            };

            var buf: [64 * 1024]u8 = undefined;
            var writer = std.Io.File.stdout().writerStreaming(lp.io, &buf);
            if (opts.dump != null or opts.json) {
                fetch_opts.writer = &writer.interface;
            }

            // Browser owns a V8 isolate, which has thread affinity — it must
            // be init/used/deinit on the same thread (fetchThread, below). So
            // we can't treat Browser like the above serve path treats Server.
            // We need Browser to be createdin fetchThread and to get a reference
            // to it here.
            var ft: FetchTerminator = .{};
            try sighandler.on(FetchTerminator.terminate, .{&ft});
            if (opts.terminate_ms) |ms| {
                try sighandler.deadline(ms);
            }

            var fetch_err: ?anyerror = null;
            var worker_thread = try std.Thread.spawn(.{}, fetchThread, .{ app, &ft, urls, fetch_opts, &fetch_err });
            worker_thread.join();
            if (fetch_err) |err| return err;
        },
        else => unreachable,
    }
}

const FetchTerminator = struct {
    mutex: std.Io.Mutex = .init,
    browser: ?*lp.Browser = null,

    fn storeBrowser(self: *FetchTerminator, browser: *lp.Browser) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        self.browser = browser;
    }

    fn releaseBrowser(self: *FetchTerminator) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        const b = self.browser orelse return;
        b.env.cancelTerminate();
        self.browser = null;
    }

    fn terminate(self: *FetchTerminator) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        const b = self.browser orelse return;
        b.env.requestTerminate();
        self.browser = null;
    }
};

fn fetchThread(app: *App, ft: *FetchTerminator, urls: []const [:0]const u8, fetch_opts: lp.FetchOpts, err_out: *?anyerror) void {
    var browser: lp.Browser = undefined;
    browser.init(app, .{}) catch |err| {
        err_out.* = err;
        log.fatal(.app, "browser init error", .{ .err = err });
        return;
    };
    defer browser.deinit();

    ft.storeBrowser(&browser);
    // if this exits normally, we want to disarm the FetchTerminator so that
    // any subsequent sighandlers don't try to shutdown an already (or in-the-
    // process-of) shutting down browser/env
    defer ft.releaseBrowser();

    lp.fetch(app, &browser, urls, fetch_opts) catch |err| {
        err_out.* = err;
        // Both are already reported per url by fetch itself.
        if (err == error.PageFailed or err == error.HttpError) return;
        log.fatal(.app, "fetch error", .{ .err = err, .url_count = urls.len });
    };
}

fn logConfigTips(config: *const Config) void {
    // Only for a person reading the terminal, not for scripts capturing stderr.
    if (!Config.stderrIsTty()) return;

    var count: usize = 0;
    var tips: [2]log.KV = undefined;
    if (config.obeyRobots() == false) {
        tips[count] = .init("robots", "use '--obey-robots' to use a sites robots.txt");
        count += 1;
    }

    if (count > 0) {
        tips[count] = .init("meta", "use '--log-filter note' to silence this message");
        log.logKVs(.note, .note, "config tips", tips[0 .. count + 1]);
    }
}
