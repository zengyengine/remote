const std = @import("std");

pub fn build(b: *std.Build) void {
    if (b.option(bool, "source-only", "Expose source files without resolving SDK dependencies") orelse false) return;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sdk = b.lazyDependency("zengy", .{ .target = target, .optimize = optimize, .@"sdk-only" = true }) orelse return;
    const module = b.addModule("remote", .{ .root_source_file = b.path("src/remote.zig"), .target = target, .optimize = optimize, .link_libc = false });
    module.addImport("engine", sdk.module("engine"));
    module.addImport("dev_tools", sdk.module("dev_tools"));
    module.addImport("picking", sdk.module("picking"));
    module.addImport("log", sdk.module("log"));
    const test_mod = b.createModule(.{ .root_source_file = b.path("tests/remote_tests.zig"), .target = target, .optimize = optimize, .link_libc = false });
    test_mod.addImport("remote", module);
    test_mod.addImport("engine", sdk.module("engine"));
    test_mod.addImport("window", sdk.module("window"));
    test_mod.addImport("graphics", sdk.module("graphics"));
    test_mod.addImport("ui_core", sdk.module("ui_core"));
    test_mod.addImport("dev_tools", sdk.module("dev_tools"));
    test_mod.addImport("picking", sdk.module("picking"));
    test_mod.addImport("log", sdk.module("log"));
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const test_step = b.step("test", "Run package tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
}

/// Compose against the consuming project's single SDK instance.
pub fn createZengyModule(b: *std.Build, package: *std.Build.Dependency, sdk: *std.Build.Dependency, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, selected: *const std.StringHashMapUnmanaged(*std.Build.Module)) *std.Build.Module {
    _ = selected;
    const module = b.createModule(.{ .root_source_file = package.path("src/remote.zig"), .target = target, .optimize = optimize, .link_libc = false });
    module.addImport("engine", sdk.module("engine"));
    module.addImport("dev_tools", sdk.module("dev_tools"));
    module.addImport("picking", sdk.module("picking"));
    module.addImport("log", sdk.module("log"));
    return module;
}
