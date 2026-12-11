# Mac mini runner and Agent VMM scripts

The BridgeForTeams Mac mini runner (`mac-mini-provisioner`, installed as `bft-runner`), its installer, and Agent VMM CI scripts. Devices, Cloud VMs, and Workloads connect through the station (`systems/station/src/connector`), which speaks the wire protocol below. Ownership and recovery: [Compute and devices](../../docs/compute-devices.md#host-reconnect-and-runtime-recovery).

Cutovers: Agent VMM owns forward Host SQLite migrations from schema 39 (resolve the exact Host installation before deleting; never replay accepted input with unknown outcome after a reset). `salix-20261027000101` drops retired registration health columns (no backup needed); repair forward within the [release budget](../../docs/release-operations.md).

## Runner provisioning installer

BFT org settings generate a short-lived wrapper command ([runbook](../../docs/bridge-for-teams/design.md)); never copy raw `BFT_*` exports. The installer installs the Agent VMM Host and `bft-runner` (which registers, heartbeats, and applies installs, controls, and updates; it starts no agents) and loads no launchd service. Server and Runner releases advance together.

### Install trust

The wrapper endpoint runs the installer bundled in the running Server image with that image's immutable per-platform URL, size, and SHA; no catalog, `latest`, sidecar, local binary, or environment fallback. One install code authorizes one runner identity. Only `darwin-arm64` is accepted. It writes `$BFT_INSTALL_PREFIX/runner.json` (0600, may hold the runner token), `runner-install-status.json`, and `com.bridgeforteams.runner.plist` (no secrets).

### Operator commands

```sh
"$HOME/.bridge-for-teams/bin/bft-runner" dry-run   # register and heartbeat once, apply nothing
"$HOME/.bridge-for-teams/bin/bft-runner" doctor
"$HOME/.bridge-for-teams/bin/bft-runner"           # heartbeat and apply
"$HOME/.bridge-for-teams/bin/bft-runner" status
"$HOME/.bridge-for-teams/bin/bft-runner" logs
```

Never pass worker flags or config paths. `doctor`/`status` report local VMM state separately from heartbeat and Salix admission.

### Service and updates

1. Run the installer as the non-root service user (it rejects root and system launchd inputs); never run the runner as root.
2. An administrator installs the Agent VMM Host release separately.
3. For a system runner, install the executor at its protected path, configure it, then install after a foreground smoke test:

   ```sh
   sudo /usr/bin/install -d -o root -g wheel -m 0755 /Library/PrivilegedHelperTools
   sudo /usr/bin/install -o root -g wheel -m 0755 \
     "$HOME/.bridge-for-teams/bin/bft-runner-service-executor" \
     /Library/PrivilegedHelperTools/bft-runner-service-executor
   sudo /Library/PrivilegedHelperTools/bft-runner-service-executor configure --service-user <service-user>
   sudo /Library/PrivilegedHelperTools/bft-runner-service-executor install   # later: start | stop | remove
   ```

The executor accepts no plist, program, environment, or identity from config. Login-agent runners call the packaged updater with the exact release ID, HTTPS URL, SHA-256, size, and a stable request ID; failures keep the current bundle and never stop heartbeats. A system-daemon runner reports `agent_vmm_administrator_update_required` and never calls `sudo`. After cutover, repair forward with the same request; the old binary is not restored.

## Agent VMM release acceptance

The macOS signing job tests the signed Keychain provider with `AGENT_VMM_PROVISIONING_PROFILE_AFK` (authorizing `D9AAN3VJK8.com.afk-surf.agent-vmm-host`) via `build/host/test-keychain.sh`; unsigned local tests prove nothing about release Keychain access.
Cross-UID MCP acceptance on a release test Mac with two real login accounts: install and activate the Host as its service owner; issue and privately transfer one MCP token per account; in each account use Codex with its own token and create an environment resource; verify the other token cannot reach it; rotate the token key and verify both old tokens fail; issue replacements and verify both environments remain. The same-UID E2E does not prove this.

## Wire protocol

One JSON object per WebSocket text frame (`apps/salix_env/lib/salix_env/protocol.ex`):

| Direction                               | Frame                                                                                                               |
| --------------------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| server → connector (greeting)           | `{"type":"connected","connector_run_id":"env_…","device_id":"dev_…","connector_id":"conn_…"}`                       |
| server → connector (request)            | `{"id","type":"request","method","params"}`                                                                         |
| connector → server (ok)                 | `{"id","type":"response","result":{…}}`                                                                             |
| connector → server (error)              | `{"id","type":"error","error":"…"}`                                                                                 |
| either way (liveness)                   | `{"type":"heartbeat"}`                                                                                              |
| connector → server (on connect/refresh) | `{"type":"metadata","capabilities":{"agent_runtimes":[…],…},"skills":[…],"system_info":{…},"connector_health":{…}}` |

`system_info`: `hostname`, `os_type`, `os_version`, `arch`, `cpu_model`, `cpu_count`, `memory_total`, `collected_at`; sent on connect and every `--system-info-interval` (default 300 s, `0` off, `SALIX_CONNECTOR_SYSTEM_INFO_INTERVAL`).

### Runtime status

Runtimes report version and auth, app-server, and workspace readiness; failures carry a stable `readiness_issue` and bounded `readiness_message` that never contains raw provider output, credentials, commands, or absolute paths. `runtime_probe` can select only an inventoried provider and identity, never a caller-supplied command.

### Codex auth

`auth` V1 (`status`, `mode`, `requires_openai_auth`, `observed_at`, `issue`) never carries account identifiers, errors, credentials, commands, or paths. `runtime_auth_v1` connectors accept `runtime_auth_read`, `runtime_auth_login_start` (device code only; URL must be exactly `https://auth.openai.com/codex/device`; 15-minute ceremony, expiries beyond it plus 60 s are rejected), and `runtime_auth_login_cancel` (attempt id only in the JSON body of the `.../auth/login` DELETE route).

### Administrator auth

`runtime_auth_status` (cache read), `runtime_auth_verify`, `runtime_auth_login_start`, `runtime_auth_input_cancel`, each bound to an authorized actor and exact runtime carrier; `runtime_auth_input_begin`/`_submit` are refused. Codex: ChatGPT device login; Claude: explicit verification of its active Anthropic or OpenRouter profile (an API key stays unverified until it succeeds). Callers cannot choose provider, executable, path, endpoint, model, or settings shape. Attempts are fenced by runtime generation and ids.

### Connector health

`connector_health` is a numeric, schema-versioned capacity snapshot (epoch ms) with no paths, commands, identities, errors, payloads, or credentials; Salix alone owns online state.

### Methods

`exec`, `read`, `write`, `delete`, `stat`, `list`, `glob`, `grep`, `computer_use`, `runtime_probe`, `runtime_auth_*` (full list: `methods` in `systems/station/src/connector/connector.ts`). `exec` caps 64 KiB per channel; inline file I/O up to 10 MiB.

## Legacy External Session state

`<state root>/external-runtime/` is never opened, written, archived, or restored, but its presence still proves a managed Cloud VM disk admitted work.

## Reconnection

`--reconnect` (default) backs off exponentially with a fresh connector run. Salix heartbeats every 15 s and closes after 45 s without one; the connector closes after 45 s without any frame and abandons a handshake after 30 s.

## Path Semantics

`--root` is the base for relative paths; absolute paths are absolute. There is **no filesystem jail**: deploy as a correctly scoped OS user. Commands run via `/bin/sh -c`.
