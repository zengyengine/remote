//! Remote JSON-RPC Inspector Protocol (`official.remote`).
//!
//! Exposes live ECS inspection, component editing, profiler pass timings,
//! panel listing, and pointer focus over JSON-RPC 2.0 (`engine.remote/1`).
//! Applications can attach an optional `RemoteIntegration` to route edits
//! through their own history and to publish panel descriptions.

const std = @import("std");
const engine = @import("engine");
const dev_tools = @import("dev_tools");
const picking = @import("picking");
const log_pkg = @import("log");

/// Owner ID used when registering `official.remote` services.
pub const MODULE_OWNER_ID: u64 = 2044;

/// An already validated reflected field edit handed to an attached integration.
pub const FieldEditRequest = struct {
    entity: engine.EntityHandle,
    schema_id: engine.reflection.SchemaId,
    /// Borrowed; valid only for the duration of the callback.
    field_name: []const u8,
    value: engine.reflection.FieldValue,
};

/// A panel description handed to a `PanelVisitor`. Strings are borrowed for the visit only.
pub const PanelView = struct {
    id: []const u8,
    title: []const u8,
    open: bool,
};

/// Synchronous callback receiving one `PanelView` per panel.
pub const PanelVisitor = struct {
    context: *anyopaque,
    visit: *const fn (context: *anyopaque, panel: PanelView) anyerror!void,
};

/// Optional application hooks for `RemoteInspectorService`.
///
/// Callbacks run synchronously on the thread that calls `handleRequest`, and only for
/// explicit RPC requests. Implementations must resolve any application state through
/// `app` at call time rather than caching pointers to removable resources.
pub const RemoteIntegration = struct {
    context: *anyopaque,
    /// Applies a validated edit. When set it is called exactly once per edit; an error is
    /// propagated and the edit is never retried as a direct write.
    edit_field: ?*const fn (context: *anyopaque, app: *engine.App, request: FieldEditRequest) anyerror!void = null,
    /// Enumerates panels for `zengy/list_panels`.
    visit_panels: ?*const fn (context: *anyopaque, app: *engine.App, visitor: PanelVisitor) anyerror!void = null,
    /// Optional owner-thread simulation controls. Without this hook these methods return an error.
    simulation_control: ?*const fn (context: *anyopaque, app: *engine.App, action: SimulationAction) anyerror!void = null,
};

pub const SimulationAction = enum { pause, resume_simulation, step };

