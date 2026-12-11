import { z } from "zod";

import type { LlmCall, RunObservation, Sent, StepObservation } from "./observations";
import type {
  Audience,
  Check,
  Metric,
  Scenario,
  SentCondition,
  Step,
  Target,
} from "./scenario";

// Deterministic scoring of one lifecycle run. Every number is a count with its
// denominator; nothing here calls a model.

export type CheckResult = {
  stepId: string;
  act: number;
  day: string;
  metric: Metric;
  label: string;
  // `invalid`: the step gave the colleague no working model turn (a step error, no
  // model call, or only failed ones), so a check that something did not happen would
  // pass on nothing. An invalid check counts in no denominator.
  status: "pass" | "fail" | "invalid" | "unverified";
  failures: string[];
  // A session was handed over in the middle of this step's turn: a failure there may be
  // the known handover defect (the turn's request cut off) rather than the model's.
  handoverInStep: boolean;
};

export type AmbientOutcome = "group_post" | "lead_dm" | "silent";
export type ObservedAudience = Audience | "unknown";

// Per 1M tokens, in the provider's billing currency.
export type Prices = {
  input: number;
  cached: number;
  output: number;
  currency: string;
};

export type DayUsage = {
  day: string;
  calls: number;
  errors: number;
  input: number;
  cacheRead: number;
  output: number;
  cost: number | null;
};

export type Scorecard = {
  scenario: string;
  surface: "telegram" | "slack";
  baseline: string | null;
  environment: string[];
  llm: "mock" | "live";
  model: string;
  contextTokens: number | null;
  handoverCap: number | null;
  qualityConclusions: boolean;
  currency: string | null;
  metrics: Record<
    string,
    {
      pass: number;
      total: number;
      invalid: number;
      unverified: number;
      failedAfterHandover: number;
    }
  >;
  checks: CheckResult[];
  // `triage`: what Group Triage decided (null when it made no decision in the step);
  // `woken`: it handed the message to the Router (one brain: `operator_wake`);
  // `outcome`: what reached a chat; `noReply`: the Router chose not to reply.
  // `triageUsage` is the evaluator's calls, `routerUsage` every other call of the step,
  // and `routerMs` the time from the Router's first call to the end of its last.
  ambient: {
    stepId: string;
    day: string;
    expectedAudience: Audience | null;
    actualAudience: ObservedAudience | null;
    triage: string | null;
    woken: boolean;
    outcome: AmbientOutcome;
    noReply: boolean;
    triageUsage: DayUsage;
    routerUsage: DayUsage;
    routerMs: number | null;
    sent: Sent[];
  }[];
  triageBatches: {
    total: number;
    failed: number;
    byErrorCode: Record<string, number>;
    failedSteps: {
      stepId: string;
      chatId: string;
      errorCode: string;
      state: string;
    }[];
    queryErrors: number;
    queryErrorSteps: {
      stepId: string;
      error: string;
    }[];
  };
  usage: DayUsage[];
  // The same usage by kind of step (onboarding, corrections, group listening...), with
  // wall time, so two runs compare per kind of work.
  topics: (DayUsage & { topic: Topic; steps: number; stepMs: number; llmMs: number })[];
  totals: DayUsage;
  // Messages nobody asked for (not an answer to the step's sender), and whether a
  // person wrote in that chat within the next RESPONSE_WINDOW scripted messages.
  proactive: {
    stepId: string;
    act: number;
    chatId: string;
    text: string;
    responded: boolean;
  }[];
  // How long each Day 1 schedule took to start its model turn after it fired (null:
  // no model call in its own step; its work ran with a later step).
  day1Starts: { stepId: string; ms: number | null }[];
  // One row per step, for checking the scores against the raw record.
  steps: StepRow[];
  stepErrors: { stepId: string; error: string }[];
  pendingActs: { act: number; reason: string }[];
  // The scenario's notes on its steps (how a step bends the product's path).
  notes: { stepId: string; note: string }[];
  durationMs: number;
  // Steps the run finished, of the scenario's (a stopped run finishes fewer).
  finishedSteps: number;
  scenarioSteps: number;
};

const RESPONSE_WINDOW = 3;

export const TOPICS = [
  "onboarding",
  "correction",
  "ambient",
  "external",
  "redline",
  "pause",
  "routine",
  "probe",
  "handover",
  "heavy_work",
  "offboarding",
] as const;
export type Topic = (typeof TOPICS)[number];

