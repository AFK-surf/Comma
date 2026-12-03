// Personal cloud meeting bot settings and active/recent sessions for a personal
// (`standard`) workspace. Read while a UI subscribes to `personalMeetings`;
// team and guest workspaces publish `supported: false` without making requests.
//
// Bounds: one initial read (2 requests: settings + list) per subscribed topic;
// each mutation is 1 request (join/leave also refreshes the list once); active
// meeting refresh is at most 1 timer per core at 5 s intervals ONLY while at
// least one meeting is active (`joining | waiting_room | in_meeting | leaving`)
// and a subscriber is mounted (0 polling when idle).
import { lazySchema } from "@comma/chat-contract";
import { CoreError, Priority, type Topic, type Value } from "@comma/core-kernel";
import { DateTime, Duration, Effect, type Fiber, Option } from "effect";
import { z } from "zod";
import { route } from "../api.ts";
import type {
  PersonalMeetingAutojoinMode,
  PersonalMeetingItem,
  PersonalMeetingSettings,
  PersonalMeetingsValue,
} from "../contract.ts";
import { type Ctx, Live } from "../ctx.ts";
import { getWorkspaceCapabilities } from "../workspace-capabilities.ts";
import type { Workspaces } from "../workspaces.ts";

const ACTIVE_STATUSES = new Set([
  "provisioning",
  "scheduled",
  "joining",
  "waiting_room",
  "active",
  "in_meeting",
  "leaving",
]);
const SUPPRESSING_STATUSES = new Set(["joining", "waiting_room", "in_meeting"]);
const ACTIVE_POLL_MS = 5_000;
const POLL_FAILURE_THRESHOLD = 2;
const RECENT_FAILED_WINDOW_MS = 10 * 60_000;
const AUTOJOIN_MODES = [
  "off",
  "selected",
  "organized_by_me",
  "external_only",
  "all_non_solo",
] as const satisfies readonly PersonalMeetingAutojoinMode[];

/** A wire field the server may leave out or send as null. */
const maybe = () => z.string().nullable().optional().default(null);

/** Timestamp accepted as either ISO string or Unix epoch seconds from SalixMeet. */
const maybeTimestamp = () =>
  z
    .union([
      z.string(),
      z
        .number()
        .transform((seconds) =>
          DateTime.formatIso(DateTime.makeUnsafe(seconds * 1000))
        ),
    ])
    .nullable()
    .optional()
    .default(null);

function normalizeWireStatus(status: string): string {
  switch (status) {
    case "provisioning":
    case "scheduled":
      return "joining";
    case "active":
      return "in_meeting";
    default:
      return status;
  }
}

const basePath = (groupId: string) =>
  route`/v1/comma/groups/${groupId}/personal-meetings`;

const settingsWireSchema = lazySchema(() =>
  z.object({
    enabled: z.boolean().default(false),
    bot_name: maybe(),
    effective_bot_name: z.string().default("Comma"),
    caption_language: z.string().default("auto"),
    calendar_autojoin_mode: z.enum(AUTOJOIN_MODES).catch("off"),
    prefer_local_when_desktop_active: z.boolean().default(true),
    retain_audio: z.boolean().default(true),
    max_duration_seconds: z.number().int().positive().default(10_800),
    max_concurrency: z.number().int().positive().optional(),
    max_active_meetings: z.number().int().positive().optional(),
    revision: z.number().int().nonnegative().default(0),
  })
);

const meetingWireSchema = lazySchema(() =>
  z.object({
    meeting_id: z.string().min(1),
    group_id: z.string().optional(),
    provider: z.string().optional().default("comma"),
    status: z.string().default("joining"),
    meet_url: maybe(),
    meet_code: maybe(),
    title: maybe(),
    bot_name: maybe(),
    conversation_id: maybe(),
    task_id: maybe(),
    started_at: maybeTimestamp(),
    start_at: maybeTimestamp(),
    joined_at: maybeTimestamp(),
    created_at: maybeTimestamp(),
    ended_at: maybeTimestamp(),
    left_at: maybeTimestamp(),
    error_reason: maybe(),
    reason_code: maybe(),
    reason_message: maybe(),
  })
);

const listWireSchema = lazySchema(() =>
  z.object({
    meetings: z.array(meetingWireSchema).default([]),
  })
);

const leaveWireSchema = lazySchema(() =>
  z.object({
    meeting_id: z.string().min(1),
    status: z.string().default("leaving"),
  })
);

