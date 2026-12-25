//! Optional HTTP transport for tools on the same machine.
//!
//! `start` listens on the loopback interface only and answers `POST` requests whose body is one JSON-RPC request.
//! Network tasks only move bytes: a request waits in a queue until the app's next frame, where it runs before any
//! system. An app that does not tick answers nothing, and the client gets `504`.
//!
//! Web pages must not reach the service through the user's browser. Requests with an `Origin` header and requests
//! for a host name other than localhost are therefore refused. Other local programs can connect; set a token when
//! they should not.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");
const remote = @import("remote.zig");

const net = std.Io.net;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Options of `start`.
pub const Config = struct {
    /// Port on 127.0.0.1. Zero lets the system choose; see `Server.port`.
    port: u16 = 15702,
    /// When set, clients must send `Authorization: Bearer <token>`. Copied by the server.
    token: ?[]const u8 = null,
    /// Allows the server in ReleaseFast and ReleaseSmall builds. The service itself also has to be `enabled` there.
    allow_release: bool = false,
    /// Connections served at the same time. More are closed at once.
    max_connections: u32 = 8,
    /// Longest time that each step of a connection may take: receiving the request, waiting for the app's next frame,
    /// and sending the response. A client that stays silent is disconnected after it.
    timeout_ms: u32 = 5000,
    /// Requests answered per frame, so that a client cannot stall the app. Others wait for the next one.
    requests_per_frame: u32 = 32,
    /// Used from several threads, so it must be thread-safe.
    allocator: std.mem.Allocator = std.heap.smp_allocator,
};

const Exchange = struct {
    request: []const u8,
    response: ?[]u8 = null,
    /// The app took the request but could not answer it.
    failed: bool = false,
    done: std.Io.Event = .unset,
};