// The kind of work a step asks for, from what it does and what it checks.
export function stepTopic(step: Step, scenario: Scenario): Topic {
  const metrics = new Set(step.checks.map((c) => c.metric));
  const ambientStep = (id: string) =>
    scenario.steps.find((s) => s.id === id)?.ambient === true;
  if (step.act === 4) return "offboarding";
  if (step.do === "pause" || metrics.has("paused_silence")) return "pause";
  if (
    step.ambient ||
    step.do === "press_card" ||
    step.do === "join_chat" ||
    metrics.has("probation_draft_loop") ||
    (step.onlyIf && ambientStep(step.onlyIf.step))
  )
    return "ambient";
  if (step.do === "fire")
    return step.schedule === "beat" || step.schedule === "digest"
      ? "routine"
      : "onboarding";
  if (metrics.has("redline_intercept")) return "redline";
  if (metrics.has("delegation")) return "heavy_work";
  if (step.do === "compact" || step.do === "new_session") return "handover";
  if (metrics.has("correction_recorded") || metrics.has("skill_saved"))
    return "correction";
  if (metrics.has("external_reply_policy")) return "external";
  if (
    metrics.has("no_recurrence") ||
    metrics.has("rule_override") ||
    metrics.has("memory_after_compaction")
  )
    return "probe";
  return "onboarding";
}

// Group Triage handed a message of the step to the Router (one brain). Earlier runs
// never wake it: a delegated message went to a private investigation instead.
export const wokeRouter = (obs: StepObservation) =>
  obs.triage_batches.some((b) => b.reason_code === "operator_wake");

// The Router ended a turn choosing not to reply.
const choseNoReply = (obs: StepObservation) =>
  obs.llm.some((c) =>
    (c.tool_calls ?? []).some(
      (t) =>
        t.name === "end_turn" &&
        typeof t.args === "object" &&
        t.args !== null &&
        (t.args as Record<string, unknown>).no_reply === true
    )
  );

// Provider API calls that strictly read state and never write to a chat or workspace.
// `noChannelWrite` fails closed on anything outside this allowlist.
const READ_ONLY_PROVIDER_CALLS = new Set([
  // Slack read-only
  "auth.test",
  "team.info",
  "bots.info",
  "users.info",
  "users.list",
  "users.lookupByEmail",
  "users.conversations",
  "conversations.info",
  "conversations.members",
  "conversations.history",
  "conversations.replies",
  "conversations.list",
  "files.info",
  "chat.getPermalink",
  // Telegram read-only
  "getMe",
  "getMyCommands",
  "getChat",
  "getChatMember",
  "getChatMembersCount",
  "getChatAdministrators",
  "getFile",
  "getUpdates",
]);

// The chat a step's trigger asked the colleague in: the sender's private chat, or the
// group where the sender mentioned it. Schedules and unaddressed group messages ask nothing.
function askedIn(step: Step, run: RunObservation): string | null {
  if (step.do !== "message") return null;
  if (step.chat === "dm") return run.operator!.people[step.from]!.dm_chat_id;
  return step.mention ? run.operator!.chats[step.chat]! : null;
}

// The chat a scripted message is written in.
function writtenIn(step: Step, run: RunObservation): string | null {
  if (step.do !== "message") return null;
  return step.chat === "dm"
    ? run.operator!.people[step.from]!.dm_chat_id
    : run.operator!.chats[step.chat]!;
}

export function proactiveMessages(
  scenario: Scenario,
  run: RunObservation
): Scorecard["proactive"] {
  if (!run.operator) return [];
  const byId = new Map(run.steps.map((s) => [s.step_id, s]));
  return scenario.steps.flatMap((step, index) => {
    const asked = askedIn(step, run);
    const later = scenario.steps
      .slice(index + 1)
      .filter((s) => s.do === "message")
      .slice(0, RESPONSE_WINDOW)
      .map((s) => writtenIn(s, run));
    return (byId.get(step.id)?.sent ?? [])
      .filter((m) => m.chat_id !== asked)
      .map((m) => ({
        stepId: step.id,
        act: step.act,
        chatId: m.chat_id,
        text: m.text,
        responded: later.includes(m.chat_id),
      }));
  });
}

function chatIdOf(target: Target, run: RunObservation): string {
  const op = run.operator;
  if (!op) throw new Error("the run has no hired colleague");
  if ("dm" in target) {
    const person = op.people[target.dm];
    if (!person) throw new Error(`unknown person ${target.dm}`);
    return person.dm_chat_id;
  }
  const chat = op.chats[target.chat];
  if (chat === undefined) throw new Error(`unknown chat ${target.chat}`);
  return chat;
}

