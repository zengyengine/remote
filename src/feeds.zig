//! Event subscriptions of remote clients. A client polls; the app never waits for one.

const std = @import("std");
const engine = @import("engine");

/// Limits of `EventFeeds`. Every feed is bounded, so a client that stops polling costs a fixed amount of memory.
pub const Limits = struct {
    feeds: usize = 16,
    events_per_feed: usize = 256,
    payload_bytes: usize = 4096,
};

/// One event copied from the bus.
pub const FeedEvent = struct {
    sequence: u64,
    frame: u64,
    name: []u8,
    payload: []u8,
    /// Size before truncation to `Limits.payload_bytes`.
    payload_len: usize,
    entity_handle: u64,

    fn deinit(self: *FeedEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.payload);
    }
};

/// Copies bus events for one client. When it is full, the oldest event is dropped.
pub const Feed = struct {
    id: u64,
    allocator: std.mem.Allocator,
    app: *engine.App,
    limits: Limits,
    subscription: engine.events.SubscriptionId,
    /// Storage of `pending`. The first `start` places were already freed; they are reused in bulk, so dropping an event
    /// does not move the others.
    events: std.ArrayList(FeedEvent) = .empty,
    start: usize = 0,
    next_sequence: u64 = 1,
    /// Events lost since the last poll.
    dropped: u64 = 0,
    last_used: u64 = 0,

    fn receive(raw: ?*anyopaque, event: engine.EventEnvelope) void {
        const self: *Feed = @ptrCast(@alignCast(raw.?));
        self.append(event) catch {
            self.dropped += 1;
        };
    }

    fn append(self: *Feed, event: engine.EventEnvelope) !void {
        const sequence = self.next_sequence;
        self.next_sequence += 1;
        if (self.pending().len >= self.limits.events_per_feed) {
            if (self.pending().len == 0) return error.FeedFull;
            self.discard(1);
            self.dropped += 1;
        }
        try self.events.ensureUnusedCapacity(self.allocator, 1);
        const name = try self.allocator.dupe(u8, event.name);
        errdefer self.allocator.free(name);
        const payload = try self.allocator.dupe(u8, event.payload[0..@min(event.payload.len, self.limits.payload_bytes)]);
        self.events.appendAssumeCapacity(.{
            .sequence = sequence,
            .frame = self.app.diagnostics.frame_count,
            .name = name,
            .payload = payload,
            .payload_len = event.payload.len,
            .entity_handle = event.entity_handle,
        });
    }

    /// Waiting events, oldest first. Valid until the feed receives or discards one.
    pub fn pending(self: *const Feed) []const FeedEvent {
        return self.events.items[self.start..];
    }

    /// Frees the oldest `n` events after a client received them.
    pub fn discard(self: *Feed, n: usize) void {
        for (self.events.items[self.start..][0..n]) |*event| event.deinit(self.allocator);
        self.start += n;
        // Moves at most as many events as were discarded since the last time, so the cost per event is constant.
        if (self.start < self.events.items.len - self.start) return;
        self.events.replaceRangeAssumeCapacity(0, self.start, &.{});
        self.start = 0;
    }

    fn destroy(self: *Feed) void {
        self.discard(self.pending().len);
        self.events.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

/// All feeds of the service.
pub const EventFeeds = struct {
    allocator: std.mem.Allocator,
    limits: Limits = .{},
    list: std.ArrayList(*Feed) = .empty,
    next_id: u64 = 1,
    /// Counts uses, to find the feed that was idle longest.
    clock: u64 = 0,

    /// Frees the feeds. The bus subscriptions must already be gone, see `closeAll`.
    pub fn deinit(self: *EventFeeds) void {
        for (self.list.items) |feed| feed.destroy();
        self.list.deinit(self.allocator);
    }

    /// Ends every subscription and frees the feeds.
    pub fn closeAll(self: *EventFeeds, app: *engine.App) void {
        while (self.list.items.len > 0) _ = self.close(app, self.list.items[self.list.items.len - 1].id);
    }

    /// Subscribes to one event name, or to all with `"*"`. At the limit, the feed that was idle longest is closed,
    /// because clients may disappear without unsubscribing.
    pub fn open(self: *EventFeeds, app: *engine.App, owner_id: u64, name: []const u8) !*Feed {
        if (self.limits.feeds == 0) return error.FeedsDisabled;
        if (self.list.items.len >= self.limits.feeds) {
            var idle = self.list.items[0];
            for (self.list.items[1..]) |feed| if (feed.last_used < idle.last_used) {
                idle = feed;
            };
            _ = self.close(app, idle.id);
        }
        try self.list.ensureUnusedCapacity(self.allocator, 1);
        const feed = try self.allocator.create(Feed);
        errdefer self.allocator.destroy(feed);
        feed.* = .{ .id = self.next_id, .allocator = self.allocator, .app = app, .limits = self.limits, .subscription = undefined };
        feed.subscription = try app.events.subscribe(owner_id, name, Feed.receive, feed);
        self.next_id += 1;
        self.list.appendAssumeCapacity(feed);
        self.touch(feed);
        return feed;
    }

    pub fn get(self: *EventFeeds, id: u64) ?*Feed {
        for (self.list.items) |feed| if (feed.id == id) {
            self.touch(feed);
            return feed;
        };
        return null;
    }

    pub fn close(self: *EventFeeds, app: *engine.App, id: u64) bool {
        for (self.list.items, 0..) |feed, i| if (feed.id == id) {
            _ = app.events.unsubscribe(feed.subscription);
            _ = self.list.orderedRemove(i);
            feed.destroy();
            return true;
        };
        return false;
    }

    fn touch(self: *EventFeeds, feed: *Feed) void {
        self.clock += 1;
        feed.last_used = self.clock;
    }
};
