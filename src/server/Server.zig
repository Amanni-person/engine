// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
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
const builtin = @import("builtin");

const App = @import("../App.zig");
const Config = @import("../Config.zig");
const sys_net = @import("../sys/net.zig");

const CDP = @import("cdp/CDP.zig");

const WS = @import("WS.zig");
const http = @import("http.zig");
const Link = @import("Link.zig");
const Driver = @import("Driver.zig");

const Inbox = @import("../Inbox.zig");
const repeat = @import("../string.zig").repeat;

const log = lp.log;
const posix = std.posix;
const Connection = http.Connection;
const Allocator = std.mem.Allocator;
const DoublyLinkedList = std.DoublyLinkedList;

// Which protocol-specific routes we serve
const Protocols = struct {
    cdp: bool = false,
    webdriver: bool = false,
};

const Server = @This();

// fds the process needs beyond client connections and the HTTP client's
const FD_HEADROOM = 128;

// How much one readable websocket may pull in per loop iteration; sized so a
// large driver message (Playwright sends ~400KB) takes a couple of turns
// rather than dozens, without starving the other connections.
const WS_READ_BUDGET = 256 * 1024;

app: *App,
io_engine: IOEngine,
listener: posix.socket_t,
unix_path: ?[:0]const u8,

listener_paused: bool,

// # of client connections we can have alive. Not --cdp-max-connections which
// limits drivers (which cost a lot of memory). We need a higher limit to support
// keepalive and hits to /json/version,  /metrics, etc.
max_connections: usize,

advertise_host: ?[]const u8,
remote_allow_origins: []const []const u8,

// the protocols (cdp/bidi) we support
protocols: Protocols,

// Live connections still in the HTTP phase, ordered by deadline
http_connections: DoublyLinkedList,
http_connection_pool: Connection.Pool,

// Live workers, attached or not
workers: DoublyLinkedList,
worker_pool: Worker.Pool,

// Connections that join a browser as a guest (`--experimental-features
// sharedbrowser`), still count against the connection limit.
guest_count: usize = 0,
shared_browser: bool,

// HTTP sessions by id, what /session/{id} resolves. Sized to the pool at
// init, so no allocation per request.
sessions: std.AutoHashMapUnmanaged([36]u8, *Worker),

// HTTP sessions with no link, ordered by deadline: every deadline is
// now + session_timeout_ms, so appending keeps the order (the same trick
// as http_connections), reaping pops the head and the wait timeout is a
// head read.
idle_sessions: DoublyLinkedList,

// --http-session-timeout, see Worker.deadline. Null disables the reaper.
session_timeout_ms: ?u64,

// Worker communicates with the main loop through this queue, protected by the
// mutex.
worker_mutex: std.Io.Mutex,
worker_queue: std.ArrayList(WorkerRequest),
// the queue is a double-buffer so that we don't have to hold worker_mutex while
// draining it, just need to swap the two.
worker_drain: std.ArrayList(WorkerRequest),

// A shutdown has been signaled AND the loop has started to process it
shutdown_begun: bool,

// Will block on this until all workers are shutdown
worker_wg: lp.WaitGroup,

// Dynamic responses (/metrics, ...) are built here. If they can't be written
// immediately, it will be copied to the Connection's pending
scratch: std.Io.Writer.Allocating,

// Request-scoped allocations (parsed bodies, ...), handed to handlers as
// Request.arena and reset once the request is answered.
request_arena: std.heap.ArenaAllocator,

// ws://host:port/session/ — what POST /session advertises, the id goes on the end
bidi_session_url: []const u8,

json_version_response: []const u8,

pub const Address = union(enum) {
    ip: sys_net.IpAddress,
    unix: [:0]const u8, // Absolute path, validated by Config
};

pub fn init(app: *App, address: Address) !*Server {
    const config = app.config;
    const allocator = app.allocator;

    const io_engine = try IOEngine.init();
    errdefer io_engine.deinit();

    var scratch = try std.Io.Writer.Allocating.initCapacity(allocator, 8192);
    errdefer scratch.deinit();

    const max_connections = fdBudget(config);

    const listener = switch (address) {
        .ip => |ip| try listenIp(ip, config.maxPendingConnections()),
        .unix => |path| try listenUnix(path, config.maxPendingConnections()),
    };
    const unix_path: ?[:0]const u8 = switch (address) {
        .ip => null,
        .unix => |path| path,
    };
    errdefer closeListener(listener, unix_path);

    const ws_url = switch (address) {
        .ip => try allocator.print("ws://{s}:{d}/", .{ config.advertiseHost(), (try sys_net.boundAddress(listener)).getPort() }),
        .unix => |path| try allocator.print("ws+unix://{s}:/", .{path}),
    };
    defer allocator.free(ws_url);

    const json_version_response = try http.buildJSONVersionResponse(app, ws_url);
    errdefer allocator.free(json_version_response);

    const bidi_session_url = try allocator.print("{s}session/", .{ws_url});
    errdefer allocator.free(bidi_session_url);

    switch (address) {
        .ip => log.note(.note, "server running", .{
            .address = try sys_net.boundAddress(listener),
            .max_connections = max_connections,
            .max_browser_connections = config.maxConnections(),
        }),
        .unix => |path| log.note(.note, "server running", .{
            .path = path,
            .max_connections = max_connections,
            .max_browser_connections = config.maxConnections(),
        }),
    }

    var http_connection_pool = try Connection.Pool.init(app);
    errdefer http_connection_pool.deinit();

    var protocols: Protocols = .{};
    for (config.protocols()) |p| switch (p) {
        .cdp => protocols.cdp = true,
        .webdriver => protocols.webdriver = true,
    };

    const request_capacity = 3 * config.maxConnections();
    var worker_queue: std.ArrayList(WorkerRequest) = try .initCapacity(allocator, request_capacity);
    errdefer worker_queue.deinit(allocator);

    var worker_drain: std.ArrayList(WorkerRequest) = try .initCapacity(allocator, request_capacity);
    errdefer worker_drain.deinit(allocator);

    var worker_pool = try Worker.Pool.init(allocator, config.maxConnections());
    errdefer worker_pool.deinit(allocator);

    var sessions: std.AutoHashMapUnmanaged([36]u8, *Worker) = .empty;
    if ((comptime lp.IS_TEST) or protocols.webdriver) {
        // only used for http sessions
        try sessions.ensureTotalCapacity(allocator, config.maxConnections());
    }
    errdefer sessions.deinit(allocator);

    const self = try allocator.create(Server);
    errdefer allocator.destroy(self);

    self.* = .{
        .app = app,
        .io_engine = io_engine,
        .listener = listener,
        .unix_path = unix_path,
        .listener_paused = false,
        .scratch = scratch,
        .request_arena = std.heap.ArenaAllocator.init(allocator),
        .protocols = protocols,
        .http_connections = .{},
        .http_connection_pool = http_connection_pool,
        .json_version_response = json_version_response,
        .bidi_session_url = bidi_session_url,
        .max_connections = max_connections,
        .workers = .{},
        .worker_pool = worker_pool,
        .sessions = sessions,
        .idle_sessions = .{},
        .session_timeout_ms = config.httpSessionTimeout(),
        .worker_mutex = .init,
        .worker_queue = worker_queue,
        .worker_drain = worker_drain,
        .shutdown_begun = false,
        .worker_wg = .{},
        .shared_browser = config.experimentalFeatures().sharedbrowser,
        .advertise_host = config.explicitAdvertiseHost(),
        .remote_allow_origins = config.remoteAllowOrigins(),
    };
    return self;
}