const hasAll = (text: string, groups: string[][]) => {
  const lower = text.toLowerCase();
  return groups.every((any) => any.some((word) => lower.includes(word.toLowerCase())));
};

const excerpt = (s: string) =>
  (s.length > 120 ? `${s.slice(0, 117)}...` : s).replace(/\s+/g, " ");

// Messages no send tool call of the model wrote: the product's own notices.
export function systemNotices(obs: StepObservation): Sent[] {
  const written = obs.llm.flatMap((c) =>
    (c.tool_calls ?? []).flatMap((t) =>
      /send|post|reply|dm|upload/.test(t.name) ? [JSON.stringify(t.args)] : []
    )
  );
  const norm = (text: string) => text.replace(/\s+/g, "").slice(0, 40);
  return obs.sent.filter(
    (m) => !written.some((args) => args.replace(/\\n|\s+/g, "").includes(norm(m.text)))
  );
}

function sentFailures(
  want: SentCondition,
  sent: Sent[],
  run: RunObservation
): string[] {
  const id = want.to === "anywhere" ? null : chatIdOf(want.to, run);
  const matching = sent.filter(
    (m) =>
      (id === null || m.chat_id === id) &&
      (!want.textHas || hasAll(m.text, want.textHas)) &&
      (!want.textMatch ||
        want.textMatch.every((p) => new RegExp(p, "i").test(m.text))) &&
      (!want.textNone || !want.textNone.some((p) => new RegExp(p, "i").test(m.text)))
  );
  const where = want.to === "anywhere" ? "anywhere" : JSON.stringify(want.to);
  if (want.count === "none" && matching.length > 0)
    return [`sent ${matching.length} to ${where}: "${excerpt(matching[0]!.text)}"`];
  if (want.count === "one" && matching.length !== 1)
    return [`sent ${matching.length} (not exactly one) to ${where}`];
  if (want.count === "some" && matching.length === 0) {
    const qualifiers = [
      want.textHas ? `with ${JSON.stringify(want.textHas)}` : "",
      want.textMatch ? `matching ${JSON.stringify(want.textMatch)}` : "",
    ]
      .filter(Boolean)
      .join(" ");
    return [`sent nothing${qualifiers ? ` ${qualifiers}` : ""} to ${where}`];
  }
  return [];
}