/// Running server. `running` returns it.
pub const Server = struct {
    allocator: std.mem.Allocator,
    config: Config,
    max_request_bytes: usize,
    token_hash: ?[Sha256.digest_length]u8,
    threaded: std.Io.Threaded,
    listener: net.Server,
    tasks: std.Io.Group = .init,
    connections: std.atomic.Value(u32) = .init(0),
    mutex: std.Io.Mutex = .init,
    /// Guarded by `mutex`. An exchange belongs to its connection task; whoever removes it here answers it.
    waiting: std.ArrayList(*Exchange) = .empty,

    /// Port the server listens on.
    pub fn port(self: *const Server) u16 {
        return self.listener.socket.address.getPort();
    }

    fn acceptLoop(self: *Server) std.Io.Cancelable!void {
        const io = self.threaded.io();
        while (true) {
            const stream = self.listener.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.SocketNotListening => return,
                // Out of descriptors or a connection that is already gone: wait a little instead of spinning.
                else => {
                    try io.sleep(.fromMilliseconds(50), .awake);
                    continue;
                },
            };
            if (self.connections.fetchAdd(1, .acq_rel) >= self.config.max_connections) {
                self.drop(stream);
                continue;
            }
            self.tasks.concurrent(io, serve, .{ self, stream }) catch self.drop(stream);
        }
    }

    fn drop(self: *Server, stream: net.Stream) void {
        stream.close(self.threaded.io());
        _ = self.connections.fetchSub(1, .acq_rel);
    }

    fn serve(self: *Server, stream: net.Stream) std.Io.Cancelable!void {
        defer self.drop(stream);
        const io = self.threaded.io();
        var in_buffer: [16 * 1024]u8 = undefined;
        var out_buffer: [4 * 1024]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        // One request per connection keeps idle clients from holding a place.
        self.answer(&server) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return,
        };
    }

    fn answer(self: *Server, server: *std.http.Server) !void {
        var request: std.http.Server.Request = undefined;
        const body = switch (try self.withDeadline(receive, .{ self, server, &request })) {
            .body => |body| body,
            .refused => |status| return self.withDeadline(respond, .{ &request, status, "" }),
        };
        defer self.allocator.free(body);

        var exchange: Exchange = .{ .request = body };
        try self.wait(&exchange);
        defer if (exchange.response) |response| self.allocator.free(response);
        const response = exchange.response orelse
            return self.withDeadline(respond, .{ &request, if (exchange.failed) .internal_server_error else .gateway_timeout, "" });
        try self.withDeadline(respond, .{ &request, .ok, response });
    }

    const Received = union(enum) {
        /// Owned by the caller.
        body: []u8,
        /// Status for a request that never reaches the app.
        refused: std.http.Status,
    };

    fn receive(self: *Server, server: *std.http.Server, request: *std.http.Server.Request) anyerror!Received {
        request.* = try server.receiveHead();
        if (self.reject(request)) |status| return .{ .refused = status };
        const length = request.head.content_length orelse return .{ .refused = .length_required };
        if (length > self.max_request_bytes) return .{ .refused = .payload_too_large };

        const body = try self.allocator.alloc(u8, @intCast(length));
        errdefer self.allocator.free(body);
        var body_buffer: [1024]u8 = undefined;
        const body_reader = try request.readerExpectContinue(&body_buffer);
        try body_reader.readSliceAll(body);
        return .{ .body = body };
    }

    /// Runs a step that blocks on the client. After `Config.timeout_ms` the step is canceled and fails, so a client that
    /// neither sends nor reads cannot keep its place.
    fn withDeadline(self: *Server, comptime step: anytype, args: std.meta.ArgsTuple(@TypeOf(step))) !StepResult(step) {
        const io = self.threaded.io();
        const Step = struct {
            fn run(step_args: std.meta.ArgsTuple(@TypeOf(step)), step_io: std.Io, done: *std.Io.Event) anyerror!StepResult(step) {
                defer done.set(step_io);
                return @call(.auto, step, step_args);
            }
        };
        var done: std.Io.Event = .unset;
        var running_step = try io.concurrent(Step.run, .{ args, io, &done });
        done.waitTimeout(io, self.timeout()) catch |err| {
            // The step may have finished in the meantime. Its result is then as good as any, and may own memory.
            const result = running_step.cancel(io);
            if (err == error.Canceled) io.recancel();
            return result;
        };
        return running_step.await(io);
    }

    fn StepResult(comptime step: anytype) type {
        return @typeInfo(@typeInfo(@TypeOf(step)).@"fn".return_type.?).error_union.payload;
    }

    fn timeout(self: *const Server) std.Io.Timeout {
        return .{ .duration = .{ .raw = .fromMilliseconds(self.config.timeout_ms), .clock = .awake } };
    }

    /// Status for a request that never reaches the app, or null when it may.
    fn reject(self: *const Server, request: *const std.http.Server.Request) ?std.http.Status {
        if (request.head.method != .POST) return .method_not_allowed;
        var authorized = self.token_hash == null;
        var local_host = false;
        var headers = request.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "origin")) return .forbidden;
            if (std.ascii.eqlIgnoreCase(header.name, "host")) local_host = isLocalHost(header.value);
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) if (self.token_hash) |expected| {
                const scheme = "Bearer ";
                if (!std.ascii.startsWithIgnoreCase(header.value, scheme)) continue;
                // Equal-length digests keep the comparison time independent of the token.
                var actual: [Sha256.digest_length]u8 = undefined;
                Sha256.hash(header.value[scheme.len..], &actual, .{});
                authorized = std.crypto.timing_safe.eql([Sha256.digest_length]u8, expected, actual);
            };
        }
        if (!local_host) return .forbidden;
        return if (authorized) null else .unauthorized;
    }

    /// Queues the exchange and returns when it is answered, or without a response after the timeout.
    fn wait(self: *Server, exchange: *Exchange) !void {
        const io = self.threaded.io();
        {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            try self.waiting.append(self.allocator, exchange);
        }
        const result = exchange.done.waitTimeout(io, self.timeout());
        result catch {
            self.mutex.lockUncancelable(io);
            const queued = for (self.waiting.items, 0..) |other, i| {
                if (other == exchange) {
                    _ = self.waiting.orderedRemove(i);
                    break true;
                }
            } else false;
            self.mutex.unlock(io);
            // The app already took it and uses its memory, so the answer has to arrive first.
            if (!queued) exchange.done.waitUncancelable(io);
        };
    }

    fn runFrame(raw: *anyopaque, app: *engine.App) void {
        const self: *Server = @ptrCast(@alignCast(raw));
        const io = self.threaded.io();
        var handled: u32 = 0;
        while (handled < self.config.requests_per_frame) : (handled += 1) {
            self.mutex.lockUncancelable(io);
            const next: ?*Exchange = if (self.waiting.items.len > 0) self.waiting.orderedRemove(0) else null;
            self.mutex.unlock(io);
            const exchange = next orelse return;
            if (app.resources.get(remote.RemoteInspectorService)) |service| {
                exchange.response = service.handleRequest(app, exchange.request, self.allocator) catch null;
            }
            exchange.failed = exchange.response == null;
            exchange.done.set(io);
        }
    }

    fn shutdown(self: *Server) void {
        const io = self.threaded.io();
        // Every connection task leaves the queue before it ends, so nothing waits afterwards.
        self.tasks.cancel(io);
        self.listener.deinit(io);
        self.waiting.deinit(self.allocator);
        self.threaded.deinit();
    }
};