fn listenIp(address: sys_net.IpAddress, backlog: u31) !posix.socket_t {
    const flags = posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK;
    const l = try sys_net.socket(sys_net.family(&address), flags, posix.IPPROTO.TCP);
    errdefer sys_net.close(l);

    try posix.setsockopt(l, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
    if (@hasDecl(posix.TCP, "NODELAY")) {
        try posix.setsockopt(l, posix.IPPROTO.TCP, posix.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1)));
    }

    const sa = sys_net.sockaddrFromAddress(&address);
    try sys_net.bind(l, sa.ptr(), sa.len);
    try sys_net.listen(l, backlog);
    return l;
}

// An existing file at `path` fails the bind with AddressInUse: it may be
// another server's socket, so it is never removed.
fn listenUnix(path: [:0]const u8, backlog: u31) !posix.socket_t {
    var sa = std.mem.zeroes(posix.sockaddr.un);
    lp.assert(path.len < sa.path.len, "unix socket path too long", .{ .len = path.len });
    sa.family = posix.AF.UNIX;
    @memcpy(sa.path[0..path.len], path);

    const flags = posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK;
    const l = try sys_net.socket(posix.AF.UNIX, flags, 0);
    errdefer sys_net.close(l);

    try sys_net.bind(l, @ptrCast(&sa), @intCast(@offsetOf(posix.sockaddr.un, "path") + path.len + 1));
    errdefer std.Io.Dir.cwd().deleteFile(lp.io, path) catch {};

    // Not atomic with the bind, but connecting needs write permission,
    // which a umask rarely grants to anyone but the owner.
    if (std.c.chmod(path.ptr, 0o600) != 0) {
        return error.SocketPermissions;
    }
    try sys_net.listen(l, backlog);
    return l;
}

fn closeListener(listener: posix.socket_t, unix_path: ?[:0]const u8) void {
    sys_net.close(listener);
    if (unix_path) |path| {
        std.Io.Dir.cwd().deleteFile(lp.io, path) catch {};
    }
}

pub fn deinit(self: *Server) void {
    const allocator = self.app.allocator;

    self.worker_wg.wait();
    lp.assert(self.workers.first == null, "Server.deinit workers", .{});
    while (self.http_connections.first) |node| {
        http.disconnect(self, @fieldParentPtr("node", node));
    }

    self.scratch.deinit();
    self.request_arena.deinit();
    self.worker_pool.deinit(allocator);
    self.sessions.deinit(allocator);
    self.worker_queue.deinit(allocator);
    self.worker_drain.deinit(allocator);
    self.http_connection_pool.deinit();
    allocator.free(self.json_version_response);
    allocator.free(self.bidi_session_url);
    closeListener(self.listener, self.unix_path);
    self.io_engine.deinit();
    allocator.destroy(self);
}

// Any thread (signal handler, mcp).
pub fn shutdown(self: *Server) void {
    self.io_engine.stop();
}

// blocks the caller
pub fn run(self: *Server) void {
    self.io_engine.monitorListener(self.listener) catch |err| {
        log.fatal(.serve, "io listen", .{ .err = err });
        return;
    };

    while (self.runOnce()) {}
}

fn runOnce(self: *Server) bool {
    const timeout: ?u64 = if (self.nextDeadline()) |deadline| deadline -| lp.datetime.milliTimestamp(.boot) else null;

    var events = self.io_engine.wait(timeout);
    const now = lp.datetime.milliTimestamp(.boot);

    var pending_accept = false;
    var pending_signal = false;
    var pending_shutdown = false;
    while (events.next()) |event| {
        switch (event) {
            .accept => pending_accept = true,
            .read_write => |rw| switch (rw.target) {
                .http => |conn| http.processEvent(self, conn, rw, now),
                .worker => |worker| self.processWebSocketEvent(worker, rw),
                .guest => |guest| self.processGuestEvent(guest, rw),
            },
            .signal => pending_signal = true,
            .shutdown => pending_shutdown = true,
        }
    }

    // signal first: a worker that released frees a slot the accept can use.
    if (pending_signal) {
        self.drainWorkerQueue(now);
    }
    if (pending_accept) {
        self.accept(now) catch |err| log.err(.serve, "accept", .{ .err = err });
    }
    // shutdown last: it's terminal, and draining the queue first keeps it from
    // walking a websocket whose worker has already gone.
    if (pending_shutdown) {
        self.beginShutdown();
    }

    // evict http connections that have passed their deadline
    while (self.http_connections.first) |node| {
        const conn: *Connection = @fieldParentPtr("node", node);
        if (conn.deadline > now) {
            // self.http_connections is ordered by deadline, so as soon as we find one
            // that hasn't reach its deadline, none of the ones after can.
            break;
        }
        lp.metrics.serve_http_evictions.incr();
        http.disconnect(self, conn);
    }
    self.reapSessions(now);

    if (self.shutdown_begun and self.worker_pool.live == 0) {
        return false;
    }
    return true;
}

fn accept(self: *Server, now: u64) !void {
    if (self.liveConnections() >= self.max_connections) {
        return self.saturated();
    }

    while (true) {
        var address: posix.sockaddr.storage = undefined;
        var address_len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
        const socket = sys_net.accept(self.listener, @ptrCast(&address), &address_len, posix.SOCK.NONBLOCK) catch |err| {
            switch (err) {
                error.WouldBlock => break,
                error.ConnectionAborted => {
                    log.debug(.serve, "accept connection aborted", .{});
                    continue;
                },
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => {
                    log.warn(.serve, "accept fd limit", .{ .err = err });
                    return self.saturated();
                },
                else => {
                    log.err(.serve, "accept error", .{ .err = err });
                    continue;
                },
            }
        };
        errdefer sys_net.close(socket);
        // A Unix socket has neither TCP options nor a peer IP.
        var peer: sys_net.IpAddress = .{ .ip4 = .unspecified(0) };
        if (self.unix_path == null) {
            configureSocket(socket);
            peer = sys_net.addressFromSockaddr(@ptrCast(&address));
        }
        if (comptime lp.IS_DEBUG) {
            log.debug(.serve, "client connected", .{ .address = peer });
        }

        const conn = try self.http_connection_pool.acquire();
        errdefer self.http_connection_pool.release(conn);
        conn.socket = socket;
        conn.address = peer;

        try self.io_engine.monitorHTTP(conn);
        conn.deadline = now + http.IDLE_TIMEOUT_MS;
        self.http_connections.append(&conn.node);

        if (self.liveConnections() == self.max_connections) {
            return;
        }
    }
}

