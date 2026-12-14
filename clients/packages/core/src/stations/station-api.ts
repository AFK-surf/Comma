// A station's own API as the core reads it over the direct connection: each chat a member has there (`GET /chats`),
// its open jobs (`GET /jobs`), the profiles a new chat can run on (`GET /overview`), and the events that say what
// changed (`GET /events`). Only the fields the core uses are read; the rest is the station's.
import { lazySchema } from "@comma/chat-contract";
import { z } from "zod";

const text = lazySchema(() => z.string().max(100_000));
/** The most of a message a quote holds, in characters (the station cuts it there). */
export const QUOTE_MAX = 4_000;
const name = lazySchema(() => z.string().max(4_096));
const nullable = <S extends z.ZodType>(schema: S) =>
  schema.nullish().transform((v) => v ?? null);

/** A message as the station shows it in a chat row (`MessageView`). */
export const messageSchema = lazySchema(() =>
  z.object({
    seq: z.number().int(),
    ts: nullable(z.string().max(256)),
    authorKind: z.string().max(64),
    author: name,
    authorName: nullable(name),
    text: nullable(text),
    createdAt: z.number().default(0),
  })
);
export type StationMessage = z.output<typeof messageSchema>;

export const cardSchema = lazySchema(() =>
  z.object({
    type: z.string().max(64),
    options: z
      .array(
        z.object({
          label: name,
          detail: name.optional(),
          recommended: z.boolean().optional(),
          action: z.string().max(64).optional(),
        })
      )
      .max(50)
      .optional(),
    placeholder: name.optional(),
    assignee: name.optional(),
  })
);
export type StationCard = z.output<typeof cardSchema>;

const askedSchema = lazySchema(() =>
  z.object({
    seq: z.number().int(),
    message: messageSchema,
    before: z.array(messageSchema).max(10).default([]),
    dismissed: z.boolean().optional(),
  })
);

const turnSchema = lazySchema(() =>
  z.object({
    outcome: nullable(z.string().max(256)),
    ending: z.string().max(64).optional(),
    declared: nullable(z.string().max(64)),
    need: nullable(name).optional(),
    waitFor: nullable(name).optional(),
    detail: nullable(text),
    endedAt: nullable(z.number()),
  })
);

export const agentSchema = lazySchema(() =>
  z.object({
    key: name,
    runtime: nullable(name),
    model: nullable(name),
    effort: nullable(name),
    process: nullable(name),
    pending: z.number().int().default(0),
    lastTurn: nullable(turnSchema),
    watch: z.unknown().optional(),
  })
);
export type StationAgent = z.output<typeof agentSchema>;

/** One chat a member has on a station (`GET /chats`, and `event: chat`). */
/** A Task that runs on another station: there, its Session, and the runtime and model it was started with. */
const runsOnSchema = lazySchema(() =>
  z.object({
    station: z.string().min(1).max(256),
    session: nullable(z.string().max(256)),
    runtime: nullable(z.string().max(64)),
    model: nullable(z.string().max(256)),
  })
);

export const chatRowSchema = lazySchema(() =>
  z.object({
    id: name,
    session: name,
    thread: nullable(z.number().int()),
    title: nullable(name),
    agents: z.array(agentSchema).max(50).default([]),
    last: nullable(
      z.object({ seq: z.number().int(), text: nullable(text), createdAt: z.number() })
    ),
    unread: z.boolean().default(false),
    lastActiveAt: z.number().default(0),
    creator: nullable(
      z.object({ id: nullable(name), email: nullable(name), name: nullable(name) })
    ).optional(),
    card: nullable(askedSchema.extend({ card: cardSchema })).optional(),
    decision: nullable(
      askedSchema.extend({ options: cardSchema.shape.options })
    ).optional(),
    need: nullable(askedSchema).optional(),
    pinned: nullable(z.number()).optional(),
    archiveReminderDismissed: z.boolean().optional(),
    archiveRecommended: z.boolean().optional(),
    archiveReviewed: z.boolean().optional(),
    runsOn: runsOnSchema.optional(),
  })
);
export type StationChatRow = z.output<typeof chatRowSchema>;

export const chatRowsSchema = lazySchema(() => z.array(chatRowSchema).max(5_000));

/** An open job (`GET /jobs`). */
export const jobSchema = lazySchema(() =>
  z.object({
    id: name,
    name: name,
    state: z.string().max(64),
    port: nullable(z.number().int()),
    watch: z.boolean().default(false),
    startedAt: z.number(),
    chat: nullable(
      z.object({ title: nullable(name), archived: nullable(z.unknown()) })
    ).optional(),
  })
);
export type StationJob = z.output<typeof jobSchema>;

