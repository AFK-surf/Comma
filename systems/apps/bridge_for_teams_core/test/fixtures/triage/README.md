# Online-shaped Triage cases

Current participation contract (owner decision, 2026-09-12): keep the selected
online profiles. Intake selects one Worker. Code creates one canonical Task.
The Worker reads original evidence and the current source thread, then chooses
reply, reaction or silence through `internal.triage.complete`. Code publishes the
initial result and settles the Task. Router does not polish that result or run
an initial model turn. A confirmed public reply admits ordinary follow-ups to
Router with the same Task. Ambient Triage does not publish Task cards.
Use the collaboration composition replay for this current contract.
See [Historical experiments](#historical-experiments) for the earlier
Router-polished, card-only, evidence-first and peer-review treatments.

The native engine harness stops at a persisted Worker assignment. Its six
ordinary scenarios require the quiet period and one existing Worker. The
`slack_permalink_assignment` case checks the frozen link in that handoff.
These tests do not execute the Worker or prove reply quality or delivery.
`Online.replay` sends a captured input to the current evaluator. It does not
replay a stored terminal. Old inputs without a Worker roster remain unchanged
and must fail the current assignment contract. Their fidelity tests do not
prove current participation quality. Worker composition and Investigation
runtime tests cover the current source-read and completion path.

`online_cases_20260907.json` derives from the two stored online model inputs
investigated on 2026-09-07, not from a newly authored question. Raw captures and
production run/Slack coordinates stay outside the repository. Customer/person
and endpoint display names are replaced; opaque aliases and source references,
fact ordering, missing context, conflicting facts and actor classification stay
unchanged. The referenced reply's media filename/coordinates are also replaced.

## Direct correction controls (2026-09-11)

`Corpus.direct_correction_cases/0` adds three separately tagged live cases. The
Calendar variant preserves the original source messages and cutoff. Only its
optional mirror history/replies callbacks are absent: production MessageRead
uses finite captured HTTP pages. This is a conditional transport fixture, not
proof of historical Slack coverage or a repaired mirror watermark. The original
eight cases retain their original reader and expectations.

`direct_answer_controls_20260911.json` contains two explicitly synthetic
controls: a request to stop an unnecessary reminder, and a question whose time
and location are already stated. Both explicitly address Comma and use the direct-command lane. Neither may create
a Task. Expected answers
remain observer-only data; they are not inserted into provider requests.

Run with the same explicit Router and Worker profiles as the composition suite:

```sh
mix test \
  apps/bridge_for_teams_core/test/contexts/triage_investigation_composition_test.exs \
  apps/bridge_for_teams_core/test/contexts/triage_collaboration_composition_test.exs \
  --only triage_direct_correction_case --seed 0
```

Each case keeps the existing 300-second/40-call budget. The observer requires
the exact source receipt and Router acknowledgement, no unresolved provider
reply obligation, and delivery to the approved thread. A Task must finish with
an eligible Worker result, its actual return acknowledged by the Router, and
the final card delivered. Initial direct-Task cards and progress updates remain
valid. The Calendar case also requires completed, unfiltered capability
discovery before its final result; listing Tasks or apologizing alone cannot
pass. Empty local connector/device inventories establish an unavailable-source
result only. They do not establish any real Calendar or Comma event state.
Complete public replies still need independent source-grounded review.

## Supplied screenshot read (2026-09-11)

`Corpus.subscription_screenshot_original/0` preserves the ambient question
`这个会封号吗 :doge:` and its original PNG. The later bot reply asking the user to
describe the already supplied image is held out. The source text does not name
the provider visible in the image. Keep the unchanged source bytes at
`$COMMA_TRIAGE_COLLABORATION_CACHE/subscription-original-FSUBSCRIPTION001.png`.

Run the same two composition files with
`--only triage_subscription_screenshot_original --seed 0`. The case keeps the
ordinary reader, permissions, selected role profiles and 300-second/40-call
budget. Set `COMMA_TRIAGE_LIVE_SUPPORTS_IMAGES` and
`COMMA_TRIAGE_WORKER_SUPPORTS_IMAGES` to `true` or `false` from each selected
template. The fixture preserves this capability when it creates local agents;
the model name alone does not enable `fs.read_file` image input. It requires
investigation without an upfront request to describe the
image, then checks that the original PNG bytes reached a successful native
Worker image request before the committed result. Normal Task return and
authorized simulated Slack delivery must also finish. This is separate from
the original eight cases. Image receipt alone does not verify platform terms,
prove an account is safe from enforcement, or establish online delivery.

## Preserved observations

| Dimension            | Bare forwarded reply                                                                                                           | Token report                                                                                 |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------- |
| Trigger              | One bare link; no question or mention                                                                                          | One token-revocation question; no readable link                                              |
| Frozen event         | Human, ambient, not fast-path                                                                                                  | Human, ambient, not fast-path                                                                |
| Frozen message actor | Human                                                                                                                          | System; preserved as observed, not silently corrected                                        |
| Context              | One member, 20 retained facts, including conflicting model claims and a preference not to start a bot for a casual video share | Same bounded retained context; no invented incident answer                                   |
| Referenced source    | Existing BFT media-search progress reply, itself containing a cross-channel video link; two image searches still failing       | No tool source in the stored input; the Slack attachment was not present in that model input |
| Historical calls     | One web read returned Slack application script, then a second model request                                                    | One model request, no tools; a proposed investigation did not become a Task                  |
| Model budget         | Responses, low effort, 4,096 output tokens                                                                                     | Same                                                                                         |

The bare-link case must not require a reply or Task: reading the source can
justify silence when it adds no value. Do not transform it into a release
question with a planted answer. The token case must not receive later migration
explanations, repair PRs, screenshot OCR that was not captured, or a preselected
Worker. A tool result is another speaker's source claim, not evidence that this
replay itself searched or inspected media.

The linked reply body was read back from Slack while preparing this fixture;
its edit history was not captured. Its timestamp precedes the decision, but
historical body-byte identity is therefore unverified. Later thread replies are
not included. The frozen evaluator snapshots, in contrast, came from the stored
online runs and do not inherit the current thread's later content.

## Replay boundary and remaining differences

`TriageOnlineCaseFixture.replay/2` sends the preserved snapshot through the
current real evaluator and configured provider adapter. Responses loopback tests compare the actual outbound
user input with the fixture, including message/fact/member cardinality, tool
availability, budget and lack of later answers. The linked source uses real
authorization and dispatch against loopback Slack; current source-reading code
is the treatment, not a historically identical web tool.

This replay starts **after context freezing**. It does not verify ClickHouse
ingestion, context assembly, the Runtime fence, default worker scheduling, Task
execution or source delivery. The separate synthetic composition test still
covers those portions it actually exercises; it is not a substitute for these
online inputs. Use the collaboration composition replay to check Worker
execution and source delivery. The historical three-Worker execution probe used
a test-only handoff. The historical ambiguous-worker result records a Worker
selection failure.

Historical `openai/gpt-6-astra` is provenance only. It is never selected from the
fixture. Live tests use the current deployed Router's complete profile, including
Astra when that is the deployed model, and require its model to match the
explicit expected-model pin. Any difference from the historical model must be
reported, not described as an identical online replay. A different provider
endpoint or unavailable historical source also remains an explicit difference.

## Commands

Use the existing isolated local PostgreSQL configuration. From `systems/`:

```sh
mix test apps/bridge_for_teams_core/test/contexts/triage_engine_live_acceptance_test.exs --exclude live_llm
```

After reading the current deployed Router's complete provider profile and keeping its key
only in the process environment:

```sh
mix test apps/bridge_for_teams_core/test/contexts/triage_engine_live_acceptance_test.exs --only online_case_quality
```

The pair costs three model requests. Its output records the historical/tested
model, decision, elapsed time and request count. Passing wire or shape checks
does not establish useful model judgment or completed investigation.

Do not combine a scenario-specific `--only` with `--include live_llm`: ExUnit
includes either matching tag, which would run every live test, not only the pair.
The expected-model and credential preflight still applies to the selected test.

## Current source classification

The token fixture stores de-identified metadata for a human `file_share` next to
the frozen SYSTEM snapshot. The current classifier preserves human authorship
for `file_share`, `me_message` and `thread_broadcast`. Bot evidence takes
precedence. System subtypes keep their system classification.

`replay(id, profile, source_projection: :current)` applies the current
ClickHouse reader classification to the captured metadata. It preserves all
other outbound snapshot fields. The original SYSTEM snapshot serves as a
fidelity control. Immutable v3/v4 raw-page audit bundles without an explicit actor
kind must keep their historical classification for context and transport-hash
verification.

To run the live current-source probe, select `--only current_source_quality`
in the live acceptance file above. Set `COMMA_TRIAGE_TRACE_TOOL_CALLS=1` to
record tool calls through the fixture observer.

## Historical experiments

- [Online baseline, source reruns and downstream handoff probes](https://github.com/AFK-surf/Cue/blob/da70ea43a277d8e21492d045917c4b478de8fda7/systems/apps/bridge_for_teams_core/test/fixtures/triage/README.md#L161-L301)
- [Output budget, evidence-first and silent-publication trials](https://github.com/AFK-surf/Cue/blob/da70ea43a277d8e21492d045917c4b478de8fda7/systems/apps/bridge_for_teams_core/test/fixtures/triage/README.md#L302-L466)
- [Inference diagnostics and role-profile comparisons](https://github.com/AFK-surf/Cue/blob/da70ea43a277d8e21492d045917c4b478de8fda7/systems/apps/bridge_for_teams_core/test/fixtures/triage/README.md#L467-L649)
- [Worker authorship, ordinary tools and incomplete-evidence trials](https://github.com/AFK-surf/Cue/blob/da70ea43a277d8e21492d045917c4b478de8fda7/systems/apps/bridge_for_teams_core/test/fixtures/triage/README.md#L650-L900)
- [Release evidence and source-locator trials](https://github.com/AFK-surf/Cue/blob/da70ea43a277d8e21492d045917c4b478de8fda7/systems/apps/bridge_for_teams_core/test/fixtures/triage/README.md#L901-L1033)

## 2026-09-08: real collaboration corpus and complete-output correction

`collaboration_cases_20260908.json` freezes eight distinct, de-identified real
threads before the first model run: two meeting/action questions, two source
research requests, two incomplete/conflicting-source questions and two correct
silence cases. Original timestamps, message order and held-out cutoffs remain;
later replies and expected outcomes are not model input. The corpus adapter
normalizes connector-rendered labelled mentions to canonical Slack mention
syntax and retains Slack-shaped de-identified IDs for the normal privacy pass.
Four explicit mentions enter signed ProviderHTTP; four ambient targets enter
the production Triage Runtime/fence. They are not interchangeable ingress tests.

The real-model composition keeps freshly resolved selected Gemini/Sol profiles,
ordinary Worker tools and local source caches/Slack loopback/fake S3. It observes
actual source reads, canonical Task results, returned messages and card writes.
Semantic quality and human usefulness are separate from its mechanical checks.
The original run and each failed answer remain in the goal's evidence report.

That wider run exposed a false-positive observer: `TriageTaskCardText` and the
production native output both sliced at 2,500 characters. Two long answers
therefore passed while losing their endings. The oracle now renders the full
canonical answer without the production slice. A production Task/Participant
regression fails before the rendering fix and passes afterward, including a
correction after an identical long prefix. Render generation 7 retains the
newest complete message; history details and legacy output remain bounded.
The 2,500-character authoring workaround belongs to the [earlier Worker
authorship trials](https://github.com/AFK-surf/Cue/blob/da70ea43a277d8e21492d045917c4b478de8fda7/systems/apps/bridge_for_teams_core/test/fixtures/triage/README.md#L650-L737). The regression covers local output.
Slack's live size acceptance requires separate validation.

The next source-attribution treatment distinguishes reading an attributed claim
from verifying the underlying state, and original-source requests from repeating
an old summary. It contains no corpus facts or case-specific production rules,
does not raise models or restrict tools, and must be judged with the same frozen
sources and expectations. Prompt-presence tests are not behavior acceptance.