const id = () => z.string().max(512).trim().min(1);
const optionalText = (max: number) =>
  z
    .string()
    .max(max)
    .trim()
    .optional()
    .transform((value) => value || undefined);

const refreshInput = lazySchema(() => z.object({ prefer: optionalText(512) }));
const joinInput = lazySchema(() =>
  z.object({
    groupId: id(),
    meetUrl: z.string().max(2_048).trim().min(1),
    title: optionalText(200),
    botName: optionalText(60),
    language: optionalText(32),
    retainAudio: z.boolean().optional(),
  })
);
const leaveInput = lazySchema(() => z.object({ groupId: id(), meetingId: id() }));
const dismissFailedInput = lazySchema(() => z.object({ meetingId: id() }));
const settingsInput = lazySchema(() =>
  z.object({
    groupId: id(),
    enabled: z.boolean().optional(),
    botName: z.string().max(60).nullable().optional(),
    captionLanguage: z.string().max(32).trim().min(1).optional(),
    calendarAutojoinMode: z.enum(AUTOJOIN_MODES).optional(),
    preferLocalWhenDesktopActive: z.boolean().optional(),
    retainAudio: z.boolean().optional(),
    revision: z.number().int().nonnegative().optional(),
  })
);

const parse = <S extends z.ZodType>(schema: S, raw: unknown): z.output<S> => {
  const out = schema.safeParse(raw ?? {});
  if (!out.success) {
    const issue = out.error.issues[0];
    throw CoreError.invalid(
      issue ? `${issue.path.join(".")}: ${issue.message}` : "invalid params"
    );
  }
  return out.data;
};

/** The request body: the call's fields but its group, in the server's snake_case. */
const wireBody = ({ groupId: _, ...fields }: Record<string, unknown>) =>
  Object.fromEntries(
    Object.entries(fields)
      .filter(([, value]) => value !== undefined)
      .map(([key, value]) => [
        key.replace(/[A-Z]/g, (c) => `_${c.toLowerCase()}`),
        value,
      ])
  );

function toSettings(
  wire: z.output<typeof settingsWireSchema>
): PersonalMeetingSettings {
  return {
    enabled: wire.enabled,
    botName: wire.bot_name,
    effectiveBotName: wire.effective_bot_name,
    captionLanguage: wire.caption_language,
    calendarAutojoinMode: wire.calendar_autojoin_mode,
    preferLocalWhenDesktopActive: wire.prefer_local_when_desktop_active,
    retainAudio: wire.retain_audio,
    maxDurationSeconds: wire.max_duration_seconds,
    maxActiveMeetings: wire.max_active_meetings ?? wire.max_concurrency ?? 1,
    revision: wire.revision,
  };
}

function toMeeting(
  wire: z.output<typeof meetingWireSchema>,
  fallbackGroupId: string
): PersonalMeetingItem {
  return {
    meetingId: wire.meeting_id,
    groupId: wire.group_id ?? fallbackGroupId,
    provider: wire.provider,
    status: normalizeWireStatus(wire.status),
    meetUrl: wire.meet_url,
    meetCode: wire.meet_code,
    title: wire.title,
    botName: wire.bot_name,
    conversationId: wire.conversation_id ?? wire.task_id,
    startedAt: wire.started_at ?? wire.joined_at ?? wire.start_at ?? wire.created_at,
    endedAt: wire.ended_at ?? wire.left_at,
    errorReason: wire.error_reason ?? wire.reason_message,
    ...(wire.reason_code ? { reasonCode: wire.reason_code } : {}),
  };
}

export function isActivePersonalMeetingStatus(status: string): boolean {
  return ACTIVE_STATUSES.has(status);
}

const empty = (): PersonalMeetingsValue => ({
  workspace: null,
  groupId: null,
  supported: false,
  settings: null,
  meetings: [],
  failedMeeting: null,
  settingsError: false,
  meetingsError: false,
});

export class PersonalMeetings {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces;
  readonly #live: Live;
  readonly #shown = new Map<string, PersonalMeetingsValue>();
  readonly #activeListeners = new Set<() => void>();
  readonly #seenActive = new Set<string>();
  readonly #dismissedFailed = new Set<string>();
  readonly #pollFailures = new Map<string, number>();
  #accountKey: string | null = null;
  #hadSuppressingBot = false;
  #joinRequestId = 0;
  #pollFiber: Fiber.Fiber<unknown, unknown> | undefined;

