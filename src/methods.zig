//! Methods beyond the 0.2 protocol: discovery, metrics, profiling, snapshots, reflected values, relations,
//! schedules and events. Handlers follow the `protocol.Handler` contract.

const std = @import("std");
const engine = @import("engine");
const remote = @import("remote.zig");
const protocol = @import("protocol.zig");

const Call = protocol.Call;
const ErrorCode = protocol.ErrorCode;

/// `rpc.discover`: every method this service answers, and what the client may do.
pub fn discover(_: ?*anyopaque, call: *Call) !void {
    const service = call.service;
    try call.out.beginObject();
    try call.field("name", "zengy.remote");
    try call.field("version", remote.version);
    try call.field("protocol", "jsonrpc-2.0");
    try call.field("read_only", service.permissions.isReadOnly());
    try call.field("permissions", service.permissions);
    try call.out.objectField("features");
    try call.out.write(.{
        .metrics = call.app.resources.contains(engine.MetricsRegistry),
        .profiler = call.app.resources.contains(engine.Profiler),
        .simulation_control = if (service.integration) |hooks| hooks.simulation_control != null else false,
    });
    try call.out.objectField("methods");
    try call.out.beginArray();
    for (remote.builtin_methods) |method| {
        try writeMethod(call, method.name, method.description, method.permission);
    }
    for (service.methods.items) |method| {
        try writeMethod(call, method.name, method.description, if (method.writes) .custom_methods else null);
    }
    try call.out.endArray();
    try call.out.endObject();
}

fn writeMethod(call: *Call, name: []const u8, description: []const u8, permission: ?protocol.Permission) !void {
    try call.out.beginObject();
    try call.field("name", name);
    try call.field("description", description);
    try call.field("access", if (permission == null) "read" else "write");
    if (permission) |needed| try call.field("permission", @tagName(needed));
    try call.field("allowed", if (permission) |needed| call.service.permissions.grants(needed) else true);
    try call.out.endObject();
}

fn requireMetrics(call: *Call) !*engine.MetricsRegistry {
    return call.app.resources.get(engine.MetricsRegistry) orelse
        call.fail(ErrorCode.not_available, "The app has no metrics registry", .{});
}

fn requireProfiler(call: *Call) !*engine.Profiler {
    return call.app.resources.get(engine.Profiler) orelse
        call.fail(ErrorCode.not_available, "The app has no profiler", .{});
}

/// `metrics.get`: statistics of every metric, or of those whose name starts with `prefix`.
pub fn metricsGet(_: ?*anyopaque, call: *Call) !void {
    const registry = try requireMetrics(call);
    const prefix = try call.text("prefix") orelse "";
    const history: usize = @intCast(try call.count("history", 0, 4096));
    try call.out.beginObject();
    try call.numberField("time_s", registry.now_s);
    try call.field("enabled", registry.enabled);
    try call.out.objectField("metrics");
    try call.out.beginArray();
    var it = registry.iterator();
    while (it.next()) |info| {
        if (!std.mem.startsWith(u8, info.name, prefix)) continue;
        const stats = registry.stats(info.id).?;
        try call.out.beginObject();
        try call.field("name", info.name);
        try call.field("unit", @tagName(info.unit));
        try call.field("description", info.description);
        try call.field("enabled", info.enabled);
        try call.field("samples", stats.total_samples);
        if (stats.retained > 0) {
            try call.numberField("latest", stats.latest);
            try call.numberField("smoothed", stats.smoothed);
            try call.numberField("average", stats.average);
            try call.numberField("minimum", stats.minimum);
            try call.numberField("maximum", stats.maximum);
            inline for (.{ .{ "p50", 0.5 }, .{ "p95", 0.95 }, .{ "p99", 0.99 } }) |entry| {
                if (try registry.percentile(call.allocator, info.id, entry[1])) |value| try call.numberField(entry[0], value);
            }
        }
        if (history > 0) {
            try call.out.objectField("history");
            try call.out.beginArray();
            var samples = registry.history(info.id);
            var skip = stats.retained -| history;
            while (samples.next()) |sample| {
                if (skip > 0) {
                    skip -= 1;
                    continue;
                }
                try call.out.write([2]f64{ sample.time_s, sample.value });
            }
            try call.out.endArray();
        }
        try call.out.endObject();
    }
    try call.out.endArray();
    try call.out.endObject();
}

