# Comma station

The resident process on every machine that serves Comma (user devices, Cloud VMs, Compute workloads); it replaced the Go `salix-connect`. External-runtime conversations (Codex, Claude Code, Antigravity CLI) are station-local chats; Salix hands a Worker's input to a chat and reads its outcome. Process and compatibility contracts: [docs/station-ts.md](docs/station-ts.md).

## Commands

```sh
pnpm --dir systems/station check
pnpm --dir systems/station test
node systems/station/scripts/native.ts status
```

## How Salix reaches the station

- **One outbound connection.** The station dials Salix `/v1/connect` (`src/connector/`, `src/connector/service.ts`) and listens on no port for Salix, on a user's computer, a Cloud VM, or an Agent VMM container. Stream chunks travel as binary frames (`SalixEnv.Protocol.encode_stream_binary`), base64 JSON only for peers that do not accept them. Stations and clients speak iroh; Salix relays iroh packets per Workspace as a custom transport (no separate relay service).
- **A desktop's own station** is in no roster and serves only `comma/mesh/1` to that device's owner when the Debug setting allows (`src/mesh/device-mesh.ts`, [Station](../../docs/architecture/DOMAIN_CONCEPTS.md#station)).
- **Device credential**: minted by Electron Main with the user's Session for 2 hours and renewed on the live connection (`connector_credential_renew`) a quarter of its life before expiry; a connection is served only while it holds an unexpired, unrevoked credential. Salix never mints one by itself. `/stations/install.sh` computers get a non-expiring enrollment credential that ends when the device is removed.
- **Workload credential** (`SALIX_WORKLOAD_CREDENTIAL`, `Compute.WorkloadCredential.issue_connect`): names the Workload and generation, no expiry; Salix refuses a non-current generation and rechecks before each command except reads and stops. The station removes it from its environment, but anything it runs (as root in a Cloudflare Container) can still read it from `/proc/<pid>/environ`, and in a coding sandbox `/run/sbx/secrets`: **what the station runs can act as the station.**
- **What a credential allows**: both allow environment work and Salix Tasks ([tasks.md](docs/tasks.md)); only a workload credential may quiesce, release, resume, and export or import archives (via pre-signed URLs), and it places a Group Workload's reported `station_identity` key in the roster without proof (coding sandboxes are not placed).
- **People** reach a user's station over iroh `comma/mesh/1` (`@comma/mesh`, `src/mesh/comma.ts`) with member credentials.
- **The desktop app** runs one station per machine from its bundled release (`scripts/bundle.sh`, own Node because RunAsNode is off); each signed-in Workspace is an instance file in `<data>/connector/instances`, removed at sign-out. launchd keeps it running after the app quits.
- **System proxy**: an HTTP(S) proxy for the Salix server goes into the instance file as `connector.proxy`; the station tries it first and dials directly after 10 s, but a Salix refusal through the proxy stands. SOCKS, the presence socket, and other HTTP requests ignore it.
- **macOS folder permissions**: the app's station is the app's child, so Desktop, Documents, and Downloads prompts appear for the app (never for a launchd station). Reads waiting over 5 s, EPERMs in those folders, and `Operation not permitted` lines from `exec` get guidance naming privacy protection only as a possible cause (Files and Folders for the app, Full Disk Access for launchd), ending with a `comma:screen/<device id>/display` link. Searches from home or above open those folders first under one 5 s deadline. Choosing app hints by `COMMA_APP_PID` is a heuristic. Off macOS errors are unchanged.

Cloudflare Group VMs retire through the [Cloud VM cutover](../../docs/agent-runtime.md#cloud-vm-cutover). Agent VMM Workloads update with the runtime catalog; desktop apps with their own update.

## Standalone release

`/stations/install.sh` installs it without the desktop app. `station-release.yml` publishes main to `https://cue-release.afk.surf/station-release` (`<commit>/comma-station-<platform>.tar.gz`, `latest.json`, `inputs/<hash>.json` from `scripts/release-inputs.sh`); a Comma release pins its revision's input-hash manifest.