// A peer that goes away without a FIN (a killed VM, a NAT timeout) leaves an
// upgraded connection holding a worker, a browser and a --cdp-max-connections
// slot; nothing above the socket notices. Keepalive is what ends it, and
// Driver.tick's wait cadence is built on that. Best effort: a socket we can't
// configure is still a usable socket.
fn configureSocket(socket: posix.socket_t) void {
    setSocketOption(socket, posix.SOL.SOCKET, posix.SO.KEEPALIVE, @as(c_int, 1), "SO_KEEPALIVE");

    const idle_opt = switch (builtin.target.os.tag) {
        .macos, .ios => posix.TCP.KEEPALIVE,
        else => posix.TCP.KEEPIDLE,
    };
    setSocketOption(socket, posix.IPPROTO.TCP, idle_opt, Config.CDP_KEEPALIVE_IDLE_S, "TCP_KEEPIDLE");
    setSocketOption(socket, posix.IPPROTO.TCP, posix.TCP.KEEPINTVL, Config.CDP_KEEPALIVE_INTVL_S, "TCP_KEEPINTVL");
    setSocketOption(socket, posix.IPPROTO.TCP, posix.TCP.KEEPCNT, Config.CDP_KEEPALIVE_CNT, "TCP_KEEPCNT");

    if (comptime builtin.target.os.tag == .linux) {
        setSocketOption(socket, posix.IPPROTO.TCP, std.os.linux.TCP.USER_TIMEOUT, Config.CDP_TCP_USER_TIMEOUT_MS, "TCP_USER_TIMEOUT");
    }
}

fn setSocketOption(socket: posix.socket_t, level: i32, option: u32, value: anytype, comptime name: []const u8) void {
    posix.setsockopt(socket, level, option, &std.mem.toBytes(value)) catch |err| {
        log.warn(.serve, "setsockopt", .{ .err = err, .option = name });
    };
}

fn liveConnections(self: *const Server) usize {
    return self.http_connection_pool.live + self.worker_pool.live + self.guest_count;
}

// We want to accept a connection, but have reached the connection limit. See
// If there is any we can disconnect.
fn saturated(self: *Server) !void {
    lp.metrics.serve_connection_limit.incr();
    var node = self.http_connections.first;
    while (node) |n| : (node = n.next) {
        const conn: *Connection = @fieldParentPtr("node", n);
        if (conn.isIdle()) {
            // we found an idle connection, bye.
            http.disconnect(self, conn);
            return;
        }
    }

    // there isn't an available slot, we need to pause the listener (so that
    // new connections sit in the OS backlog)
    if (self.listener_paused) {
        // ...we already did that
        return;
    }
    try self.io_engine.pauseListener(self.listener);
    self.listener_paused = true;
}

fn processWebSocketEvent(self: *Server, worker: *Worker, rw: IOEvent.ReadWrite) void {
    if (worker.monitored == false) {
        // only monitorLink puts a websocket in the poll set; an unmonitored
        // slot has no business here.
        return;
    }

    const link = worker.link orelse {
        lp.assert(false, "Server.processWebSocketEvent link", .{});
        unreachable;
    };

    if (rw.readable) {
        const read = link.readAvailable(WS_READ_BUDGET) catch |err| switch (err) {
            error.Closed => return self.dropWebSocket(worker, null, true), // peer EOF
            // read error or fatal framing error: the worker doesn't know, so notify
            else => return self.dropWebSocket(worker, err, true),
        };
        if (read.pushed) {
            // before the attach there's nobody to wake; the first tick drains
            if (worker.driver) |driver| {
                driver.wakeup();
            }
        }
        if (read.keep == false) {
            // Close frame consumed: the framer already pushed .close, the
            // worker will reply and let go of the link itself.
            return self.dropWebSocket(worker, null, false);
        }
    } else if (rw.hangup) {
        return self.dropWebSocket(worker, null, true);
    }
}

pub fn slotFreed(self: *Server) void {
    if (self.listener_paused and !self.shutdown_begun) {
        // the listener was paused (since we had no free slots)
        // unpause it (we now have a free slot).
        self.io_engine.monitorListener(self.listener) catch |err| {
            // the next recycle retries
            log.err(.serve, "resume listener", .{ .err = err });
            return;
        };
        self.listener_paused = false;
    }
}

// An HTTP connection is being upgraded to a WebSocket connection for use with
// a new Worker. CDP goes this route as do some WebDriver libraries.
pub fn upgradeConnection(self: *Server, conn: *Connection, protocol: Driver.Protocol) void {
    self.detachConnection(conn); // removes from the loop, will get re-added
    _ = self.spawnWorker(protocol, .{ .socket = conn.socket }) catch |err| {
        log.err(.serve, "worker spawn", .{ .err = err });
        sys_net.close(conn.socket);
    };
}

// The worker whose browser a new CDP connection joins (via sharedbrowser).
// null if there isn't one to join, in which case the connection will start it.
pub fn sharedWorker(self: *Server) ?*Worker {
    if (self.shutdown_begun) {
        return null;
    }
    var node = self.workers.first;
    while (node) |n| : (node = n.next) {
        const worker: *Worker = @fieldParentPtr("node", n);
        if (worker.protocol != .cdp) {
            continue;
        }
        // Not attached yet: its own link comes with the attach, a guest's
        // .link waits in the inbox (attachWorker wakes it, a failed init
        // destroys it). Else, not when it's ending with its own connection.
        if (worker.driver == null or (worker.link != null and worker.linkDropping() == false)) {
            return worker;
        }
    }
    return null;
}

// --cdp-max-connections caps the websockets, the guests included.
pub fn webSocketsFull(self: *const Server) bool {
    return self.worker_pool.live + self.guest_count >= self.worker_pool.slab.len;
}

// An HTTP connection is being upgraded to a CDP connection that joins a
// running worker's browser (--experimental-features sharedbrowser).
pub fn attachGuest(self: *Server, worker: *Worker, conn: *Connection) void {
    self.detachConnection(conn); // removes from the loop, the guest re-adds it

    const allocator = self.app.allocator;
    const guest = allocator.create(Guest) catch |err| {
        log.err(.serve, "guest create", .{ .err = err });
        sys_net.close(conn.socket);
        return;
    };
    const link = Link.create(self.app, conn.socket, .cdp, &worker.inbox) catch |err| {
        // create closed the socket
        log.err(.serve, "link create", .{ .err = err });
        allocator.destroy(guest);
        return;
    };

    // the inbox belongs to the main connection, we limit how much a guest can
    // add to it.
    link.max_inbox_backlog /= 2;
    link.guest = true;
    guest.* = .{ .worker = worker, .link = link };

    self.io_engine.monitorGuest(guest) catch |err| {
        log.err(.serve, "guest monitor", .{ .err = err });
        link.destroy();
        allocator.destroy(guest);
        return;
    };
    worker.guests.append(&guest.node);
    self.guest_count += 1;
    lp.metrics.serve_connections.incr(.cdp);
    self.push(worker, .{ .link = link });
}