/// `metrics.configure`: collection switch of all metrics, or switch and interval of one.
pub fn metricsConfigure(_: ?*anyopaque, call: *Call) !void {
    const registry = try requireMetrics(call);
    const name = try call.text("name") orelse {
        registry.enabled = try call.flag("enabled", registry.enabled);
        return writeOk(call);
    };
    const id = registry.find(name) orelse return call.fail(ErrorCode.type_not_found, "Metric not found", .{});
    if (try call.param("interval_s")) |value| {
        const seconds: f64 = switch (value) {
            .float => |v| v,
            .integer => |v| @floatFromInt(v),
            else => return call.fail(ErrorCode.invalid_params, "interval_s must be a number", .{}),
        };
        if (!registry.setInterval(id, seconds)) return call.fail(ErrorCode.invalid_params, "interval_s must not be negative", .{});
    }
    if (try call.param("enabled") != null) _ = registry.setMetricEnabled(id, try call.flag("enabled", true));
    try writeOk(call);
}

/// `profiler.frame`: spans of one completed frame. `age` 0 is the newest.
pub fn profilerFrame(_: ?*anyopaque, call: *Call) !void {
    const profiler = try requireProfiler(call);
    const age: usize = @intCast(try call.count("age", 0, std.math.maxInt(u32)));
    const frame = try profiler.copyFrame(call.allocator, age) orelse
        return call.fail(ErrorCode.value_not_present, "The profiler does not retain that frame", .{});
    try call.out.beginObject();
    try call.field("index", frame.index);
    try call.field("duration_ns", frame.duration_ns);
    try call.field("dropped_spans", frame.dropped);
    try call.out.objectField("spans");
    try call.out.beginArray();
    for (frame.spans) |*span| {
        try call.out.beginObject();
        try call.field("name", span.name());
        try call.field("category", span.category());
        try call.field("track", @tagName(span.track));
        try call.field("thread", span.thread_id);
        try call.field("depth", span.depth);
        try call.field("start_ns", span.start_ns -| frame.start_ns);
        try call.field("duration_ns", span.duration_ns);
        try call.out.endObject();
    }
    try call.out.endArray();
    try call.out.endObject();
}

/// `profiler.systems`: run time of every system, slowest average first.
pub fn profilerSystems(_: ?*anyopaque, call: *Call) !void {
    const profiler = try requireProfiler(call);
    var timings = try profiler.systemTimings(call.allocator);
    defer timings.deinit();
    const limit: usize = @intCast(try call.count("limit", timings.entries.len, timings.entries.len));
    try call.out.beginObject();
    try call.out.objectField("systems");
    try call.out.beginArray();
    for (timings.entries[0..limit]) |entry| {
        try call.out.beginObject();
        try call.field("name", entry.name);
        try call.field("runs", entry.timing.runs);
        try call.field("last_ns", entry.timing.last_ns);
        try call.field("max_ns", entry.timing.max_ns);
        try call.numberField("average_ns", entry.timing.averageNs());
        try call.numberField("smoothed_ns", entry.timing.smoothed_ns);
        try call.out.endObject();
    }
    try call.out.endArray();
    try call.out.endObject();
}

/// `profiler.trace`: Trace Event Format JSON of the newest frames, for Perfetto or `chrome://tracing`.
pub fn profilerTrace(_: ?*anyopaque, call: *Call) !void {
    const profiler = try requireProfiler(call);
    const frames: usize = @intCast(try call.count("frames", 60, 1000));
    // The trace is a complete JSON value, so it can be written in place of the next value.
    try call.out.beginWriteRaw();
    try profiler.writeChromeTrace(call.allocator, call.out.writer, frames);
    call.out.endWriteRaw();
}

/// `profiler.configure`: starts or stops span recording.
pub fn profilerConfigure(_: ?*anyopaque, call: *Call) !void {
    const profiler = try requireProfiler(call);
    profiler.setEnabled(try call.flag("enabled", profiler.isEnabled()));
    if (try call.flag("reset", false)) profiler.reset();
    try writeOk(call);
}

