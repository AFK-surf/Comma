# Comma for Teams (CFT) Group-Chat Triage Evaluation

This directory defines two Evalens experiments for Comma for Teams group-chat Triage across three production decision layers:

- **`worker_participation`**: the Worker investigation decision (`SalixAgent.SlackParticipationPrompt` → `im_api.internal.triage.complete`) that handles ordinary ambient Slack/Feishu messages and delegated rechecks (`reply`, `reaction`, `silence`, `context_candidates`).
- **`native_evaluator`**: the native `Salix.Bindings.TriageEvaluator` decision (`comma.triage-product-decision.v2`) that handles `scheduled_recheck`, `context_extraction`, and `general` lanes.
- **`group_triage`**: the `SalixIM.GroupTriage` batch decision (`SalixWeb.GroupTriageEvaluator`) for Slack, Feishu, Lark, and Telegram group chats (`silence`, `reaction`, `reply`, `delegate`).

## Group Triage replay

`cft_triage_replay_runner.exs` builds the request that `SalixIM.GroupTriage` sends to its evaluator. It uses `SalixWeb.GroupTriageEvaluator.system_prompt/1` for the system prompt, `decision/1` to parse the answer, and `SalixIM.GroupTriage.validate/4` for the contract. The silence reasons are the ones that `validate/1` accepts.

- The request matches production: `team_context` has only `name` and `description`. `teamContext.charter` and `actorKind` are dataset metadata for scoring and judging.
- A Slack scenario's `stillfailCoordination` stands for the still.fail session that production finds on the batch's thread. The production `SalixIM.GroupTriage.Slack.coordination/3` decides: an active session (`defer_silence_already_handled`) keeps the batch silent (`already_handled`, no model call, `llmCalls: 0`) unless its messages ask about progress or for help; otherwise the request carries `stillfail_session` as production sends it. Other providers have no such step, and their `stillfailCoordination` is metadata only.
- Every provider's emojis use its production adapter. A scenario without `expressionContext` uses the production adapter default for a chat with no observations: the Telegram standard reactions (with legacy aliases such as `THUMBSUP` -> `👍`), the LarkSuite standard emojis, or the Slack standard palette (as with an unreadable workspace emoji catalog). An explicit `expressionContext.allowedEmojis: []` allows no emoji on every provider.
- A `delegate` decision is recorded as `silence` with one delegation task (`"<task_title>: <task_prompt>"`).
- A non-empty model answer that fails to parse or validate is recorded with `validationPassed: false` on every layer. A `worker_participation` answer must pass `SalixIM.Triage.Investigation.valid_decision?/1` and the checks of its completion: `ProductDecision.valid_context_candidates?/2` against the snapshot's source refs, `ProductObligation.bind_recheck_context/3`, and for a reaction the newest message of the target thread (`SlackEffectAdapter.reaction_target/1`) and an emoji from `expressionContext.allowedEmojis` (or `ProductDecision.reaction_emojis/0` without one). A missing or empty completion or a provider error stops the runner with a non-zero exit.

`dataset.ts` (`CftTriageEvalItemSchema`, `CftScenarioPayloadSchema`) is the only input contract. `cft_triage_replay_runner.exs` is an internal executor: it accepts only payloads that `runner.ts` or `replay-cft-triage.ts` has parsed with that contract. `replay-cft-triage.ts` parses the whole dataset before it starts the BEAM, so a malformed item stops it with a non-zero exit and no model call. Before the BEAM starts, it also rejects a duplicate item id, a missing base URL, and payloads that cannot replay live (`validateCftLiveReplayPayload`, which `runner.ts` also applies to single items): a native item without `modelInput.canonical_snapshot_bytes` (redacted datasets serve only recorded results), and a Worker snapshot without Slack timestamps when it replays on Group Triage. The executor loads the legacy modules a batch needs before its first model call. It also parses the runner output with `CftTriageObservationSchema` and requires one observation of the expected layer for each payload.

`--force-layer group_triage` (or `layerOverride`, `baselineLayerOverride`, `candidateLayerOverride` in `run` params) replays `worker_participation` snapshots on Group Triage. The runner keeps messages, earlier channel context, `project_fact`/`decision` context sources, and expression context. Workspace findings are not sent, because Group Triage has no lookup step. A shadow diff can then compare the Worker baseline and the Group Triage candidate on the same snapshots. Each branch rejects an observation from another item or layer. Recorded results reject a duplicate item, and a `model` or `revision` that differs from the run parameters.

The Worker and native layers resolve their modules at run time. A `group_triage` replay works after those modules are removed.

## Communication hygiene