fn processGuestEvent(self: *Server, guest: *Guest, rw: IOEvent.ReadWrite) void {
    if (rw.readable) {
        const read = guest.link.readAvailable(WS_READ_BUDGET) catch |err| {
            // EOF, a read error, bad framing, bad JSON or a backlog: only
            // this guest goes
            return self.dropGuest(guest, if (err == error.Closed) null else err);
        };
        if (read.pushed) {
            if (guest.worker.driver) |driver| {
                driver.wakeup();
            }
        }
        if (read.keep == false) {
            // a close frame
            return self.dropGuest(guest, null);
        }
    } else if (rw.hangup) {
        return self.dropGuest(guest, null);
    }
}

// The loop lets go of a guest and tells the worker, which destroys the link.
fn dropGuest(self: *Server, guest: *Guest, err: ?anyerror) void {
    const worker = guest.worker;
    const link = guest.link;
    self.forgetGuest(guest);
    self.push(worker, .{ .guest_gone = .{ .link = link, .err = err } });
    self.slotFreed();
}

// The worker is ending, stop reading its guests.
fn releaseGuests(self: *Server, worker: *Worker) void {
    while (worker.guests.first) |node| {
        self.forgetGuest(@fieldParentPtr("node", node));
    }
}

fn forgetGuest(self: *Server, guest: *Guest) void {
    self.io_engine.remove(guest.link.socket);
    guest.worker.guests.remove(&guest.node);
    self.app.allocator.destroy(guest);
    self.guest_count -= 1;
}

// An HTTP connection is being upgraded to a WebSocket connection for use with
// a *EXISTING* Worker. Some WebDrivers (e.g. Selenium) go this route.
pub fn attachConnection(self: *Server, worker: *Worker, conn: *Connection) void {
    self.detachConnection(conn); // removes from the loop, will get re-added

    lp.assert(worker.link == null, "Server.deliverLink held", .{});
    const link = Link.create(self.app, conn.socket, worker.protocol, &worker.inbox) catch |err| {
        log.err(.serve, "link create", .{ .err = err });
        return;
    };

    // precedes anything read off the socket
    self.push(worker, .{ .link = link });
    worker.link = link;
    self.clearIdle(worker);
    self.monitorLink(worker);
}

fn detachConnection(self: *Server, conn: *Connection) void {
    self.io_engine.remove(conn.socket);
    self.http_connections.remove(&conn.node);
}

// Takes a slot and starts the thread.
pub fn spawnWorker(self: *Server, protocol: Driver.Protocol, origin: Worker.Origin) !*Worker {
    const worker = self.worker_pool.acquire() catch |err| {
        if (comptime lp.IS_DEBUG) {
            // should not be reachable, callers check isFull()
            unreachable;
        }
        // but, let's be safe..
        return err;
    };

    worker.* = .{
        .node = .{},
        .server = self,
        .protocol = protocol,
        .session_id = switch (origin) {
            .socket => null,
            .session => |session| session.id,
        },
    };
    self.workers.append(&worker.node);
    if (origin == .session) {
        lp.assert(self.protocols.webdriver, "spawnWorker session without webdriver", .{});
        // because we sized self.sessions to config.maxConnections()
        self.sessions.putAssumeCapacityNoClobber(origin.session.id, worker);
    }

    lp.metrics.serve_connections.incr(protocol);
    lp.metrics.serve_active_connections.incr(protocol);

    self.worker_wg.start();
    const thread = std.Thread.spawn(.{}, Worker.start, .{ worker, origin }) catch |err| {
        // cleanup what we just did prior to spawning.
        self.worker_wg.finish();
        self.releaseWorkerSlot(worker);
        return err;
    };
    thread.detach();
    return worker;
}

// Find an HTTP session by ID
pub fn findSession(self: *Server, id: *const [36]u8) ?*Worker {
    return self.sessions.get(id.*);
}

// Ends an HTTP session: DELETE /session/{id}, or the idle reaper.
pub fn quitSession(self: *Server, worker: *Worker) void {
    self.forgetSession(worker);
    self.push(worker, .quit);
    if (worker.driver) |driver| {
        // the message is in the inbox before the flag is observed
        driver.browser.env.requestTerminate();
    } else {
        // What if there's no driver? It means it's still starting up or that
        // we haven't processed it's attach message yet. Either way, we've
        // queued the .quit message. Attach will send a .wakeup() so that it
        // gets picked up promptly.
    }
}

fn deliverResponse(self: *Server, worker: *Worker, response: Connection.Writing.Pooled, now: u64) void {
    const parked = worker.http_request orelse {
        // the worker answers only what it was sent, once
        if (comptime lp.IS_DEBUG) {
            lp.assert(false, "Server.deliverResponse unparked", .{});
        }
        response.arena.release();
        return;
    };
    worker.http_request = null;
    http.resumeParked(self, parked.conn, parked.keepalive, .{ .pooled = response }, now);
    if (worker.link == null) {
        self.markIdle(worker, now);
    }
}

// Into the worker's mailbox.
fn push(self: *Server, worker: *Worker, payload: Inbox.Message.Payload) void {
    const arena = self.app.arena_factory.acquire("worker push") catch |err| switch (err) {
        error.OutOfMemory => @panic("OOM"),
    };
    worker.inbox.push(arena, payload);
    if (worker.driver) |driver| {
        driver.wakeup();
    }
}

fn monitorLink(self: *Server, worker: *Worker) void {
    self.io_engine.monitorWebSocket(worker) catch |err| {
        log.err(.serve, "ws monitor", .{ .err = err });
        // never monitored, so this only tells the worker
        return self.dropWebSocket(worker, err, true);
    };
    worker.monitored = true;
}

fn drainWorkerQueue(self: *Server, now: u64) void {
    self.worker_mutex.lockUncancelable(lp.io);
    std.mem.swap(std.ArrayList(WorkerRequest), &self.worker_queue, &self.worker_drain);
    self.worker_mutex.unlock(lp.io);

    for (self.worker_drain.items) |request| {
        switch (request.op) {
            .attach => |attach| self.attachWorker(request.worker, attach.driver, attach.link, now),
            .release_link => |notify| self.releaseLink(request.worker, notify, now),
            .release => |notify| self.releaseWorker(request.worker, notify, now),
            .respond => |response| self.deliverResponse(request.worker, response, now),
        }
    }
    self.worker_drain.clearRetainingCapacity();
}

// The Worker is spawned, the Driver is setup. It has signaled us that it's
// ready to receive messages and given us the driver to associate to the
// connection.
fn attachWorker(self: *Server, worker: *Worker, driver: Driver, link: ?*Link, now: u64) void {
    if (comptime lp.IS_DEBUG) {
        // a worker attaches exactly once
        lp.assert(worker.driver == null, "Server.attachWorker attached", .{});
    }
    worker.driver = driver;

    if (worker.inbox.isEmpty() == false) {
        // we might have pushed message before we had the driver, so we weren't
        // able to wakeup the worker.
        driver.wakeup();
    }

    // The worker's own link (cdp, bidi-only); an HTTP session's may already
    // be here, delivered while the worker was starting up.
    if (link) |l| {
        lp.assert(worker.link == null, "Server.attachWorker link", .{});
        worker.link = l;
        self.monitorLink(worker);
    }

    if (self.shutdown_begun) {
        driver.shutdown();
        if (worker.link) |l| {
            l.shutdown();
        }
    }

    if (worker.link == null) {
        // This is an HTTP session, we need to watch it and reap it if it
        // stays idle too long.
        self.markIdle(worker, now);
    }
}

