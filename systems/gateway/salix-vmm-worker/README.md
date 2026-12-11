# salix-vmm-worker

The Agent VMM worker of one Salix node, started and owned as a port by `SalixStore.AgentVMM.Worker`. It keeps transport state only; Salix owns registration, allocation, command, session, mesh, and trust facts. `proto/` holds the protobuf schema (compiled without `protoc`); the image builds it in a stage of `systems/Dockerfile`.

## Host connections

TLS 1.3, ALPN `agent-vmm/rpc/1`, then `yamux`, one stream per call. Frames: tag byte, big-endian `u32` length, payload: `0x00` request header JSON (`v`, `method`, `metadata`, `timeout_ms`), `0x01` one protobuf message, `0x02` end of request, `0x03` status JSON (`code`, `message`, `details_b64`).
Hosts call `RemoteControllerService/Connect` and the six `PersonalMeshRegistryService` methods with the registration ID and `authorization: Bearer <base64>`. Only `HostHello.protocol_version` `5` is accepted (`REMOTE_PROTOCOL_UNSUPPORTED` otherwise). Salix authenticates and settles the hello before readiness; claim failures retry 200 ms–5 s without closing; an inventory-changing command ends the connection after its result commits.

## Runtime sessions

A succeeded `OpenSession` binds one allocation generation to its connection; runtime calls carry `x-agentvmm-allocation-id`, `x-agentvmm-allocation-generation`, and `authorization: Bearer <tunnel_nonce>`. Salix names one typed operation per call; no arbitrary Host RPC. `process.start` is idempotent by request ID (≤ 256 processes, 1024 start records per session). Timeouts: 90 s, `compute.image.import` 750 s. Errors use a finite vocabulary; Host error text and resource names never reach Salix.

## Salix side

JSON frames with `{:packet, 4}`: stdin/stdout (configuration first, `ready`, `call`, `event`, `reply` per `SalixStore.AgentVMMGatewayControl`) and a Unix socket in a Salix-only directory (`session_call`; `iroh_tunnel` carries one `agent-vmm/service-tunnel/1` stream; ≤ 64 tunnels, 15 s to connect, 1 h lifetime). The worker exits when stdin closes.

## Tests

```sh
cargo test
make testhost PROFILE=dev   # salix_vmm_test_host; apps/salix_web/test/agent_vmm_worker_e2e_test.exs runs it against the real store
```

The `test-host` feature is never in the release image.