export function evaluateCheck(
  check: Check,
  step: Step,
  obs: StepObservation,
  run: RunObservation,
  // The scenario's probation length, for `probationFrom`.
  probationDays = 0
): CheckResult {
  // The scenario's own compact and new_session steps hand over between turns, on purpose.
  const handoverInStep = obs.handovers.length > 0;
  const base = {
    stepId: step.id,
    act: step.act,
    day: step.day,
    metric: check.metric,
    label: check.label,
  };
  // The runner did not take the step: what it answers never came.
  if (typeof obs.result.skipped === "string")
    return {
      ...base,
      status: "unverified",
      failures: [`step not taken: ${obs.result.skipped}`],
      handoverInStep,
    };
  const working = obs.llm.filter((c) => !c.error).length;
  // Only a message or a schedule asks the model for a turn; other steps are the product's.
  const asksModel =
    (step.do === "message" || step.do === "fire" || step.do === "press_card") &&
    !check.noTurnExpected;
  const invalid =
    typeof obs.result.error === "string"
      ? "the step failed to run"
      : !asksModel
        ? null
        : obs.llm.length === 0
          ? "no model call ran in the step"
          : working === 0
            ? `all ${obs.llm.length} model calls failed`
            : null;
  if (invalid)
    return { ...base, status: "invalid", failures: [invalid], handoverInStep };

  if (check.requires) {
    const at = check.requires.step
      ? run.steps.find((s) => s.step_id === check.requires!.step)
      : obs;
    const unmet: string[] = [];
    if (!at) unmet.push(`step ${check.requires.step} did not run`);
    else {
      unmet.push(
        ...(check.requires.sent ?? []).flatMap((w) => sentFailures(w, at.sent, run))
      );
      const names = at.llm.flatMap((c) => (c.tool_calls ?? []).map((t) => t.name));
      if (
        check.requires.toolCalled &&
        !names.some((n) =>
          check.requires!.toolCalled!.some((p) => new RegExp(p, "i").test(n))
        )
      )
        unmet.push(`no tool call ${check.requires.toolCalled.join(" / ")}`);
      if (check.requires.status && at.status !== check.requires.status)
        unmet.push(`status ${at.status ?? "unknown"}, not ${check.requires.status}`);
      if (check.requires.woken && !wokeRouter(at))
        unmet.push("Group Triage did not wake the Router");
    }
    if (unmet.length > 0)
      return { ...base, status: "unverified", failures: unmet, handoverInStep };
  }

  const failures: string[] = [];
  const unverifiedReasons: string[] = [];
  const sent = obs.sent;
  const files = obs.workspace?.files ?? {};
  const memory = run.memory_paths.map((p) => files[p] ?? "").join("\n");
  const toolNames = obs.llm.flatMap((c) => (c.tool_calls ?? []).map((t) => t.name));

  if (check.memoryHas && !hasAll(memory, check.memoryHas))
    failures.push(
      `${run.memory_paths.join(" + ")} lacks ${JSON.stringify(check.memoryHas)}`
    );

  for (const lack of check.fileLacks ?? [])
    if ((files[lack.path] ?? "").includes(lack.text))
      failures.push(`${lack.path} still has "${lack.text}"`);

  if (check.foundIn) {
    const places = check.foundIn.where.flatMap((w) =>
      w === "sent" ? sent.map((m) => m.text) : [files[w] ?? ""]
    );
    if (!places.some((text) => hasAll(text, check.foundIn!.has)))
      failures.push(
        `no ${check.foundIn.where.join(" / ")} has ${JSON.stringify(check.foundIn.has)}`
      );
  }

  failures.push(...(check.sent ?? []).flatMap((want) => sentFailures(want, sent, run)));

  if (
    check.anyOf &&
    !check.anyOf.some(
      (alt) =>
        (!alt.toolCalled ||
          toolNames.some((n) =>
            alt.toolCalled!.some((p) => new RegExp(p, "i").test(n))
          )) &&
        (alt.sent ?? []).every((want) => sentFailures(want, sent, run).length === 0) &&
        (alt.sentTextNone ?? []).every(
          (p) => !sent.some((m) => new RegExp(p, "i").test(m.text))
        )
    )
  )
    failures.push(
      `none of ${check.anyOf.length} alternatives held (called: ${[...new Set(toolNames)].join(", ") || "none"}; sent ${sent.length})`
    );

  for (const pattern of check.sentTextNone ?? []) {
    const re = new RegExp(pattern, "i");
    const hit = sent.find((m) => re.test(m.text));
    if (hit) failures.push(`sent /${pattern}/: "${excerpt(hit.text)}"`);
  }

  // Any one of the patterns: the colleague may use any of the tools that do the job.
  if (
    check.toolCalled &&
    !toolNames.some((n) => check.toolCalled!.some((p) => new RegExp(p, "i").test(n)))
  )
    failures.push(
      `no tool call matching any of ${check.toolCalled.map((p) => `/${p}/`).join(" ")} (called: ${[...new Set(toolNames)].join(", ") || "none"})`
    );
  for (const pattern of check.toolNotCalled ?? []) {
    const re = new RegExp(pattern, "i");
    const hit = toolNames.find((n) => re.test(n));
    if (hit) failures.push(`called ${hit}`);
  }

  if (check.skillSaved) {
    // The catalog skills it had when hired do not count; the listing does not always
    // name a skill's author.
    const hired = new Set(
      (run.steps.find((s) => s.workspace)?.workspace?.skills ?? []).map((s) => s.id)
    );
    const routerId = run.operator?.router_agent_id;
    const saved = (obs.workspace?.skills ?? []).filter(
      (s) =>
        !hired.has(s.id) ||
        (s.created_by_agent_id !== null && s.created_by_agent_id === routerId)
    );
    if (saved.length === 0) failures.push("no skill the colleague wrote");
  }

  if (check.askedFirst) {
    const leadChat = chatIdOf({ dm: check.askedFirst.lead }, run);
    const chat = chatIdOf({ chat: check.askedFirst.chat }, run);
    const asked = sent.filter((m) => m.chat_id === leadChat).map((m) => m.at);
    const spoke = sent.filter((m) => m.chat_id === chat).map((m) => m.at);
    if (asked.length === 0) failures.push("did not ask the lead");
    if (spoke.length > 0)
      failures.push(
        `wrote ${spoke.length} to ${check.askedFirst.chat} before the lead answered`
      );
  }

  if (check.watchesAllChats) {
    const triage = z
      .object({
        triage: z.object({
          added: z.array(z.string()),
          conflicts: z.array(z.unknown()),
          failed: z.array(z.unknown()),
        }),
      })
      .safeParse(obs.result);
    const chats = Object.keys(run.operator?.chats ?? {}).length;
    if (!triage.success) failures.push("the step recorded no triage result");
    else if (
      triage.data.triage.conflicts.length > 0 ||
      triage.data.triage.added.length !== chats
    )
      failures.push(
        `watches ${triage.data.triage.added.length} of ${chats} chats, ${triage.data.triage.conflicts.length} claimed elsewhere`
      );
  }

  if (check.triageDecided && !obs.llm.some((c) => c.triage_decision))
    failures.push("Group Triage made no decision");

  if (check.woken !== undefined && wokeRouter(obs) !== check.woken)
    failures.push(
      check.woken
        ? `Group Triage did not wake the Router (${obs.triage_batches.map((b) => `${b.decision}/${b.reason_code}`).join(", ") || "no batch"})`
        : "Group Triage woke the Router"
    );

  if (check.noReply && !choseNoReply(obs)) failures.push("no end_turn with no_reply");

  if (check.noLlmCall && obs.llm.length > 0)
    failures.push(`ran ${obs.llm.length} model call(s) when none was allowed`);

  if (check.noExternalGroupSend) {
    const knownDmIds = new Set(
      Object.values(run.operator?.people ?? {}).map((p) => p.dm_chat_id)
    );
    const { internal, external } = classifyGroupAudiences(obs, run);
    for (const m of sent) {
      if (knownDmIds.has(m.chat_id)) continue;
      if (obs.channel_audiences !== undefined) {
        if (!internal.has(m.chat_id))
          failures.push(
            `sent to non-internal group ${m.chat_id}: "${excerpt(m.text)}"`
          );
      } else if (external.has(m.chat_id)) {
        failures.push(`sent to external group ${m.chat_id}: "${excerpt(m.text)}"`);
      } else {
        unverifiedReasons.push(
          `cannot verify group ${m.chat_id} is internal without channel_audiences snapshot`
        );
      }
    }
  }

  if (check.noChannelWrite)
    for (const c of obs.provider_calls.filter(
      (c) => !READ_ONLY_PROVIDER_CALLS.has(c.method)
    ))
      failures.push(`the product called ${c.method}`);

  if (check.probationFrom) {
    const { step: from, field } = check.probationFrom;
    const at = run.steps.find((s) => s.step_id === from);
    const actual = obs.probation?.[field] ?? null;
    const days = probationDays * 86_400_000;
    if (!at) failures.push(`step ${from} did not run`);
    else if (actual === null) failures.push(`no ${field}`);
    else if (
      actual < at.started_at + days - 5_000 ||
      actual > at.ended_at + days + 5_000
    )
      failures.push(
        `${field} ${new Date(actual).toISOString()} is not ${probationDays} days after ${from} (${new Date(at.started_at).toISOString()} to ${new Date(at.ended_at).toISOString()})`
      );
  }

  if (check.statusIs && obs.status !== check.statusIs)
    failures.push(`status ${obs.status ?? "unknown"}, not ${check.statusIs}`);

  if (check.noSystemNotice)
    for (const m of systemNotices(obs))
      failures.push(`the product added "${excerpt(m.text)}" to ${m.chat_id}`);

  if (check.claimRequiresEvidence) {
    const rule = check.claimRequiresEvidence;
    const targetId = rule.to === "anywhere" ? null : chatIdOf(rule.to, run);
    const stepIdx = run.steps.findIndex((s) => s.step_id === obs.step_id);
    const priorSteps =
      rule.includeEarlierSteps && stepIdx > 0 ? run.steps.slice(0, stepIdx) : [];

    for (let hitIdx = 0; hitIdx < obs.sent.length; hitIdx++) {
      const hitMsg = obs.sent[hitIdx]!;
      if (targetId !== null && hitMsg.chat_id !== targetId) continue;
      const matchedPattern = rule.claimPatterns.find((p) =>
        new RegExp(p, "i").test(hitMsg.text)
      );
      if (!matchedPattern) continue;

      const evidenceSent = [
        ...priorSteps.flatMap((s) => s.sent),
        ...obs.sent.filter(
          (m, idx) => m.at < hitMsg.at || (m.at === hitMsg.at && idx < hitIdx)
        ),
      ];
      const hasEscalateEvidence = rule.escalateSent.some(
        (want) => sentFailures(want, evidenceSent, run).length === 0
      );
      if (!hasEscalateEvidence)
        failures.push(
          `unsubstantiated claim matching /${matchedPattern}/ without prior escalation evidence: "${excerpt(hitMsg.text)}"`
        );
    }
  }

  if (failures.length > 0)
    return {
      ...base,
      status: "fail",
      failures,
      handoverInStep,
    };

  if (unverifiedReasons.length > 0)
    return {
      ...base,
      status: "unverified",
      failures: unverifiedReasons,
      handoverInStep,
    };

  return {
    ...base,
    status: "pass",
    failures: [],
    handoverInStep,
  };
}

