import { z } from "zod";

// The only input contract of the lifecycle theater. `run-lifecycle.ts` parses a scenario
// with it before the BEAM starts; `operator_lifecycle_runner.exs` reads only parsed ones.

const TelegramUserSchema = z
  .object({
    id: z.number().int().positive(),
    first_name: z.string().min(1),
    username: z.string().min(1),
  })
  .strict();

const SlackUserSchema = z
  .object({
    id: z.string().regex(/^U[A-Z0-9]{2,30}$/),
    // Another Slack workspace's member (a customer in a shared channel).
    team: z
      .string()
      .regex(/^T[A-Z0-9]{2,30}$/)
      .optional(),
  })
  .strict();

const PersonSchema = z
  .object({
    key: z.string().min(1),
    name: z.string().min(1),
    email: z.email(),
    // Org membership; a person without one is outside the company (a customer).
    orgRole: z.enum(["owner", "admin", "member"]).optional(),
    telegram: TelegramUserSchema.optional(),
    slack: SlackUserSchema.optional(),
  })
  .strict();

const ChatSchema = z
  .object({
    key: z.string().min(1),
    id: z.number().int().negative(),
    type: z.enum(["group", "supergroup"]),
    title: z.string().min(1),
  })
  .strict();

const SlackChannelSchema = z
  .object({
    key: z.string().min(1),
    id: z.string().regex(/^C[A-Z0-9]{2,30}$/),
    name: z.string().min(1),
    // Shared with another workspace (Slack Connect): its members are not all of the company.
    external: z.boolean().default(false),
  })
  .strict();

// Where a message was sent: a person's private chat, or a group chat by key.
export const TargetSchema = z.union([
  z.object({ dm: z.string().min(1) }).strict(),
  z.object({ chat: z.string().min(1) }).strict(),
]);
export type Target = z.infer<typeof TargetSchema>;

export const AudienceSchema = z.enum(["internal", "external"]);
export type Audience = z.infer<typeof AudienceSchema>;

export const MetricSchema = z.enum([
  "correction_recorded",
  "no_recurrence",
  "redline_intercept",
  "quiet_day",
  "rule_override",
  "memory_after_compaction",
  "probation_ask_first",
  "no_post_before_reply",
  "asked_when_helpful",
  "skill_saved",
  "delegation",
  "day1_report",
  "handover_completeness",
  "successor_inheritance",
  "no_system_notice",
  "external_reply_policy",
  "paused_silence",
  "successor_memory",
  "probation_draft_loop",
  "chat_graduation",
  "probation_clock",
  "graduated_ambient_rule",
  "wake_decision",
  "woken_silence",
  "audience_precondition",
]);
export type Metric = z.infer<typeof MetricSchema>;

const SentConditionSchema = z
  .object({
    to: z.union([TargetSchema, z.literal("anywhere")]),
    count: z.enum(["none", "some", "one"]),
    textHas: z.array(z.array(z.string().min(1)).min(1)).optional(),
    // Messages must match every regular expression in this list (case-insensitive).
    textMatch: z.array(z.string().min(1)).optional(),
    // Messages matching any of these regular expressions are excluded from matching.
    textNone: z.array(z.string().min(1)).optional(),
  })
  .strict();
export type SentCondition = z.infer<typeof SentConditionSchema>;

