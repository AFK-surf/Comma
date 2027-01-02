# Billing and models

Admission, grant issuance, refunds, and selection paths are covered by `billing_core`, `comma_web`, and `salix_agent` tests. This page keeps money and model contracts.

## Financial authority

- PostgreSQL grants own balances; ClickHouse is analytics only and never feeds admission, issuance, or compensation. Delayed dashboards cannot prove credits. Fee admission: `BillingCore.FeeControl.authorize/1` ([paid-work admission](architecture/DOMAIN_CONCEPTS.md#paid-work-admission)).
- Plan, package, and provider lookup keys are stable product identity; Stripe IDs are synced mappings. Migrations never sync providers.
- Only confirmed cash grants credits, one Grant per invoice or PaymentIntent allocation. A paid monthly upgrade revokes the old cycle's subscription credits and issues the new plan's full credits; packs and redeemed credits stay. Full refunds and lost disputes revoke unspent and future rights; open disputes suspend them; partial refunds keep credits.
- Subscription changes keep cadence. By owner decision, a monthly upgrade (a higher price) charges the full new price at once and restarts the billing cycle, with no refund or credit for the unused old cycle. Annual plans cannot upgrade. A downgrade applies at renewal; failed payments keep the current tier. An unknown change result blocks another change.
- Comma Recharge expires at UTC month end; CFT [organization top-ups](architecture/DOMAIN_CONCEPTS.md#team-workspace-credit-pool) never expire ([cutover task](../systems/apps/bridge_for_teams_core/lib/mix/tasks/cue.org_pool_cutover.ex)).
- Redeem codes bind a Package Version; monthly packages have one Cycle and annual ones twelve, each expiring at Cycle end. Repair missing annual Cycles through the subscription command with the original redemption identity.

## Admin package sale status

The sale command reserves the package version in its audit event before it calls Stripe.
An active lease blocks other Admin sale commands for that version with `409 admin_command_in_progress`.
On success, the command updates the local price and records a receipt.

If Stripe times out, the command returns `504 stripe_price_update_timed_out`.
Other unknown results return `503 stripe_price_update_uncertain`.
Retry the same request with its original Admin idempotency key. Each attempt uses a new Stripe idempotency key.
A new Admin command can take over after the lease expires and 120 seconds have passed since the last attempt started.
The cooldown gives an earlier Stripe request time to complete. Takeover closes the old audit event and rejects its late local write.

## Credit multipliers

A Grant's `usage_credits.credit_multipliers` snapshot sets the credits spent per list-price credit.
Lookup reads at most three keys, in this order: `<kind>:<catalog model>`, `<kind>:<sku>`, `<kind>:*`. Usage that matches no key uses 1×.
`*` is valid only as the whole target. The normalizer refuses `*` alone and prefix patterns such as `llm:deepseek-*`.
Use a positive finite decimal string. In lowest terms, its numerator can have only 2 and 5 as prime factors, so its reciprocal also terminates.
The ledger's remainder table stores the fractional credit after applying the multiplier, with `0 <= r < 1`.

A charge event can name a `channel`. On `external_api` (the [external model API](architecture/external-api.md)), two rules apply:

- Only a Grant with `usage_credits.external_api` set to `true` pays for the usage. An absent key means `false`. The normalizer refuses a value that is not a boolean.
- Lookup skips `<kind>:*`. The two exact keys still apply; other usage uses 1×.

Comma Personal v2 costs USD 9.90 per month before tax and grants 10,000 displayed credits per paid period.
Its Grant charges the DeepSeek Flash preset catalog models at 0.125×, including their failover routes.
Personal v1 keeps its 80,000 displayed credits per paid period and its 1× rate.
Both versions use the same package-level hosted model policy.

Internal subscription redemption uses the UTC month start. Personal v2 codes first redeem on January 1, 2027.
Stripe purchases use the paid period in the invoice.

## Media job credit holds

`BillingCore.MediaJobs` holds credits while a paid media job runs. Grants hold in settlement order, each the most that the job can cost there, for every possible rounding remainder.
A job holds its whole upper bound or it does not start, and it does not start after its deadline. A hold writes no ledger row and starts no top-up.

Changed platform image, image operation, video, and transcription routes need an active positive price when an operator saves them. The save check uses the same price lookup as the credit hold. Operators can clear a route, and tenant-funded routes skip the check.

- Admission, charges, balances, and revocation use `remaining_credits - held_credits`.
- Success charges the real usage, first from the Grants that held it. This applies even if a Grant was revoked, suspended, or expired after the job started. Usage up to the job's list price limit is never paid by other Grants and never becomes grace. Usage above the limit is ordinary usage.
- Failure releases the hold and charges nothing.
- An upgrade or a refund does not wait for a job. It takes the credits that are not held and reports the rest as unapplied. A Grant that is reduced in full becomes `revoked`, so credits released later cannot be spent.
- After the lease expires, another worker can take over the job and ask the provider for the result. Only the deadline ends a job as `failed` without that result. After the deadline, a submission or a settlement releases the hold and charges nothing.
- In a Team pool window, a hold on a disputed or refunded Grant counts as consumed. When the job ends, the window is reconciled again. Consumed, spendable, and planned credits together never exceed the window's entitlement because of a hold.

## Comma BYOK

Provider keys stay in the [client core](../clients/packages/core/src/sign-in-loopback.ts), never a renderer. Tenant-credential calls record `not_billable` and skip model-credit charges; platform calls keep them. Self-hosted Compose (`COMMA_ENVIRONMENT=selfhost`) issues one `unlimited_metered` grant and needs no Stripe.

## Default Router and Worker models

An Agent holds `model` or follows its role's Platform Model tier; an unset tier fails its following Agents until configured. BFT admins restrict choices ([model settings](bridge-for-teams/design.md#model-settings)). [Platform Router](architecture/DOMAIN_CONCEPTS.md) keys: `record` charges 0, `deduct` spends credits.

## Free Comma Router models

Comma Admin Billing holds a database list of at most 100 provider/SKU pairs (empty by default; saves need confirmation, reason, and audit; no file or env configuration). A matching Router main-model or `comma_proactive` judgment call (admitted by the hosted model policy, with no explicit settlement, on an active non-metered-IM-guest Workspace) needs no credit balance, ignores the spend cap, and records `charge_status = free_router_model`. Workers, tools, compute, and storage keep their rules. List changes affect later admissions only.

## Hosted model allowance

[BillingCore.HostedModels](../systems/apps/billing_core/lib/billing_core/hosted_models.ex) holds one policy per key in `billing_hosted_model_policies`. A policy is `unrestricted` or an allowlist of catalog ids (`models`) and exact `(vendor, family)` pairs (`families`), with a `default_model`. Each check reads the row by primary key, with no cache, so a change applies to the next call.

- Revisions come from one sequence, so a removed and recreated override never reuses one.
- Keys: `package:<package_code>`, `class:team_workspace`, `class:cft`, `class:personal_free`, and an organization override `account:ba_teams_<org_id>`.
- Seeds: `package:comma_personal` allows `deepseek-flash`, `deepseek-v4.1-flash-1214`, `deepseek-v4-1-flash-1017`, and `deepseek-v4.1-flash`, default `deepseek-flash`. `deepseek-flash` is a floating alias of the newest Flash. A new Flash version needs an admin change. The class rows start `unrestricted`. An admin applies the DeepSeek V4.1 Flash preset to `class:team_workspace` after organization overrides exist.
- Resolution: a Team Workspace member account resolves to its organization; its cap, pool, and organization account must agree. An organization uses its override, else `class:team_workspace` when self-serve, else `class:cft`. A personal account uses the `package:` row of each live subscription: a Stripe or store subscription by status, any other subscription (a redeem code, a manual term) only while a Cycle covers now. A package without a row is unrestricted, except `comma_personal`. Live subscriptions with different policies (a legacy plan beside `comma_personal`) fail closed. Without a live subscription the account uses `class:personal_free`.
- Admission: `BillingCore.LLMMetering.before_llm_call/1` asks [Comma.Billing.HostedModels](../systems/apps/comma_core/lib/comma/billing/hosted_models.ex) before Fee Control. Tenant-funded calls (BYOK, account pools, Profiles) skip it. An unrestricted policy admits at once. Otherwise the outbound `(provider, model)` must map to an allowed catalog id ([SalixAgent.Models](../systems/apps/salix_agent/lib/salix_agent/models.ex)): a catalog route, or a request that names a catalog id at its own vendor. A refusal has reason `model_not_in_plan` and is not retried.
- Fail closed: a missing required row, conflicting subscriptions, an unreadable policy, or an unresolved organization refuses the call (`hosted_model_policy_unavailable`, retryable) and logs an error. Conflicting live subscriptions stay so until one ends: they refuse with `hosted_model_policy_conflict`, not retried. Under an allowlist, a route without a catalog id is `model_not_in_plan`. Nothing falls back to `unrestricted`.
- Platform work with an explicit `model_purpose` is not checked: `decision` (Jev), `billing_probe`, and `proactive_image` recorded at no charge (`settlement: record`). Every other call is checked, including hosted image and video generation. Image generation on the Tenant's own Codex account is tenant-funded.
- Standing Memory extraction is system work billed to the session's Billing Account, as title generation is, or else to the Group's billing owner. A platform call without either is not sent. A billing denial ends that consolidation pass without moving its cursor.
- `BillingCore.Entitlements.Policy` `llm_models` is not this authority. A signup grant is unrestricted, and merged grants are unrestricted when any grant is.
- Model choice ([SalixAgent.HostedModelPolicy](../systems/apps/salix_agent/lib/salix_agent/hosted_model_policy.ex), the Group's billing account): only platform choices are limited: a tier's platform model ("Comma"), a platform-served model, a choice with the platform Router mark, and in a Team Workspace its catalog choices. One outside the allowlist runs its `default_model` on platform keys, or the first allowed model a platform key serves; nothing serves is `hosted_model_unavailable`. This covers a followed default, a kept Agent choice, an old Session choice, and a Group's default Task model. A new Session choice outside it is `model_not_in_plan`. The Tenant's own Profiles and station runtimes are not limited. A CFT swarm without an override keeps its unrestricted class.
- Narrowing: Routers list no platform-served model outside the allowlist, so a QCC `gpt-6.1-terra` override falls back. The platform route table keeps only allowed routes; one or none left runs the built-in model. A CFT organization may store and is offered only allowed platform models; its own `allowed_models` only narrow further. A platform Router's mixed route asks before its platform keys in both billings (`LLMMetering.platform_admit_fun/1`, set by every dispatching entry): the fee check in `deduct`, the allowance alone in `record`. A refusal, or a dispatch without the check, keeps only the Tenant's own candidates.
- A restricted account can use platform analysis, vision description, image generation, and video generation only for models in its allowlist. Generation on the Tenant's credentials stays available. If the allowlist excludes the analysis model, titles and suggestions use the Agent's model. Without an allowed vision describer, image reads use native image input. Platform station runtimes require the `worker` tier model in the allowlist. Meeting notes use the Agent's model unless the allowlist includes the `summary` tier model. Title generation, like Standing Memory, bills the session's account or else the Group's billing owner, and sends no platform call without one. The CFT dashboard's What's new note (`Salix.Bindings.WhatsNewModel`) is platform release content: the platform pays, and no customer account owns it.
- Comma Admin (`/v1/comma/admin/billing/hosted-models`, `/v1/comma/admin/organizations/:org_id/hosted-models`): reads, a preview, and receipted, audited writes at `expected_revision` (409 on another). An allowlist saves only when its ids and families are in the catalog, a platform key serves its `default_model`, and every `(provider, sku)` a platform key sends for its served models has a current token price for each component metering charges and the catalog price names (`input`, `output`, and `cache_read` or `cache_write` where named; a `(provider, sku)` priced by context tier needs both tiers, any other the bare component). Keys or prices that cannot be read refuse the save.

## Subscription accounts

`/v1/comma/workspaces/:workspace_id/subscription-accounts` imports, updates, deletes, refreshes quota, and runs OAuth; responses set `Cache-Control: no-store`. JSON imports (BFT only) are limited to 2 MB.
`POST /:id/quota/reset` takes `version`, `request_id`, and for Claude `kind` (`session`, `weekly`, `model`, `full`, `credit`); reuse `request_id` on retry. A refresh failure never undoes a confirmed reset. Pool calls have no model-credit charge.
Local setup: [Development](development.md#local-subscription-setup), [model switching](development.md#local-model-switching). The desktop menu bar shows cycle credit use and 5-hour and weekly quota for at most three plans, reading at most once a minute while open.

## Sandbox starts

The Workspace pays for a [sandbox Task](compute-devices.md#coding-sandboxes)'s VM: `vm`, provider `l4es`, SKU `sandbox-<size>` (`SalixWeb.CodingSandboxes.authorize/5`). A placement refusal creates no Task; a wake refusal leaves it stopped. Running time is metered in 15-minute segments; a `sandbox_keepalive` refusal stops the sandbox.
Unpriced usage is waived at ingest as `waived_missing_pricing` with zero credits and an audit snapshot in `pending_meter_charges`, and is never retroactively charged. Set the first price's `effective_at` to the charging start; earlier intervals are `waived_pre_pricing`.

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
