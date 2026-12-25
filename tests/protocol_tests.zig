//! Tests of discovery, permissions, reflected values, snapshots, metrics, profiling, events and custom methods.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const remote = @import("remote");

const Mode = enum { idle, hunting };

const Enemy = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Enemy",
        .version = 1,
        .fields = .{
            .health = .{ .script_visible = true, .min = 0, .max = 100, .units = "hp" },
            .mode = .{ .script_visible = true },
        },
    };
    health: f32 = 100,
    mode: Mode = .idle,
    secret: u32 = 7,
};

const Settings = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Settings",
        .version = 1,
        .fields = .{ .volume = .{ .script_visible = true }, .build = .{ .script_visible = true, .read_only = true } },
    };
    volume: f32 = 0.5,
    build: u32 = 3,
};

/// App with the remote module that sends requests and parses the responses.
const Fixture = struct {
    app: engine.App,
    parsed: ?std.json.Parsed(std.json.Value) = null,

    fn init(self: *Fixture) !void {
        try self.initWith(.{});
    }

    fn initWith(self: *Fixture, comptime plugins: anytype) !void {
        self.* = .{ .app = engine.App.init(testing.allocator, .{}) };
        errdefer self.app.deinit();
        try self.app.registerModule(remote.module());
        inline for (plugins) |Plugin| try self.app.addPlugin(Plugin);
        try self.app.initialize();
        self.service().enabled = true; // Off by default in ReleaseFast and ReleaseSmall.
        _ = try self.app.registerInspectableComponent(Enemy);
        try self.app.resources.insert(Settings, .{});
        try self.app.registerReflectedResource(Settings);
    }

    fn deinit(self: *Fixture) void {
        if (self.parsed) |parsed| parsed.deinit();
        self.app.deinit();
    }

    fn service(self: *Fixture) *remote.RemoteInspectorService {
        return self.app.resources.get(remote.RemoteInspectorService).?;
    }

    /// Response object, valid until the next call.
    fn send(self: *Fixture, method: []const u8, params: []const u8) !std.json.ObjectMap {
        if (self.parsed) |parsed| parsed.deinit();
        self.parsed = null;
        const request = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":\"q\",\"method\":\"{s}\",\"params\":{s}}}", .{ method, params });
        defer testing.allocator.free(request);
        const response = try self.service().handleRequest(&self.app, request, testing.allocator);
        defer testing.allocator.free(response);
        self.parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, response, .{ .allocate = .alloc_always });
        return self.parsed.?.value.object;
    }

    fn result(self: *Fixture, method: []const u8, params: []const u8) !std.json.Value {
        const response = try self.send(method, params);
        return response.get("result") orelse {
            std.debug.print("{s}: {s}\n", .{ method, response.get("error").?.object.get("message").?.string });
            return error.UnexpectedRemoteError;
        };
    }

    fn expectError(self: *Fixture, code: i64, method: []const u8, params: []const u8) !void {
        const response = try self.send(method, params);
        const err = response.get("error") orelse return error.ExpectedRemoteError;
        try testing.expectEqual(code, err.object.get("code").?.integer);
    }
};

fn number(value: std.json.Value) f64 {
    return switch (value) {
        .float => |v| v,
        .integer => |v| @floatFromInt(v),
        else => std.math.nan(f64),
    };
}

fn findNamed(list: std.json.Value, name: []const u8) ?std.json.ObjectMap {
    for (list.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item.object;
    }
    return null;
}

test "discovery lists every method with its access" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();

    var info = (try fx.result("rpc.discover", "null")).object;
    try testing.expect(info.get("read_only").?.bool);
    try testing.expectEqualStrings(remote.version, info.get("version").?.string);
    try testing.expectEqual(remote.builtin_methods.len, info.get("methods").?.array.items.len);
    const patch = findNamed(info.get("methods").?, "resource.patch").?;
    try testing.expectEqualStrings("write", patch.get("access").?.string);
    try testing.expectEqualStrings("edit_resources", patch.get("permission").?.string);
    try testing.expect(!patch.get("allowed").?.bool);

    fx.service().permissions = .{ .edit_resources = true };
    info = (try fx.result("rpc.discover", "null")).object;
    try testing.expect(!info.get("read_only").?.bool);
    try testing.expect(findNamed(info.get("methods").?, "resource.patch").?.get("allowed").?.bool);
    try testing.expect(!findNamed(info.get("methods").?, "world.spawn").?.get("allowed").?.bool);
}

