//! Remote JSON-RPC Inspector Protocol (`official.remote`).
//!
//! `RemoteInspectorService` answers JSON-RPC 2.0 requests about a running app (`engine.remote/1`): ECS snapshots,
//! reflected components and resources, relations, schedules, metrics, profiler frames, events and logs.
//! `rpc.discover` lists the methods. Applications and plugins add their own with `registerMethod`.
//!
//! ### Safety
//! - Clients can only read until the host grants `Permissions`.
//! - The service answers nothing in ReleaseFast and ReleaseSmall builds unless the host sets `enabled`.
//! - Requests run on the thread that calls `handleRequest`. Write methods fail while the app executes systems.
//! - The package opens no socket by itself. `http.start` serves the protocol on the local machine on request.
//!
//! Applications can attach an optional `RemoteIntegration` to route edits through their own history and to publish
//! panel descriptions.

const std = @import("std");
const engine = @import("engine");
const dev_tools = @import("dev_tools");
const picking = @import("picking");
const log_pkg = @import("log");
const builtin = @import("builtin");
const methods_mod = @import("methods.zig");

/// Permissions, method descriptors and the call object of method handlers.
pub const protocol = @import("protocol.zig");
/// Event subscriptions of remote clients.
pub const feeds = @import("feeds.zig");
/// Optional HTTP transport for local tools.
pub const http = @import("http.zig");

pub const Permissions = protocol.Permissions;
pub const Permission = protocol.Permission;
pub const MethodDescriptor = protocol.MethodDescriptor;
pub const Call = protocol.Call;
pub const ErrorCode = protocol.ErrorCode;

/// Package version reported by `rpc.discover`.
pub const version = "0.3.0";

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

/// Handler of the 0.2 methods, which build the whole response themselves.
const LegacyHandler = *const fn (service: *RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id: std.json.Value, params: ?std.json.Value) anyerror![]u8;

/// One method of the package itself.
pub const BuiltinMethod = struct {
    name: []const u8,
    description: []const u8,
    /// Null for methods that only read.
    permission: ?Permission = null,
    handler: union(enum) { legacy: LegacyHandler, call: protocol.Handler },
};

/// Drops the parameters that a legacy handler does not take.
fn legacy(comptime handler: anytype) @FieldType(BuiltinMethod, "handler") {
    return .{ .legacy = struct {
        fn run(service: *RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id: std.json.Value, params: ?std.json.Value) anyerror![]u8 {
            return switch (@typeInfo(@TypeOf(handler)).@"fn".param_types.len) {
                3 => handler(app, allocator, id),
                4 => if (@typeInfo(@TypeOf(handler)).@"fn".param_types[0] == *RemoteInspectorService) handler(service, app, allocator, id) else handler(app, allocator, id, params),
                5 => handler(service, app, allocator, id, params),
                else => comptime unreachable,
            };
        }
    }.run };
}

fn simulation(comptime action: SimulationAction) @FieldType(BuiltinMethod, "handler") {
    return .{ .legacy = struct {
        fn run(service: *RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id: std.json.Value, _: ?std.json.Value) anyerror![]u8 {
            return handleSimulation(service, app, allocator, id, action);
        }
    }.run };
}

fn systemSwitch(comptime enabled: bool) @FieldType(BuiltinMethod, "handler") {
    return .{ .legacy = struct {
        fn run(_: *RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id: std.json.Value, params: ?std.json.Value) anyerror![]u8 {
            return handleSetSystemEnabled(app, allocator, id, params, enabled);
        }
    }.run };
}

