# @comma/mesh

Direct client-core ↔ station connections and the `comma/mesh/1` protocol: client half `MeshClient`, serving half `serveMesh`. Credentials, authorization (`verify`, `handle`), device identity, request paths, and relay choice belong to the caller.

## What is in this package

- `link.ts`: the QUIC surface the mesh needs (`MeshEndpoint`, `MeshConnection`, `BiStream`). A peer is named by its endpoint id, an Ed25519 public key. A connection can say how it runs (`nextVia`: direct, an iroh relay, or Salix) and tells each change.
- `native-link.ts`: that surface on an iroh binding that answers as the station's addon does. The desktop's and the browser's bindings both answer so.
- `station-native.ts` (`@comma/mesh/station-native`): that surface on the station's native addon (`systems/station/native/mesh`, `mesh.node`, Node), which is iroh. The connection is direct when the network allows it, through a relay otherwise. The desktop app carries the addon in its bundled station. A client's endpoint is never announced. With relays, it looks stations up on the LAN and in the DHT. With `salixOnly`, it has no IP path and no relay, and reaches stations through Salix alone, to test that path.
- `native/` (Rust, `comma-mesh-native`): the same endpoint for the phones, linked into the client core's engine (`clients/packages/core/native/engine.cpp`) as a static library. The engine answers the core's `mesh.*` operations with it (`clients/packages/core/src/hosts/mobile-mesh.ts`). It is the station's iroh with the same settings and the station's Salix transport, and it carries Salix's sockets itself. It does not look stations up by mDNS: a phone dials the addresses the control plane gives. `systems/station/scripts/native.ts` builds it (part `client-mesh`, for `android-arm64`, `ios-arm64` and `ios-sim-arm64`), and the Android and iOS builds fetch it prebuilt. A build that cannot get it reaches no station. The same part is built as a shared library for `darwin-arm64`, `linux-x64` and `win32-x64` (`cargo rustc --crate-type cdylib`), which the Pion desktop app loads at run time (`clients/pion/packages/comma_mesh`). `examples/mesh_station.rs` is a station on loopback that speaks `comma/mesh/1` and as much of a station's API as a new Task and its chat need, for that app's end-to-end runs. `examples/salix_relay.rs` is Comma's client relay on loopback (single-use tickets, the endpoint key's register, frames passed between the endpoints registered), so those runs reach a station through Salix alone.
- `wasm/` (Rust, `comma-mesh-wasm`) and `web.ts` (`@comma/mesh/web`): the same endpoint in the browser, through iroh relays and Salix only, because a browser has no UDP. The web app's core worker loads it the first time it reaches a station (`clients/apps/web/vite.config.ts`, `virtual:comma-mesh`). `systems/station/scripts/native.ts` builds it (part `web-mesh`, target `wasm32`, with the Android NDK's clang). A build that cannot get it reaches no station.
- `salix-relay.ts`: Salix as a relay, for an endpoint bound with `salixRelay`. By default (`salix-first`) it ranks with direct paths and races them by round trip, with an iroh relay as the backup; with `relay-first` it goes last. What the control plane says (`route_policy`) picks, read only at bind: a change needs a rebuilt endpoint and moves nothing already open. Under `relay-first`, a local test found Salix took over about 30 seconds after the relay went down, and an open connection did not move back within 60 seconds of its return. A socket holding more than 128 KiB unwritten takes no more packets (it can pass that by one), and QUIC sends them again. That bounds the backlog and does not put control first: packets and control messages share the socket. It opens Comma's client relay socket with a single-use ticket, proves the endpoint's id over the socket's challenge, and carries the endpoint's packets in binary frames. Each peer's packets go on the socket that the peer was last heard on. The caller gives it how to sign with the endpoint's key: Node's crypto on the desktop, the browser build on the web.
- `wire.ts`: the `comma/mesh/1` protocol, both directions.
- `client.ts`: requests to peers. Keeps one connection per peer and opens a new one after the old one goes. Asks the caller for a credential at each hello and at each renewal. Says how each open connection runs (`nextVia`).
- `server.ts`: admits a connection by its credential (`verify`) and answers each request (`handle`).
- `screen-wire.ts`: the frames of a view of a station's screen, both directions (below).
- `memory.ts` (`@comma/mesh/testing`): endpoints in memory, for tests. Nothing in it is timed.

## What is not in this package

- What a credential is, who issues it, and what a principal may do. `verify` and `handle` belong to the caller.
- Device identity, enrollment and presence.
- The requests a station serves (paths and bodies).
- Which relays to use and where the addon is. The caller gives them to `bindNativeEndpoint`.

## Protocol `comma/mesh/1`

Frames: 4-byte big-endian length + UTF-8 JSON, ≤ 64 KiB.

1. First bidirectional stream is control: `{"type":"hello","version":1,"credential":…}` → `welcome` or `refused` (`code`, `message`; nothing more is served).
2. `{"type":"credential","credential":…}` on control → `renewed` or `refused`.
3. Each further stream is one request: `{"type":"request","method","path","headers"}` + body, finish → `{"type":"response","status","headers"}` + body, or one `{"type":"error","code","message"}`.
4. `credential_expired` → renew once and resend only replayable bodies.
5. Stream reset codes: 1 `cancelled`, 2 `protocol`.

Mesh error codes: `unauthorized`, `credential_expired`, `internal` (details stay on the server), `protocol`, `frame_too_large`, `unreachable`, `disconnected`, `cancelled`, `closed`.

## Views of a screen

`GET /screens` (old stations 404: never send a view to an unlisted screen, it reads the whole body first), `GET /screens?devices=1`, `POST /screens/start`, `POST /screens/<id>/close`, `POST /screens/<id>/view` (ask in `x-comma-screen`; 200 `application/x-comma-screen` or `{error}`, 403 without Full access). Frames: `config`, `video`, `state`, `input`, `ack`, `keyframe`, `control`.

- Pacing follows client `ack`s (`screen-pace.ts`; none → two frames). `state.ended` with `endedCode: "screen_refused"` waits for a manual retry.
- `{control: boolean}` switches Watch/Control in place: Watch drops later input at once; Control rechecks credential, owner, Full access, drive permission, non-preview, and the device instance (accepted race: [android-screen.md](../../../systems/station/docs/android-screen.md#which-device)); refusal returns `refused` and stays on Watch. Old stations (no `switches: true`) need a new view for Control.
- Rate ceiling pixels × 16 (≤ 60 Mbit/s), 8 Mbit/s through Salix (relay passes 4 MiB/s per connection, 2 MiB/s per node); `quality` `smooth`, `hd`, `original` ([details](../../../systems/station/docs/desktop-screen.md)). Only `codecs` and `control` are required; new fields must stay optional.
- `agent`, `agentPointer`, `cursor`, `video`, `latency` ride in `state`.