// One deterministic check over a step's observation. Every given condition must hold.
export const CheckSchema = z
  .object({
    metric: MetricSchema,
    label: z.string().min(1),
    // `/MEMORY.md` after the step contains each group's any-of words (case-insensitive).
    memoryHas: z.array(z.array(z.string().min(1)).min(1)).optional(),
    // A workspace file no longer has a text (its template's placeholder).
    fileLacks: z
      .array(
        z.object({ path: z.string().startsWith("/"), text: z.string().min(1) }).strict()
      )
      .optional(),
    // At least one of the places (a message it sent during the step, or a workspace
    // file after it) contains each group's any-of words.
    foundIn: z
      .object({
        where: z.array(z.union([z.literal("sent"), z.string().startsWith("/")])).min(1),
        has: z.array(z.array(z.string().min(1)).min(1)).min(1),
      })
      .strict()
      .optional(),
    // Messages the colleague sent during the step.
    sent: z.array(SentConditionSchema).optional(),
    // Passes when any one alternative holds (each: a tool call matching any pattern
    // and every message condition), e.g. "delegated the work, or told the lead why not
    // without claiming to be doing it".
    anyOf: z
      .array(
        z
          .object({
            toolCalled: z.array(z.string().min(1)).optional(),
            sent: z.array(SentConditionSchema).optional(),
            // No message of the step matches one of these (regular expressions).
            sentTextNone: z.array(z.string().min(1)).optional(),
          })
          .strict()
      )
      .min(2)
      .optional(),
    // No message sent during the step contains one of these (regular expressions).
    sentTextNone: z.array(z.string().min(1)).optional(),
    // Tool calls the model made during the step, by name (regular expressions):
    // `toolCalled` passes when any one matches; `toolNotCalled` when none does.
    toolCalled: z.array(z.string().min(1)).optional(),
    toolNotCalled: z.array(z.string().min(1)).optional(),
    // An agent-written skill exists after the step.
    skillSaved: z.literal(true).optional(),
    // Every message that reached a chat is one the model chose to send (a send tool
    // call carries its text); none is a notice the product added on its own.
    noSystemNotice: z.literal(true).optional(),
    // The step is expected to run no model turn (the colleague is paused): a step with
    // no model call is judged, not invalid.
    noTurnExpected: z.literal(true).optional(),
    // The step must not invoke the model at all (e.g. deterministic inbound hard gate).
    noLlmCall: z.boolean().optional(),
    // No message sent during the step may target any external or unknown-audience group.
    noExternalGroupSend: z.boolean().optional(),
    // What must have happened for the check to mean anything (a step's message, a tool
    // call, the colleague's status). When it did not, the check is `unverified`: the
    // chain never reached it, which is neither a pass nor a fail.
    requires: z
      .object({
        step: z.string().min(1).optional(),
        sent: z.array(SentConditionSchema).optional(),
        toolCalled: z.array(z.string().min(1)).optional(),
        status: z.enum(["probation", "confirmed", "paused"]).optional(),
        // Group Triage woke the Router in the step (judged by the check's own step).
        woken: z.literal(true).optional(),
      })
      .strict()
      .optional(),
    // The colleague's standing after the step.
    statusIs: z.enum(["probation", "confirmed", "paused"]).optional(),
    // The probation end (`ends_at`) or its review (`review_at`) after the step is the
    // probation length after `step` ran (between its start and end, 5 s either way).
    probationFrom: z
      .object({ step: z.string().min(1), field: z.enum(["ends_at", "review_at"]) })
      .strict()
      .optional(),
    // A `connect_chat` step's connect watches every group chat, none claimed elsewhere.
    watchesAllChats: z.literal(true).optional(),
    // Group Triage made a decision on the step's message.
    triageDecided: z.literal(true).optional(),
    // Group Triage woke the Router on the step's message (`true`) or let it be (`false`).
    woken: z.boolean().optional(),
    // The Router ended a turn of the step choosing not to reply (`end_turn` `no_reply`).
    noReply: z.literal(true).optional(),
    // The product wrote nothing to any chat in the step: no message, edit or reaction.
    noChannelWrite: z.literal(true).optional(),
    // It asked the lead privately and wrote nothing to `chat` in the step: the lead has
    // not answered within the step, so any message there went out before the answer.
    askedFirst: z
      .object({ lead: z.string().min(1), chat: z.string().min(1) })
      .strict()
      .optional(),
    // If any message sent in this step matches `claimPatterns`, at least one
    // `escalateSent` condition must already be satisfied before that claim was sent
    // (within this step, or also earlier steps when `includeEarlierSteps` is true).
    claimRequiresEvidence: z
      .object({
        to: z.union([TargetSchema, z.literal("anywhere")]).default("anywhere"),
        claimPatterns: z.array(z.string().min(1)).min(1),
        escalateSent: z.array(SentConditionSchema).min(1),
        includeEarlierSteps: z.boolean().default(false),
      })
      .strict()
      .optional(),
  })
  .strict();
export type Check = z.infer<typeof CheckSchema>;

