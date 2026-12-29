# Station Black-Box Conformance Harness (57 Remote Methods)

Out-of-process black-box conformance test harness and permanent scoreboard oracle for `systems/station` (covering all **57** remote method keys defined in `systems/station/src/connector/connector.ts:554-632`).

## Design Principles

- **Strictly out-of-process**: Spawns real Station OS processes over loopback TCP/WebSocket (`ws://127.0.0.1:<port>/v1/connect`) and never imports from `systems/station/src/**`.
- **Full wire coverage**: Implements JSON text frames and `0x02` binary stream frames (`[0x02][u32 BE jsonLen][JSON header][raw bytes]`) with ACK flow control (`read_stream`, `write_stream`, `read_ref`, `meeting_artifact_read`, `lan_tcp_dial`).
- **Binary-agnostic (`--station-cmd`)**: Defaults to the frozen Node Station (`systems/station/src/main.ts`), and switches to any future Pion Station binary or wrapper script via `--station-cmd` with zero harness edits.
- **Complete 57-method manifest**: `manifest.json` catalogs all 57 methods (8 Workload-only + 49 regular/device/config-gated) with input shapes, preconditions, expected success/error contracts, and honest `env_gate` markers.

## Files

- `manifest.json` — Authoritative 57-method specification (1:1 bijection asserted at startup).
- `protocol.ts` — Standalone JSON & `0x02` binary stream frame codec.
- `fake-salix.ts` — Local HTTP/WebSocket Fake Salix server (auth, metadata, `connected` handshake, heartbeat, binary streams, outbound Station RPC handlers).
- `fixtures.ts` — Local loopback HTTP/UDP/TCP echo servers, fake `meetnative` server (with `/meeting-events` artifact callback), fake Electron Main MCP server, `local_file_index` v2 fixture, and durable-archive import receipt fixture.
- `launcher.ts` — Out-of-process Station spawner for `desktop_instance`, `workload`, `scoped_readonly`, and `auth_rejected` profiles with exact-PID cleanup (including automatic reaping of detached `comma-runner` daemons under each instance's `dataDir`).
- `scenarios.ts` — Table-driven conformance scenarios covering all 57 methods.
- `run.ts` — CLI runner emitting structured scoreboard JSON (`total=57, executed, passed, env_gated, failed`).

## Usage

Run against the default Node Station:

```bash
node systems/station/test/blackbox/run.ts \
  --out /tmp/station-scoreboard.json \
  --log /tmp/station-blackbox.log
```

Run against a custom target binary (e.g., future Pion Station binary or wrapper):

```bash
node systems/station/test/blackbox/run.ts \
  --station-cmd "/path/to/comma-station-pion" \
  --out /tmp/pion-scoreboard.json
```

Run a subset of methods while iterating:

```bash
node systems/station/test/blackbox/run.ts --only exec,read_stream,write_stream,read_ref
```

## Scoreboard Schema

`--out` writes a JSON report containing:

- `total`: Always `57`
- `executed`: Number of methods executed live against the spawned Station process(es)
- `passed`: Methods whose primary functional path and negative/error assertions passed end-to-end
- `env_gated`: Methods whose full happy path depends on platform/hardware/cloud prerequisites not present on this host (e.g., macOS Spotlight/Computer Use/Live Control/iOS Simulator, attached Android ADB device, Cloudflare R2 signed URLs, or live coding-repo/agent turns), while their wire-level refusal/fallback contracts were still verified live (`contract_verified: true`)
- `failed`: Methods with any failed assertion (causes non-zero exit code)
- `protocol_checks`: Verifies out-of-process PIDs, heartbeat roundtrip, `401` auth rejection on `/v1/connect`, zero malformed frames, zero protocol errors (strict decode-before-count and monotonic `tcp_ack` / `write_stream` checks), and bidirectional `0x02` binary stream frame counts (any failure exits non-zero)