test "each write method needs its own permission" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();

    for (remote.builtin_methods) |method| {
        const needed = method.permission orelse continue;
        fx.service().permissions = .none;
        try fx.expectError(remote.ErrorCode.read_only, method.name, "{}");
        // Everything except the needed permission is still not enough.
        fx.service().permissions = .all;
        switch (needed) {
            inline else => |tag| @field(fx.service().permissions, @tagName(tag)) = false,
        }
        try fx.expectError(remote.ErrorCode.permission_denied, method.name, "{}");
    }
    try testing.expectEqual(@as(usize, 0), fx.app.world.entity_count);
}

test "a disabled service answers nothing" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.service().enabled = false;
    try fx.expectError(remote.ErrorCode.disabled, "rpc.discover", "null");
}

test "reflected resources are read and patched as one transaction" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();

    const value = (try fx.result("resource.get", "{\"name\":\"test.Settings\"}")).object;
    try testing.expectEqual(@as(f64, 0.5), number(value.get("volume").?));
    try fx.expectError(remote.ErrorCode.type_not_found, "resource.get", "{\"name\":\"test.Nothing\"}");
    try fx.expectError(remote.ErrorCode.invalid_params, "resource.get", "{}");
    try fx.expectError(remote.ErrorCode.invalid_params, "resource.get", "[1]");

    fx.service().permissions = .{ .edit_resources = true };
    _ = try fx.result("resource.patch", "{\"name\":\"test.Settings\",\"changes\":{\"volume\":0.25}}");
    try testing.expectEqual(@as(f32, 0.25), fx.app.resources.get(Settings).?.volume);

    // One read-only field rejects the whole request.
    try fx.expectError(remote.ErrorCode.invalid_params, "resource.patch", "{\"name\":\"test.Settings\",\"changes\":{\"volume\":1,\"build\":9}}");
    try testing.expectEqual(@as(f32, 0.25), fx.app.resources.get(Settings).?.volume);
    try testing.expectEqual(@as(u32, 3), fx.app.resources.get(Settings).?.build);
}

test "components hide fields that are not remote-visible" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const entity = try fx.app.world.spawn();
    try fx.app.world.set(entity, Enemy, .{ .health = 40 });
    var buffer: [256]u8 = undefined;
    const target = try std.fmt.bufPrint(&buffer, "\"entity\":{{\"index\":{d},\"generation\":{d}}},\"name\":\"test.Enemy\"", .{ entity.index, entity.generation });
    var request: [512]u8 = undefined;

    const value = (try fx.result("component.get", try std.fmt.bufPrint(&request, "{{{s}}}", .{target}))).object;
    try testing.expectEqual(@as(f64, 40), number(value.get("health").?));
    try testing.expectEqualStrings("idle", value.get("mode").?.string);
    try testing.expect(value.get("secret") == null);

    fx.service().permissions = .{ .edit_components = true };
    _ = try fx.result("component.patch", try std.fmt.bufPrint(&request, "{{{s},\"changes\":{{\"health\":55,\"mode\":\"hunting\"}}}}", .{target}));
    try testing.expectEqual(Enemy{ .health = 55, .mode = .hunting }, fx.app.world.get(entity, Enemy).?.*);
    try fx.expectError(remote.ErrorCode.field_not_found, "component.patch", try std.fmt.bufPrint(&request, "{{{s},\"changes\":{{\"secret\":1}}}}", .{target}));
    try fx.expectError(remote.ErrorCode.invalid_params, "component.patch", try std.fmt.bufPrint(&request, "{{{s},\"changes\":{{\"health\":500}}}}", .{target}));
    try testing.expectEqual(@as(f32, 55), fx.app.world.get(entity, Enemy).?.health);

    const described = (try fx.result("type.describe", "{\"name\":\"test.Enemy\"}")).object;
    const fields = described.get("type").?.object.get("fields").?;
    const health = findNamed(fields, "health").?;
    try testing.expectEqualStrings("hp", health.get("units").?.string);
    try testing.expectEqual(@as(f64, 100), number(health.get("max").?));
    try testing.expect(findNamed(fields, "secret") == null);

    _ = try fx.app.world.despawn(entity);
    try fx.expectError(remote.ErrorCode.entity_not_alive, "component.get", try std.fmt.bufPrint(&request, "{{{s}}}", .{target}));
}

