# Release operations

Manifest validation, state schema, and approval parsing are enforced by `systems/apps/comma/lib/comma/release_manifest_v2.ex`, `Comma.ReleaseMigrationLint` (`release_manifest_v2_test.exs`), and `systems/ops/comma-release/release/shutdown_approval.go`. This page keeps operator procedures, approvals, and budgets.

## Authority and artifacts

Stage mainline artifacts and promote staging-proven releases only with `Comma Deployment`. Merge approval is not deployment approval; unmerged artifacts and recovery snapshots are never promoted. Check the deployed revision before claiming a live fix.

## Marketing website

`.github/workflows/client-build.yml` builds `website/dist` (`pnpm build:website:cloudflare`) and main deploys it with `pnpm deploy:website` to Worker `comma-website-static` on `comma.surf`. The `prod` token `COMMA_WEBSITE_CLOUDFLARE_API_TOKEN` needs Worker and custom-domain permissions. Keep Worker Git builds disconnected; no branch deployments.

## Staging Web (`app-staging.comma.surf`)

`.github/workflows/comma-pion-web-staging.yml` builds `clients/pion/packages/comma_web/dist-staging` (`build-web.sh --channel staging`, `REQUIRE_PDFJS=1`, `REQUIRE_MESH=1`) and deploys it via `clients/pion/packages/comma_web/wrangler.staging.jsonc` (`PION_SPA="1"`) to Worker `cue-web-static-staging` on `app-staging.comma.surf` using the `staging` environment (`CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID`). Keep `cue-web-static-staging` Workers Builds Git triggers disconnected so React Web commits never overwrite Staging Web. Production Web (`app.comma.surf`) remains on `clients/apps/web/wrangler.jsonc`.

## Rollout policy and human shutdown approval

Graceful rolling updates are the default. Mixed-version errors never justify shutdown; only an incompatible durable-data cutover (`exclusive`, the Session lifecycle hard cut, or the legacy shutdown path) does, and on staging it needs a human approval before migrations or writer fencing.

1. Start Comma Deployment. It opens one issue titled with `HUMAN APPROVAL REQUIRED - AGENTS MUST NOT APPROVE`.
2. Check the shutdown reason, durable facts, disposable scope, backup evidence, and recovery in the linked change.
3. A human with write access posts a standalone comment (`yes`, `ok`, `lgtm`, `approved`, `go ahead`, `同意`, `批准`, …).

Agents never post, edit, or impersonate approval, including with a human's token; GitHub cannot tell them apart. Slack replies do not approve. The executor waits 10 minutes; closure, edits, API failure, or timeout stop before shutdown, and old comments never approve a new invocation. Never bypass the executor with manual scale, shutdown, or Helm commands.

## Adding or repairing a migration

Every PostgreSQL or ClickHouse migration enters `systems/apps/comma/priv/release/migration-manifest-v2.json` in the same change as `expand`, `contract`, `exclusive`, or `local_seed` with its safety facts. Use the named manifest repair for the exact failure; never clear ledger rows or run `down` generically. Pending reserved legacy steps give `blocked_legacy`: do not convert them to ordinary exclusive mode.

### Long-running concurrent index steps

A step runs as `application_name` `comma-release:<step id>` with `statement_timeout` = `timeoutSeconds` (≤ 1800 s). A failed concurrent build leaves an invalid index.

1. Find the pid in `pg_stat_activity` by `application_name` (progress: `pg_stat_progress_create_index`).
2. `SELECT pg_cancel_backend(<pid>)`.
3. `DROP INDEX CONCURRENTLY IF EXISTS <index>` for each invalid index of the step.
4. Fix the migration or budget, then run the named repair.

## Data safety and recovery

