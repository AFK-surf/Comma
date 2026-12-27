// Upcoming and in-progress calendar meetings from bound calendar plugins
// (Google Calendar / Outlook). Reads the server's zero-provider-call projection
// (`GET /v1/comma/groups/:groupId/upcoming-meetings`).
//
// Bounds: 1 initial read per subscribed topic; at most 1 refresh timer per core
// at 3-minute intervals ONLY while at least one subscriber is mounted (0 polling
// when unsubscribed; guest workspaces publish empty without making requests).
import { lazySchema } from "@comma/chat-contract";
import { CoreError, Priority, type Topic, type Value } from "@comma/core-kernel";
import { Duration, Effect, type Fiber, Option } from "effect";
import { z } from "zod";
import { route } from "../api.ts";
import type {
  UpcomingMeetingItem,
  UpcomingMeetingPlatform,
  UpcomingMeetingsValue,
} from "../contract.ts";
import { type Ctx, Live } from "../ctx.ts";
import type { Workspaces } from "../workspaces.ts";

const REFRESH_INTERVAL_MS = 180_000;
const PLATFORMS = ["google_meet", "zoom", "teams", "lark"] as const;

const maybeString = () => z.string().nullable().optional().default(null);

const platformSchema = lazySchema(() =>
  z
    .string()
    .nullable()
    .optional()
    .transform((value): UpcomingMeetingPlatform | null =>
      value && (PLATFORMS as readonly string[]).includes(value)
        ? (value as UpcomingMeetingPlatform)
        : null
    )
);

const attendeeWireSchema = lazySchema(() =>
  z.object({
    name: z.string().optional(),
    email: z.string().optional(),
  })
);

const upcomingMeetingWireSchema = lazySchema(() =>
  z.object({
    id: z.string().min(1),
    title: z.string().default("Meeting"),
    start_at: z.string().min(1),
    end_at: z.string().min(1),
    attendee_count: z.number().int().nonnegative().default(0),
    attendees: z.array(attendeeWireSchema).optional().default([]),
    meeting_url: maybeString(),
    meeting_platform: platformSchema,
    meet_code: maybeString(),
    html_link: maybeString(),
    source_toolkit: z.string().default("googlecalendar"),
    organizer_self: z.boolean().default(false),
    bot_eligible: z.boolean().default(false),
  })
);

const upcomingMeetingsWireSchema = lazySchema(() =>
  z.object({
    calendar_connected: z.boolean().default(false),
    meetings: z.array(upcomingMeetingWireSchema).default([]),
  })
);

const optionalText = (max: number) =>
  z
    .string()
    .max(max)
    .trim()
    .optional()
    .transform((value) => value || undefined);

const refreshInput = lazySchema(() => z.object({ prefer: optionalText(512) }));
const dismissInput = lazySchema(() =>
  z.object({ occurrenceKey: z.string().max(512).trim().min(1) })
);

function parse<T>(schema: z.ZodType<T>, input: unknown): T {
  const result = schema.safeParse(input);
  if (!result.success) {
    throw new CoreError(
      "invalid_input",
      result.error.issues[0]?.message ?? "Invalid input."
    );
  }
  return result.data;
}

function toMeeting(
  wire: z.output<typeof upcomingMeetingWireSchema>
): UpcomingMeetingItem {
  return {
    id: wire.id,
    occurrenceKey: `${wire.id}:${wire.start_at}`,
    title: wire.title,
    startAt: wire.start_at,
    endAt: wire.end_at,
    attendeeCount: wire.attendee_count,
    attendees: wire.attendees.slice(0, 4).map((a) => ({
      ...(a.name ? { name: a.name } : {}),
      ...(a.email ? { email: a.email } : {}),
    })),
    meetingUrl: wire.meeting_url,
    meetingPlatform: wire.meeting_platform,
    meetCode: wire.meet_code,
    htmlLink: wire.html_link,
    sourceToolkit: wire.source_toolkit,
    organizerSelf: wire.organizer_self,
    botEligible: wire.bot_eligible,
  };
}

const empty = (): UpcomingMeetingsValue => ({
  workspace: null,
  groupId: null,
  calendarConnected: false,
  meetings: [],
  dismissedKeys: [],
  error: false,
});

export class UpcomingMeetings {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces;
  readonly #live: Live;
  readonly #shown = new Map<string, UpcomingMeetingsValue>();
  readonly #dismissed = new Set<string>();
  #accountKey: string | null = null;
  #pollFiber: Fiber.Fiber<unknown, unknown> | undefined;