/// Remote inspector service handling JSON-RPC 2.0 inspection & mutation requests.
pub const RemoteInspectorService = struct {
    requests_handled: u64 = 0,
    integration: ?RemoteIntegration = null,
    /// Mutations are denied until the host explicitly enables them.
    read_only: bool = true,
    max_request_bytes: usize = 1024 * 1024,

    pub fn setReadOnly(self: *RemoteInspectorService, read_only: bool) void {
        self.read_only = read_only;
    }

    /// Attaches (or replaces) the optional application integration.
    pub fn setIntegration(self: *RemoteInspectorService, integration: RemoteIntegration) void {
        self.integration = integration;
    }

    /// Detaches the integration; later requests follow the no-integration behavior.
    pub fn clearIntegration(self: *RemoteInspectorService) void {
        self.integration = null;
    }

    /// Processes a JSON-RPC 2.0 request against `app` and returns an owned JSON response.
    pub fn handleRequest(
        self: *RemoteInspectorService,
        app: *engine.App,
        json_req: []const u8,
        allocator: std.mem.Allocator,
    ) ![]u8 {
        self.requests_handled = std.math.add(u64, self.requests_handled, 1) catch std.math.maxInt(u64);
        if (json_req.len > self.max_request_bytes) return writeError(allocator, .{ .null = {} }, -32600, "Request too large");

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_req, .{}) catch {
            return allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}");
        };
        defer parsed.deinit();

        const root = parsed.value;
        if (root != .object) {
            return allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}");
        }

        const id_val = root.object.get("id") orelse std.json.Value{ .null = {} };
        const method_val = root.object.get("method") orelse {
            return writeError(allocator, id_val, -32600, "Missing method");
        };
        if (method_val != .string) {
            return writeError(allocator, id_val, -32600, "Invalid method");
        }
        const method = method_val.string;
        const params = root.object.get("params");

        if (std.mem.eql(u8, method, "zengy/list_entities")) {
            return handleListEntities(app, allocator, id_val, null);
        } else if (std.mem.eql(u8, method, "world.query")) {
            return handleListEntities(app, allocator, id_val, params);
        } else if (std.mem.eql(u8, method, "zengy/get_entity")) {
            return handleGetEntity(app, allocator, id_val, params);
        } else if (std.mem.eql(u8, method, "zengy/set_component_field")) {
            return handleSetField(self, app, allocator, id_val, params);
        } else if (std.mem.eql(u8, method, "zengy/get_profiler")) {
            return handleGetProfiler(app, allocator, id_val);
        } else if (std.mem.eql(u8, method, "zengy/list_panels")) {
            return handleListPanels(self.integration, app, allocator, id_val);
        } else if (std.mem.eql(u8, method, "zengy/get_focus")) {
            return handleGetFocus(app, allocator, id_val);
        } else if (std.mem.eql(u8, method, "zengy/get_logs")) {
            return handleGetLogs(app, allocator, id_val);
        } else if (std.mem.eql(u8, method, "world.spawn")) {
            return handleSpawn(self, app, allocator, id_val);
        } else if (std.mem.eql(u8, method, "world.despawn")) {
            return handleDespawn(self, app, allocator, id_val, params);
        } else if (std.mem.eql(u8, method, "world.insert_component")) {
            return handleInsertComponent(self, app, allocator, id_val, params);
        } else if (std.mem.eql(u8, method, "world.remove_component")) {
            return handleRemoveComponent(self, app, allocator, id_val, params);
        } else if (std.mem.eql(u8, method, "schema.list")) {
            return handleListSchemas(app, allocator, id_val);
        } else if (std.mem.eql(u8, method, "schema.describe")) {
            return handleDescribeSchema(app, allocator, id_val, params);
        } else if (std.mem.eql(u8, method, "scheduler.list_systems")) {
            return handleListSystems(app, allocator, id_val);
        } else if (std.mem.eql(u8, method, "scheduler.get_dependencies")) {
            return handleSystemDependencies(app, allocator, id_val, params);
        } else if (std.mem.eql(u8, method, "scheduler.enable_system") or std.mem.eql(u8, method, "scheduler.disable_system")) {
            return handleSetSystemEnabled(self, app, allocator, id_val, params, std.mem.eql(u8, method, "scheduler.enable_system"));
        } else if (std.mem.eql(u8, method, "diagnostics.get_metrics")) {
            return handleMetrics(self, app, allocator, id_val);
        } else if (std.mem.eql(u8, method, "simulation.pause")) {
            return handleSimulation(self, app, allocator, id_val, .pause);
        } else if (std.mem.eql(u8, method, "simulation.resume")) {
            return handleSimulation(self, app, allocator, id_val, .resume_simulation);
        } else if (std.mem.eql(u8, method, "simulation.step")) {
            return handleSimulation(self, app, allocator, id_val, .step);
        }

        return writeError(allocator, id_val, -32601, "Method not found");
    }
};

fn appendIdJson(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, id_val: std.json.Value) !void {
    switch (id_val) {
        .integer => |i| try buf.print(allocator, "{d}", .{i}),
        .float => |n| if (std.math.isFinite(n)) try buf.print(allocator, "{d}", .{n}) else try buf.appendSlice(allocator, "null"),
        .string => |s| try appendJsonString(buf, allocator, s),
        else => try buf.appendSlice(allocator, "null"),
    }
}

fn appendJsonString(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, value: []const u8) !void {
    try buf.append(allocator, '"');
    for (value) |byte| switch (byte) {
        '"' => try buf.appendSlice(allocator, "\\\""),
        '\\' => try buf.appendSlice(allocator, "\\\\"),
        '\n' => try buf.appendSlice(allocator, "\\n"),
        '\r' => try buf.appendSlice(allocator, "\\r"),
        '\t' => try buf.appendSlice(allocator, "\\t"),
        0...8, 11...12, 14...0x1f => try buf.print(allocator, "\\u00{x:0>2}", .{byte}),
        else => try buf.append(allocator, byte),
    };
    try buf.append(allocator, '"');
}