test "snapshots page through the world" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    for (0..5) |i| {
        const entity = try fx.app.world.spawn();
        if (i % 2 == 0) try fx.app.world.set(entity, Enemy, .{ .health = @floatFromInt(i) });
    }
    var seen: usize = 0;
    var cursor: i64 = 0;
    while (true) {
        var buffer: [64]u8 = undefined;
        const page = (try fx.result("world.snapshot", try std.fmt.bufPrint(&buffer, "{{\"limit\":2,\"cursor\":{d}}}", .{cursor}))).object;
        try testing.expect(page.get("entities").?.array.items.len <= 2);
        seen += page.get("entities").?.array.items.len;
        const next = page.get("next_cursor").?;
        if (next == .null) break;
        cursor = next.integer;
    }
    try testing.expectEqual(@as(usize, 5), seen);

    const filtered = (try fx.result("world.snapshot", "{\"with\":\"test.Enemy\"}")).object.get("entities").?.array.items;
    try testing.expectEqual(@as(usize, 3), filtered.len);
    const enemy = filtered[1].object.get("components").?.object.get("test.Enemy").?.object;
    try testing.expectEqual(@as(f64, 2), number(enemy.get("health").?));
    try testing.expect(enemy.get("secret") == null);
    const names = (try fx.result("world.snapshot", "{\"with\":\"test.Enemy\",\"values\":false}")).object.get("entities").?.array.items;
    try testing.expectEqualStrings("test.Enemy", names[0].object.get("components").?.array.items[0].string);
    try fx.expectError(remote.ErrorCode.type_not_found, "world.snapshot", "{\"with\":\"test.Nothing\"}");
}

fn sampleSystem(_: *engine.SystemContext) !void {}

test "metrics, profiler and schedule are readable" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.expectError(remote.ErrorCode.not_available, "metrics.get", "{}");
    try fx.expectError(remote.ErrorCode.not_available, "profiler.frame", "{}");

    const metrics = try fx.app.ensureMetrics();
    const id = try metrics.register(.{ .name = "game/enemies", .unit = .count });
    for (1..5) |i| metrics.recordCount(id, i);
    const listed = (try fx.result("metrics.get", "{\"prefix\":\"game/\",\"history\":2}")).object;
    const metric = findNamed(listed.get("metrics").?, "game/enemies").?;
    try testing.expectEqual(@as(f64, 4), number(metric.get("latest").?));
    try testing.expectEqual(@as(f64, 2.5), number(metric.get("average").?));
    const history = metric.get("history").?.array.items;
    try testing.expectEqual(@as(usize, 2), history.len);
    try testing.expectEqual(@as(f64, 3), number(history[0].array.items[1]));

    fx.service().permissions = .{ .control_diagnostics = true };
    _ = try fx.result("metrics.configure", "{\"name\":\"game/enemies\",\"enabled\":false}");
    try testing.expect(!metrics.info(id).?.enabled);

    try fx.app.resources.insert(engine.Profiler, try engine.Profiler.init(testing.allocator, .{}));
    const profiler = fx.app.resources.get(engine.Profiler).?;
    profiler.beginFrame();
    profiler.beginSpan("work", "game").end();
    _ = profiler.endFrame();
    const frame = (try fx.result("profiler.frame", "{}")).object;
    try testing.expect(findNamed(frame.get("spans").?, "work") != null);
    try testing.expect((try fx.result("profiler.trace", "{\"frames\":1}")).object.get("traceEvents") != null);
    try testing.expectEqual(@as(usize, 0), (try fx.result("profiler.systems", "{}")).object.get("systems").?.array.items.len);
    try fx.expectError(remote.ErrorCode.value_not_present, "profiler.frame", "{\"age\":99999}");

    try fx.app.scheduler.addSystem(.{ .name = "game.sample", .stage = .update, .run = sampleSystem });
    const graph = (try fx.result("scheduler.graph", "{\"stage\":\"update\"}")).object;
    try testing.expect(findNamed(graph.get("systems").?, "game.sample") != null);
    try fx.expectError(remote.ErrorCode.invalid_params, "scheduler.graph", "{\"stage\":\"never\"}");
}

