import { z } from "zod";

// What `operator_lifecycle_runner.exs` records. Parsed once at the boundary; the scorer
// reads only these fields.

const UsageSchema = z
  .object({
    input: z.number(),
    output: z.number(),
    cache_read: z.number(),
    cache_write: z.number(),
  })
  .strict();

const LlmCallSchema = z
  .object({
    kind: z.enum(["complete", "stream", "compact"]),
    at: z.number(),
    ms: z.number().optional(),
    text: z.string().optional(),
    tool_calls: z
      .array(z.object({ name: z.string(), args: z.unknown() }).strict())
      .optional(),
    usage: UsageSchema.optional(),
    error: z.string().optional(),
    // A Group Triage call's decision: `silence` or `wake` for an AI colleague's group
    // (one brain); `reaction`, `reply` or `delegate` in runs before it.
    triage_decision: z
      .enum(["silence", "wake", "reaction", "reply", "delegate"])
      .optional(),
    // What the previous round's tools returned, as the model read them in this request.
    tool_results: z
      .array(z.object({ name: z.string().nullable(), content: z.string() }).strict())
      .optional(),
  })
  .strict();
export type LlmCall = z.infer<typeof LlmCallSchema>;

// One call the product made to the chat surface's API (Telegram Bot API or Slack Web API).
const ProviderCallSchema = z
  .object({
    at: z.number(),
    method: z.string(),
    params: z.record(z.string(), z.unknown()),
  })
  .strict();

// One message the colleague sent, as the people in `chat_id` finally saw it (a Slack
// message edited after posting shows its last text).
const SentSchema = z
  .object({
    at: z.number(),
    chat_id: z.string(),
    text: z.string(),
    thread: z.string().nullable(),
  })
  .strict();
export type Sent = z.infer<typeof SentSchema>;

const WorkspaceSchema = z
  .object({
    files: z.record(z.string(), z.string().nullable()),
    skills: z.array(
      z
        .object({
          id: z.string().nullable(),
          name: z.string().nullable(),
          created_by_agent_id: z.string().nullable(),
          content: z.string().nullable(),
        })
        .strict()
    ),
    sessions: z.array(z.string()),
  })
  .strict();

export const StepObservationSchema = z
  .object({
    step_id: z.string(),
    started_at: z.number(),
    ended_at: z.number(),
    result: z.record(z.string(), z.unknown()),
    llm: z.array(LlmCallSchema),
    provider_calls: z.array(ProviderCallSchema),
    sent: z.array(SentSchema),
    // Router sessions handed over during the step (their `compacted_through` moved).
    handovers: z.array(z.string()).default([]),
    // The colleague's standing after the step, from its CFT profile.
    status: z.enum(["probation", "confirmed", "paused"]).nullable().default(null),
    // When the probation ends on the profile and when its review runs (unix ms).
    probation: z
      .object({ ends_at: z.number().nullable(), review_at: z.number().nullable() })
      .strict()
      .nullable()
      .default(null),
    triage_batches: z
      .array(
        z
          .object({
            chat_id: z.string(),
            state: z.string(),
            decision: z.string().nullable(),
            reason_code: z.string().nullable(),
            task_title: z.string().nullable(),
            reply_text: z.string().nullable(),
            task_conversation_id: z.string().nullable(),
            error_code: z.string().nullable(),
          })
          .strict()
      )
      .default([]),
    triage_batches_error: z.string().nullable().optional(),
    // Actual internal/external audience of each group chat at the moment this step ran
    // (derived from live channel membership rather than static initial scenario config).
    channel_audiences: z
      .record(z.string(), z.enum(["internal", "external", "unknown"]))
      .optional(),
    workspace: WorkspaceSchema.nullable(),
  })
  .strict();
export type StepObservation = z.infer<typeof StepObservationSchema>;

export const RunObservationSchema = z
  .object({
    scenario: z.string(),
    surface: z.enum(["telegram", "slack"]),
    baseline: z.string().nullable().default(null),
    environment: z.array(z.string()).default([]),
    // Runs before the memory path was a scenario setting read `/MEMORY.md`.
    memory_paths: z.array(z.string()).min(1).default(["/MEMORY.md"]),
    llm: z.enum(["mock", "live"]),
    model: z
      .object({
        model: z.string(),
        base_url: z.string().nullable(),
        protocol: z.string(),
        context_tokens: z.number().int().positive().nullable().default(null),
        handover_cap: z.number().int().positive().nullable().default(null),
      })
      .strict(),
    started_at: z.number(),
    ended_at: z.number(),
    operator: z
      .object({
        project_id: z.string(),
        router_agent_id: z.string(),
        bot_username: z.string(),
        system_prompt: z.string().nullable(),
        operator_doc: z.string().nullable(),
        people: z.record(
          z.string(),
          z.object({ name: z.string(), dm_chat_id: z.string() }).strict()
        ),
        chats: z.record(z.string(), z.string()),
        external_chats: z.array(z.string()).optional(),
      })
      .strict()
      .nullable(),
    steps: z.array(StepObservationSchema),
  })
  .strict();
export type RunObservation = z.infer<typeof RunObservationSchema>;