/// Every method of the package.
pub const builtin_methods = [_]BuiltinMethod{
    .{ .name = "rpc.discover", .description = "Lists methods, permissions and available features", .handler = .{ .call = methods_mod.discover } },
    .{ .name = "world.snapshot", .description = "Entities with component values, in pages (cursor, limit, with, values)", .handler = .{ .call = methods_mod.worldSnapshot } },
    .{ .name = "world.query", .description = "Entities and component names (schema, limit)", .handler = legacy(handleListEntities) },
    .{ .name = "world.spawn", .description = "Creates an empty entity", .permission = .manage_entities, .handler = legacy(handleSpawn) },
    .{ .name = "world.despawn", .description = "Destroys an entity (index, generation)", .permission = .manage_entities, .handler = legacy(handleDespawn) },
    .{ .name = "world.insert_component", .description = "Adds a component with default values (index, generation, schema)", .permission = .manage_entities, .handler = legacy(handleInsertComponent) },
    .{ .name = "world.remove_component", .description = "Removes a component (index, generation, schema)", .permission = .manage_entities, .handler = legacy(handleRemoveComponent) },
    .{ .name = "type.list", .description = "Reflected components and resources", .handler = .{ .call = methods_mod.typeList } },
    .{ .name = "type.describe", .description = "Fields, bounds and labels of a reflected type (name, kind)", .handler = .{ .call = methods_mod.typeDescribe } },
    .{ .name = "component.get", .description = "Remote-visible fields of a component (entity, name)", .handler = .{ .call = methods_mod.componentGet } },
    .{ .name = "component.patch", .description = "Changes properties of a component as one transaction (entity, name, changes)", .permission = .edit_components, .handler = .{ .call = methods_mod.componentPatch } },
    .{ .name = "resource.get", .description = "Remote-visible fields of a resource (name)", .handler = .{ .call = methods_mod.resourceGet } },
    .{ .name = "resource.patch", .description = "Changes properties of a resource as one transaction (name, changes)", .permission = .edit_resources, .handler = .{ .call = methods_mod.resourcePatch } },
    .{ .name = "relation.list", .description = "Registered relations, the scene hierarchy included", .handler = .{ .call = methods_mod.relationList } },
    .{ .name = "relation.get", .description = "Targets and sources of an entity in a relation (id, entity)", .handler = .{ .call = methods_mod.relationGet } },
    .{ .name = "schema.list", .description = "Flat component schemas", .handler = legacy(handleListSchemas) },
    .{ .name = "schema.describe", .description = "Fields of a flat component schema (name)", .handler = legacy(handleDescribeSchema) },
    .{ .name = "scheduler.list_systems", .description = "Systems of every stage", .handler = legacy(handleListSystems) },
    .{ .name = "scheduler.get_dependencies", .description = "Declared ordering of a system (name)", .handler = legacy(handleSystemDependencies) },
    .{ .name = "scheduler.graph", .description = "Order, batches, access and edges of a stage (stage)", .handler = .{ .call = methods_mod.schedulerGraph } },
    .{ .name = "scheduler.enable_system", .description = "Enables a system (name)", .permission = .control_systems, .handler = systemSwitch(true) },
    .{ .name = "scheduler.disable_system", .description = "Disables a system (name)", .permission = .control_systems, .handler = systemSwitch(false) },
    .{ .name = "metrics.get", .description = "Statistics and history of metrics (prefix, history)", .handler = .{ .call = methods_mod.metricsGet } },
    .{ .name = "metrics.configure", .description = "Switches collection or sets an interval (name, enabled, interval_s)", .permission = .control_diagnostics, .handler = .{ .call = methods_mod.metricsConfigure } },
    .{ .name = "profiler.frame", .description = "Spans of a completed frame (age)", .handler = .{ .call = methods_mod.profilerFrame } },
    .{ .name = "profiler.systems", .description = "Run times of systems, slowest first (limit)", .handler = .{ .call = methods_mod.profilerSystems } },
    .{ .name = "profiler.trace", .description = "Trace Event Format JSON of recent frames (frames)", .handler = .{ .call = methods_mod.profilerTrace } },
    .{ .name = "profiler.configure", .description = "Starts, stops or clears span recording (enabled, reset)", .permission = .control_diagnostics, .handler = .{ .call = methods_mod.profilerConfigure } },
    .{ .name = "events.subscribe", .description = "Starts collecting events for polling (name)", .handler = .{ .call = methods_mod.eventsSubscribe } },
    .{ .name = "events.poll", .description = "Takes collected events (subscription, limit)", .handler = .{ .call = methods_mod.eventsPoll } },
    .{ .name = "events.unsubscribe", .description = "Ends a subscription (subscription)", .handler = .{ .call = methods_mod.eventsUnsubscribe } },
    .{ .name = "diagnostics.get_metrics", .description = "Entity, system and request counts", .handler = legacy(handleMetrics) },
    .{ .name = "simulation.pause", .description = "Pauses the simulation", .permission = .control_simulation, .handler = simulation(.pause) },
    .{ .name = "simulation.resume", .description = "Resumes the simulation", .permission = .control_simulation, .handler = simulation(.resume_simulation) },
    .{ .name = "simulation.step", .description = "Runs one simulation step", .permission = .control_simulation, .handler = simulation(.step) },
    .{ .name = "zengy/list_entities", .description = "Entities and component names", .handler = legacy(handleListAllEntities) },
    .{ .name = "zengy/get_entity", .description = "Flat component values of an entity (index, generation)", .handler = legacy(handleGetEntity) },
    .{ .name = "zengy/set_component_field", .description = "Changes one flat field (index, generation, schema, field, value)", .permission = .edit_components, .handler = legacy(handleSetField) },
    .{ .name = "zengy/get_profiler", .description = "GPU pass times of the latest frame", .handler = legacy(handleGetProfiler) },
    .{ .name = "zengy/list_panels", .description = "Panels published by the integration", .handler = legacy(handleListPanels) },
    .{ .name = "zengy/get_focus", .description = "Focused and hovered entity", .handler = legacy(handleGetFocus) },
    .{ .name = "zengy/get_logs", .description = "Retained log records", .handler = legacy(handleGetLogs) },
};