export const jobsSchema = lazySchema(() => z.array(jobSchema).max(2_000));

export const overviewUpdatesSchema = lazySchema(() =>
  z
    .array(
      z.object({
        id: name,
        installed: z.boolean(),
      })
    )
    .max(64)
    .optional()
);

/**
 * Runtimes explicitly reported as not installed in `GET /overview`'s `updates`.
 * If `updates` has `{ id: "station", installed: false }`, the station's initial
 * update check has not completed yet — return an empty set to avoid filtering.
 */
export function uninstalledRuntimesFromOverview(
  updates: ReadonlyArray<{ id: string; installed: boolean }> | undefined
): Set<string> {
  if (!updates || updates.length === 0) return new Set();
  if (updates.some((u) => u.id === "station" && u.installed === false))
    return new Set();
  const missing = new Set<string>();
  for (const u of updates) {
    if (u.id !== "station" && u.installed === false) missing.add(u.id);
  }
  return missing;
}

/** The profiles a new chat can run on (`GET /overview`'s `profiles`). */
export const overviewSchema = lazySchema(() =>
  z.object({
    profiles: z
      .array(
        z.object({
          id: name,
          runtime: nullable(name),
          runtimes: z.array(name).max(16).optional(),
        })
      )
      .max(200)
      .default([]),
    updates: overviewUpdatesSchema,
  })
);

/** What `POST /sessions` answers: the new chat's session and its chat. */
export const madeSchema = lazySchema(() =>
  z.object({
    key: name,
    thread: z.object({ id: z.number().int() }),
  })
);

/** `POST /threads/:id/messages`: the message's number. */
export const sentSchema = lazySchema(() => z.object({ n: z.number().int() }));

/** One entry of a chat (`GET /threads/:id/entries`, and `event: thread`): a message, or an edit of one. */
export const entrySchema = lazySchema(() =>
  z.object({
    n: z.number().int(),
    kind: z.string().max(32),
    target: nullable(z.number().int()),
    ts: nullable(z.string().max(256)),
    authorKind: z.string().max(64),
    author: name,
    authorName: nullable(name),
    text: nullable(text),
    attachments: z
      .array(
        z.object({
          name: name,
          path: z.string().max(8_192),
          size: z.number().default(0),
        })
      )
      .max(50)
      .default([]),
    /** What it quotes: a message of the chat (`ts`), or a passage, a page or an image marked elsewhere. */
    quotes: z
      .array(
        z.object({
          ts: z.string().max(256).nullish(),
          author: name.nullish(),
          text: z
            .string()
            .max(QUOTE_MAX * 2)
            .nullish(),
        })
      )
      .max(50)
      .default([]),
    card: cardSchema.optional(),
    ending: z.string().max(64).optional(),
    at: z.number().default(0),
    /** The key steps its agent finished, for the Task's Activity alone; a `milestone` entry holds nothing else. */
    milestones: z.array(name).max(50).optional(),
    /** A request made elsewhere that Salix's Router handed the Task (`task.say`). */
    request: z.literal(true).optional(),
    /** An agent's post: the message it answers, the last its session was handed before it. */
    answers: z.number().int().optional(),
  })
);
export type StationEntry = z.output<typeof entrySchema>;

export const entriesSchema = lazySchema(() =>
  z.object({
    last: z.number().int(),
    entries: z.array(entrySchema).max(2_000),
  })
);

/** A chat's summary (`GET /threads/:id`, and `POST /threads`). */
export const threadSchema = lazySchema(() =>
  z.object({
    id: z.number().int(),
    title: nullable(name),
    autoTitle: nullable(name).optional(),
    firstText: nullable(text).optional(),
    last: z.number().int().default(0),
    read: z.number().int().default(0),
    runsOn: runsOnSchema.optional(),
  })
);
export type StationThread = z.output<typeof threadSchema>;

/** A thread event's data: the entries just written. */
export const threadEventSchema = lazySchema(() =>
  z.object({
    id: z.number().int(),
    entries: z.array(entrySchema).max(2_000),
  })
);

/** `POST /uploads`: where the station keeps the file until a message takes it. */
export const uploadedSchema = lazySchema(() =>
  z.object({
    name: name,
    path: z.string().max(8_192),
    size: z.number(),
  })
);