fn writeOk(call: *Call) !void {
    try call.out.write(.{ .ok = true });
}

/// `world.snapshot`: entities with their component values, in pages. Continue with the returned `next_cursor`.
/// Pages read at different frames may differ; compare `frame`.
pub fn worldSnapshot(_: ?*anyopaque, call: *Call) !void {
    const app = call.app;
    const cursor: usize = @intCast(try call.count("cursor", 0, std.math.maxInt(u32)));
    const limit: usize = @intCast(try call.count("limit", 100, 1000));
    const values = try call.flag("values", true);
    var required: ?engine.ComponentTypeId = null;
    if (try call.text("with")) |name| {
        required = remote.componentTypeId(app, name) orelse return call.fail(ErrorCode.type_not_found, "Unknown component {s}", .{name});
    }
    try call.out.beginObject();
    try call.field("frame", app.diagnostics.frame_count);
    try call.field("entity_count", app.world.entity_count);
    try call.out.objectField("entities");
    try call.out.beginArray();
    var written: usize = 0;
    var index = cursor;
    const total = app.world.alive_flags.items.len;
    while (index < total and written < limit) : (index += 1) {
        if (!app.world.alive_flags.items[index]) continue;
        const handle: engine.EntityHandle = .{ .index = @intCast(index), .generation = app.world.generations.items[index] };
        if (required) |type_id| if (!app.world.hasRaw(handle, type_id)) continue;
        written += 1;
        try call.out.beginObject();
        try call.out.objectField("entity");
        try call.writeEntity(handle);
        try call.out.objectField("components");
        if (values) try writeComponentValues(call, handle) else try writeComponentNames(call, handle);
        try call.out.endObject();
    }
    try call.out.endArray();
    try call.out.objectField("next_cursor");
    if (index < total) try call.out.write(index) else try call.out.write(null);
    try call.out.endObject();
}

fn writeComponentNames(call: *Call, handle: engine.EntityHandle) !void {
    try call.out.beginArray();
    var it = call.app.types.schemas.valueIterator();
    while (it.next()) |schema| {
        if (!isLatest(call.app, schema.*) or !call.app.world.hasRaw(handle, schema.component_type_id)) continue;
        try call.out.write(try fullName(call, schema.*));
    }
    for (call.app.introspection.list()) |*info| {
        if (info.kind != .component or call.app.types.getByName(info.name) != null) continue;
        if (call.app.introspection.find(.component, info.name) != info) continue;
        if (call.app.introspection.exists(call.app, .{ .component = .{ .entity = handle, .name = info.name } })) try call.out.write(info.name);
    }
    try call.out.endArray();
}

/// Reflected components appear as `component.get` shows them. Components with only a flat schema, such as those of C
/// plugins and scripts, declare no visibility and appear in full.
fn writeComponentValues(call: *Call, handle: engine.EntityHandle) !void {
    try call.out.beginObject();
    for (call.app.introspection.list()) |*info| {
        if (info.kind != .component) continue;
        // Versions of one type share the name, which addresses the version that the entity has.
        if (call.app.introspection.find(.component, info.name) != info) continue;
        const target: engine.introspection.Target = .{ .component = .{ .entity = handle, .name = info.name } };
        if (!call.app.introspection.exists(call.app, target)) continue;
        try call.out.objectField(info.name);
        try writeReflected(call, target);
    }
    var it = call.app.types.schemas.valueIterator();
    while (it.next()) |schema| {
        if (!isLatest(call.app, schema.*)) continue;
        const name = try fullName(call, schema.*);
        if (call.app.introspection.find(.component, name) != null) continue;
        const bytes = call.app.world.getRawConst(handle, schema.component_type_id) orelse continue;
        try call.out.objectField(name);
        try call.out.beginObject();
        for (schema.fields) |field| {
            try call.out.objectField(field.name);
            try writeFieldValue(call, try engine.TypeRegistry.getField(schema.*, bytes, field.name));
        }
        try call.out.endObject();
    }
    try call.out.endObject();
}

fn isLatest(app: *engine.App, schema: engine.reflection.ComponentSchema) bool {
    return app.types.latest_version.get(schema.stable_id) == schema.version;
}