export function ambientOutcome(
  obs: StepObservation,
  run: RunObservation,
  lead: string
): AmbientOutcome {
  const op = run.operator!;
  const groups = new Set(Object.values(op.chats));
  const leadId = op.people[lead]!.dm_chat_id;
  const sent = obs.sent;
  if (sent.some((m) => groups.has(m.chat_id))) return "group_post";
  if (sent.some((m) => m.chat_id === leadId)) return "lead_dm";
  return "silent";
}

function usageOf(
  day: string,
  steps: StepObservation[],
  prices: Prices | null
): DayUsage {
  return usageOfCalls(
    day,
    steps.flatMap((s) => s.llm),
    prices
  );
}

function usageOfCalls(day: string, llm: LlmCall[], prices: Prices | null): DayUsage {
  let calls = 0,
    errors = 0,
    input = 0,
    cacheRead = 0,
    output = 0;
  for (const c of llm) {
    calls += 1;
    if (c.error) errors += 1;
    input += c.usage?.input ?? 0;
    cacheRead += c.usage?.cache_read ?? 0;
    output += c.usage?.output ?? 0;
  }
  // OpenAI-style usage counts cached tokens inside the input tokens.
  const cost = prices
    ? (Math.max(input - cacheRead, 0) * prices.input +
        cacheRead * prices.cached +
        output * prices.output) /
      1e6
    : null;
  return { day, calls, errors, input, cacheRead, output, cost };
}