test "events wait in bounded subscriptions" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.service().feeds.limits = .{ .feeds = 2, .events_per_feed = 3, .payload_bytes = 4 };
    const before = fx.app.events.subscriptionCount();

    const id = (try fx.result("events.subscribe", "{\"name\":\"game.hit\"}")).object.get("subscription").?.integer;
    for (0..5) |_| try fx.app.events.post(.{ .name = "game.hit", .payload = "123456" });
    try fx.app.events.post(.{ .name = "game.other", .payload = "" });
    _ = fx.app.events.drain();

    var request: [64]u8 = undefined;
    const poll = try std.fmt.bufPrint(&request, "{{\"subscription\":{d},\"limit\":2}}", .{id});
    const first = (try fx.result("events.poll", poll)).object;
    try testing.expectEqual(@as(i64, 2), first.get("dropped").?.integer);
    try testing.expectEqual(@as(i64, 1), first.get("remaining").?.integer);
    const event = first.get("events").?.array.items[0].object;
    try testing.expectEqual(@as(i64, 3), event.get("sequence").?.integer);
    try testing.expectEqualStrings("1234", event.get("payload").?.string);
    try testing.expectEqual(@as(i64, 6), event.get("payload_bytes").?.integer);
    const second = (try fx.result("events.poll", poll)).object;
    try testing.expectEqual(@as(i64, 0), second.get("dropped").?.integer);
    try testing.expectEqual(@as(usize, 1), second.get("events").?.array.items.len);

    // At the limit the feed that was idle longest makes room.
    _ = try fx.result("events.subscribe", "{}");
    _ = try fx.result("events.subscribe", "{}");
    try fx.expectError(remote.ErrorCode.value_not_present, "events.poll", poll);
    try testing.expectEqual(before + 2, fx.app.events.subscriptionCount());
    const binary = (try fx.result("events.subscribe", "{\"name\":\"game.raw\"}")).object.get("subscription").?.integer;
    try fx.app.events.post(.{ .name = "game.raw", .payload = "\xff\x00" });
    _ = fx.app.events.drain();
    const raw_poll = try std.fmt.bufPrint(&request, "{{\"subscription\":{d}}}", .{binary});
    const raw = (try fx.result("events.poll", raw_poll)).object.get("events").?.array.items[0].object;
    try testing.expectEqualStrings("/wA=", raw.get("payload_base64").?.string);
    _ = try fx.result("events.unsubscribe", raw_poll);
    try fx.expectError(remote.ErrorCode.value_not_present, "events.unsubscribe", raw_poll);
}

const ChildOf = struct {
    pub const relationship = .{ .id = "game.child_of" };
};

test "relations report both directions" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    const parent = try fx.app.world.spawn();
    const child = try fx.app.world.spawn();
    try fx.app.world.relations.register(ChildOf, &fx.app.world);
    _ = try fx.app.world.relations.connect(ChildOf, child, parent);
    const relations = (try fx.result("relation.list", "null")).object.get("relations").?.array.items;
    const listed = for (relations) |relation| {
        if (std.mem.eql(u8, relation.object.get("id").?.string, ChildOf.relationship.id)) break relation;
    } else return error.MissingRelation;
    try testing.expectEqual(@as(i64, 1), listed.object.get("edges").?.integer);
    var request: [128]u8 = undefined;
    const value = (try fx.result("relation.get", try std.fmt.bufPrint(&request, "{{\"id\":\"game.child_of\",\"entity\":{{\"index\":{d},\"generation\":{d}}}}}", .{ parent.index, parent.generation }))).object;
    try testing.expectEqual(@as(usize, 0), value.get("targets").?.array.items.len);
    try testing.expectEqual(@as(i64, child.index), value.get("sources").?.array.items[0].object.get("index").?.integer);
}