fn checkWritable(service: *const RemoteInspectorService, allocator: std.mem.Allocator, id_val: std.json.Value) !?[]u8 {
    if (!service.read_only) return null;
    return try writeError(allocator, id_val, -32010, "Remote service is read-only");
}

fn handleSpawn(service: *const RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    if (try checkWritable(service, allocator, id_val)) |response| return response;
    const entity = try app.world.spawn();
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"entity\":{\"index\":");
    try buf.print(allocator, "{d},\"generation\":{d}", .{ entity.index, entity.generation });
    try buf.appendSlice(allocator, "}}}");
    return buf.toOwnedSlice(allocator);
}

fn handleDespawn(service: *const RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
    if (try checkWritable(service, allocator, id_val)) |response| return response;
    const entity = parseEntityFromParams(params) orelse return writeError(allocator, id_val, -32602, "Invalid entity params");
    if (!app.world.isAlive(entity)) return writeError(allocator, id_val, -32001, "Entity not alive");
    _ = try app.world.despawn(entity);
    return writeResultOk(allocator, id_val);
}

fn parseComponentTarget(app: *engine.App, params: ?std.json.Value) ?struct { entity: engine.EntityHandle, type_id: engine.ComponentTypeId, schema: engine.reflection.ComponentSchema } {
    const entity = parseEntityFromParams(params) orelse return null;
    const p = params orelse return null;
    if (p != .object) return null;
    const schema_value = p.object.get("schema") orelse return null;
    if (schema_value != .string) return null;
    const schema_id = app.types.name_to_schema.get(schema_value.string) orelse return null;
    const schema = app.types.getById(schema_id) orelse return null;
    return .{ .entity = entity, .type_id = schema.component_type_id, .schema = schema };
}

fn handleInsertComponent(service: *const RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
    if (try checkWritable(service, allocator, id_val)) |response| return response;
    const target = parseComponentTarget(app, params) orelse return writeError(allocator, id_val, -32602, "Invalid component params");
    if (!app.world.isAlive(target.entity)) return writeError(allocator, id_val, -32001, "Entity not alive");
    if (app.world.getRawConst(target.entity, target.type_id) != null) return writeError(allocator, id_val, -32004, "Component already present");
    const bytes = try allocator.alloc(u8, target.schema.byte_size);
    defer allocator.free(bytes);
    try engine.TypeRegistry.initializeComponentBytes(target.schema, bytes);
    try app.world.setRaw(target.entity, target.type_id, bytes);
    return writeResultOk(allocator, id_val);
}

fn handleRemoveComponent(service: *const RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
    if (try checkWritable(service, allocator, id_val)) |response| return response;
    const target = parseComponentTarget(app, params) orelse return writeError(allocator, id_val, -32602, "Invalid component params");
    if (!app.world.isAlive(target.entity)) return writeError(allocator, id_val, -32001, "Entity not alive");
    if (app.world.getRawConst(target.entity, target.type_id) == null) return writeError(allocator, id_val, -32004, "Component not present");
    _ = try app.world.removeRaw(target.entity, target.type_id);
    return writeResultOk(allocator, id_val);
}

fn writeResultOk(allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"ok\":true}}");
    return buf.toOwnedSlice(allocator);
}

fn handleListSchemas(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"schemas\":[");
    var first = true;
    var iterator = app.types.schemas.valueIterator();
    while (iterator.next()) |schema| {
        if (!first) try buf.append(allocator, ',');
        first = false;
        try buf.appendSlice(allocator, "{\"name\":");
        const full_name = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ schema.namespace, schema.name });
        defer allocator.free(full_name);
        try appendJsonString(&buf, allocator, full_name);
        try buf.append(allocator, '}');
    }
    try buf.appendSlice(allocator, "]}}");
    return buf.toOwnedSlice(allocator);
}