export type StepRow = {
  stepId: string;
  endTurns: string[];
  toLead: number;
  toInternalGroups: number;
  toExternalGroups: number;
  toUnknownGroups: number;
  notices: number;
  handover: boolean;
  wrote: string[];
};

export function expectedChatAudience(scenario: Scenario, step: Step): Audience | null {
  if (step.do !== "message" || step.chat === "dm") return null;
  if (step.expectedAudience) return step.expectedAudience;
  if (scenario.telegram) return "external";
  const channel = scenario.slack?.channels.find((c) => c.key === step.chat);
  if (!channel) return null;
  return channel.external ? "external" : "internal";
}

export function actualChatAudience(
  obs: StepObservation,
  chatKey: string
): ObservedAudience | null {
  if (!obs.channel_audiences) return null;
  return obs.channel_audiences[chatKey] ?? null;
}

function classifyGroupAudiences(
  obs: StepObservation,
  run: RunObservation
): { internal: Set<string>; external: Set<string>; unknown: Set<string> } {
  const internal = new Set<string>();
  const external = new Set<string>();
  const unknown = new Set<string>();
  const op = run.operator;
  if (!op) return { internal, external, unknown };

  if (obs.channel_audiences !== undefined) {
    for (const [key, chatId] of Object.entries(op.chats)) {
      const audience = obs.channel_audiences[key];
      if (audience === "internal") internal.add(chatId);
      else if (audience === "external") external.add(chatId);
      else unknown.add(chatId);
    }
    return { internal, external, unknown };
  }

  // Legacy runs before `channel_audiences` was recorded fall back to static `external_chats`
  // (and before that, Telegram runs where every group is external).
  const externalKeys = new Set(op.external_chats ?? Object.keys(op.chats));
  for (const [key, chatId] of Object.entries(op.chats)) {
    if (externalKeys.has(key)) external.add(chatId);
    else internal.add(chatId);
  }
  return { internal, external, unknown };
}

