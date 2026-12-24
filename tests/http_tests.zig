//! Tests of the local HTTP transport over real loopback sockets.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const remote = @import("remote");

const Client = struct {
    io: std.Io,
    port: u16,
    request: []const u8,
    response: [4096]u8 = undefined,
    len: usize = 0,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Client) std.Io.Cancelable!void {
        defer self.done.store(true, .release);
        self.exchange() catch {};
    }

    fn exchange(self: *Client) !void {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.port) };
        const stream = try address.connect(self.io, .{ .mode = .stream });
        defer stream.close(self.io);
        var out: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &out);
        try writer.interface.writeAll(self.request);
        try writer.interface.flush();
        var in: [1024]u8 = undefined;
        var reader = stream.reader(self.io, &in);
        self.len = try reader.interface.readSliceShort(&self.response);
    }
};

const discover_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"diagnostics.get_metrics\"}";

fn httpRequest(buffer: []u8, method: []const u8, headers: []const u8, body: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s} / HTTP/1.1\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{ method, headers, body.len, body });
}

const Fixture = struct {
    app: engine.App,
    threaded: std.Io.Threaded,

    fn init(self: *Fixture) !void {
        self.app = engine.App.init(testing.allocator, .{});
        errdefer self.app.deinit();
        try self.app.registerModule(remote.module());
        try self.app.initialize();
        self.threaded = .init(testing.allocator, .{});
    }

    fn deinit(self: *Fixture) void {
        self.app.deinit();
        self.threaded.deinit();
    }

    /// Sends one request, ticks the app until the answer is there, and checks how the response starts.
    fn expect(self: *Fixture, server: *remote.http.Server, tick: bool, request: []const u8, status: []const u8) !Client {
        const io = self.threaded.io();
        var client: Client = .{ .io = io, .port = server.port(), .request = request };
        var group: std.Io.Group = .init;
        try group.concurrent(io, Client.run, .{&client});
        defer group.cancel(io);
        var spins: u32 = 0;
        while (!client.done.load(.acquire)) : (spins += 1) {
            if (spins > 5000) return error.TestTimedOut;
            if (tick) try self.app.tick(0.001);
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        try testing.expectStringStartsWith(client.response[0..client.len], status);
        return client;
    }
};

fn failEdit(_: *anyopaque, _: *engine.App, _: remote.FieldEditRequest) anyerror!void {
    return error.EditFailed;
}

test "http answers on the next frame and refuses browsers and strangers" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const server = try remote.http.start(&fx.app, .{ .port = 0, .token = "s3cret", .allow_release = true, .allocator = testing.allocator });
    try testing.expectError(error.AlreadyRunning, remote.http.start(&fx.app, .{ .port = 0, .allow_release = true }));
    fx.app.resources.get(remote.RemoteInspectorService).?.enabled = true;
    var buffer: [1024]u8 = undefined;
    const auth = "Host: localhost:1\r\nAuthorization: Bearer s3cret\r\n";

    const ok = try fx.expect(server, true, try httpRequest(&buffer, "POST", auth, discover_body), "HTTP/1.1 200");
    try testing.expect(std.mem.indexOf(u8, ok.response[0..ok.len], "\"read_only\":true") != null);

    // None of these reach the app.
    const service = fx.app.resources.get(remote.RemoteInspectorService).?;
    const handled = service.requests_handled;
    _ = try fx.expect(server, true, try httpRequest(&buffer, "GET", auth, ""), "HTTP/1.1 405");
    _ = try fx.expect(server, true, try httpRequest(&buffer, "POST", "Host: localhost\r\n", discover_body), "HTTP/1.1 401");
    _ = try fx.expect(server, true, try httpRequest(&buffer, "POST", "Host: localhost\r\nAuthorization: Bearer wrong\r\n", discover_body), "HTTP/1.1 401");
    _ = try fx.expect(server, true, try httpRequest(&buffer, "POST", auth ++ "Origin: https://example.com\r\n", discover_body), "HTTP/1.1 403");
    _ = try fx.expect(server, true, try httpRequest(&buffer, "POST", "Host: evil.example\r\nAuthorization: Bearer s3cret\r\n", discover_body), "HTTP/1.1 403");
    _ = try fx.expect(server, true, "POST / HTTP/1.1\r\n" ++ auth ++ "Content-Length: 99999999\r\n\r\n", "HTTP/1.1 413");
    try testing.expectEqual(handled, service.requests_handled);

    // An edit hook that fails leaves the request without a JSON-RPC response.
    const schema = try fx.app.types.registerSchema("game", "Health", 1, .blittable, &.{
        .{ .name = "hp", .field_type = .f32_t, .default_value = .{ .f32_t = 25.0 } },
    });
    _ = try fx.app.world.registerDynamicComponent("game.Health", schema.byte_size);
    const entity = try fx.app.world.spawn();
    try fx.app.world.setRaw(entity, schema.component_type_id, &@as([4]u8, @splat(0)));
    service.setIntegration(.{ .context = service, .edit_field = failEdit });
    service.permissions = .{ .edit_components = true };
    var body: [256]u8 = undefined;
    const edit = try std.fmt.bufPrint(&body, "{{\"id\":1,\"method\":\"zengy/set_component_field\",\"params\":{{\"index\":{d},\"generation\":{d},\"schema\":\"game.Health\",\"field\":\"hp\",\"value\":1.5}}}}", .{ entity.index, entity.generation });
    _ = try fx.expect(server, true, try httpRequest(&buffer, "POST", auth, edit), "HTTP/1.1 500");

    remote.http.stop(&fx.app);
    try testing.expect(remote.http.running(&fx.app) == null);
}

test "http times out when the app does not tick, and stops with the app" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectError(error.EmptyToken, remote.http.start(&fx.app, .{ .port = 0, .token = "", .allow_release = true }));
    const server = try remote.http.start(&fx.app, .{ .port = 0, .timeout_ms = 30, .allow_release = true, .allocator = testing.allocator });
    var buffer: [512]u8 = undefined;
    _ = try fx.expect(server, false, try httpRequest(&buffer, "POST", "Host: 127.0.0.1\r\n", discover_body), "HTTP/1.1 504");
    // The server is still running here. The fixture's `deinit` has to stop it.
}
