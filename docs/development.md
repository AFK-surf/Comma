# Development

Local runs do not validate releases. See [Testing](testing.md) and [Release operations](release-operations.md).

## Comma App

Staging UI work:

```sh
COMMA_BUILD_FLAVOR=dev COMMA_API_BASE_URL=https://salix-staging.comma.surf pnpm --dir clients dev:electron
```

This runs Comma Dev (`comma-dev://`). Never select the staging flavor (it shares the installed Comma Staging profile) and never clear a profile automatically to switch backends. Local backend or fixtures: `make dev-electron`. Package only to validate signing, keychain, installation, updates, or packaged resources.

## App proof provider configuration

`comma.auth.abuse` in [config.example.json](../systems/config/config.example.json); real secrets go in the secret-mounted `config.json`. Keep `enabled: false` during setup. `comma.auth.redis_url` selects the challenge store. Never add fake proof acceptance to production configuration; local checks: [abuse chain](testing.md#app-registration-abuse-checks).

| Field | Value |
| --- | --- |
| `turnstile.site_key`, `turnstile.secret` | Managed widget (no pre-clearance) allowing `salix.comma.surf` / `salix-staging.comma.surf` |
| `apple.app_id`, `apple.environment` | e.g. `TEAMID.surf.comma.ios`; `production` for TestFlight and App Store |
| `play.project_number` | Linked Google Cloud project (decimal string) |
| `play.decoder_service_account` | Runtime identity needs `iam.serviceAccounts.getAccessToken` on it; no private key in config |
| `play.certificate_digests` | **Play Console → App integrity → App signing key certificate** SHA-256, as unpadded URL-safe base64 of the 32 bytes (not the upload key) |

Enable App Attest on the main iOS App ID. Regenerate the profile and update `IOS_APP_PROFILE_B64` in `ios-testflight`.
See the [TestFlight secrets and variables](../clients/apps/apple/README.md#testflight). Play Integrity checks package `surf.comma.android` from a Play internal-testing install.

## Local model switching

If model selection returns `agent_configuration_rollout_pending`: check bootstrap, run `make dev-container-restart` with the original port overrides (e.g. `COMMA_DEV_REDIS_PORT=16379`), retry, and confirm with `GET /v1/comma/workspaces/:workspace_id/agent-models`. Never write admission markers by hand or swap API keys to hide it. Local bootstrap refuses databases with Bridge tables.

## Local subscription setup

After a Compose volume change, run `make dev-container-rebuild` with the original port overrides. The local key lives at `/var/lib/comma-dev/subscription-storage-key` in `comma-dev-cache` (override: `subscription_proxy.storage_key`, then `SALIX_SUBSCRIPTION_STORAGE_KEY`). Keep it with the database; never delete the volume to repair startup.

## Cloud VM stations

[Domain concepts](architecture/DOMAIN_CONCEPTS.md#cloud-vm-stations). Image changes deploy only through the mainline release flow. A Group VM wakes only with the exact parameters from `device.get`; callers retry after `vm_waking`. Disk loss follows the [Cloud VM data policy](compute-devices.md#cloud-vm-data-policy); old gzip or Salix-S3 archives are not restored.

## Compute Node Host setup

Lifecycle: [Compute Node initialization](product-features.md#compute-node-settings-and-initialization). Electron Main variables:

| Variable | Meaning |
| --- | --- |
| `COMMA_VMM_DOWNLOAD_URL` | HTTPS archive (default from `.github/agent-vmm-host.json`, SHA-256 and size pinned; an override is unpinned) |
| `COMMA_VMM_SOURCE_PATH` | Dev-only VMM checkout; builds a local bundle and repairs the shared VMM service to use it (interrupts other registrations; no download fallback) |

Claim endpoints need HTTPS (HTTP only on localhost). The renderer never supplies an executable, path, or URL. A whole-Host restart interrupts all registrations; force disposal needs separate confirmation.

### Host preparation

Preparation does not prove readiness: that needs Host health, a Gateway connection, and Salix admission. Traversal and symbolic links are rejected.

## Local Agent VMM Worker

Set `SALIX_AGENT_VMM_GATEWAY_ENABLED=true` and the worker variables in `systems/config/runtime.exs`; build with `make -C systems/gateway/salix-vmm-worker`. Certificate paths must exist inside the Salix container, and the Host must use an address the container resolves. A restart drops live sessions.

## SSH terminal development

```sh
# after Comma migrations, on a backend running comma_product
COMMA_SSH_LISTEN_PORT=2222 <start backend>
ssh -t -p 2222 -o IdentitiesOnly=yes -i ~/.ssh/id_ed25519 comma@localhost
```

Enter your email and code, then pick a workspace ([commands](clients.md#ssh-terminal-client)). Staging and production use a TCP LoadBalancer ([Kubernetes](../k8s/comma/README.md#ssh-terminal-endpoint)).