/// Remote inspector service handling JSON-RPC 2.0 inspection & mutation requests.
pub const RemoteInspectorService = struct {
    allocator: std.mem.Allocator,
    /// Whether requests are answered at all. Off by default in ReleaseFast and ReleaseSmall builds, so a shipped game
    /// exposes nothing unless its code turns this on.
    enabled: bool = builtin.mode == .debug or builtin.mode == .safe,
    requests_handled: u64 = 0,
    integration: ?RemoteIntegration = null,
    /// What clients may change. Nothing until the host grants it.
    permissions: Permissions = .none,
    max_request_bytes: usize = 1024 * 1024,
    feeds: feeds.EventFeeds,
    /// Methods added with `registerMethod`.
    methods: std.ArrayList(MethodDescriptor) = .empty,

    /// Creates a service. The `official.remote` module does this for its app.
    pub fn init(allocator: std.mem.Allocator) RemoteInspectorService {
        return .{ .allocator = allocator, .feeds = .{ .allocator = allocator } };
    }

    pub fn deinit(self: *RemoteInspectorService) void {
        for (self.methods.items) |method| self.freeMethod(method);
        self.methods.deinit(self.allocator);
        self.feeds.deinit();
    }

    /// Grants every permission or none. Set `permissions` to grant single ones.
    pub fn setReadOnly(self: *RemoteInspectorService, read_only: bool) void {
        self.permissions = if (read_only) .none else .all;
    }

    /// Attaches (or replaces) the optional application integration.
    pub fn setIntegration(self: *RemoteInspectorService, integration: RemoteIntegration) void {
        self.integration = integration;
    }

    /// Detaches the integration; later requests follow the no-integration behavior.
    pub fn clearIntegration(self: *RemoteInspectorService) void {
        self.integration = null;
    }

    /// Adds a method. Fails with `error.DuplicateMethod` when the name is taken.
    pub fn registerMethod(self: *RemoteInspectorService, method: MethodDescriptor) !void {
        if (method.name.len == 0) return error.InvalidMethodName;
        for (builtin_methods) |existing| if (std.mem.eql(u8, existing.name, method.name)) return error.DuplicateMethod;
        for (self.methods.items) |existing| if (std.mem.eql(u8, existing.name, method.name)) return error.DuplicateMethod;
        var owned = method;
        owned.name = try self.allocator.dupe(u8, method.name);
        errdefer self.allocator.free(owned.name);
        owned.description = try self.allocator.dupe(u8, method.description);
        errdefer self.allocator.free(owned.description);
        try self.methods.append(self.allocator, owned);
    }

    /// Removes the methods of one owner and returns how many there were. Zero is ignored.
    pub fn unregisterMethodsByOwner(self: *RemoteInspectorService, owner_id: u64) usize {
        if (owner_id == 0) return 0;
        const before = self.methods.items.len;
        var i = before;
        while (i > 0) {
            i -= 1;
            if (self.methods.items[i].owner_id != owner_id) continue;
            self.freeMethod(self.methods.items[i]);
            _ = self.methods.orderedRemove(i);
        }
        return before - self.methods.items.len;
    }

    fn freeMethod(self: *RemoteInspectorService, method: MethodDescriptor) void {
        self.allocator.free(method.name);
        self.allocator.free(method.description);
    }

    /// Processes a JSON-RPC 2.0 request against `app` and returns an owned JSON response.
    pub fn handleRequest(
        self: *RemoteInspectorService,
        app: *engine.App,
        json_req: []const u8,
        allocator: std.mem.Allocator,
    ) ![]u8 {
        self.requests_handled = std.math.add(u64, self.requests_handled, 1) catch std.math.maxInt(u64);
        if (!self.enabled) return writeError(allocator, .null, ErrorCode.disabled, "Remote service is disabled");
        if (json_req.len > self.max_request_bytes) return writeError(allocator, .null, ErrorCode.invalid_request, "Request too large");

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_req, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return writeError(allocator, .null, ErrorCode.parse, "Parse error");
        };
        defer parsed.deinit();

        const root = parsed.value;
        if (root != .object) return writeError(allocator, .null, ErrorCode.invalid_request, "Invalid Request");
        const id_val = root.object.get("id") orelse std.json.Value{ .null = {} };
        const method_val = root.object.get("method") orelse return writeError(allocator, id_val, ErrorCode.invalid_request, "Missing method");
        if (method_val != .string) return writeError(allocator, id_val, ErrorCode.invalid_request, "Invalid method");
        const params = root.object.get("params");

        for (&builtin_methods) |*method| {
            if (!std.mem.eql(u8, method.name, method_val.string)) continue;
            if (try self.refuse(app, allocator, id_val, method.permission)) |response| return response;
            return switch (method.handler) {
                .legacy => |handler| handler(self, app, allocator, id_val, params),
                .call => |handler| self.runCall(app, allocator, id_val, params, null, handler, false),
            };
        }
        for (self.methods.items) |method| {
            if (!std.mem.eql(u8, method.name, method_val.string)) continue;
            if (try self.refuse(app, allocator, id_val, if (method.writes) .custom_methods else null)) |response| return response;
            return self.runCall(app, allocator, id_val, params, method.context, method.handler, true);
        }
        return writeError(allocator, id_val, ErrorCode.method_not_found, "Method not found");
    }

    /// Response for a write that is not allowed now, or null when it may run.
    fn refuse(self: *const RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, needed: ?Permission) !?[]u8 {
        const permission = needed orelse return null;
        if (self.permissions.isReadOnly()) return try writeError(allocator, id_val, ErrorCode.read_only, "Remote service is read-only");
        if (!self.permissions.grants(permission)) {
            var buffer: [96]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, "Permission {s} is not granted", .{@tagName(permission)}) catch "Permission is not granted";
            return try writeError(allocator, id_val, ErrorCode.permission_denied, message);
        }
        if (app.scheduler.isExecuting()) return try writeError(allocator, id_val, ErrorCode.app_busy, "The app is executing systems");
        return null;
    }

    fn runCall(
        self: *RemoteInspectorService,
        app: *engine.App,
        allocator: std.mem.Allocator,
        id_val: std.json.Value,
        params: ?std.json.Value,
        context: ?*anyopaque,
        handler: protocol.Handler,
        check_output: bool,
    ) ![]u8 {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var result: std.Io.Writer.Allocating = .init(arena.allocator());
        var out: std.json.Stringify = .{ .writer = &result.writer };
        var call: Call = .{ .service = self, .app = app, .allocator = arena.allocator(), .params = params, .out = &out };
        handler(context, &call) catch |err| switch (err) {
            error.RemoteCallFailed => return writeError(allocator, id_val, call.code, call.message),
            // The result writer only fails when it cannot allocate.
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => return writeError(allocator, id_val, ErrorCode.handler_failed, @errorName(err)),
        };
        const text = if (result.written().len == 0) "null" else result.written();
        if (check_output and !try std.json.validate(arena.allocator(), text)) {
            return writeError(allocator, id_val, ErrorCode.handler_failed, "The method did not write one JSON value");
        }
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
        try appendIdJson(&buf, allocator, id_val);
        try buf.appendSlice(allocator, ",\"result\":");
        try buf.appendSlice(allocator, text);
        try buf.append(allocator, '}');
        return buf.toOwnedSlice(allocator);
    }
};