fn fullName(call: *Call, schema: engine.reflection.ComponentSchema) ![]const u8 {
    return std.fmt.allocPrint(call.allocator, "{s}.{s}", .{ schema.namespace, schema.name });
}

fn writeFieldValue(call: *Call, value: engine.reflection.FieldValue) !void {
    switch (value) {
        .f32_t => |v| if (std.math.isFinite(v)) try call.out.write(v) else try call.out.write(null),
        .f64_t => |v| if (std.math.isFinite(v)) try call.out.write(v) else try call.out.write(null),
        inline .vec2_t, .vec3_t, .vec4_t => |v| {
            try call.out.beginArray();
            for (v) |part| if (std.math.isFinite(part)) try call.out.write(part) else try call.out.write(null);
            try call.out.endArray();
        },
        .entity_ref_t => |handle| try call.writeEntity(handle),
        .fixed_str64_t => |bytes| {
            const text = std.mem.sliceTo(&bytes, 0);
            if (std.unicode.utf8ValidateSlice(text)) try call.out.write(text) else try call.out.write(null);
        },
        inline else => |v| try call.out.write(v),
    }
}

fn writeReflected(call: *Call, target: engine.introspection.Target) !void {
    const value = call.app.introspection.read(call.app, call.allocator, target, .remote) catch |err| return reflectionError(call, err);
    try engine.reflection.json.write(&value, call.out);
}

fn reflectionError(call: *Call, err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory => err,
        error.TypeNotReflected => call.fail(ErrorCode.type_not_found, "Type not found", .{}),
        error.ResourceNotFound, error.ComponentNotFound => call.fail(ErrorCode.value_not_present, "Value not present", .{}),
        error.EntityNotAlive => call.fail(ErrorCode.entity_not_alive, "Entity not alive", .{}),
        error.PropertyNotFound => call.fail(ErrorCode.field_not_found, "Property not found", .{}),
        error.EcsExecuting => call.fail(ErrorCode.app_busy, "The app is executing systems", .{}),
        else => call.fail(ErrorCode.invalid_params, "Edit rejected: {s}", .{@errorName(err)}),
    };
}

/// `type.list`: reflected components and resources.
pub fn typeList(_: ?*anyopaque, call: *Call) !void {
    try call.out.beginObject();
    try call.out.objectField("types");
    try call.out.beginArray();
    for (call.app.introspection.list()) |*info| {
        try call.out.write(.{ .name = info.name, .kind = @tagName(info.kind), .version = info.version, .owner = info.owner_id });
    }
    try call.out.endArray();
    try call.out.endObject();
}

/// `type.describe`: fields, nested types, bounds and labels of one reflected type.
pub fn typeDescribe(_: ?*anyopaque, call: *Call) !void {
    const name = try call.requiredText("name");
    const kind = if (try call.text("kind")) |text|
        std.meta.stringToEnum(engine.introspection.Kind, text) orelse return call.fail(ErrorCode.invalid_params, "kind must be component or resource", .{})
    else
        null;
    const registry = &call.app.introspection;
    const info = (if (kind) |wanted| registry.find(wanted, name) else registry.find(.component, name) orelse registry.find(.resource, name)) orelse
        return call.fail(ErrorCode.type_not_found, "Type not found", .{});
    try call.out.beginObject();
    try call.field("name", info.name);
    try call.field("kind", @tagName(info.kind));
    try call.field("version", info.version);
    try call.out.objectField("type");
    try writeDescriptor(call, info.remote_descriptor);
    try call.out.endObject();
}