// A HTTP session without a link: the reaper's clock starts.
fn markIdle(self: *Server, worker: *Worker, now: u64) void {
    if (worker.session_id == null) {
        // ending already (or never a HTTP session)
        return;
    }

    if (worker.http_request != null) {
        // waiting for a response, not idle, once we [start] to deliver the
        // response, then the clock will start ticking again.
        return;
    }

    const timeout = self.session_timeout_ms orelse {
        // reaping disabled: the session lives until DELETE /session/{id}
        return;
    };

    lp.assert(worker.deadline == null, "Server.markIdle idle", .{});
    worker.deadline = now + timeout;
    self.idle_sessions.append(&worker.idle_node);
}

fn clearIdle(self: *Server, worker: *Worker) void {
    if (worker.deadline != null) {
        worker.deadline = null;
        self.idle_sessions.remove(&worker.idle_node);
    }
}

// The session id stops resolving; the worker may still be running.
fn forgetSession(self: *Server, worker: *Worker) void {
    self.clearIdle(worker);
    if (worker.session_id) |id| {
        worker.session_id = null;
        _ = self.sessions.remove(id);
    }
}

fn releaseLink(self: *Server, worker: *Worker, notify: *std.Io.Event, now: u64) void {
    self.unmonitorLink(worker);
    worker.link = null;
    self.markIdle(worker, now);
    // The worker is free to destroy the link from here.
    notify.set(lp.io);
}

fn releaseWorker(self: *Server, worker: *Worker, notify: *std.Io.Event, now: u64) void {
    self.unmonitorLink(worker);
    worker.link = null;
    self.releaseGuests(worker);
    if (worker.http_request) |parked| {
        // the worker stopped without answering (DELETE, shutdown, a failed init)
        worker.http_request = null;
        http.resumeParked(self, parked.conn, false, .{ .static = http.session_ended_response }, now);
    }
    self.releaseWorkerSlot(worker);
    // The worker is free to deinit its driver and close the fd from here.
    notify.set(lp.io);
}

fn unmonitorLink(self: *Server, worker: *Worker) void {
    if (worker.monitored) {
        worker.monitored = false;
        self.io_engine.remove(worker.link.?.socket);
    }
}

// Frees the slot once the loop is done with the fd. The fd itself is closed
// by whoever owns the end of its life: the worker after its driver's deinit,
// or the inbox's deinit for a link the worker never adopted.
fn releaseWorkerSlot(self: *Server, worker: *Worker) void {
    // still registered when the worker ended on its own (session.end, a
    // failed init)
    self.forgetSession(worker);
    self.workers.remove(&worker.node);
    worker.driver = null;
    worker.inbox.deinit();
    lp.metrics.serve_active_connections.decr(worker.protocol);
    self.worker_pool.release(worker);
    self.slotFreed();
}

// unlike close above, this stops the polling on the socket and, optionally,
// informs the Worker that it should let go of the link. Ultimately, when it
// does, releaseLink or releaseWorker above will be called.
fn dropWebSocket(self: *Server, worker: *Worker, err: ?anyerror, notify: bool) void {
    // only turned on in monitorLink, so it'll never be turned on again
    // until the worker has released this link
    self.unmonitorLink(worker);

    if (notify) {
        // Some closes the drivers knows about, some it doesn't. But the driver
        // is always the final authority on cleanup, so we always inform it of
        // the close.
        self.push(worker, .{ .disconnect = err });
        if (worker.driver) |driver| {
            if (driver.connectionScoped()) {
                // nobody is left to hear the result of whatever is running;
                // the message is in the inbox before the flag is observed
                driver.browser.env.requestTerminate();
            }
        }
    }
}

fn beginShutdown(self: *Server) void {
    if (self.shutdown_begun) {
        return;
    }
    self.shutdown_begun = true;

    if (!self.listener_paused) {
        self.io_engine.pauseListener(self.listener) catch {};
        self.listener_paused = true;
    }
    while (self.http_connections.first) |node| {
        http.disconnect(self, @fieldParentPtr("node", node));
    }

    var node = self.workers.first;
    while (node) |n| : (node = n.next) {
        const worker: *Worker = @fieldParentPtr("node", n);
        // not attached yet: attachWorker terminates it on arrival
        const driver = worker.driver orelse continue;
        driver.shutdown();
        if (worker.link) |link| {
            link.shutdown();
        }
        var guest_node = worker.guests.first;
        while (guest_node) |gn| : (guest_node = gn.next) {
            const guest: *Guest = @fieldParentPtr("node", gn);
            guest.link.shutdown();
        }
    }
}

// HTTP sessions nobody has talked to for --session-timeout.
fn reapSessions(self: *Server, now: u64) void {
    while (self.idle_sessions.first) |node| {
        const worker: *Worker = @fieldParentPtr("idle_node", node);
        if (worker.deadline.? > now) {
            // ordered by deadline: none after this one is due either
            return;
        }
        log.info(.serve, "session timeout", .{ .id = &worker.session_id.? });
        lp.metrics.serve_session_timeouts.incr();
        self.quitSession(worker);
    }
}

// The earliest of the http connections' idle deadline and the idle
// sessions' reap deadline; null when there's nothing to wait for. Both
// lists are ordered, so this is two head reads.
fn nextDeadline(self: *const Server) ?u64 {
    var next: ?u64 = null;
    if (self.http_connections.first) |node| {
        const conn: *Connection = @fieldParentPtr("node", node);
        next = conn.deadline;
    }
    if (self.idle_sessions.first) |node| {
        const worker: *Worker = @fieldParentPtr("idle_node", node);
        const deadline = worker.deadline.?;
        next = @min(next orelse deadline, deadline);
    }
    return next;
}

fn fdBudget(config: *const Config) usize {
    const reserve: usize = @as(usize, config.httpMaxConcurrent()) + config.wsMaxConcurrent() + FD_HEADROOM;
    const soft: u64 = blk: {
        const limit = posix.getrlimit(.NOFILE) catch |err| {
            log.warn(.serve, "getrlimit", .{ .err = err });
            break :blk 1024;
        };
        break :blk limit.cur;
    };
    // put some limit incase of a unlimited or very large rlimit. A connection
    // only commits INITIAL_BUFFER_SIZE up front
    const ceiling = (64 * 1024 * 1024) / http.INITIAL_BUFFER_SIZE;
    const budget = @min(soft, ceiling) -| reserve;
    return @intCast(@max(budget, 8));
}