fn handleDescribeSchema(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
    const p = params orelse return writeError(allocator, id_val, -32602, "Missing schema params");
    if (p != .object) return writeError(allocator, id_val, -32602, "Invalid schema params");
    const name = p.object.get("name") orelse p.object.get("schema") orelse return writeError(allocator, id_val, -32602, "Missing schema name");
    if (name != .string) return writeError(allocator, id_val, -32602, "Invalid schema name");
    const schema_id = app.types.name_to_schema.get(name.string) orelse return writeError(allocator, id_val, -32002, "Schema not found");
    const schema = app.types.getById(schema_id) orelse return writeError(allocator, id_val, -32002, "Schema not found");
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"name\":");
    try appendJsonString(&buf, allocator, name.string);
    try buf.appendSlice(allocator, ",\"version\":");
    try buf.print(allocator, "{d},\"fields\":[", .{schema.version});
    for (schema.fields, 0..) |field, index| {
        if (index > 0) try buf.append(allocator, ',');
        try buf.appendSlice(allocator, "{\"name\":");
        try appendJsonString(&buf, allocator, field.name);
        try buf.appendSlice(allocator, ",\"type\":");
        try appendJsonString(&buf, allocator, @tagName(field.field_type));
        try buf.append(allocator, '}');
    }
    try buf.appendSlice(allocator, "]}}");
    return buf.toOwnedSlice(allocator);
}

fn handleListSystems(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"systems\":[");
    var first = true;
    for (app.scheduler.stages, 0..) |systems, stage_idx| for (systems.items) |system| {
        if (!first) try buf.append(allocator, ',');
        first = false;
        try buf.appendSlice(allocator, "{\"name\":");
        try appendJsonString(&buf, allocator, system.name);
        try buf.appendSlice(allocator, ",\"stage\":");
        try appendJsonString(&buf, allocator, @tagName(@as(engine.Stage, @fromBackingInt(@intCast(stage_idx)))));
        try buf.print(allocator, ",\"enabled\":{}}}", .{system.enabled});
    };
    try buf.appendSlice(allocator, "]}}");
    return buf.toOwnedSlice(allocator);
}

fn handleSystemDependencies(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
    const p = params orelse return writeError(allocator, id_val, -32602, "Missing system params");
    if (p != .object) return writeError(allocator, id_val, -32602, "Invalid system params");
    const name = p.object.get("name") orelse return writeError(allocator, id_val, -32602, "Missing system name");
    if (name != .string) return writeError(allocator, id_val, -32602, "Invalid system name");
    for (app.scheduler.stages) |stage| for (stage.items) |system| {
        if (!std.mem.eql(u8, system.name, name.string)) continue;
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        try appendIdJson(&buf, allocator, id_val);
        try buf.appendSlice(allocator, ",\"result\":{\"before\":[");
        try appendStringArray(&buf, allocator, system.before);
        try buf.appendSlice(allocator, "],\"after\":[");
        try appendStringArray(&buf, allocator, system.after);
        try buf.appendSlice(allocator, "]}}");
        return buf.toOwnedSlice(allocator);
    };
    return writeError(allocator, id_val, -32020, "Unknown system");
}

fn appendStringArray(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, values: []const []const u8) !void {
    for (values, 0..) |value, index| {
        if (index > 0) try buf.append(allocator, ',');
        try appendJsonString(buf, allocator, value);
    }
}

fn handleSetSystemEnabled(service: *const RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value, enabled: bool) ![]u8 {
    if (try checkWritable(service, allocator, id_val)) |response| return response;
    const p = params orelse return writeError(allocator, id_val, -32602, "Missing system params");
    if (p != .object) return writeError(allocator, id_val, -32602, "Invalid system params");
    const name = p.object.get("name") orelse return writeError(allocator, id_val, -32602, "Missing system name");
    if (name != .string) return writeError(allocator, id_val, -32602, "Invalid system name");
    app.scheduler.setSystemEnabled(name.string, enabled) catch return writeError(allocator, id_val, -32020, "Unknown system");
    return writeResultOk(allocator, id_val);
}

