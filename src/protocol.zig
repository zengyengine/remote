//! Building blocks of remote methods: permissions, descriptors, and the call object handlers work with.

const std = @import("std");
const engine = @import("engine");
const remote = @import("remote.zig");

/// JSON-RPC and package error codes.
pub const ErrorCode = struct {
    pub const parse = -32700;
    pub const invalid_request = -32600;
    pub const method_not_found = -32601;
    pub const invalid_params = -32602;
    pub const handler_failed = -32000;
    pub const entity_not_alive = -32001;
    pub const type_not_found = -32002;
    pub const field_not_found = -32003;
    pub const value_not_present = -32004;
    /// The service grants no permission at all.
    pub const read_only = -32010;
    /// The method needs a permission that the service does not grant.
    pub const permission_denied = -32011;
    /// The app is inside a frame, where the method may not run.
    pub const app_busy = -32012;
    /// The service is switched off, which is the default in ReleaseFast and ReleaseSmall builds.
    pub const disabled = -32013;
    pub const unknown_system = -32020;
    pub const not_available = -32030;
};

/// What remote clients may change. Everything is denied unless the host grants it.
pub const Permissions = struct {
    /// Change component values.
    edit_components: bool = false,
    /// Spawn and despawn entities, add and remove components.
    manage_entities: bool = false,
    /// Change reflected resources.
    edit_resources: bool = false,
    /// Enable and disable systems.
    control_systems: bool = false,
    /// Pause, resume and step the simulation through the integration.
    control_simulation: bool = false,
    /// Switch the profiler and metric collection.
    control_diagnostics: bool = false,
    /// Run write methods that the application or its plugins registered.
    custom_methods: bool = false,

    pub const none: Permissions = .{};
    pub const all: Permissions = .{
        .edit_components = true,
        .manage_entities = true,
        .edit_resources = true,
        .control_systems = true,
        .control_simulation = true,
        .control_diagnostics = true,
        .custom_methods = true,
    };

    pub fn grants(self: Permissions, permission: Permission) bool {
        return switch (permission) {
            inline else => |tag| @field(self, @tagName(tag)),
        };
    }

    pub fn isReadOnly(self: Permissions) bool {
        return std.meta.eql(self, none);
    }
};

/// Names one field of `Permissions`.
pub const Permission = std.meta.FieldEnum(Permissions);

/// Error a handler returns after `Call.fail` stored the response.
pub const Failed = error{RemoteCallFailed};

/// Handles one request. It writes exactly one JSON value to `call.out`, or nothing for `null`. A returned error
/// becomes a JSON-RPC error; use `Call.fail` to choose code and message.
pub const Handler = *const fn (context: ?*anyopaque, call: *Call) anyerror!void;

/// A method that an application or plugin adds with `RemoteInspectorService.registerMethod`.
pub const MethodDescriptor = struct {
    /// Unique name, by convention `namespace.verb`. Copied by the service.
    name: []const u8,
    description: []const u8 = "",
    /// Set it for a method that changes anything. It then needs `Permissions.custom_methods`, and does not run while
    /// the app executes systems.
    writes: bool = false,
    context: ?*anyopaque = null,
    handler: Handler,
    /// Owner for `unregisterMethodsByOwner`. `registerPluginMethod` fills it in.
    owner_id: u64 = 0,
};