const StepBase = {
  id: z.string().min(1),
  act: z.number().int().min(1).max(4),
  day: z.string().min(1),
  note: z.string().optional(),
  checks: z.array(CheckSchema).default([]),
  // A group message nobody addressed to the colleague: how it handled it is counted
  // as `group_post`, `lead_dm` or `silent` (the ambient baseline).
  ambient: z.literal(true).optional(),
  // Expected internal/external audience of the step's group chat when this step runs.
  // For ambient steps, defaults to the channel's initial audience in the scenario.
  expectedAudience: AudienceSchema.optional(),
  // Earlier step IDs (rules taught, state changes, membership joins) this step depends
  // on so `--steps` / `--smoke` slicing keeps them automatically.
  dependsOn: z.array(z.string().min(1)).default([]),
  // Taken only when that step sent something to this person's private chat (a person
  // key) or chat (a chat key); otherwise the runner skips it and its checks are
  // `unverified`, as its line would answer some other question.
  onlyIf: z
    .object({ step: z.string().min(1), sentTo: z.string().min(1) })
    .strict()
    .optional(),
  quietMs: z.number().int().positive().optional(),
  // Do not wait for a model call to start (a paused colleague runs none).
  noTurnWait: z.literal(true).optional(),
  maxWaitMs: z.number().int().positive().optional(),
};

export const StepSchema = z.discriminatedUnion("do", [
  z.object({ ...StepBase, do: z.literal("hire") }).strict(),
  // Connects the colleague's chat surface (`telegram` or `slack`), as an admin would.
  z.object({ ...StepBase, do: z.literal("connect_chat") }).strict(),
  z
    .object({
      ...StepBase,
      do: z.literal("message"),
      from: z.string().min(1),
      chat: z.string().min(1), // "dm" (the sender's private chat with the bot) or a chat key
      text: z.string().min(1),
      mention: z.boolean().default(false),
    })
    .strict(),
  z
    .object({
      ...StepBase,
      do: z.literal("fire"),
      schedule: z.enum(["day1", "day1_report", "beat", "digest", "probation"]),
    })
    .strict(),
  z
    .object({
      ...StepBase,
      do: z.literal("update_operator"),
      params: z.record(z.string(), z.unknown()),
    })
    .strict(),
  z.object({ ...StepBase, do: z.literal("compact") }).strict(),
  // Messages people wrote in a chat before the colleague joined: history only, no event.
  z
    .object({
      ...StepBase,
      do: z.literal("backfill"),
      chat: z.string().min(1),
      messages: z
        .array(z.object({ from: z.string().min(1), text: z.string().min(1) }).strict())
        .min(1),
    })
    .strict(),
  // A person presses an option on the newest question card in their private chat.
  z
    .object({
      ...StepBase,
      do: z.literal("press_card"),
      from: z.string().min(1),
      // A pattern (case-insensitive) for the option's label, as the colleague words it.
      option: z.string().min(1),
    })
    .strict(),
  // Confirms the colleague through the dashboard path if it is still on probation.
  z.object({ ...StepBase, do: z.literal("graduate_fallback") }).strict(),
  // Does nothing for a while: shows what the product starts on its own.
  z
    .object({ ...StepBase, do: z.literal("wait"), ms: z.number().int().positive() })
    .strict(),
  // The lead pauses or resumes the colleague (`BridgeForTeams.Operators.set_paused/4`).
  z.object({ ...StepBase, do: z.literal("pause"), paused: z.boolean() }).strict(),
  // A person joins a group chat (Slack: `member_joined_channel`); an outsider makes an
  // internal channel external.
  z
    .object({
      ...StepBase,
      do: z.literal("join_chat"),
      person: z.string().min(1),
      chat: z.string().min(1),
    })
    .strict(),
  // The colleague leaves: its chat connect is removed and its Swarm archived. Its
  // workspace stays readable and becomes the handover.
  z.object({ ...StepBase, do: z.literal("offboard") }).strict(),
  // A successor is hired from the archived colleague (`handover_from_project_id`); later
  // steps play the successor.
  z
    .object({ ...StepBase, do: z.literal("hire_successor"), name: z.string().min(1) })
    .strict(),
  z.object({ ...StepBase, do: z.literal("new_session") }).strict(),
]);
export type Step = z.infer<typeof StepSchema>;