fn handleMetrics(service: *const RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    var entities: usize = 0;
    for (app.world.alive_flags.items) |alive| if (alive) {
        entities += 1;
    };
    var systems: usize = 0;
    for (app.scheduler.stages) |stage| systems += stage.items.len;
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"entities\":");
    try buf.print(allocator, "{d},\"systems\":{d},\"requests_handled\":{d},\"read_only\":", .{ entities, systems, service.requests_handled });
    try buf.appendSlice(allocator, if (service.read_only) "true}}" else "false}}");
    return buf.toOwnedSlice(allocator);
}

fn handleSimulation(service: *const RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, action: SimulationAction) ![]u8 {
    if (try checkWritable(service, allocator, id_val)) |response| return response;
    const integration = service.integration;
    const hooks = integration orelse return writeError(allocator, id_val, -32030, "Simulation control is not configured");
    const callback = hooks.simulation_control orelse return writeError(allocator, id_val, -32030, "Simulation control is not configured");
    callback(hooks.context, app, action) catch return writeError(allocator, id_val, -32031, "Simulation control failed");
    return writeResultOk(allocator, id_val);
}

fn writeError(allocator: std.mem.Allocator, id_val: std.json.Value, code: i32, msg: []const u8) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.print(allocator, ",\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}", .{ code, msg });
    return buf.toOwnedSlice(allocator);
}

fn handleListEntities(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
    var required_type: ?engine.ComponentTypeId = null;
    var limit: usize = 10_000;
    if (params) |p| {
        if (p != .object) return writeError(allocator, id_val, -32602, "Invalid query params");
        if (p.object.get("schema")) |schema_value| {
            if (schema_value != .string) return writeError(allocator, id_val, -32602, "Invalid schema name");
            const schema_id = app.types.name_to_schema.get(schema_value.string) orelse return writeError(allocator, id_val, -32002, "Schema not found");
            const schema = app.types.getById(schema_id) orelse return writeError(allocator, id_val, -32002, "Schema not found");
            required_type = schema.component_type_id;
        }
        if (p.object.get("limit")) |limit_value| {
            if (limit_value != .integer or limit_value.integer < 0) return writeError(allocator, id_val, -32602, "Invalid query limit");
            limit = @min(@as(u64, @intCast(limit_value.integer)), 10_000);
        }
    }
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"entities\":[");

    var first_ent = true;
    var emitted: usize = 0;
    for (app.world.alive_flags.items, 0..) |alive, idx| {
        if (!alive) continue;
        const handle = engine.EntityHandle{
            .index = @intCast(idx),
            .generation = app.world.generations.items[idx],
        };
        if (required_type) |type_id| if (app.world.getRawConst(handle, type_id) == null) continue;
        if (emitted >= limit) break;
        if (!first_ent) try buf.append(allocator, ',');
        first_ent = false;
        emitted += 1;

        try buf.print(allocator, "{{\"index\":{d},\"generation\":{d},\"components\":[", .{ handle.index, handle.generation });
        var first_comp = true;
        var it = app.types.schemas.valueIterator();
        while (it.next()) |schema| {
            if (app.world.getRawConst(handle, schema.component_type_id) != null) {
                if (!first_comp) try buf.append(allocator, ',');
                first_comp = false;
                const full_name = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ schema.namespace, schema.name });
                defer allocator.free(full_name);
                try appendJsonString(&buf, allocator, full_name);
            }
        }
        try buf.appendSlice(allocator, "]}");
    }

    try buf.appendSlice(allocator, "]}}");
    return buf.toOwnedSlice(allocator);
}

fn parseEntityFromParams(params: ?std.json.Value) ?engine.EntityHandle {
    const p = params orelse return null;
    if (p != .object) return null;
    const idx_val = p.object.get("index") orelse p.object.get("id") orelse return null;
    if (idx_val != .integer or idx_val.integer < 0) return null;
    const gen_val = p.object.get("generation");
    const gen: u32 = if (gen_val != null and gen_val.? == .integer and gen_val.?.integer >= 0 and gen_val.?.integer <= std.math.maxInt(u32)) @intCast(gen_val.?.integer) else if (gen_val == null) 1 else return null;
    if (idx_val.integer > std.math.maxInt(u32)) return null;
    return .{ .index = @intCast(idx_val.integer), .generation = gen };
}