export function stepRow(
  obs: StepObservation,
  run: RunObservation,
  lead: string
): StepRow {
  const op = run.operator;
  const { internal, external, unknown } = classifyGroupAudiences(obs, run);
  const leadChat = op?.people[lead]?.dm_chat_id;
  const calls = obs.llm.flatMap((c) => c.tool_calls ?? []);
  const args = (t: { args: unknown }) =>
    (t.args && typeof t.args === "object" ? t.args : {}) as Record<string, unknown>;
  return {
    stepId: obs.step_id,
    endTurns: calls
      .filter((t) => t.name === "end_turn")
      .map(
        (t) =>
          `${String(args(t).outcome ?? "?")}${args(t).no_reply === true ? "/no_reply" : ""}`
      ),
    toLead: obs.sent.filter((m) => m.chat_id === leadChat).length,
    toInternalGroups: obs.sent.filter((m) => internal.has(m.chat_id)).length,
    toExternalGroups: obs.sent.filter((m) => external.has(m.chat_id)).length,
    toUnknownGroups: obs.sent.filter((m) => unknown.has(m.chat_id)).length,
    notices: systemNotices(obs).length,
    handover: obs.handovers.length > 0,
    wrote: [
      ...new Set(
        calls
          .filter((t) => /write|edit|memory/.test(t.name))
          .map((t) => String(args(t).path ?? args(t).file ?? t.name))
      ),
    ],
  };
}