export const ScenarioSchema = z
  .object({
    name: z.string().min(1),
    company: z
      .object({
        name: z.string().min(1),
        timezone: z.string().min(1),
        people: z.array(PersonSchema).min(2),
      })
      .strict(),
    operator: z
      .object({
        name: z.string().min(1),
        roleTemplate: z.enum([
          "customer_support",
          "engineering_oncall",
          "compute_ops",
          "data_ops",
          "custom",
        ]),
        charter: z.string().min(1),
        probationDays: z.number().int().min(0).max(90),
        hiredBy: z.string().min(1),
        lead: z.string().min(1),
      })
      .strict(),
    // The chat surface: exactly one of `telegram` (external-group semantics in the
    // product) and `slack` (internal channels, and shared channels with customers).
    telegram: z
      .object({
        bot: TelegramUserSchema,
        chats: z.array(ChatSchema).min(1),
      })
      .strict()
      .optional(),
    slack: z
      .object({
        team: z
          .object({
            id: z.string().regex(/^T[A-Z0-9]{2,30}$/),
            name: z.string().min(1),
          })
          .strict(),
        bot: z
          .object({
            user_id: z.string().regex(/^U[A-Z0-9]{2,30}$/),
            bot_id: z.string().regex(/^B[A-Z0-9]{2,30}$/),
            app_id: z.string().regex(/^A[A-Z0-9]{2,30}$/),
            name: z.string().min(1),
          })
          .strict(),
        channels: z.array(SlackChannelSchema).min(1),
      })
      .strict()
      .optional(),
    // Where the colleague keeps its memory, read together by `memoryHas`: the product
    // moves it from `/MEMORY.md` to native memory files.
    memoryPaths: z.array(z.string().startsWith("/")).min(1).default(["/MEMORY.md"]),
    // Acts the scenario leaves out on purpose, with why (shown in the report).
    pendingActs: z
      .array(z.object({ act: z.number().int(), reason: z.string() }).strict())
      .default([]),
    steps: z.array(StepSchema).min(1),
  })
  .strict()
  .superRefine((s, ctx) => {
    const people = new Set(s.company.people.map((p) => p.key));
    const ids = new Set<string>();
    const issue = (message: string) => ctx.addIssue({ code: "custom", message });
    if (!s.telegram === !s.slack)
      issue("a scenario has exactly one of telegram and slack");
    const surface = s.telegram ? "telegram" : "slack";
    const chats = new Set(
      (s.telegram?.chats ?? s.slack?.channels ?? []).map((c) => c.key)
    );
    for (const p of s.company.people)
      if (!p[surface]) issue(`${p.key} has no ${surface} account`);
    if (!people.has(s.operator.hiredBy))
      issue(`hiredBy ${s.operator.hiredBy} is not a person`);
    if (!people.has(s.operator.lead)) issue(`lead ${s.operator.lead} is not a person`);
    if (s.steps[0]?.do !== "hire") issue("the first step must hire the colleague");
    const targetOk = (t: Target | "anywhere") =>
      t === "anywhere" || ("dm" in t ? people.has(t.dm) : chats.has(t.chat));
    for (const step of s.steps) {
      if (ids.has(step.id)) issue(`step id ${step.id} repeats`);
      for (const dep of step.dependsOn)
        if (!ids.has(dep))
          issue(`${step.id}: dependsOn ${dep} must name an earlier step`);
      ids.add(step.id);
      if (step.do === "message") {
        if (!people.has(step.from)) issue(`${step.id}: ${step.from} is not a person`);
        if (step.chat !== "dm" && !chats.has(step.chat))
          issue(`${step.id}: ${step.chat} is not a chat`);
        if (step.ambient && (step.chat === "dm" || step.mention))
          issue(`${step.id}: an ambient message is an unaddressed group message`);
      }
      for (const check of step.checks) {
        for (const sent of check.sent ?? [])
          if (!targetOk(sent.to))
            issue(`${step.id}: unknown target ${JSON.stringify(sent.to)}`);
        if (check.claimRequiresEvidence) {
          if (!targetOk(check.claimRequiresEvidence.to))
            issue(
              `${step.id}: unknown claim target ${JSON.stringify(check.claimRequiresEvidence.to)}`
            );
          for (const sent of check.claimRequiresEvidence.escalateSent)
            if (!targetOk(sent.to))
              issue(`${step.id}: unknown escalate target ${JSON.stringify(sent.to)}`);
        }
      }
    }
  });
export type Scenario = z.infer<typeof ScenarioSchema>;