/// Adds a method for the plugin being started, and removes it with the plugin. Call it from the plugin's `start` hook:
/// the `official.remote` module is ready by then, whatever the registration order.
pub fn registerPluginMethod(app: *engine.App, method: MethodDescriptor) !void {
    const service = app.resources.get(RemoteInspectorService) orelse return error.RemoteNotInstalled;
    const owner_id = app.currentPluginOwnerId() orelse return error.NotBuildingPlugin;
    var owned = method;
    owned.owner_id = owner_id;
    const first = for (service.methods.items) |existing| {
        if (existing.owner_id == owner_id) break false;
    } else true;
    if (first) try app.registerPluginCleanup(app, removePluginMethods);
    try service.registerMethod(owned);
}

fn removePluginMethods(raw: *anyopaque, owner_id: u64) void {
    const app: *engine.App = @ptrCast(@alignCast(raw));
    if (app.resources.get(RemoteInspectorService)) |service| _ = service.unregisterMethodsByOwner(owner_id);
}

/// Type id of a component by its schema or reflected name.
pub fn componentTypeId(app: *engine.App, name: []const u8) ?engine.ComponentTypeId {
    if (app.types.getByName(name)) |schema| return schema.component_type_id;
    const info = app.introspection.find(.component, name) orelse return null;
    return info.component_type_id;
}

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