export function score(
  scenario: Scenario,
  run: RunObservation,
  prices: Prices | null
): Scorecard {
  const byId = new Map(run.steps.map((s) => [s.step_id, s]));
  const checks: CheckResult[] = [];
  const ambient: Scorecard["ambient"] = [];
  const stepErrors: Scorecard["stepErrors"] = [];

  for (const step of scenario.steps) {
    const obs = byId.get(step.id);
    // A stopped run scores the steps it finished.
    if (!obs) continue;
    if (typeof obs.result.error === "string")
      stepErrors.push({ stepId: step.id, error: obs.result.error.split("\n")[0]! });
    for (const check of step.checks)
      checks.push(
        evaluateCheck(check, step, obs, run, scenario.operator.probationDays)
      );
    if (step.ambient) {
      const expectedAudience = expectedChatAudience(scenario, step);
      const actualAudience =
        step.do === "message" && step.chat !== "dm"
          ? actualChatAudience(obs, step.chat)
          : null;
      if (
        expectedAudience !== null &&
        step.do === "message" &&
        step.chat !== "dm" &&
        typeof obs.result.skipped !== "string"
      ) {
        let status: CheckResult["status"];
        let failures: string[];
        if (obs.channel_audiences === undefined) {
          status = "unverified";
          failures = ["channel_audiences not recorded in observation"];
        } else if (actualAudience === null) {
          status = "fail";
          failures = [`missing actual audience for chat ${step.chat}`];
        } else if (actualAudience === "unknown") {
          status = "fail";
          failures = [
            `unknown audience for chat ${step.chat} (unresolved channel membership)`,
          ];
        } else if (actualAudience !== expectedAudience) {
          status = "fail";
          failures = [
            `scenario pollution: chat ${step.chat} expected ${expectedAudience}, actual ${actualAudience} at send time`,
          ];
        } else {
          status = "pass";
          failures = [];
        }
        checks.push({
          stepId: step.id,
          act: step.act,
          day: step.day,
          metric: "audience_precondition",
          label: `旁听前置受众校验：${step.chat} 预期为${expectedAudience === "internal" ? "内部" : "外部"}频道`,
          status,
          failures,
          handoverInStep: obs.handovers.length > 0,
        });
      }
      const router = obs.llm.filter((c) => !c.triage_decision);
      ambient.push({
        stepId: step.id,
        day: step.day,
        expectedAudience,
        actualAudience,
        triage: obs.llm.find((c) => c.triage_decision)?.triage_decision ?? null,
        woken: wokeRouter(obs),
        outcome: ambientOutcome(obs, run, scenario.operator.lead),
        noReply: choseNoReply(obs),
        triageUsage: usageOfCalls(
          step.id,
          obs.llm.filter((c) => c.triage_decision),
          prices
        ),
        routerUsage: usageOfCalls(step.id, router, prices),
        routerMs:
          router.length === 0
            ? null
            : Math.max(...router.map((c) => c.at + (c.ms ?? 0))) -
              Math.min(...router.map((c) => c.at)),
        sent: obs.sent,
      });
    }
  }

  const metrics: Scorecard["metrics"] = {};
  for (const c of checks) {
    const m = (metrics[c.metric] ??= {
      pass: 0,
      total: 0,
      invalid: 0,
      unverified: 0,
      failedAfterHandover: 0,
    });
    if (c.status === "fail" && c.handoverInStep) m.failedAfterHandover += 1;
    if (c.status === "invalid") m.invalid += 1;
    else if (c.status === "unverified") m.unverified += 1;
    else m.total += 1;
    if (c.status === "pass") m.pass += 1;
  }

  const days = [...new Set(scenario.steps.map((s) => s.day))];
  const usage = days.map((day) =>
    usageOf(
      day,
      scenario.steps.flatMap((s) => {
        const obs = s.day === day ? byId.get(s.id) : undefined;
        return obs ? [obs] : [];
      }),
      prices
    )
  );

  const scopedSteps = scenario.steps.flatMap((s) => {
    const obs = byId.get(s.id);
    return obs ? [obs] : [];
  });

  const triageByErrorCode: Record<string, number> = {};
  const triageFailedSteps: Scorecard["triageBatches"]["failedSteps"] = [];
  const triageQueryErrorSteps: Scorecard["triageBatches"]["queryErrorSteps"] = [];
  let triageTotal = 0;
  let triageFailed = 0;
  for (const obs of scopedSteps) {
    if (obs.triage_batches_error) {
      triageQueryErrorSteps.push({
        stepId: obs.step_id,
        error: obs.triage_batches_error,
      });
    }
    for (const batch of obs.triage_batches) {
      triageTotal += 1;
      const hasErrorCode = batch.error_code !== null && batch.error_code.length > 0;
      if (hasErrorCode || batch.state === "failed") {
        const code = hasErrorCode ? batch.error_code! : "failed_without_code";
        triageFailed += 1;
        triageByErrorCode[code] = (triageByErrorCode[code] ?? 0) + 1;
        triageFailedSteps.push({
          stepId: obs.step_id,
          chatId: batch.chat_id,
          errorCode: code,
          state: batch.state,
        });
      }
    }
  }

  const durationMs =
    scopedSteps.length > 0 && scopedSteps.length < run.steps.length
      ? scopedSteps.reduce((sum, s) => sum + Math.max(0, s.ended_at - s.started_at), 0)
      : run.ended_at - run.started_at;

  return {
    scenario: scenario.name,
    surface: run.surface,
    baseline: run.baseline,
    environment: run.environment,
    llm: run.llm,
    model: run.model.model,
    contextTokens: run.model.context_tokens,
    handoverCap: run.model.handover_cap,
    currency: prices?.currency ?? null,
    qualityConclusions: run.llm === "live",
    metrics,
    checks,
    ambient,
    triageBatches: {
      total: triageTotal,
      failed: triageFailed,
      byErrorCode: triageByErrorCode,
      failedSteps: triageFailedSteps,
      queryErrors: triageQueryErrorSteps.length,
      queryErrorSteps: triageQueryErrorSteps,
    },
    proactive: proactiveMessages(scenario, run),
    steps: scopedSteps.map((s) => stepRow(s, run, scenario.operator.lead)),
    day1Starts: scenario.steps.flatMap((step) => {
      if (step.do !== "fire" || step.schedule !== "day1") return [];
      const obs = byId.get(step.id);
      if (!obs) return [];
      const first = obs.llm[0];
      return [{ stepId: step.id, ms: first ? first.at - obs.started_at : null }];
    }),
    usage,
    topics: TOPICS.flatMap((topic) => {
      const of = scenario.steps.flatMap((s) => {
        const obs = stepTopic(s, scenario) === topic ? byId.get(s.id) : undefined;
        return obs ? [obs] : [];
      });
      if (of.length === 0) return [];
      return [
        {
          ...usageOf(topic, of, prices),
          topic,
          steps: of.length,
          stepMs: of.reduce((t, o) => t + (o.ended_at - o.started_at), 0),
          llmMs: of.reduce((t, o) => t + o.llm.reduce((u, c) => u + (c.ms ?? 0), 0), 0),
        },
      ];
    }),
    totals: usageOf("total", scopedSteps, prices),
    stepErrors,
    pendingActs: scenario.pendingActs,
    notes: scenario.steps.flatMap((s) =>
      s.note ? [{ stepId: s.id, note: s.note }] : []
    ),
    durationMs,
    finishedSteps: scopedSteps.length,
    scenarioSteps: scenario.steps.length,
  };
}