fn writeDescriptor(call: *Call, desc: *const engine.reflection.native.TypeDescriptor) !void {
    try call.out.beginObject();
    try call.field("kind", @tagName(desc.kind));
    if (desc.bits > 0) try call.field("bits", desc.bits);
    if (desc.kind == .array) try call.field("length", desc.len);
    if (desc.enum_names.len > 0) try call.field("values", desc.enum_names);
    if (desc.child) |child| {
        try call.out.objectField("child");
        try writeDescriptor(call, child);
    }
    if (desc.kind == .structure) {
        try call.out.objectField("fields");
        try call.out.beginArray();
        for (desc.fields) |*field| {
            try call.out.beginObject();
            try call.field("name", field.name);
            if (field.metadata.label) |label| try call.field("label", label);
            if (field.metadata.units) |units| try call.field("units", units);
            if (field.metadata.range) |range| try call.field("range", range);
            if (field.policy.min) |min| try call.field("min", min);
            if (field.policy.max) |max| try call.field("max", max);
            try call.field("writable", !field.policy.read_only and field.policy.editable and !field.policy.transient);
            try call.out.objectField("type");
            try writeDescriptor(call, field.type_desc);
            try call.out.endObject();
        }
        try call.out.endArray();
    }
    if (desc.kind == .tagged_union) {
        try call.out.objectField("variants");
        try call.out.beginArray();
        for (desc.variants) |*variant| {
            try call.out.beginObject();
            try call.field("name", variant.name);
            if (variant.type_desc) |payload| {
                try call.out.objectField("type");
                try writeDescriptor(call, payload);
            }
            try call.out.endObject();
        }
        try call.out.endArray();
    }
    try call.out.endObject();
}

/// `resource.get`: remote-visible fields of a reflected resource.
pub fn resourceGet(_: ?*anyopaque, call: *Call) !void {
    try writeReflected(call, .{ .resource = try call.requiredText("name") });
}

/// `component.get`: remote-visible fields of a reflected component.
pub fn componentGet(_: ?*anyopaque, call: *Call) !void {
    const entity = try call.entity("entity");
    try writeReflected(call, .{ .component = .{ .entity = entity, .name = try call.requiredText("name") } });
}

/// `resource.patch`: applies all of `changes`, an object of path and value, or none.
pub fn resourcePatch(_: ?*anyopaque, call: *Call) !void {
    try patch(call, .{ .resource = try call.requiredText("name") });
}

/// `component.patch`: like `resource.patch`, for one component of an entity.
pub fn componentPatch(_: ?*anyopaque, call: *Call) !void {
    // An edit hook must see every component edit, and it only understands flat fields.
    if (call.service.integration) |hooks| if (hooks.edit_field != null) {
        return call.fail(ErrorCode.not_available, "The application routes component edits through zengy/set_component_field", .{});
    };
    const entity = try call.entity("entity");
    try patch(call, .{ .component = .{ .entity = entity, .name = try call.requiredText("name") } });
}

fn patch(call: *Call, target: engine.introspection.Target) !void {
    const info = call.app.introspection.resolve(call.app, target) orelse return call.fail(ErrorCode.type_not_found, "Type not found", .{});
    const changes = try call.param("changes") orelse return call.fail(ErrorCode.invalid_params, "changes is required", .{});
    if (changes != .object) return call.fail(ErrorCode.invalid_params, "changes must map property paths to values", .{});
    const entries = try call.allocator.alloc(engine.reflection.patch.Entry, changes.object.count());
    for (changes.object.keys(), changes.object.values(), entries) |path, json, *entry| {
        const access = engine.reflection.patch.resolve(info.remote_descriptor, path) catch |err| return reflectionError(call, err);
        entry.* = .{
            .path = path,
            .value = engine.reflection.json.parse(call.allocator, access.type_desc, json) catch |err| return reflectionError(call, err),
        };
    }
    call.app.introspection.patch(call.app, target, .remote, entries) catch |err| return reflectionError(call, err);
    try writeOk(call);
}

/// `relation.list`: every registered relation, the scene hierarchy included.
pub fn relationList(_: ?*anyopaque, call: *Call) !void {
    const relations = try call.app.world.relations.listRelations(call.allocator);
    try call.out.beginObject();
    try call.out.objectField("relations");
    try call.out.beginArray();
    for (relations) |relation| try call.out.write(.{ .id = relation.id, .edges = relation.edge_count });
    try call.out.endArray();
    try call.out.endObject();
}