fn appendFieldValueJson(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, val: engine.reflection.FieldValue) !void {
    switch (val) {
        .bool_t => |b| try buf.appendSlice(allocator, if (b) "true" else "false"),
        .i32_t => |v| try buf.print(allocator, "{d}", .{v}),
        .i64_t => |v| try buf.print(allocator, "{d}", .{v}),
        .u32_t => |v| try buf.print(allocator, "{d}", .{v}),
        .u64_t => |v| try buf.print(allocator, "{d}", .{v}),
        .f32_t => |v| try buf.print(allocator, "{d:.4}", .{v}),
        .f64_t => |v| try buf.print(allocator, "{d:.4}", .{v}),
        .vec2_t => |v| try buf.print(allocator, "[{d:.4},{d:.4}]", .{ v[0], v[1] }),
        .vec3_t => |v| try buf.print(allocator, "[{d:.4},{d:.4},{d:.4}]", .{ v[0], v[1], v[2] }),
        .vec4_t => |v| try buf.print(allocator, "[{d:.4},{d:.4},{d:.4},{d:.4}]", .{ v[0], v[1], v[2], v[3] }),
        .enum_u32_t => |v| try buf.print(allocator, "{d}", .{v}),
        .entity_ref_t => |e| try buf.print(allocator, "{{\"index\":{d},\"generation\":{d}}}", .{ e.index, e.generation }),
        .asset_ref_t => |a| try buf.print(allocator, "{d}", .{a}),
        .fixed_str64_t => |s| {
            const trimmed = std.mem.sliceTo(&s, 0);
            try appendJsonString(buf, allocator, trimmed);
        },
    }
}

fn handleGetEntity(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
    const handle = parseEntityFromParams(params) orelse return writeError(allocator, id_val, -32602, "Invalid entity params");
    if (!app.world.isAlive(handle)) return writeError(allocator, id_val, -32001, "Entity not alive");

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.print(allocator, ",\"result\":{{\"index\":{d},\"generation\":{d},\"components\":{{", .{ handle.index, handle.generation });

    var first_comp = true;
    var it = app.types.schemas.valueIterator();
    while (it.next()) |schema| {
        const bytes = app.world.getRawConst(handle, schema.component_type_id) orelse continue;
        if (!first_comp) try buf.append(allocator, ',');
        first_comp = false;
        const full_name = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ schema.namespace, schema.name });
        defer allocator.free(full_name);
        try appendJsonString(&buf, allocator, full_name);
        try buf.appendSlice(allocator, ":{");
        for (schema.fields, 0..) |f, fi| {
            if (fi > 0) try buf.append(allocator, ',');
            try appendJsonString(&buf, allocator, f.name);
            try buf.append(allocator, ':');
            const fv = try engine.TypeRegistry.getField(schema.*, bytes, f.name);
            try appendFieldValueJson(&buf, allocator, fv);
        }
        try buf.append(allocator, '}');
    }

    try buf.appendSlice(allocator, "}}}");
    return buf.toOwnedSlice(allocator);
}

fn jsonToF32(v: std.json.Value) ?f32 {
    const result: f32 = switch (v) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => return null,
    };
    if (!std.math.isFinite(result)) return null;
    return result;
}

fn jsonToI32(v: std.json.Value) ?i32 {
    if (v != .integer or v.integer < std.math.minInt(i32) or v.integer > std.math.maxInt(i32)) return null;
    return @intCast(v.integer);
}

fn jsonToU32(v: std.json.Value) ?u32 {
    if (v != .integer or v.integer < 0 or v.integer > std.math.maxInt(u32)) return null;
    return @intCast(v.integer);
}

