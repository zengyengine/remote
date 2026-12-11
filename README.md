# Remote development

The optional remote package provides development and inspection infrastructure. It is not an integrated SDK namespace or a multiplayer framework. Do not expose inspection endpoints to untrusted networks without reviewing authentication and access policy.

## Published release and installation

[v0.1.0](https://github.com/zengyengine/remote/releases/tag/v0.1.0) is published for Zengy SDK v0.3.0. From a compatible managed game:

```sh
zengy add remote
```

The source on this branch is the unpublished 0.2.0 candidate for Zengy SDK 0.4.0.

Use the provider in a controlled development environment; inspect its public API for actual services.

Managed projects generate provider composition; custom unmanaged applications wire their own dependencies. Consult the [registry](https://github.com/zengyengine/registry), [official documentation](https://github.com/zengyengine/website/blob/main/content/docs/packages/official/remote.md) and [package usage](https://github.com/zengyengine/website/blob/main/content/docs/packages/using-packages.md). Run the standalone tests against the SDK pin in build.zig.zon. Published tags remain immutable.