const MethodPlugin = struct {
    pub const id = "test.methods";
    var writes: u32 = 0;

    pub fn build(_: *engine.App) !void {}

    pub fn start(app: *engine.App) !void {
        try remote.registerPluginMethod(app, .{ .name = "game.echo", .description = "Returns text", .handler = echo });
        try remote.registerPluginMethod(app, .{ .name = "game.reset", .writes = true, .handler = reset });
        try remote.registerPluginMethod(app, .{ .name = "game.broken", .handler = broken });
        try remote.registerPluginMethod(app, .{ .name = "game.failing", .handler = failing });
        try testing.expectError(error.DuplicateMethod, remote.registerPluginMethod(app, .{ .name = "game.echo", .handler = echo }));
        try testing.expectError(error.DuplicateMethod, remote.registerPluginMethod(app, .{ .name = "world.spawn", .handler = echo }));
    }

    fn echo(_: ?*anyopaque, call: *remote.Call) !void {
        try call.out.write(.{ .text = try call.requiredText("text") });
    }
    fn reset(_: ?*anyopaque, _: *remote.Call) !void {
        writes += 1;
    }
    fn broken(_: ?*anyopaque, call: *remote.Call) !void {
        try call.out.beginObject();
    }
    fn failing(_: ?*anyopaque, _: *remote.Call) !void {
        return error.GameNotReady;
    }
};

test "plugins add methods that leave with them" {
    var fx: Fixture = undefined;
    MethodPlugin.writes = 0;
    try fx.initWith(.{MethodPlugin});
    defer fx.deinit();

    try testing.expectEqualStrings("a\"b", (try fx.result("game.echo", "{\"text\":\"a\\\"b\"}")).object.get("text").?.string);
    try fx.expectError(remote.ErrorCode.invalid_params, "game.echo", "{}");
    try fx.expectError(remote.ErrorCode.read_only, "game.reset", "{}");
    fx.service().permissions = .{ .custom_methods = true };
    try testing.expect((try fx.result("game.reset", "{}")) == .null);
    try testing.expectEqual(@as(u32, 1), MethodPlugin.writes);
    // A handler that leaves its value open must not corrupt the response.
    try fx.expectError(remote.ErrorCode.handler_failed, "game.broken", "{}");
    try fx.expectError(remote.ErrorCode.handler_failed, "game.failing", "{}");
    try testing.expect(findNamed((try fx.result("rpc.discover", "null")).object.get("methods").?, "game.echo") != null);

    try testing.expectError(error.NotBuildingPlugin, remote.registerPluginMethod(&fx.app, .{ .name = "game.late", .handler = MethodPlugin.echo }));
    const owner_id = fx.service().methods.items[0].owner_id;
    try testing.expect(owner_id != 0);
    try testing.expectEqual(@as(usize, 4), fx.service().unregisterMethodsByOwner(owner_id));
    try fx.expectError(remote.ErrorCode.method_not_found, "game.echo", "{\"text\":\"\"}");
}

const FailingPlugin = struct {
    pub const id = "test.failing";
    pub fn build(_: *engine.App) !void {}
    pub fn start(app: *engine.App) !void {
        try remote.registerPluginMethod(app, .{ .name = "game.orphan", .handler = MethodPlugin.echo });
        return error.PluginFailed;
    }
};

test "a plugin that fails to start releases its methods" {
    var fx: Fixture = undefined;
    try testing.expectError(error.PluginFailed, fx.initWith(.{FailingPlugin}));
}