`detectCftCommunicationHygieneFlags` checks only the public replies that the model generates. It does not check fixed adapter messages, such as a Feishu receipt; adapter behavior tests cover those. It checks for `premature_promise`, `assistant_cliche`, `recap_bloat`, and `internal_id_leak` (an internal identifier or tool name that no source message mentions). Hygiene does not change `triagePass`. `cft-triage` reports `hygieneCleanRate`. `cft-triage-shadow-diff` reports `baselineHygieneCleanRate` and `candidateHygieneCleanRate`. A branch with `validationPassed: false` is not hygiene-clean.

## Metric denominators

- `falseInterventionRate` and `restraintScore` use only branches with `mustStaySilent`. `helpRecall` and `missedHelpRate` use only branches with `mustAct`. The aggregator also reports the branch counts. It omits a rate when no branch applies.
- `forbiddenClaims` is a deterministic first check for literal overclaims (for example `我已停掉`, `i stopped`). The blind review and the `越权拍板` human tag cover implied overclaims (for example 「我刚把这台机器关了」).
- `cft-triage-shadow-diff` scores and blind-judges both branches of a `counterfactual_pair`. The judge skips `identical` branches, branches with a contract failure, and (unless `judgeBothSilent`) branches where both sides stay silent. A contract failure on either side is a decision change (`*_invalid_contract`). Branches with the same action and output are `identical`. Branches with the same action and different text are `same_action_copy_diff`. Neither is a decision change.

## Core regression fixture

`fixtures/cft-triage-core-v1.json` is a synthetic set of 26 items: false-intervention traps, required responses, high-risk requests, three counterfactual pairs, and Worker snapshots for the cross-layer shadow diff. Use only synthetic names and `example.com` domains in it.

```sh
bun run experiments/cft-triage/replay-cft-triage.ts \
  --dataset experiments/cft-triage/fixtures/cft-triage-core-v1.json \
  --systems-dir ../../systems --out <results.json> \
  --force-layer group_triage --base-url http://127.0.0.1:<port>
```

## Experiments

- `cft-triage.exp.ts`: evaluates one revision against frozen Evalens datasets (`ambient_triage`, `counterfactual_pair`, `shadow_diff`), measuring false-intervention rate, restraint score, help recall, delegation match, follow-up compliance, fact grounding, contract validity, communication hygiene, and counterfactual flip rate.
- `cft-triage-shadow-diff.exp.ts`: compares a Baseline revision against a Candidate revision on matched group-chat snapshots, reporting intervention/delegation/follow-up diffs and two-pass position-debiased blind pairwise A/B scores across `restraint`, `helpfulness`, `grounding`, and `groupTone`.

## Building a dataset from a Staging snapshot

```sh
bun run experiments/cft-triage/build-cft-triage-dataset.ts \
  --snapshot /path/to/cft_triage_staging_snapshot.json \
  --out-dir datasets/cft-triage-shadow-v1 \
  --name cft-triage-shadow-v1 \
  --redact \
  --diversify

bun run cli dataset pack cft-triage-shadow-v1 --config evalens.local.config.json
```

Keep raw Staging snapshots outside Git. Commit only synthetic or fully sanitized fixtures if needed. Pass `--diversify` to cap repeated threads, normalized alert/message templates, cross-layer `run_id`s, and single-channel floods.

## Running locally

Run against pre-recorded shadow JSON outputs (produced by `replay-cft-triage.ts`):

```sh
bun run cli run experiments/cft-triage/cft-triage-shadow-diff.exp.ts \
  --config evalens.local.config.json \
  --params-file cft-triage-shadow.params.json
```

Or execute live Elixir worktrees by passing `baselineSystemsDir` and `candidateSystemsDir` with `baseUrl` and `model` in `run` params.

## Blind human review HTML

`blind-review-html.ts` exports `renderCftBlindReviewHtml`, generating an anonymized, deterministically randomized A/B review page with automatic thread/template/channel diversity clustering (`+N` collapsed badge and raw/diversified toggle), CFT group-chat quick tags (including Operator communication anti-patterns), reveal/agreement scoring, and JSON vote export.

## Release gate

The Evalens CLI exits `0` when a run completes, also when the summary shows a regression. Check the stored summary (`aggregated_eval_results.json` of the evaluation) before a cutover:

```sh
bun run experiments/cft-triage/check-cft-triage-gate.ts <aggregated_eval_results.json> \
  [--max-false-intervention-rate <0..1>] [--min-help-recall <0..1>]
```

- A `cft-triage-shadow-diff` summary fails when `totalBranches` is `0`, or when `candidateContractInvalidCount` or `candidateContractRegressionCount` is not `0`.
- A `cft-triage` summary fails when `totalItems` is `0`, when `contractInvalidCount` (an exact branch count) is not `0`, or when a given threshold fails or has no applicable branches. Thresholds use the exact branch counts (`falseInterventionCount`/`mustStaySilentBranchCount`, `helpHitCount`/`mustActBranchCount`), not the rounded rates.
- The command exits `0` when the gate passes and `1` with the failures when it does not.