fn handleSetField(service: *const RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
    const handle = parseEntityFromParams(params) orelse return writeError(allocator, id_val, -32602, "Invalid entity params");
    if (!app.world.isAlive(handle)) return writeError(allocator, id_val, -32001, "Entity not alive");

    const obj = params.?.object;
    const schema_val = obj.get("schema") orelse return writeError(allocator, id_val, -32602, "Missing schema");
    const field_val = obj.get("field") orelse return writeError(allocator, id_val, -32602, "Missing field");
    const val_json = obj.get("value") orelse return writeError(allocator, id_val, -32602, "Missing value");
    if (schema_val != .string or field_val != .string) return writeError(allocator, id_val, -32602, "Invalid schema/field");

    const schema_id = app.types.name_to_schema.get(schema_val.string) orelse return writeError(allocator, id_val, -32002, "Schema not found");
    const schema = app.types.getById(schema_id) orelse return writeError(allocator, id_val, -32002, "Schema not found");

    var field_desc: ?engine.reflection.FieldDescriptor = null;
    for (schema.fields) |fd| {
        if (std.mem.eql(u8, fd.name, field_val.string)) {
            field_desc = fd;
            break;
        }
    }
    const fd = field_desc orelse return writeError(allocator, id_val, -32003, "Field not found");

    const typed_val: engine.reflection.FieldValue = switch (fd.field_type) {
        .bool_t => if (val_json == .bool) .{ .bool_t = val_json.bool } else return writeError(allocator, id_val, -32602, "Expected bool"),
        .i32_t => .{ .i32_t = jsonToI32(val_json) orelse return writeError(allocator, id_val, -32602, "Expected i32") },
        .u32_t => .{ .u32_t = jsonToU32(val_json) orelse return writeError(allocator, id_val, -32602, "Expected u32") },
        .f32_t => .{ .f32_t = jsonToF32(val_json) orelse return writeError(allocator, id_val, -32602, "Expected f32") },
        .vec3_t => blk: {
            if (val_json != .array or val_json.array.items.len != 3) return writeError(allocator, id_val, -32602, "Expected [3]f32");
            break :blk .{ .vec3_t = .{
                jsonToF32(val_json.array.items[0]) orelse return writeError(allocator, id_val, -32602, "Expected f32"),
                jsonToF32(val_json.array.items[1]) orelse return writeError(allocator, id_val, -32602, "Expected f32"),
                jsonToF32(val_json.array.items[2]) orelse return writeError(allocator, id_val, -32602, "Expected f32"),
            } };
        },
        else => return writeError(allocator, id_val, -32602, "Unsupported field type"),
    };

    const edit_hook: ?struct { context: *anyopaque, edit: *const fn (*anyopaque, *engine.App, FieldEditRequest) anyerror!void } = blk: {
        const hooks = service.integration orelse break :blk null;
        const edit = hooks.edit_field orelse break :blk null;
        break :blk .{ .context = hooks.context, .edit = edit };
    };
    if (service.read_only and edit_hook == null) return writeError(allocator, id_val, -32010, "Remote service is read-only");
    if (edit_hook) |h| {
        try h.edit(h.context, app, .{
            .entity = handle,
            .schema_id = schema.schema_id,
            .field_name = fd.name,
            .value = typed_val,
        });
    } else {
        const bytes = app.world.getRaw(handle, schema.component_type_id) orelse return writeError(allocator, id_val, -32004, "Component not present");
        try engine.TypeRegistry.setField(schema, bytes, fd.name, typed_val);
    }

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"ok\":true}}");
    return buf.toOwnedSlice(allocator);
}

fn handleGetProfiler(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);

    if (app.resources.get(dev_tools.FrameProfilerService)) |prof| {
        try buf.print(
            allocator,
            ",\"result\":{{\"frame_index\":{d},\"total_ms\":{d:.3},\"fps\":{d:.1},\"passes\":[",
            .{ prof.latest_snapshot.frame_index, prof.totalFrameMs(), prof.fps() },
        );
        for (prof.latestPasses(), 0..) |p, i| {
            if (i > 0) try buf.append(allocator, ',');
            try buf.appendSlice(allocator, "{\"name\":");
            try appendJsonString(&buf, allocator, p.nameSlice());
            try buf.appendSlice(allocator, ",\"category\":");
            try appendJsonString(&buf, allocator, @tagName(p.category));
            try buf.print(allocator, ",\"duration_ms\":{d:.3},\"ema_ms\":{d:.3}}}", .{ p.duration_ms, p.ema_ms });
        }
        try buf.appendSlice(allocator, "]}}");
    } else {
        try buf.appendSlice(allocator, ",\"result\":{\"frame_index\":0,\"total_ms\":0.0,\"fps\":0.0,\"passes\":[]}}");
    }
    return buf.toOwnedSlice(allocator);
}