/// One request being handled.
pub const Call = struct {
    service: *remote.RemoteInspectorService,
    app: *engine.App,
    /// Arena that lives until the response is built. Nothing allocated from it needs to be freed.
    allocator: std.mem.Allocator,
    params: ?std.json.Value,
    out: *std.json.Stringify,
    code: i32 = ErrorCode.handler_failed,
    message: []const u8 = "Method failed",

    /// Stores the error response. Use as `return call.fail(code, "...", .{})`.
    pub fn fail(self: *Call, code: i32, comptime format: []const u8, args: anytype) Failed {
        self.code = code;
        self.message = std.fmt.allocPrint(self.allocator, format, args) catch "Method failed";
        return error.RemoteCallFailed;
    }

    /// Named parameter, or null when it is absent or `null`.
    pub fn param(self: *Call, name: []const u8) Failed!?std.json.Value {
        const params = self.params orelse return null;
        if (params == .null) return null;
        if (params != .object) return self.fail(ErrorCode.invalid_params, "params must be an object", .{});
        const value = params.object.get(name) orelse return null;
        return if (value == .null) null else value;
    }

    pub fn text(self: *Call, name: []const u8) Failed!?[]const u8 {
        const value = try self.param(name) orelse return null;
        if (value != .string) return self.fail(ErrorCode.invalid_params, "{s} must be a string", .{name});
        return value.string;
    }

    pub fn requiredText(self: *Call, name: []const u8) Failed![]const u8 {
        return try self.text(name) orelse self.fail(ErrorCode.invalid_params, "{s} is required", .{name});
    }

    /// Unsigned integer, limited to `maximum`.
    pub fn count(self: *Call, name: []const u8, default: u64, maximum: u64) Failed!u64 {
        const value = try self.param(name) orelse return @min(default, maximum);
        if (value != .integer or value.integer < 0) return self.fail(ErrorCode.invalid_params, "{s} must be a non-negative integer", .{name});
        return @min(@as(u64, @intCast(value.integer)), maximum);
    }

    pub fn flag(self: *Call, name: []const u8, default: bool) Failed!bool {
        const value = try self.param(name) orelse return default;
        if (value != .bool) return self.fail(ErrorCode.invalid_params, "{s} must be true or false", .{name});
        return value.bool;
    }

    /// Live entity from `{"index": n, "generation": n}` in the parameter `name`.
    pub fn entity(self: *Call, name: []const u8) Failed!engine.EntityHandle {
        const value = try self.param(name) orelse return self.fail(ErrorCode.invalid_params, "{s} is required", .{name});
        const handle: ?engine.EntityHandle = if (value == .object) blk: {
            const index = value.object.get("index") orelse break :blk null;
            const generation = value.object.get("generation") orelse break :blk null;
            if (index != .integer or generation != .integer) break :blk null;
            break :blk .{
                .index = std.math.cast(u32, index.integer) orelse break :blk null,
                .generation = std.math.cast(u32, generation.integer) orelse break :blk null,
            };
        } else null;
        const found = handle orelse return self.fail(ErrorCode.invalid_params, "{s} must be {{\"index\", \"generation\"}}", .{name});
        if (!self.app.world.isAlive(found)) return self.fail(ErrorCode.entity_not_alive, "Entity not alive", .{});
        return found;
    }

    pub fn writeEntity(self: *Call, handle: engine.EntityHandle) !void {
        try self.out.beginObject();
        try self.field("index", handle.index);
        try self.field("generation", handle.generation);
        try self.out.endObject();
    }

    /// Writes one object field with a value that `std.json` can print.
    pub fn field(self: *Call, name: []const u8, value: anytype) !void {
        try self.out.objectField(name);
        try self.out.write(value);
    }

    /// Writes a text field. Bytes that are not UTF-8 go to `<name>_base64` instead.
    pub fn textField(self: *Call, comptime name: []const u8, value: []const u8) !void {
        if (std.unicode.utf8ValidateSlice(value)) return self.field(name, value);
        const encoder = std.base64.standard.Encoder;
        const encoded = try self.allocator.alloc(u8, encoder.calcSize(value.len));
        try self.field(name ++ "_base64", encoder.encode(encoded, value));
    }

    /// Writes a float field, or `null` when it is not finite.
    pub fn numberField(self: *Call, name: []const u8, value: f64) !void {
        try self.out.objectField(name);
        if (std.math.isFinite(value)) try self.out.write(value) else try self.out.write(null);
    }
};