  constructor(ctx: Ctx, workspaces: Workspaces) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;

    kernel.source("upcomingMeetings", {
      start: (topic) => {
        this.#live.run(topic, this.#load(topic));
        this.#ensurePoll();
      },
      stop: (topic) => {
        this.#live.stop(topic);
        this.#shown.delete(String(topic.prefer ?? ""));
        if (this.#topics().length === 0) this.#stopPoll();
      },
      compute: (topic): Value => {
        const value = this.#shown.get(String(topic.prefer ?? "")) ?? empty();
        return {
          ok: {
            ...value,
            dismissedKeys: [...this.#dismissed],
          },
        };
      },
    });

    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#stopPoll();
      this.#shown.clear();
      this.#dismissed.clear();
      for (const topic of this.#topics()) {
        this.#live.stop(topic);
        kernel.store.invalidate(topic);
        this.#live.run(topic, this.#load(topic));
      }
      if (this.#topics().length > 0) this.#ensurePoll();
    });

    kernel.calls({
      "upcomingMeetings.refresh": {
        run: (p) => {
          const { prefer } = parse(refreshInput, p);
          const matching = this.#topics().filter(
            (t) => prefer === undefined || String(t.prefer ?? "") === prefer
          );
          return Effect.forEach(matching, (t) => this.#load(t)).pipe(Effect.as(null));
        },
      },
      "upcomingMeetings.dismiss": {
        run: (p) => {
          const { occurrenceKey } = parse(dismissInput, p);
          return Effect.sync(() => {
            this.#dismissed.add(occurrenceKey);
            for (const topic of this.#topics()) {
              this.#ctx.kernel.store.invalidate(topic);
            }
            return null;
          });
        },
      },
    });
  }

  #topics(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((t) => t.topic === "upcomingMeetings");
  }

  #publish(prefer: string, value: UpcomingMeetingsValue): void {
    this.#shown.set(prefer, value);
    for (const topic of this.#topics()) {
      if (String(topic.prefer ?? "") === prefer) {
        this.#ctx.kernel.store.invalidate(topic);
      }
    }
  }

  #ensurePoll(): void {
    if (this.#pollFiber) return;
    this.#pollFiber = this.#ctx.runner.fork(
      Effect.gen({ self: this }, function* () {
        while (this.#topics().length > 0) {
          yield* Effect.sleep(Duration.millis(REFRESH_INTERVAL_MS));
          if (this.#topics().length === 0) break;
          yield* Effect.forEach(this.#topics(), (t) => this.#load(t));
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

  #load(topic: Topic): Effect.Effect<void> {
    const prefer = String(topic.prefer ?? "");
    return Effect.gen({ self: this }, function* () {
      const ctx = this.#ctx;
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      if (!this.#workspaces.list(account.value)?.some((w) => w.id === prefer)) {
        yield* this.#workspaces.refresh(Priority.shown).pipe(Effect.ignore);
      }
      const workspace = this.#workspaces.resolveForAccount(
        account.value,
        prefer,
        prefer ? { strict: true } : undefined
      );
      const was = this.#shown.get(prefer) ?? empty();
      if (!workspace || workspace.kind === "guest") {
        this.#publish(prefer, {
          workspace: workspace?.id ?? null,
          groupId: workspace?.group_id ?? null,
          calendarConnected: false,
          meetings: [],
          dismissedKeys: [...this.#dismissed],
          error: !workspace,
        });
        return;
      }
      const groupId = workspace.group_id;
      const response = yield* ctx.api
        .request(
          account.value,
          "GET",
          route`/v1/comma/groups/${groupId}/upcoming-meetings`,
          upcomingMeetingsWireSchema
        )
        .pipe(Effect.option);

      const sameGroup = was.groupId === groupId;
      if (Option.isSome(response)) {
        this.#publish(prefer, {
          workspace: workspace.id,
          groupId,
          calendarConnected: response.value.calendar_connected,
          meetings: response.value.meetings.map(toMeeting),
          dismissedKeys: [...this.#dismissed],
          error: false,
        });
      } else {
        this.#publish(prefer, {
          workspace: workspace.id,
          groupId,
          calendarConnected: sameGroup ? was.calendarConnected : false,
          meetings: sameGroup ? was.meetings : [],
          dismissedKeys: [...this.#dismissed],
          error: true,
        });
      }
    });
  }
}
