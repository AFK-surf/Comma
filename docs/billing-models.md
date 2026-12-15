# Billing and models

Admission, grant issuance, refunds, and selection paths are covered by `billing_core`, `comma_web`, and `salix_agent` tests. This page keeps money and model contracts.

## Financial authority

- PostgreSQL grants own balances; ClickHouse is analytics only and never feeds admission, issuance, or compensation. Delayed dashboards cannot prove credits. Fee admission: `BillingCore.FeeControl.authorize/1` ([paid-work admission](architecture/DOMAIN_CONCEPTS.md#paid-work-admission)).
- Plan, package, and provider lookup keys are stable product identity; Stripe IDs are synced mappings. Migrations never sync providers.
- Only confirmed cash grants credits, one Grant per invoice or PaymentIntent allocation. Upgrades grant the prorated positive difference (rounded down). Full refunds and lost disputes revoke unspent and future rights; open disputes suspend them; partial refunds keep credits.
- Subscription changes keep cadence; a downgrade applies at renewal; failed payments keep the current tier. An unknown change result blocks another change.
- Comma Recharge expires at UTC month end; CFT [organization top-ups](architecture/DOMAIN_CONCEPTS.md#team-workspace-credit-pool) never expire ([cutover task](../systems/apps/bridge_for_teams_core/lib/mix/tasks/cue.org_pool_cutover.ex)).
- Redeem codes bind a Package Version; monthly packages have one Cycle and annual ones twelve, each expiring at Cycle end. Repair missing annual Cycles through the subscription command with the original redemption identity.

## Comma BYOK

Provider keys stay in the [client core](../clients/packages/core/src/sign-in-loopback.ts), never a renderer. Tenant-credential calls record `not_billable` and skip model-credit charges; platform calls keep them. Self-hosted Compose (`COMMA_ENVIRONMENT=selfhost`) issues one `unlimited_metered` grant and needs no Stripe.

## Default Router and Worker models

An Agent holds `model` or follows its role's Platform Model tier; an unset tier fails its following Agents until configured. BFT admins restrict choices ([model settings](bridge-for-teams/design.md#model-settings)). [Platform Router](architecture/DOMAIN_CONCEPTS.md) keys: `record` charges 0, `deduct` spends credits.

## Free Comma Router models

Comma Admin Billing holds a database list of at most 100 provider/SKU pairs (empty by default; saves need confirmation, reason, and audit; no file or env configuration). A matching Router main-model call needs no credit balance, ignores the spend cap, and records `charge_status = free_router_model`. Workers, tools, compute, and storage keep their rules. List changes affect later admissions only.

## Subscription accounts

`/v1/comma/workspaces/:workspace_id/subscription-accounts` imports, updates, deletes, refreshes quota, and runs OAuth; responses set `Cache-Control: no-store`. JSON imports (BFT only) are limited to 2 MB.
`POST /:id/quota/reset` takes `version`, `request_id`, and for Claude `kind` (`session`, `weekly`, `model`, `full`, `credit`); reuse `request_id` on retry. A refresh failure never undoes a confirmed reset. Pool calls have no model-credit charge.
Local setup: [Development](development.md#local-subscription-setup), [model switching](development.md#local-model-switching). The desktop menu bar shows cycle credit use and 5-hour and weekly quota for at most three plans, reading at most once a minute while open.

## Sandbox starts

The Workspace pays for a [sandbox Task](compute-devices.md#coding-sandboxes)'s VM: `vm`, provider `l4es`, SKU `sandbox-<size>` (`SalixWeb.CodingSandboxes.authorize/5`). A placement refusal creates no Task; a wake refusal leaves it stopped. Running time is metered in 15-minute segments; a `sandbox_keepalive` refusal stops the sandbox.
Unpriced usage is `pending_pricing`, then `expired_unpriced` after 31 days. Set the first price's `effective_at` to the charging start; earlier intervals are `waived_pre_pricing`.

## Runtime agent pages

`GET /v1/runtime/agents/page?group_id=…&limit=1..100` returns `data`, `next_cursor`, `has_more`. Filters apply per page, so follow the cursor while `has_more` is true even on empty pages. `include_archived=true` adds archived Agents. `GET /v1/runtime/agents` keeps its array response.

## LLM usage delivery

Usage is buffered in node-local ETS (1,000 rows) with no durable journal: the owner accepts loss on crash, capacity rejection, or shutdown timeout (30 s drain). Ledger idempotency prevents duplicate debits on retry.

## Codex subscription images

`provider_config.account_pool = "codex"` on an OpenAI image choice routes it to the Tenant's Codex subscription. Tenant, endpoint, key, and header fields from users cannot change that route. Empty pools fail without platform fallback; Claude image pools are unsupported.

## Task model selection

The Dashboard Group page edits a route table (Key, Description, Model, Reasoning effort): at most 32 entries and 8 KiB, keys ≤ 128 bytes, descriptions ≤ 1024 bytes. JSON files use `mode: routes`, `schema_version: 2`, `entries`, at most 64 KiB, and omit the enable switch, Profile, and revision. Stale editors are rejected.
Optional Group `task_model_selection` picks an internal Task's model before its first commit when no explicit model is given (`routes` classifies against descriptions; one entry selects directly; `jev` asks for one candidate). In `explicit` mode every creation path must supply model, effort, and Profile. A computer-use Task (`conversation_metadata.voice_cua_mode` or `computer_use` true) always skips Group and platform `routes`/`jev`. A new single-session Salix Task with no explicit `model`, external `runs_on`, or `sessions` list runs `gpt-6.1-terra` at `low` effort when the organization `model_filter` allows it and a platform or subscription source serves it; otherwise it keeps the static Group or Worker default. Explicit `model`, external `runs_on`, `sessions`, and `explicit` mode keep their own rules. A decision failure leaves the Task uncommitted and never substitutes `default_task_model`.
Errors (`{:task_model_selection_failed, message}`): `402 billing_unavailable` (`insufficient_credits`, `account_inactive`, `missing_account`, `billing_unavailable`), `429 rate_limited`, `400 task_model_selection_failed` (`input_too_large` over 64 KiB, `invalid_request`), `503` for outages. The public `decide` tool keeps its 12 KiB limit.
`learning` enables Salix-owned statistics; infrastructure failures never count as model failures ([learning](architecture/DOMAIN_CONCEPTS.md#adaptive-task-routing), [routing usage](architecture/DOMAIN_CONCEPTS.md#routing-usage-statistics)). Model lists read the local catalog only, never remote `/models`.
