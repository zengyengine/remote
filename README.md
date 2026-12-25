# Remote development

The optional remote package provides development and inspection infrastructure. It is not an integrated SDK namespace or a multiplayer framework. Do not expose inspection endpoints to untrusted networks without reviewing authentication and access policy.

## Zig Build integration

Remote is optional development infrastructure. Add it as a Zig dependency only to projects that need inspection services, then compose its public module from your project's `build.zig` with the shared SDK dependency and register it explicitly. The package does not open endpoints or install itself automatically; keep its access policy under the game's control.

Remote 0.3.0 targets SDK 0.5.x; 0.2.0 targets SDK 0.4.x; 0.1.0 targets SDK 0.3.x. Its `build.zig.zon` pins the SDK revision for reproducible builds. Run `zig build test` with Zig 0.17.1. See the [provider documentation](https://github.com/zengyengine/website/blob/main/content/docs/packages/official/remote.md) and [package usage guide](https://github.com/zengyengine/website/blob/main/content/docs/packages/using-packages.md).

## Use

`RemoteInspectorService.handleRequest` answers one JSON-RPC 2.0 request about a running app. Send `rpc.discover` for the list of methods with their access, permission and description.

```zig
try app.registerModule(remote.module());
try app.initialize();

const service = app.resources.get(remote.RemoteInspectorService).?;
service.permissions = .{ .edit_components = true };

// Optional: serve local tools at http://127.0.0.1:15702.
_ = try remote.http.start(&app, .{ .token = token });
```

```sh
curl -s http://127.0.0.1:15702 -H "Authorization: Bearer $TOKEN" \
  -d '{"jsonrpc":"2.0","id":1,"method":"metrics.get","params":{"prefix":"frame/"}}'
```

| Methods | Purpose |
| --- | --- |
| `rpc.discover` | Methods, permissions and features |
| `world.*`, `component.*`, `resource.*`, `type.*`, `relation.*` | Snapshots, reflected values, hierarchies and edits |
| `scheduler.*` | Systems, order, parallel batches and dependencies |
| `metrics.*`, `profiler.*`, `diagnostics.get_metrics` | Metrics with history, frame spans, system times, trace export |
| `events.*` | Bounded event subscriptions that the client polls |
| `simulation.*` | Pause, resume and step through the integration |
| `schema.*`, `zengy/*` | Protocol of 0.2: flat schemas, entities, panels, focus and logs |

Metrics and spans need the SDK's `observability` plugin. Reflected types need `App.registerInspectableComponent` or `App.registerReflectedResource`; only fields declared `script_visible` are shown, in the methods of 0.2 as well. Flat schemas, as C plugins and scripts register them, declare no visibility and are shown in full.

A plugin adds its own methods from its `start` hook with `remote.registerPluginMethod`. They are removed with the plugin.

## Access policy

- Clients can only read until the host sets `permissions`. Each kind of change has its own permission.
- The service answers nothing in ReleaseFast and ReleaseSmall builds unless the host sets `enabled`. The HTTP transport also needs `allow_release` there.
- The HTTP transport listens on 127.0.0.1 only. It refuses requests that carry an `Origin` header or name another host, so web pages cannot use it. Other programs on the machine can connect; set a `token` to keep them out. It has no encryption: do not forward the port to a network.
- An HTTP client has `timeout_ms` to send its request and to read the answer. After that it is disconnected, so silent clients cannot occupy the few places. Connections are not limited per program: a local program that keeps reconnecting can still slow others down.
- HTTP requests run between frames on the app's thread. Read methods can be expensive; the number per frame is limited.

## Changes in 0.3.0

- `RemoteInspectorService.read_only` is replaced by `permissions`. `setReadOnly(false)` grants everything, as before.
- An edit hook no longer bypasses read-only mode. Grant `edit_components` to let edits reach it.
- `zengy/set_component_field` applies the field rules of the schema and is refused while systems execute.
- `schema.describe`, `zengy/get_entity` and `zengy/set_component_field` treat fields that are not `script_visible` as missing.
- Failed requests never contain unescaped text, and unknown handler errors become error responses. Errors of an edit hook are still returned to the caller of `handleRequest`; the HTTP transport answers them with status 500.
