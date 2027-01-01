# Remote development

The optional remote package provides development and inspection infrastructure. It is not an integrated SDK namespace or a multiplayer framework. Do not expose inspection endpoints to untrusted networks without reviewing authentication and access policy.

## Zig Build integration

For a consumer-owned SDK build, pass `.@"source-only" = true` in the package dependency options before composing the module with your selected SDK. This prevents a second SDK resolution; standalone package tests use the default build mode.

Remote is optional development infrastructure. Add it as a Zig dependency only to projects that need inspection services, then compose its public module from your project's `build.zig` with the shared SDK dependency and register it explicitly. The package does not open endpoints or install itself automatically; keep its access policy under the game's control.

Remote 0.2.0 targets SDK 0.5.0. Its `build.zig.zon` pins the SDK revision for reproducible builds. Run `zig build test` with Zig 0.17.1. See the [provider documentation](https://github.com/zengyengine/website/blob/main/content/docs/packages/official/remote.md) and [package usage guide](https://github.com/zengyengine/website/blob/main/content/docs/packages/using-packages.md).