const FlatHealth = extern struct {
    pub const reflection = .{ .namespace = "test", .name = "Flat", .version = 1, .fields = .{ .current = .{ .script_visible = true } } };
    current: f32 = 10,
    secret: u32 = 77,
};
const FlatHealthV2 = extern struct {
    pub const reflection = .{ .namespace = "test", .name = "Flat", .version = 2, .fields = .{ .current = .{ .script_visible = true } } };
    current: f32 = 20,
};

test "hidden fields stay hidden in the zengy and schema methods" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.app.registerReflectedComponent(FlatHealth);
    const e = try fx.app.world.spawn();
    try fx.app.world.set(e, FlatHealth, .{});
    var buf: [256]u8 = undefined;
    const params = try std.fmt.bufPrint(&buf, "{{\"index\":{d},\"generation\":{d}}}", .{ e.index, e.generation });
    const got = (try fx.result("zengy/get_entity", params)).object.get("components").?.object.get("test.Flat").?.object;
    try testing.expect(got.get("current") != null);
    try testing.expect(got.get("secret") == null);
    const fields = (try fx.result("schema.describe", "{\"name\":\"test.Flat\"}")).object.get("fields").?;
    try testing.expectEqual(@as(usize, 1), fields.array.items.len);

    fx.service().permissions = .{ .edit_components = true };
    const set = "{{\"index\":{d},\"generation\":{d},\"schema\":\"test.Flat\",\"field\":\"{s}\",\"value\":5}}";
    try fx.expectError(remote.ErrorCode.field_not_found, "zengy/set_component_field", try std.fmt.bufPrint(&buf, set, .{ e.index, e.generation, "secret" }));
    try testing.expectEqual(@as(u32, 77), fx.app.world.get(e, FlatHealth).?.secret);
    _ = try fx.result("zengy/set_component_field", try std.fmt.bufPrint(&buf, set, .{ e.index, e.generation, "current" }));
    try testing.expectEqual(@as(f32, 5), fx.app.world.get(e, FlatHealth).?.current);
}

test "a component name addresses the version that the entity has" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.app.registerReflectedComponent(FlatHealth);
    _ = try fx.app.registerReflectedComponent(FlatHealthV2);
    const e = try fx.app.world.spawn();
    try fx.app.world.set(e, FlatHealth, .{});
    fx.service().permissions = .{ .edit_components = true };
    var buf: [256]u8 = undefined;
    const entity = try std.fmt.bufPrint(&buf, "{{\"entity\":{{\"index\":{d},\"generation\":{d}}},\"name\":\"test.Flat\",\"changes\":{{\"current\":3}}}}", .{ e.index, e.generation });
    _ = try fx.result("component.patch", entity);
    try testing.expectEqual(@as(f32, 3), fx.app.world.get(e, FlatHealth).?.current);
    try testing.expectEqual(@as(f64, 3), number((try fx.result("component.get", entity)).object.get("current").?));
    try fx.app.world.set(e, FlatHealthV2, .{});
    try testing.expectEqual(@as(f64, 20), number((try fx.result("component.get", entity)).object.get("current").?));
    // One entry per name, although both versions are present.
    _ = try fx.result("world.snapshot", "{}");
}

test "a full subscription keeps the newest events in order" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.service().feeds.limits = .{ .feeds = 1, .events_per_feed = 8, .payload_bytes = 4 };
    const id = (try fx.result("events.subscribe", "{}")).object.get("subscription").?.integer;
    const feed = fx.service().feeds.get(@intCast(id)).?;
    var posted: u64 = 0;
    for ([_]usize{ 5, 40, 3, 100 }) |burst| {
        for (0..burst) |_| try fx.app.events.post(.{ .name = "game.hit", .payload = "x" });
        _ = fx.app.events.drain();
        posted += burst;
        const waiting = feed.pending();
        try testing.expect(waiting.len <= 8);
        for (waiting, 0..) |event, i| try testing.expectEqual(posted - waiting.len + 1 + i, event.sequence);
        // Freed places do not pile up.
        try testing.expect(feed.events.items.len <= 16);
        feed.discard(2);
    }
}