Resolve a destructive target with a bounded read; never infer disposability ([Cloud VM data policy](compute-devices.md#cloud-vm-data-policy)). A destructive durable-data approval names: a fresh backup ID and time, an isolated restore rehearsal and its duration, the manifest owner and Data/Runtime approver, and exact migration IDs, checksums, and budget. PITR alone is not restore evidence.
Before cutover, recovery may restore the approved snapshot; after cutover, keep old writers stopped and repair forward.

### Salix PostgreSQL authority cutover

Exclusive step `salix-20261028000300` imports Session and Conversation units after old writers, callbacks, and maintenance stop. Unsettled publications stop import; never discard them or invent sequences.
`Comma.Release.inventory_salix_pg(:s | :c, cursor, opts)` validates read-only; `Comma.Release.import_salix_pg(:s | :c, confirm_no_writers: true, max_pages: 1)` resumes after the writer freeze. If old writers ran again, reset the approved import scope and never reuse old cursors.

### Agent VMM registration cutover

Expand `salix-20261103150000` folds installation operations into Registrations online; failure before commit retries the same migration, after commit repairs forward. Contract `salix-20261103150100` needs exact selection and a backup after no old Pod remains.

### Pre-cutover runtime repair

Dispatch Comma Deployment with `repair_release_id` (CLI: `comma-release repair --replace-release OLD_ID` with a new `COMMA_RELEASE_ID`). Requires `recovering`, no cutover, and no hard cut; new plans stay online.

### Forward repair

`prepare`, reruns, and `reconcile` never resume `forward_only`. Read `comma-release status`, fix the named failure, and keep the recorded `COMMA_RELEASE_ID`, chart, and configuration.

| Recorded `forwardPhase` | Resume |
| --- | --- |
| `cutover` | `comma-release migrate --resume-forward` |
| `applying` | `comma-release apply --resume-forward` (or dispatch `Comma Forward Repair`) |
| `verifying` | `comma-release verify --resume-forward` |

Add `--retry-failed` only after repairing a confirmed failed cutover. Then run `apply`, `verify`, `sync-provider`, and `finish-agent-configuration`. On failure, run `recover` with the same release ID first.

## Hard budgets

| Operation | Staging | Production | Responds |
| --- | --- | --- | --- |
| Rollout and convergence | 20 min | 20 min | Platform release operator, on-call |
| Writer-fenced cutover | 10 min | 5 min | Data/Runtime and Platform |
| Migration repair before escalation | 20 min | 10 min | Manifest owner, Data/Runtime on-call |
| Provider convergence | 30 min | 15 min | BFT provider on-call |
| Agent and Group handoff | 10 min | 5 min | Platform |

The first Salix PG production cutover has an owner-approved 15-minute total outage; prove it at production scale first. On expiry, stop promotion, keep the fenced Helm revision, and page Platform and Data/Runtime. [Cloud VM cutover](agent-runtime.md#cloud-vm-cutover) has no drain gate.

## Provider and Agent convergence

Core success does not wait for providers. Budget exhaustion sets `provider_degraded`, pages provider on-call, and keeps core `succeeded`; never roll back the application or database for it. Agent handoff failure exits nonzero: repair, then `comma-release finish-agent-configuration`.

## Secrets and packaged files

`comma-release` owns content-addressed candidate Secrets. Payloads never enter Helm values, rendered manifests, release state, logs, ConfigMaps, or charts. Pin Helm checksums; never install `latest`.

Legacy `:7443` `vmm-remote` retirement (one-time cleanup after cutover):

- **Rollback window**: keep the orphaned `:7443` Service, static regional IP, TLS Secret, and GCP KMS CA key versions untouched for at least **24 hours** after production cutover while confirming zero legacy host traffic on `:7443` and healthy `station_vmm` (`/v1/connect`) allocations.
- **Resource ownership verification** (before deletion): verify the Service and Secret carry Helm release ownership annotations (`kubectl -n comma get service/salix-vmm-gateway-remote secret/salix-vmm-gateway-tls -o jsonpath='{range .items[*]}{.metadata.name}: {.metadata.annotations}{"\n"}{end}'`) and confirm the static regional IP matches the Service's `status.loadBalancer.ingress[0].ip` (`gcloud compute addresses describe salix-vmm-gateway-<env>-ip --region us-west1 --format='value(address,status,users)'`) so no unrelated load balancer address is deleted.
- **Kubernetes & network cleanup**: the retired `salix-vmm-gateway-remote` Service carried `helm.sh/resource-policy: keep`, so Helm does not remove it automatically. Once verified, delete the orphaned Service (`kubectl -n comma delete service/salix-vmm-gateway-remote --ignore-not-found`), release the static regional IP (`gcloud compute addresses delete salix-vmm-gateway-<env>-ip --region us-west1`), and remove the retired `salix-vmm-gateway-tls` Secret (`kubectl -n comma delete secret/salix-vmm-gateway-tls --ignore-not-found`).
- **Retired KMS CA disposition**: disable (do not immediately destroy) the retired GCP Cloud KMS CA key versions (`gcloud kms keys versions disable ...`) after the 24-hour rollback window, retain disabled versions for auditability for 30 days, and schedule destruction only after confirming no legacy client or audit trail depends on them.

## Completion evidence

Record candidate and deployed revisions, final core and provider state, fence status, data verification, required re-enrollment, and elapsed budget. Workflow or Pod health alone is not convergence.

## Self-hosting with Compose

Root `compose.yaml` is a single-node install, never hosted environments ([guide](../systems/DEPLOYMENT.md#self-hosted-compose)). Stop serving containers before schema upgrades and keep all named volumes. Back up PostgreSQL, object storage, ClickHouse, Redis, and the configuration volume together while stopped, and verify a restore on isolated volumes before switching users.
