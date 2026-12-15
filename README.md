# Remote development

The optional remote package provides development and inspection infrastructure. It is not an integrated SDK namespace or a multiplayer framework. Do not expose inspection endpoints to untrusted networks without reviewing authentication and access policy.

## Zig Build integration

Remote is optional development infrastructure. Add it as a Zig dependency only to projects that need inspection services, then compose its public module from your project's `build.zig` with the shared SDK dependency and register it explicitly. The package does not open endpoints or install itself automatically; keep its access policy under the game's control.

Remote 0.2.0 targets SDK 0.4.x; 0.1.0 targets SDK 0.3.x. Its `build.zig.zon` pins the SDK revision for reproducible builds. Run `zig build test` with Zig 0.17.1. See the [provider documentation](https://github.com/zengyengine/website/blob/main/content/docs/packages/official/remote.md) and [package usage guide](https://github.com/zengyengine/website/blob/main/content/docs/packages/using-packages.md).