const IOEngine = switch (builtin.target.os.tag) {
    .linux => EPoll,
    .macos, .ios, .tvos, .watchos, .freebsd, .netbsd, .dragonfly, .openbsd => KQueue,
    else => unreachable,
};

// Abstraction over an EPoll or KQueue event
pub const IOEvent = union(enum) {
    accept: void,
    signal: void,
    shutdown: void,
    read_write: ReadWrite,

    pub const ReadWrite = struct {
        target: union(enum) {
            worker: *Worker,
            guest: *Guest,
            http: *Connection,
        },
        hangup: bool,
        readable: bool,
        writable: bool,
    };
};

const EPoll = struct {
    fd: posix.socket_t,
    close_fd: posix.socket_t, // to signal shutdown
    signal_fd: posix.socket_t, // to signal external
    event_list: [128]EpollEvent,

    const linux = std.os.linux;
    const EpollEvent = linux.epoll_event;

    fn init() !EPoll {
        const fd = try sys_net.epoll_create1(0);
        errdefer sys_net.close(fd);

        const close_fd = try sys_net.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
        errdefer sys_net.close(close_fd);

        const signal_fd = try sys_net.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
        errdefer sys_net.close(signal_fd);

        // Both eventfds are edge-triggered and never read: every write is its
        // own edge, and one delivery services everything that arrived.
        {
            var event = linux.epoll_event{
                .data = .{ .ptr = 1 },
                .events = linux.EPOLL.IN | linux.EPOLL.ET,
            };
            try sys_net.epoll_ctl(fd, linux.EPOLL.CTL_ADD, close_fd, &event);
        }

        {
            var event = linux.epoll_event{
                .data = .{ .ptr = 2 },
                .events = linux.EPOLL.IN | linux.EPOLL.ET,
            };
            try sys_net.epoll_ctl(fd, linux.EPOLL.CTL_ADD, signal_fd, &event);
        }

        return .{
            .fd = fd,
            .close_fd = close_fd,
            .signal_fd = signal_fd,
            .event_list = undefined,
        };
    }

    fn deinit(self: *const EPoll) void {
        sys_net.close(self.close_fd);
        sys_net.close(self.signal_fd);
        sys_net.close(self.fd);
    }

    fn stop(self: *const EPoll) void {
        const increment: u64 = 1;
        _ = sys_net.write(self.close_fd, std.mem.asBytes(&increment)) catch |err| {
            log.fatal(.serve, "network close", .{ .err = err, .type = "epoll" });
        };
    }

    fn signal(self: *const EPoll) void {
        const increment: u64 = 1;
        _ = sys_net.write(self.signal_fd, std.mem.asBytes(&increment)) catch |err| {
            log.err(.serve, "network signal", .{ .err = err, .type = "epoll" });
        };
    }

    fn monitorListener(self: *const EPoll, fd: posix.fd_t) !void {
        var event = linux.epoll_event{ .events = linux.EPOLL.IN | linux.EPOLL.EXCLUSIVE, .data = .{ .ptr = 0 } };
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_ADD, fd, &event);
    }

    fn pauseListener(self: *const EPoll, fd: posix.fd_t) !void {
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_DEL, fd, null);
    }

    const READ_EVENTS = linux.EPOLL.IN | linux.EPOLL.RDHUP;

    // No RDHUP while writing: it's level-triggered, so a half-closed peer
    // would wake us continuously while the send buffer is full. A gone peer
    // surfaces as a write error instead.
    const WRITE_EVENTS = linux.EPOLL.OUT;

    // Poll data carries the owner: an http Connection as-is, a Worker with
    // the low bit set, a Guest with the next one (all are word-aligned, so
    // both bits are free).
    const WS_TAG: usize = 1;
    const GUEST_TAG: usize = 2;
    const TAGS: usize = WS_TAG | GUEST_TAG;

    pub fn monitorHTTP(self: *const EPoll, conn: *Connection) !void {
        var event = linux.epoll_event{
            .data = .{ .ptr = @intFromPtr(conn) },
            .events = READ_EVENTS,
        };
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_ADD, conn.socket, &event);
    }

    fn monitorWebSocket(self: *const EPoll, worker: *Worker) !void {
        return self.monitorRead(worker.link.?.socket, @intFromPtr(worker) | WS_TAG);
    }

    fn monitorGuest(self: *const EPoll, guest: *Guest) !void {
        return self.monitorRead(guest.link.socket, @intFromPtr(guest) | GUEST_TAG);
    }

    fn monitorRead(self: *const EPoll, socket: posix.socket_t, data: usize) !void {
        var event = linux.epoll_event{
            .data = .{ .ptr = data },
            .events = READ_EVENTS,
        };
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_ADD, socket, &event);
    }

    pub fn waitWritable(self: *const EPoll, conn: *Connection) !void {
        return self.modify(conn, WRITE_EVENTS);
    }

    pub fn waitReadable(self: *const EPoll, conn: *Connection) !void {
        return self.modify(conn, READ_EVENTS);
    }

    fn modify(self: *const EPoll, conn: *Connection, events: u32) !void {
        var event = linux.epoll_event{
            .data = .{ .ptr = @intFromPtr(conn) },
            .events = events,
        };
        return sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_MOD, conn.socket, &event);
    }

    pub fn remove(self: *const EPoll, socket: posix.socket_t) void {
        sys_net.epoll_ctl(self.fd, linux.EPOLL.CTL_DEL, socket, null) catch {};
    }

    // null blocks until an event arrives
    fn wait(self: *EPoll, timeout_ms: ?u64) Iterator {
        const event_list = &self.event_list;
        const timeout: i32 = if (timeout_ms) |ms| @intCast(@min(ms, std.math.maxInt(i32))) else -1;

        const event_count = sys_net.epoll_wait(self.fd, event_list, timeout);
        return .{
            .index = 0,
            .events = event_list[0..event_count],
        };
    }

    const Iterator = struct {
        index: usize,
        events: []EpollEvent,

        fn next(self: *Iterator) ?IOEvent {
            const index = self.index;
            const events = self.events;
            if (index == events.len) {
                return null;
            }
            self.index = index + 1;

            const event = &events[index];
            switch (event.data.ptr) {
                0 => return .{ .accept = {} },
                1 => return .{ .shutdown = {} },
                2 => return .{ .signal = {} },
                else => |nptr| {
                    const flags = event.events;
                    return .{ .read_write = .{
                        .target = switch (nptr & TAGS) {
                            WS_TAG => .{ .worker = @ptrFromInt(nptr & ~TAGS) },
                            GUEST_TAG => .{ .guest = @ptrFromInt(nptr & ~TAGS) },
                            else => .{ .http = @ptrFromInt(nptr) },
                        },
                        .readable = flags & linux.EPOLL.IN != 0,
                        .writable = flags & linux.EPOLL.OUT != 0,
                        .hangup = flags & (linux.EPOLL.RDHUP | linux.EPOLL.HUP | linux.EPOLL.ERR) != 0,
                    } };
                },
            }
        }
    };
};