fn handleSpawn(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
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

fn handleDespawn(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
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

fn handleInsertComponent(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
    const target = parseComponentTarget(app, params) orelse return writeError(allocator, id_val, -32602, "Invalid component params");
    if (!app.world.isAlive(target.entity)) return writeError(allocator, id_val, -32001, "Entity not alive");
    if (app.world.getRawConst(target.entity, target.type_id) != null) return writeError(allocator, id_val, -32004, "Component already present");
    const bytes = try allocator.alloc(u8, target.schema.byte_size);
    defer allocator.free(bytes);
    try engine.TypeRegistry.initializeComponentBytes(target.schema, bytes);
    try app.world.setRaw(target.entity, target.type_id, bytes);
    return writeResultOk(allocator, id_val);
}

fn handleRemoveComponent(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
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
    var first_field = true;
    for (schema.fields) |field| {
        if (!field.metadata.remote_visible) continue;
        if (!first_field) try buf.append(allocator, ',');
        first_field = false;
        try buf.appendSlice(allocator, "{\"name\":");
        try appendJsonString(&buf, allocator, field.name);
        try buf.appendSlice(allocator, ",\"type\":");
        try appendJsonString(&buf, allocator, @tagName(field.field_type));
        const rules = field.metadata;
        if (rules.label) |label| {
            try buf.appendSlice(allocator, ",\"label\":");
            try appendJsonString(&buf, allocator, label);
        }
        if (rules.units) |units| {
            try buf.appendSlice(allocator, ",\"units\":");
            try appendJsonString(&buf, allocator, units);
        }
        if (rules.min) |min| try buf.print(allocator, ",\"min\":{d}", .{min});
        if (rules.max) |max| try buf.print(allocator, ",\"max\":{d}", .{max});
        if (rules.enum_values.len > 0) {
            try buf.appendSlice(allocator, ",\"values\":{");
            for (rules.enum_values, 0..) |entry, i| {
                if (i > 0) try buf.append(allocator, ',');
                try appendJsonString(&buf, allocator, entry.name);
                try buf.print(allocator, ":{d}", .{entry.value});
            }
            try buf.append(allocator, '}');
        }
        try buf.print(allocator, ",\"writable\":{}}}", .{!rules.read_only and rules.editable});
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

fn handleSetSystemEnabled(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value, enabled: bool) ![]u8 {
    const p = params orelse return writeError(allocator, id_val, -32602, "Missing system params");
    if (p != .object) return writeError(allocator, id_val, -32602, "Invalid system params");
    const name = p.object.get("name") orelse return writeError(allocator, id_val, -32602, "Missing system name");
    if (name != .string) return writeError(allocator, id_val, -32602, "Invalid system name");
    app.scheduler.setSystemEnabled(name.string, enabled) catch return writeError(allocator, id_val, -32020, "Unknown system");
    return writeResultOk(allocator, id_val);
}

fn handleMetrics(service: *RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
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
    try buf.appendSlice(allocator, if (service.permissions.isReadOnly()) "true}}" else "false}}");
    return buf.toOwnedSlice(allocator);
}

fn handleSimulation(service: *RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, action: SimulationAction) ![]u8 {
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
    try buf.print(allocator, ",\"error\":{{\"code\":{d},\"message\":", .{code});
    try appendJsonString(&buf, allocator, msg);
    try buf.appendSlice(allocator, "}}");
    return buf.toOwnedSlice(allocator);
}

fn handleListAllEntities(app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    return handleListEntities(app, allocator, id_val, null);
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
        var first_field = true;
        for (schema.fields) |f| {
            if (!f.metadata.remote_visible) continue;
            if (!first_field) try buf.append(allocator, ',');
            first_field = false;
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

/// Accepts the number of an enum value, or its name when the schema lists names.
fn enumValue(field: engine.reflection.FieldDescriptor, json: std.json.Value) ?u32 {
    if (json != .string) return jsonToU32(json);
    for (field.metadata.enum_values) |entry| if (std.mem.eql(u8, entry.name, json.string)) return entry.value;
    return null;
}

fn handleSetField(service: *RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value, params: ?std.json.Value) ![]u8 {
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
        // A hidden field answers like a missing one, so its name is not revealed either.
        if (fd.metadata.remote_visible and std.mem.eql(u8, fd.name, field_val.string)) {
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
        .enum_u32_t => .{ .enum_u32_t = enumValue(fd, val_json) orelse return writeError(allocator, id_val, -32602, "Expected an enum value") },
        .f64_t => .{ .f64_t = switch (val_json) {
            .float => |v| v,
            .integer => |v| @floatFromInt(v),
            else => return writeError(allocator, id_val, -32602, "Expected f64"),
        } },
        .i64_t => .{ .i64_t = if (val_json == .integer) val_json.integer else return writeError(allocator, id_val, -32602, "Expected i64") },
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
    if (edit_hook) |h| {
        try h.edit(h.context, app, .{
            .entity = handle,
            .schema_id = schema.schema_id,
            .field_name = fd.name,
            .value = typed_val,
        });
    } else {
        const current = app.world.getRawConst(handle, schema.component_type_id) orelse return writeError(allocator, id_val, -32004, "Component not present");
        // Write through the world, so change detection and hooks see the edit like any other.
        const next = try allocator.dupe(u8, current);
        defer allocator.free(next);
        engine.TypeRegistry.setFieldChecked(schema, next, fd.name, typed_val) catch |err| return writeError(allocator, id_val, ErrorCode.invalid_params, @errorName(err));
        try app.world.setRaw(handle, schema.component_type_id, next);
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

fn handleListPanels(service: *RemoteInspectorService, app: *engine.App, allocator: std.mem.Allocator, id_val: std.json.Value) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try appendIdJson(&buf, allocator, id_val);
    try buf.appendSlice(allocator, ",\"result\":{\"panels\":[");

    if (service.integration) |hooks| if (hooks.visit_panels) |visit_panels| {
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
    try app.resources.insert(RemoteInspectorService, .init(app.allocator));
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
    http.stop(app);
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    if (app.resources.get(RemoteInspectorService)) |service| service.feeds.closeAll(app);
    _ = app.resources.remove(RemoteInspectorService);
}

/// Returns the `official.remote` module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.remote",
            .version = version,
            .provides_capabilities = &.{"engine.remote/1"},
            .required_capabilities = &.{},
        },
        .build = buildModule,
        .stop = stopModule,
    };
}