/// Appends each visited panel to the response; JSON encoding stays in Remote.
const PanelJsonContext = struct {
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    count: usize = 0,

    fn visit(raw: *anyopaque, panel: PanelView) anyerror!void {
        const self: *PanelJsonContext = @ptrCast(@alignCast(raw));
        if (self.count > 0) try self.buf.append(self.allocator, ',');
        self.count += 1;
        try self.buf.appendSlice(self.allocator, "{\"id\":");
        try appendJsonString(self.buf, self.allocator, panel.id);
        try self.buf.appendSlice(self.allocator, ",\"title\":");
        try appendJsonString(self.buf, self.allocator, panel.title);
        try self.buf.print(self.allocator, ",\"open\":{}}}", .{panel.open});
    }
};

fn handleListPanels(integration: ?RemoteIntegration, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"panels\":[");

    if (integration) |hooks| if (hooks.visit_panels) |visit_panels| {
        var ctx = PanelJsonContext{ .buf = &buf, .allocator = allocator };
        try visit_panels(hooks.context, app, .{ .context = &ctx, .visit = PanelJsonContext.visit });
    };
    try buf.appendSlice(allocator, "]}}");
    return buf.toOwnedSlice(allocator);
}

fn handleGetFocus(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{");

    if (app.resources.get(picking.InputFocus)) |focus| {
        try buf.appendSlice(allocator, "\"focused\":");
        if (focus.focused_entity) |f| {
            try buf.print(allocator, "{{\"index\":{d},\"generation\":{d}}}", .{ f.index, f.generation });
        } else {
            try buf.appendSlice(allocator, "null");
        }
        try buf.appendSlice(allocator, ",\"hovered\":");
        if (focus.hovered_entity) |h| {
            try buf.print(allocator, "{{\"index\":{d},\"generation\":{d}}}", .{ h.index, h.generation });
        } else {
            try buf.appendSlice(allocator, "null");
        }
    } else {
        try buf.appendSlice(allocator, "\"focused\":null,\"hovered\":null");
    }
    try buf.appendSlice(allocator, "}}");
    return buf.toOwnedSlice(allocator);
}

fn handleGetLogs(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"logs\":[");

    if (app.resources.get(log_pkg.LogService)) |lsvc| {
        for (lsvc.recentRecords(), 0..) |rec, i| {
            if (i > 0) try buf.append(allocator, ',');
            try appendLogRecord(&buf, allocator, @tagName(rec.level), rec.subsystemSlice(), rec.messageSlice());
        }
    } else {
        const total = app.diagnostics.count();
        var i: usize = 0;
        while (i < total) : (i += 1) {
            if (app.diagnostics.get(i)) |rec| {
                if (i > 0) try buf.append(allocator, ',');
                try appendLogRecord(&buf, allocator, @tagName(rec.level), rec.subsystem, rec.message);
            }
        }
    }
    try buf.appendSlice(allocator, "]}}");
    return buf.toOwnedSlice(allocator);
}

fn appendLogRecord(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, level: []const u8, subsystem: []const u8, message: []const u8) !void {
    try buf.appendSlice(allocator, "{\"level\":");
    try appendJsonString(buf, allocator, level);
    try buf.appendSlice(allocator, ",\"subsystem\":");
    try appendJsonString(buf, allocator, subsystem);
    try buf.appendSlice(allocator, ",\"message\":");
    try appendJsonString(buf, allocator, message);
    try buf.append(allocator, '}');
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    try app.resources.insert(RemoteInspectorService, .{});
    const svc = app.resources.get(RemoteInspectorService).?;
    try app.services.register(.{
        .capability = "engine.remote",
        .major_version = 1,
        .provider_id = "official.remote",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(RemoteInspectorService),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(RemoteInspectorService);
}

/// Returns the `official.remote` module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.remote",
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.remote/1"},
            .required_capabilities = &.{},
        },
        .build = buildModule,
        .stop = stopModule,
    };
}