/// `relation.get`: what an entity points to, and what points to it. In a hierarchy, `targets` holds the parent and
/// `sources` the children.
pub fn relationGet(_: ?*anyopaque, call: *Call) !void {
    const id = try call.requiredText("id");
    const entity = try call.entity("entity");
    const relations = &call.app.world.relations;
    const known = for (try relations.listRelations(call.allocator)) |relation| {
        if (std.mem.eql(u8, relation.id, id)) break true;
    } else false;
    if (!known) return call.fail(ErrorCode.type_not_found, "Relation not found", .{});
    try call.out.beginObject();
    inline for (.{ .targets, .sources }) |direction| {
        var related: std.ArrayList(engine.EntityHandle) = .empty;
        try relations.appendRelated(call.allocator, id, entity, direction, &related);
        try call.out.objectField(@tagName(direction));
        try call.out.beginArray();
        for (related.items) |handle| try call.writeEntity(handle);
        try call.out.endArray();
    }
    try call.out.endObject();
}

/// `scheduler.graph`: systems of a stage with access, resolved order, parallel batches and dependencies.
pub fn schedulerGraph(_: ?*anyopaque, call: *Call) !void {
    const name = try call.requiredText("stage");
    const stage = std.meta.stringToEnum(engine.Stage, name) orelse return call.fail(ErrorCode.invalid_params, "Unknown stage {s}", .{name});
    var snapshot = try call.app.scheduleSnapshot(call.allocator, stage);
    defer snapshot.deinit();
    try call.out.beginObject();
    try call.field("stage", name);
    try call.field("parallel", snapshot.parallel);
    try call.out.objectField("systems");
    try call.out.beginArray();
    for (snapshot.systems) |system| {
        try call.out.write(.{
            .name = system.name,
            .owner = system.owner_id,
            .enabled = system.enabled,
            .exclusive = system.exclusive,
            .thread = @tagName(system.thread_affinity),
            .sets = system.sets,
            .reads = system.reads,
            .writes = system.writes,
        });
    }
    try call.out.endArray();
    try call.field("order", snapshot.order);
    try call.out.objectField("batches");
    try call.out.beginArray();
    for (0..snapshot.batchCount()) |i| try call.out.write(snapshot.batch(i));
    try call.out.endArray();
    try call.field("edges", snapshot.edges);
    try call.out.endObject();
}

/// `events.subscribe`: starts copying bus events for this client and returns the subscription to poll.
pub fn eventsSubscribe(_: ?*anyopaque, call: *Call) !void {
    const name = try call.text("name") orelse "*";
    const feed = call.service.feeds.open(call.app, remote.MODULE_OWNER_ID, name) catch |err| switch (err) {
        error.FeedsDisabled => return call.fail(ErrorCode.not_available, "Event subscriptions are switched off", .{}),
        else => return err,
    };
    try call.out.write(.{ .subscription = feed.id, .capacity = feed.limits.events_per_feed });
}

/// `events.poll`: takes the oldest waiting events. `dropped` counts events lost since the last poll.
pub fn eventsPoll(_: ?*anyopaque, call: *Call) !void {
    const id = try call.count("subscription", 0, std.math.maxInt(u64));
    const feed = call.service.feeds.get(id) orelse return call.fail(ErrorCode.value_not_present, "Subscription not found", .{});
    const n: usize = @intCast(try call.count("limit", 100, feed.pending().len));
    try call.out.beginObject();
    try call.field("dropped", feed.dropped);
    try call.out.objectField("events");
    try call.out.beginArray();
    for (feed.pending()[0..n]) |event| {
        try call.out.beginObject();
        try call.field("sequence", event.sequence);
        try call.field("frame", event.frame);
        try call.textField("name", event.name);
        try call.textField("payload", event.payload);
        if (event.payload_len > event.payload.len) try call.field("payload_bytes", event.payload_len);
        try call.field("entity", event.entity_handle);
        try call.out.endObject();
    }
    try call.out.endArray();
    try call.field("remaining", feed.pending().len - n);
    try call.out.endObject();
    feed.discard(n);
    feed.dropped = 0;
}

/// `events.unsubscribe`: ends a subscription.
pub fn eventsUnsubscribe(_: ?*anyopaque, call: *Call) !void {
    const id = try call.count("subscription", 0, std.math.maxInt(u64));
    if (!call.service.feeds.close(call.app, id)) return call.fail(ErrorCode.value_not_present, "Subscription not found", .{});
    try writeOk(call);
}