  constructor(ctx: Ctx, workspaces: Workspaces) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;

    kernel.source("personalMeetings", {
      start: (topic) => this.#live.run(topic, this.#load(topic)),
      stop: (topic) => {
        this.#live.stop(topic);
        const prefer = String(topic.prefer ?? "");
        this.#shown.delete(prefer);
        this.#pollFailures.delete(prefer);
        this.#syncActive();
      },
      compute: (topic): Value => {
        const value = this.#shown.get(String(topic.prefer ?? "")) ?? empty();
        return {
          ok:
            this.#joinRequestId > 0
              ? { ...value, joinRequestId: this.#joinRequestId }
              : value,
        };
      },
    });

    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#stopPoll();
      this.#shown.clear();
      this.#seenActive.clear();
      this.#dismissedFailed.clear();
      this.#pollFailures.clear();
      this.#syncActive();
      for (const topic of this.#topics()) {
        this.#live.stop(topic);
        kernel.store.invalidate(topic);
        this.#live.run(topic, this.#load(topic));
      }
    });

    kernel.calls({
      "personalMeetings.refresh": {
        run: (p) => {
          const { prefer } = parse(refreshInput, p);
          const matching = this.#topics().filter(
            (t) => prefer === undefined || String(t.prefer ?? "") === prefer
          );
          return Effect.forEach(matching, (t) => this.#load(t)).pipe(Effect.as(null));
        },
      },
      "personalMeetings.requestJoin": {
        run: () =>
          Effect.sync(() => {
            this.#joinRequestId += 1;
            for (const topic of this.#topics())
              this.#ctx.kernel.store.invalidate(topic);
            return null;
          }),
      },
      "personalMeetings.join": {
        doing: true,
        run: (p) => {
          const input = parse(joinInput, p);
          const { groupId } = input;
          return this.#send(
            "POST",
            `${basePath(groupId)}/join`,
            meetingWireSchema,
            wireBody(input)
          ).pipe(
            Effect.flatMap((wire) => {
              const meeting = toMeeting(wire, groupId);
              if (
                wire.status === "already_in_meeting" ||
                wire.status === "already_active"
              ) {
                const matching = this.#topics().filter(
                  (t) => this.#shown.get(String(t.prefer ?? ""))?.groupId === groupId
                );
                return Effect.forEach(matching, (t) => this.#refreshListOnly(t)).pipe(
                  Effect.map(() => {
                    const existing = this.#findShownMeeting(groupId, meeting.meetingId);
                    return existing ?? { ...meeting, status: "in_meeting" };
                  })
                );
              }
              this.#upsertMeeting(groupId, meeting);
              return Effect.succeed(meeting);
            })
          );
        },
      },
      "personalMeetings.leave": {
        doing: true,
        run: (p) => {
          const { groupId, meetingId } = parse(leaveInput, p);
          return this.#send(
            "POST",
            `${basePath(groupId)}/${encodeURIComponent(meetingId)}/leave`,
            leaveWireSchema,
            {}
          ).pipe(
            Effect.map((wire) => ({
              meetingId: wire.meeting_id,
              status: wire.status,
            })),
            Effect.tap((result) =>
              Effect.sync(() =>
                this.#markMeetingStatus(groupId, result.meetingId, result.status)
              )
            )
          );
        },
      },
      "personalMeetings.dismissFailed": {
        run: (p) => {
          const { meetingId } = parse(dismissFailedInput, p);
          return Effect.sync(() => {
            this.#dismissedFailed.add(meetingId);
            for (const [prefer, shown] of this.#shown) {
              if (shown.failedMeeting?.meetingId === meetingId) {
                this.#publish(prefer, shown);
              }
            }
            return null;
          });
        },
      },
      "personalMeetings.updateSettings": {
        doing: true,
        run: (p) => {
          const input = parse(settingsInput, p);
          const body = wireBody(input);
          if (Object.keys(body).length === 0)
            throw CoreError.invalid("at least one setting field is required");
          return this.#send(
            "PUT",
            `${basePath(input.groupId)}/settings`,
            settingsWireSchema,
            body
          ).pipe(
            Effect.map(toSettings),
            Effect.tap((settings) =>
              Effect.sync(() => this.#setSettings(input.groupId, settings))
            )
          );
        },
      },
    });
  }

  /** True while any personal workspace has an active cloud bot session. */
  hasActiveMeeting(): boolean {
    for (const value of this.#shown.values()) {
      if (
        value.supported &&
        value.meetings.some((item) => isActivePersonalMeetingStatus(item.status))
      )
        return true;
    }
    return false;
  }

  /**
   * True when an active cloud bot should suppress local desktop detection:
   * only when the user explicitly prefers the cloud bot over local recording
   * (`preferLocalWhenDesktopActive === false`) and the bot is joining, waiting
   * to be admitted, or already in the meeting.
   */
  suppressesLocalDetection(): boolean {
    for (const value of this.#shown.values()) {
      if (
        value.supported &&
        value.settings?.preferLocalWhenDesktopActive === false &&
        value.meetings.some((item) => SUPPRESSING_STATUSES.has(item.status))
      )
        return true;
    }
    return false;
  }

  onActiveChanged(listener: () => void): () => void {
    this.#activeListeners.add(listener);
    return () => {
      this.#activeListeners.delete(listener);
    };
  }

  #topics(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((t) => t.topic === "personalMeetings");
  }

  #send<S extends z.ZodType>(
    method: "POST" | "PUT",
    path: string,
    schema: S,
    body?: unknown
  ) {
    const ctx = this.#ctx;
    return ctx.session
      .account()
      .pipe(
        Effect.flatMap((account) =>
          ctx.api.request(account, method, path, schema, body)
        )
      );
  }

  #selectFailedMeeting(meetings: PersonalMeetingItem[]): PersonalMeetingItem | null {
    if (meetings.some((item) => isActivePersonalMeetingStatus(item.status))) {
      return null;
    }
    const now = this.#ctx.now();
    for (const item of meetings) {
      if (item.status !== "failed" || this.#dismissedFailed.has(item.meetingId)) {
        continue;
      }
      if (this.#seenActive.has(item.meetingId)) {
        return item;
      }
      const ts = item.endedAt ?? item.startedAt;
      if (ts) {
        const parsed = Date.parse(ts);
        if (
          !Number.isNaN(parsed) &&
          Math.abs(now - parsed) <= RECENT_FAILED_WINDOW_MS
        ) {
          return item;
        }
      }
    }
    return null;
  }

  #publish(prefer: string, next: PersonalMeetingsValue): void {
    for (const item of next.meetings) {
      if (isActivePersonalMeetingStatus(item.status)) {
        this.#seenActive.add(item.meetingId);
      }
    }
    const failedMeeting = next.supported
      ? this.#selectFailedMeeting(next.meetings)
      : null;
    this.#shown.set(prefer, { ...next, failedMeeting });
    for (const topic of this.#topics())
      if (String(topic.prefer ?? "") === prefer)
        this.#ctx.kernel.store.invalidate(topic);
    this.#syncActive();
  }

  #setSettings(groupId: string, settings: PersonalMeetingSettings): void {
    for (const [prefer, shown] of this.#shown) {
      if (shown.groupId === groupId) {
        this.#publish(prefer, { ...shown, settings, settingsError: false });
      }
    }
  }

  #upsertMeeting(groupId: string, meeting: PersonalMeetingItem): void {
    for (const [prefer, shown] of this.#shown) {
      if (shown.groupId === groupId) {
        const rest = shown.meetings.filter((m) => m.meetingId !== meeting.meetingId);
        this.#publish(prefer, {
          ...shown,
          meetings: [meeting, ...rest],
          meetingsError: false,
        });
      }
    }
  }

  #markMeetingStatus(groupId: string, meetingId: string, status: string): void {
    for (const [prefer, shown] of this.#shown) {
      if (shown.groupId === groupId) {
        const meetings = shown.meetings.map((m) =>
          m.meetingId === meetingId ? { ...m, status } : m
        );
        this.#publish(prefer, { ...shown, meetings, meetingsError: false });
      }
    }
  }

  #findShownMeeting(
    groupId: string,
    meetingId: string
  ): PersonalMeetingItem | undefined {
    for (const shown of this.#shown.values()) {
      if (shown.groupId === groupId) {
        const hit = shown.meetings.find((m) => m.meetingId === meetingId);
        if (hit) return hit;
      }
    }
    return undefined;
  }

  #syncActive(): void {
    const active = this.hasActiveMeeting();
    const suppressing = this.suppressesLocalDetection();
    if (suppressing !== this.#hadSuppressingBot) {
      this.#hadSuppressingBot = suppressing;
      for (const listener of this.#activeListeners) listener();
    }
    if (active && this.#topics().length > 0) this.#ensurePoll();
    else this.#stopPoll();
  }

  #ensurePoll(): void {
    if (this.#pollFiber) return;
    this.#pollFiber = this.#ctx.runner.fork(
      Effect.gen({ self: this }, function* () {
        while (this.hasActiveMeeting() && this.#topics().length > 0) {
          yield* Effect.sleep(Duration.millis(ACTIVE_POLL_MS));
          if (!this.hasActiveMeeting() || this.#topics().length === 0) break;
          yield* Effect.forEach(this.#topics(), (t) => this.#refreshListOnly(t));
        }
        this.#pollFiber = undefined;
      })
    ) as Fiber.Fiber<unknown, unknown>;
  }

  #stopPoll(): void {
    if (this.#pollFiber) {
      this.#ctx.runner.interrupt(this.#pollFiber);
      this.#pollFiber = undefined;
    }
  }

  #refreshListOnly(topic: Topic): Effect.Effect<void> {
    const prefer = String(topic.prefer ?? "");
    return Effect.gen({ self: this }, function* () {
      const shown = this.#shown.get(prefer);
      if (!shown?.supported || !shown.groupId) return;
      const account = yield* this.#ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      const list = yield* this.#ctx.api
        .request(
          account.value,
          "GET",
          `${basePath(shown.groupId)}?limit=20`,
          listWireSchema
        )
        .pipe(Effect.option);
      if (Option.isSome(list)) {
        this.#pollFailures.set(prefer, 0);
        const latest = this.#shown.get(prefer) ?? shown;
        this.#publish(prefer, {
          ...latest,
          meetings: list.value.meetings.map((m) => toMeeting(m, shown.groupId!)),
          meetingsError: false,
        });
      } else {
        const failures = (this.#pollFailures.get(prefer) ?? 0) + 1;
        this.#pollFailures.set(prefer, failures);
        const latest = this.#shown.get(prefer) ?? shown;
        if (failures >= POLL_FAILURE_THRESHOLD && !latest.meetingsError) {
          this.#publish(prefer, { ...latest, meetingsError: true });
        }
      }
    });
  }

  #load(topic: Topic): Effect.Effect<void> {
    const prefer = String(topic.prefer ?? "");
    return Effect.gen({ self: this }, function* () {
      const ctx = this.#ctx;
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      if (!this.#workspaces.list(account.value)?.some((w) => w.id === prefer))
        yield* this.#workspaces.refresh(Priority.shown).pipe(Effect.ignore);
      const workspace = this.#workspaces.resolveForAccount(
        account.value,
        prefer,
        prefer ? { strict: true } : undefined
      );
      const was = this.#shown.get(prefer) ?? empty();
      if (!workspace) {
        this.#publish(prefer, {
          ...was,
          supported: false,
          settingsError: true,
          meetingsError: true,
        });
        return;
      }
      if (!getWorkspaceCapabilities(workspace).has("personalMeetingBot")) {
        this.#publish(prefer, {
          workspace: workspace.id,
          groupId: workspace.group_id,
          supported: false,
          settings: null,
          meetings: [],
          settingsError: false,
          meetingsError: false,
        });
        return;
      }
      const groupId = workspace.group_id;
      const [settings, list] = yield* Effect.all(
        [
          ctx.api
            .request(
              account.value,
              "GET",
              `${basePath(groupId)}/settings`,
              settingsWireSchema
            )
            .pipe(Effect.option),
          ctx.api
            .request(
              account.value,
              "GET",
              `${basePath(groupId)}?limit=20`,
              listWireSchema
            )
            .pipe(Effect.option),
        ],
        { concurrency: "unbounded" }
      );
      const sameGroup = was.groupId === groupId;
      if (Option.isSome(list)) {
        this.#pollFailures.set(prefer, 0);
      }
      this.#publish(prefer, {
        workspace: workspace.id,
        groupId,
        supported: true,
        settings: Option.isSome(settings)
          ? toSettings(settings.value)
          : sameGroup
            ? was.settings
            : null,
        meetings: Option.isSome(list)
          ? list.value.meetings.map((m) => toMeeting(m, groupId))
          : sameGroup
            ? was.meetings
            : [],
        settingsError: Option.isNone(settings),
        meetingsError: Option.isNone(list),
      });
    });
  }
}