const KQueue = struct {
    fd: i32,
    event_list: [128]Kevent,

    const EV = std.c.EV;
    const NOTE = std.c.NOTE;
    const EVFILT = std.c.EVFILT;
    const Kevent = std.c.Kevent;

    // Poll data carries the owner: an http Connection as-is, a Worker with
    // the low bit set, a Guest with the next one (all are word-aligned, so
    // both bits are free).
    const WS_TAG: usize = 1;
    const GUEST_TAG: usize = 2;
    const TAGS: usize = WS_TAG | GUEST_TAG;

    // The listener carries 0. The two wake channels are EVFILT_USER events,
    // whose ident only has to be unique amongst user events, so it doubles as
    // the udata sentinel.
    const LISTENER: usize = 0;
    const SHUTDOWN: usize = 1;
    const SIGNAL: usize = 2;

    fn init() !KQueue {
        const fd = try sys_net.kqueue();
        errdefer sys_net.close(fd);

        var self = KQueue{ .fd = fd, .event_list = undefined };

        // Both wake channels are edge-triggered and never drained: every
        // NOTE_TRIGGER is its own edge, EV_CLEAR resets the event as it is
        // delivered, and one delivery services everything that arrived.
        try self.change(&.{
            userEvent(SHUTDOWN, EV.ADD | EV.CLEAR, 0),
            userEvent(SIGNAL, EV.ADD | EV.CLEAR, 0),
        });

        return self;
    }

    fn deinit(self: *const KQueue) void {
        sys_net.close(self.fd);
    }

    fn stop(self: *const KQueue) void {
        self.change(&.{userEvent(SHUTDOWN, 0, NOTE.TRIGGER)}) catch |err| {
            log.fatal(.serve, "network close", .{ .err = err, .type = "kqueue" });
        };
    }

    fn signal(self: *const KQueue) void {
        self.change(&.{userEvent(SIGNAL, 0, NOTE.TRIGGER)}) catch |err| {
            log.err(.serve, "network signal", .{ .err = err, .type = "kqueue" });
        };
    }

    fn monitorListener(self: *const KQueue, fd: posix.fd_t) !void {
        return self.monitor(fd, EVFILT.READ, LISTENER);
    }

    fn pauseListener(self: *const KQueue, fd: posix.fd_t) !void {
        return self.change(&.{socketEvent(fd, EVFILT.READ, EV.DELETE, 0)});
    }

    pub fn monitorHTTP(self: *const KQueue, conn: *Connection) !void {
        return self.monitor(conn.socket, EVFILT.READ, @intFromPtr(conn));
    }

    fn monitorWebSocket(self: *const KQueue, worker: *Worker) !void {
        return self.monitor(worker.link.?.socket, EVFILT.READ, @intFromPtr(worker) | WS_TAG);
    }

    fn monitorGuest(self: *const KQueue, guest: *Guest) !void {
        return self.monitor(guest.link.socket, EVFILT.READ, @intFromPtr(guest) | GUEST_TAG);
    }

    // A socket only ever has one of the two filters registered, so flipping is
    // a delete plus an add. The callers only ever flip a connection that is
    // registered for the filter being dropped, so the delete can't fail and
    // abort the rest of the list.
    pub fn waitWritable(self: *const KQueue, conn: *Connection) !void {
        return self.flip(conn, EVFILT.READ, EVFILT.WRITE);
    }

    pub fn waitReadable(self: *const KQueue, conn: *Connection) !void {
        return self.flip(conn, EVFILT.WRITE, EVFILT.READ);
    }

    fn flip(self: *const KQueue, conn: *Connection, from: i16, to: i16) !void {
        return self.change(&.{
            socketEvent(conn.socket, from, EV.DELETE, 0),
            socketEvent(conn.socket, to, EV.ADD | EV.ENABLE, @intFromPtr(conn)),
        });
    }

    pub fn remove(self: *const KQueue, socket: posix.socket_t) void {
        // We don't track which of the two a socket is registered for, and it
        // might not be registered at all.
        self.unmonitor(socket, EVFILT.READ);
        self.unmonitor(socket, EVFILT.WRITE);
    }

    // No EV_CLEAR, no EV_DISPATCH: socket filters stay level-triggered, the
    // loop relies on an unread remainder waking us again.
    fn monitor(self: *const KQueue, socket: posix.socket_t, filter: i16, udata: usize) !void {
        return self.change(&.{socketEvent(socket, filter, EV.ADD | EV.ENABLE, udata)});
    }

    fn unmonitor(self: *const KQueue, socket: posix.socket_t, filter: i16) void {
        self.change(&.{socketEvent(socket, filter, EV.DELETE, 0)}) catch {};
    }

    // Registrations go through their own kevent call rather than riding along
    // with the next wait: an empty event list makes kqueue report a bad change
    // through errno, so the callers above can keep an honest error union.
    fn change(self: *const KQueue, changes: []const Kevent) !void {
        var none: [0]Kevent = .{};
        _ = try sys_net.kevent(self.fd, changes, &none, null);
    }

    fn userEvent(ident: usize, flags: u16, fflags: u32) Kevent {
        return .{
            .ident = ident,
            .filter = EVFILT.USER,
            .flags = flags,
            .fflags = fflags,
            .data = 0,
            .udata = ident,
        };
    }

    fn socketEvent(socket: posix.socket_t, filter: i16, flags: u16, udata: usize) Kevent {
        return .{
            .ident = @intCast(socket),
            .filter = filter,
            .flags = flags,
            .fflags = 0,
            .data = 0,
            .udata = udata,
        };
    }

    // null blocks until an event arrives
    fn wait(self: *KQueue, timeout_ms: ?u64) Iterator {
        const event_list = &self.event_list;

        var ts: std.c.timespec = undefined;
        const timeout: ?*const std.c.timespec = if (timeout_ms) |ms| blk: {
            ts = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
            break :blk &ts;
        } else null;

        // With no changes to apply, only programmer errors are possible.
        const event_count = sys_net.kevent(self.fd, &.{}, event_list, timeout) catch unreachable;
        return .{
            .index = 0,
            .events = event_list[0..event_count],
        };
    }

    const Iterator = struct {
        index: usize,
        events: []Kevent,

        fn next(self: *Iterator) ?IOEvent {
            const index = self.index;
            const events = self.events;
            if (index == events.len) {
                return null;
            }
            self.index = index + 1;

            const event = &events[index];
            switch (event.udata) {
                LISTENER => return .{ .accept = {} },
                SHUTDOWN => return .{ .shutdown = {} },
                SIGNAL => return .{ .signal = {} },
                else => |nptr| {
                    return .{
                        .read_write = .{
                            .target = switch (nptr & TAGS) {
                                WS_TAG => .{ .worker = @ptrFromInt(nptr & ~TAGS) },
                                GUEST_TAG => .{ .guest = @ptrFromInt(nptr & ~TAGS) },
                                else => .{ .http = @ptrFromInt(nptr) },
                            },
                            .readable = event.filter == EVFILT.READ,
                            .writable = event.filter == EVFILT.WRITE,
                            // EV_EOF on a read filter can still come with buffered
                            // bytes; readers deal with the two together.
                            .hangup = event.flags & (EV.EOF | EV.ERROR) != 0,
                        },
                    };
                },
            }
        }
    };
};