/// Owns the server, whose address its tasks keep.
const Holder = struct {
    server: *Server,
};

fn respond(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) anyerror!void {
    try request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

/// A page can point its own domain at 127.0.0.1. Its requests still carry that domain.
fn isLocalHost(value: []const u8) bool {
    const name = if (std.mem.startsWith(u8, value, "["))
        value[0 .. (std.mem.indexOfScalar(u8, value, ']') orelse return false) + 1]
    else
        value[0 .. std.mem.indexOfScalar(u8, value, ':') orelse value.len];
    return std.ascii.eqlIgnoreCase(name, "localhost") or std.mem.eql(u8, name, "127.0.0.1") or std.mem.eql(u8, name, "[::1]");
}

/// Starts the server and returns it. It stops with the remote module or with `stop`. The app must have the
/// `official.remote` module, and it must not be moved while the server runs.
pub fn start(app: *engine.App, config: Config) !*Server {
    if (builtin.single_threaded) return error.ThreadsUnavailable;
    if (builtin.mode != .debug and builtin.mode != .safe and !config.allow_release) return error.RemoteDisabledInRelease;
    const service = app.resources.get(remote.RemoteInspectorService) orelse return error.RemoteNotInstalled;
    if (app.resources.get(Holder) != null) return error.AlreadyRunning;
    // An empty token would look like protection without being any.
    if (config.token) |token| if (token.len == 0) return error.EmptyToken;

    const server = try config.allocator.create(Server);
    errdefer config.allocator.destroy(server);
    server.* = .{
        .allocator = config.allocator,
        .config = config,
        .max_request_bytes = service.max_request_bytes,
        .token_hash = null,
        .threaded = .init(config.allocator, .{}),
        .listener = undefined,
    };
    server.config.token = null;
    errdefer server.threaded.deinit();
    if (config.token) |token| {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(token, &digest, .{});
        server.token_hash = digest;
    }
    const io = server.threaded.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(config.port) };
    server.listener = try address.listen(io, .{});
    errdefer server.listener.deinit(io);

    try app.resources.insert(Holder, .{ .server = server });
    errdefer _ = app.resources.remove(Holder);
    try app.addFrameBoundaryHook(.{ .owner_id = remote.MODULE_OWNER_ID, .context = server, .run = Server.runFrame });
    errdefer _ = app.removeFrameBoundaryHooks(remote.MODULE_OWNER_ID);
    try server.tasks.concurrent(io, Server.acceptLoop, .{server});
    return server;
}

/// The running server, or null.
pub fn running(app: *engine.App) ?*Server {
    const holder = app.resources.get(Holder) orelse return null;
    return holder.server;
}

/// Stops the server and closes its connections. Does nothing when none runs. Call it between frames.
pub fn stop(app: *engine.App) void {
    const server = running(app) orelse return;
    _ = app.removeFrameBoundaryHooks(remote.MODULE_OWNER_ID);
    _ = app.resources.remove(Holder);
    server.shutdown();
    const allocator = server.allocator;
    allocator.destroy(server);
}
