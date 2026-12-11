# CommaCore

The native Apple core keeps credentials in Keychain and bounds SSE frames and queues before publication.

Run tests from the repository root:

```sh
swift test --package-path clients/packages/apple-core
```

Use explicit cache paths when the shell sandbox cannot write default Swift caches:

```sh
CLANG_MODULE_CACHE_PATH=/tmp/comma-clang-cache \
SWIFT_MODULECACHE_PATH=/tmp/comma-swift-cache \
swift test --package-path clients/packages/apple-core \
  --scratch-path /tmp/comma-apple-core-build \
  --cache-path /tmp/comma-swiftpm-cache --disable-sandbox
```

[Native client contracts](../../../docs/clients.md#native-apple-clients) own the product behavior and request budgets.