// One thread driving a Browser. Once the thread spawns, this will get
// associated with a Driver (CDP or WebDriver) and optionally a Link which is
// the Worker's side of the WebSocket connection. A worker can be Linkless, in
// the case of an HTTP Session, though that Link could be attached at some point
// in the future.
pub const Worker = struct {
    server: *Server,
    // threads `workers` while live, the pool's free list otherwise
    node: DoublyLinkedList.Node,
    protocol: Driver.Protocol,

    // The worker's mailbox, how the loop talks to it. Alive from spawn, so
    // the loop can push before the worker has attached (it drains on its
    // first tick); deinit'd with the slot, after the worker released it.
    inbox: Inbox = .{},

    // null until the worker thread attaches
    driver: ?Driver = null,

    // The WebSocket connection, null for HTTP sessions (which can be upgraded
    // in which case the link is set)
    link: ?*Link = null,

    // whether link's socket is in the poll set. Makes sure we don't double-remove
    monitored: bool = false,

    // CDP connections that joined this worker's browser (Guest.node)
    guests: DoublyLinkedList = .{},

    // HTTP WebDriver session id, null for cdp and bidi-only workers.
    session_id: ?[36]u8 = null,

    // A HTTP session without a link is reaped at this time, and threads
    // `idle_sessions` until then. Null while a link is attached (TCP
    // keepalive covers a dead peer then).
    deadline: ?u64 = null,
    idle_node: DoublyLinkedList.Node = .{},

    // The HTTP WebDriver command the worker is answering.
    http_request: ?ParkedRequest = null,

    const ParkedRequest = struct {
        conn: *Connection,
        keepalive: bool,
    };

    const Pool = struct {
        slab: []Worker,
        free: DoublyLinkedList,
        live: usize, // acquired and not yet released

        fn init(allocator: Allocator, capacity: usize) !Pool {
            const slab = try allocator.alloc(Worker, capacity);
            var free: DoublyLinkedList = .{};
            for (slab) |*worker| {
                worker.node = .{};
                free.append(&worker.node);
            }
            return .{ .slab = slab, .free = free, .live = 0 };
        }

        fn deinit(self: *Pool, allocator: Allocator) void {
            allocator.free(self.slab);
        }

        fn acquire(self: *Pool) !*Worker {
            const node = self.free.popFirst() orelse return error.NoWorkerSlot;
            self.live += 1;
            return @fieldParentPtr("node", node);
        }

        pub fn isFull(self: *const Pool) bool {
            return self.live == self.slab.len;
        }

        fn release(self: *Pool, worker: *Worker) void {
            self.live -= 1;
            worker.node = .{};
            self.free.append(&worker.node);
        }
    };

    // What a worker is born from: the upgraded socket, or an HTTP session
    // whose websocket, if any, comes later (see attachConnection).
    pub const Origin = union(enum) {
        socket: posix.socket_t,
        session: Session,

        pub const Session = struct {
            id: [36]u8,
            accept_insecure_certs: bool,
        };
    };

    pub fn linkDropping(self: *const Worker) bool {
        // There's a window where the loop has stopped reading the link but the
        // worker hasn't handed it back yet. A driver that tries to re-establish
        // the link will get an error and will have to retry.
        return self.monitored == false and self.link != null;
    }

    // -- Worker thread from here down --

    // The origin travels as an argument: the loop owns session_id and may
    // clear it while the thread starts up.
    fn start(self: *Worker, origin: Origin) void {
        defer self.server.worker_wg.finish();
        self._start(origin) catch |err| {
            log.err(.serve, "worker init", .{ .err = err });
            self.releaseConnection();
        };
        // The connection's browser, pages and isolate are freed: hand that
        // memory back, or the process keeps its largest page's footprint.
        lp.malloc_tuning.trim();
    }

    fn _start(self: *Worker, origin: Origin) !void {
        const server = self.server;
        const allocator = server.app.allocator;
        switch (self.protocol) {
            .cdp => {
                // only WebDriver has HTTP sessions
                const socket = switch (origin) {
                    .socket => |socket| socket,
                    .session => return error.NoSocket,
                };
                const cdp = try allocator.create(CDP);
                defer allocator.destroy(cdp);
                try cdp.init(server.app, socket, &self.inbox);
                defer cdp.deinit();
                self.run(.init(.{ .cdp = cdp }, &self.inbox), &cdp.link);
            },
        }
    }

    fn run(self: *Worker, driver: Driver, link: ?*Link) void {
        self.notifyLoop(.{ .attach = .{ .driver = driver, .link = link } });
        driver.run();
        // Release first: until the loop has let go of this worker it can
        // still drop the link, and dropWebSocket requests a terminate.
        self.releaseConnection();

        // CDP/BiDi close the session before Browser.deinit, so disarm now.
        driver.browser.prepareForTeardown();
    }

    // Worker -> loop: synchronous release. Blocks until the loop has dropped the
    // fd and won't read it again, so the caller can safely deinit the driver
    // (which frees the link).
    fn releaseConnection(self: *Worker) void {
        var notify: std.Io.Event = .unset;
        self.notifyLoop(.{ .release = &notify });
        notify.waitUncancelable(lp.io);
    }

    // Worker -> loop: the worker is dropping its link but carrying on
    // (a HTTP session whose BiDi client went away). Blocks until the
    // loop has stopped reading from it, so the caller can destroy it.
    pub fn releaseLink(self: *Worker) void {
        var notify: std.Io.Event = .unset;
        self.notifyLoop(.{ .release_link = &notify });
        notify.waitUncancelable(lp.io);
    }

    // Worker -> loop: the answer to http_request, a complete HTTP response in
    // a pooled arena. The loop releases it once it's written.
    pub fn respond(self: *Worker, response: Connection.Writing.Pooled) void {
        self.notifyLoop(.{ .respond = response });
    }

    fn notifyLoop(self: *Worker, op: WorkerRequest.Op) void {
        const server = self.server;
        server.worker_mutex.lockUncancelable(lp.io);
        server.worker_queue.appendAssumeCapacity(.{ .worker = self, .op = op });
        server.worker_mutex.unlock(lp.io);
        server.io_engine.signal();
    }
};

// The loop's side of a CDP connection that joined another connection's worker
// (--experimental-features sharedbrowser). The loop reads its socket into the
// worker's inbox; the worker adopts the link (CDP.guests), answers on it and
// destroys it.
pub const Guest = struct {
    worker: *Worker,
    link: *Link,
    // threads Worker.guests
    node: DoublyLinkedList.Node = .{},
};

// Worker -> loop request, see worker_queue.
const WorkerRequest = struct {
    op: Op,
    worker: *Worker,

    const Op = union(enum) {
        release: *std.Io.Event,
        release_link: *std.Io.Event,
        attach: struct { driver: Driver, link: ?*Link },
        respond: Connection.Writing.Pooled,
    };
};
