# Comma Agent Instructions

Development skills are in `.codex/skills` (alias `.claude/skills`) and `systems/.claude/skills`.
Product Agent skills in `resources/salix-system-files/skills` do not govern development.
Also follow [`systems/AGENTS.md`](systems/AGENTS.md) for `systems/`, Salix, Cloud VMs, providers, releases, and migrations;
[`tla/AGENTS.md`](tla/AGENTS.md) for TLA+ and modeled protocols;
[`clients/AGENTS.md`](clients/AGENTS.md) for client apps, UI, native bridge, and client tests.

## Domain concepts

Read [the inventory](docs/architecture/DOMAIN_CONCEPTS.md) before adding or changing a domain entity.
Add one only when no existing entity, relationship, value, or explicit projection can represent the behavior. Do not duplicate identities or lifecycle authorities.
A new page, provider, transport, DTO, or storage layout alone is no justification.
Record it in the inventory in the same change: why reuse is insufficient, identity and scope, owner, lifecycle, relationships, and implementation links.
Update affected entries when renaming, merging, retiring, or re-owning a concept.

## Deployment source

Deploy staging only with the image and chart built from the merged `main` commit. Production uses the existing staging-proven mainline promotion flow.
Never deploy an unmerged branch artifact, even through an image-tag override, or a branch you plan to merge later.
Manually chosen rollback artifacts also come from the approved mainline release flow.
Prefer local Docker. For cluster validation, push a locally built image tag only to an isolated test workload, never staging or production.
Never push a test branch unless asked.
Failed-transaction recovery may restore the pre-release snapshot before an incompatible cutover. That snapshot is no later release candidate.
An environment serving a historical branch artifact is not reconciled until a mainline release commits.
Merge authorization, CI and review gates, stored-data safety, and post-rollout convergence still apply.

## Configuration updates

Before each update to a 1Password-stored configuration file, download the latest copy for the target environment.
Apply only the requested field changes to that copy. Keep previously removed fields out of the upload.

## Documentation

Use the `ste-writing` skill for docs, READMEs, runbooks, release notes, and PR text:
STE-flavored by default, strict for procedures and safety text; another style if the user asks for detailed writing or another style.

Run `pnpm docs:check`. Keep product contracts, operating procedures, and proof limits current. Keep historical decisions in Git.
Never rewrite a published migration or historical evidence only to update a citation. Never delete unrelated facts, secrets, or user data during doc cleanup.

## Pull request text

Title: `feat:`, `refactor:`, or `fix:`, optionally scoped. Body: a few short lines on the change in the template's needed sections; no motivation, investigation history, test results, or verification reports. A policy change goes in the changed contract.

## New trust boundaries

An independent reviewer must validate the failure boundary and operator decision for any new release or availability gate.
Each new security check needs an independent expected-value authority, a verification owner, and a defined fail-closed result.
A same-origin digest or same-trust-domain signature provides provenance only. Get owner review before expanding a protected boundary.

## Runtime and data access

- Keep entity-owned behavior local. Use RPC only for distributed contracts.
- Bound request, render, and polling paths. No full fan-out scans: use cached, precomputed, or indexed data.
- Reconcile many children in a worker, queue, or pipeline. Keep interaction-critical state cheap to load and UI-shaped.
- Before adding polling, timers, or per-client refresh, estimate per-user/org cardinality and document the bound. Tests must reject unbounded per-child RPC and full scans.

## Tests

A fix needs a regression that reproduces the failure. Keep production provider and customer systems out of tests.
Never assert prompt wording, CSS class names, source or workflow text, AST shape, or the absence of a retired identifier. Assert user-visible output and real authorization or ownership boundaries. Compiler, type, lint, and generated-file checks stay.

## Approval

Get the human owner's decision before weakening an existing product, API, operational, security, or data guarantee. Record it in the contract.
Stop after three review rounds with the same class of blocker. Ask the owner to resolve the structural issue.
Merge after reviewer convergence and applicable CI on the current head. Recheck affected contracts against direct evidence.
Merge only through the Monoid Garden queue (`afk-ai/Comma`), never with `gh pr merge`; see `.github/CI.md`.
A test that cannot fail on its defect does not close a blocker.
Never remove a worktree or checkout that holds uncommitted changes or work owned by others.
