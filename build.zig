const std = @import("std");

/// Source distribution only: the consuming SDK owns module construction and type identity.
pub fn build(b: *std.Build) void {
    if (!(b.option(bool, "source-only", "Use sources in the consuming SDK") orelse false)) @panic("This source snapshot must be consumed with -Dsource-only=true; use the standalone package release for independent builds.");
}
