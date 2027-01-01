// A workspace's provider warning: a subscription it depends on (its Router's, its Tasks', a Loop's) that the provider
// signed out, until the person signs in again (`GET …/provider-warning`), and whether they closed its notice for this
// sign-out (`POST …/provider-warning/dismiss`). The server decides which profile, if any; the UI words it.
//
// Bounds: no timer. A workspace is read once when its `providerWarning` topic starts (the app opens, another
// workspace or account is worked in), on `providerWarning.refresh` (the UI asks when its window is focused, at most
// once per `minIntervalMs`, and when a chat stops on a sign-in), and after this device reads the workspace's profiles
// again (a sign-in finished, a profile changed or was removed). One read runs at a time per workspace: one asked
// meanwhile makes it read once more when it ends.
import { CoreError, type Topic, type Value } from "@comma/core-kernel";
import { Effect, Option } from "effect";
import type { z } from "zod";
import { route } from "./api.ts";
import { providerWarningAnswerSchema } from "./comma/schemas.ts";
import type { ProviderWarning } from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";
import type { Models } from "./models.ts";

const warningPath = (workspace: string) =>
  route`/v1/comma/workspaces/${workspace}/provider-warning`;

type Wire = NonNullable<z.output<typeof providerWarningAnswerSchema>["warning"]>;

function shown(wire: Wire | null): ProviderWarning | null {
  return wire
    ? {
        profileId: wire.profile_id,
        provider: wire.provider,
        accountLabel: wire.account_label?.trim() || null,
        epoch: wire.epoch,
        dismissed: wire.dismissed,
      }
    : null;
}

const same = (a: ProviderWarning | null, b: ProviderWarning | null) =>
  a === b ||
  (a !== null &&
    b !== null &&
    a.profileId === b.profileId &&
    a.provider === b.provider &&
    a.accountLabel === b.accountLabel &&
    a.epoch === b.epoch &&
    a.dismissed === b.dismissed);

function textOf(raw: unknown, field: string): string {
  const value = (raw as Record<string, unknown> | null)?.[field];
  if (typeof value !== "string" || value === "" || value.length > 256)
    throw CoreError.invalid(`${field} is required`);
  return value;
}

/** One sign-out of one profile. */
const signOut = (warning: { profileId: string; epoch: string }) =>
  `${warning.epoch}:${warning.profileId}`;

export class ProviderWarnings {
  readonly #ctx: Ctx;
  readonly #live: Live;
  /** What each workspace was last answered (absent: not read yet, which shows as none). */
  readonly #warnings = new Map<string, ProviderWarning | null>();
  /** The read running for a workspace, and whether it reads once more when it ends. */
  readonly #reading = new Map<string, { again: boolean }>();
  /** How often a workspace's warning changed or a dismissal was answered: an answer asked for before the last is stale. */
  readonly #changes = new Map<string, number>();
  /** The sign-outs closed here whose dismissal is not answered yet: a read meanwhile may still say they are open. */
  readonly #closing = new Map<string, Set<string>>();
  readonly #readAt = new Map<string, number>();
  #accountKey: string | null = null;
  /** Counts account changes: nothing asked for before the last one is shown. */
  #accountTurn = 0;

  constructor(ctx: Ctx, models: Models) {
    this.#ctx = ctx;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;
    kernel.source("providerWarning", {
      start: (topic) => this.#live.run(topic, this.#read(String(topic.workspace))),
      stop: (topic) => this.#live.stop(topic),
      compute: (topic): Value => ({
        ok: this.#warnings.get(String(topic.workspace)) ?? null,
      }),
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      // Another account (or none): nothing read for the one before is shown.
      this.#accountKey = key;
      this.#accountTurn += 1;
      this.#warnings.clear();
      this.#reading.clear();
      this.#closing.clear();
      this.#readAt.clear();
      for (const topic of this.#topics()) {
        this.#live.stop(topic);
        kernel.store.invalidate(topic);
        this.#live.run(topic, this.#read(String(topic.workspace)));
      }
    });
    // A sign-in that finished, or a profile changed or removed: what the workspace depends on may serve again.
    models.onProfilesRead((workspace) => {
      const topic = this.#topics().find((t) => t.workspace === workspace);
      if (topic) this.#live.run(topic, this.#read(workspace));
    });
    kernel.calls({
      "providerWarning.refresh": {
        run: (p) => {
          const workspace = textOf(p, "workspace");
          const minIntervalMs = (p as { minIntervalMs?: unknown } | null)
            ?.minIntervalMs;
          if (
            minIntervalMs !== undefined &&
            (typeof minIntervalMs !== "number" ||
              !Number.isFinite(minIntervalMs) ||
              minIntervalMs < 0)
          )
            throw CoreError.invalid("minIntervalMs must be a non-negative number");
          return Effect.suspend(() => {
            const last = this.#readAt.get(workspace);
            if (
              typeof minIntervalMs === "number" &&
              last !== undefined &&
              ctx.now() - last < minIntervalMs
            )
              return Effect.succeed(null);
            return this.#read(workspace).pipe(Effect.as(null));
          });
        },
      },
      "providerWarning.dismiss": {
        run: (p) => {
          const workspace = textOf(p, "workspace");
          const asked = signOut({
            profileId: textOf(p, "profileId"),
            epoch: textOf(p, "epoch"),
          });
          return Effect.suspend(() => {
            const warning = this.#warnings.get(workspace);
            // Another sign-out shows by now (or none): what was closed is gone already.
            if (!warning || warning.dismissed || signOut(warning) !== asked)
              return Effect.succeed(null);
            return this.#dismiss(workspace, warning).pipe(Effect.as(null));
          });
        },
      },
    });
  }

  /** Closes a sign-out's notice at once, and tells the server. */
  #dismiss(
    workspace: string,
    warning: ProviderWarning
  ): Effect.Effect<void, CoreError> {
    const ctx = this.#ctx;
    const key = signOut(warning);
    const turn = this.#accountTurn;
    const closing = this.#closing.get(workspace) ?? new Set<string>();
    this.#closing.set(workspace, closing.add(key));
    this.#set(workspace, { ...warning, dismissed: true });
    const changes = this.#changes.get(workspace);
    // A read under way was begun before the server settled this, so it reads once more.
    const settled = () => {
      if (closing.delete(key)) this.#changed(workspace);
    };
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api.request(
          account,
          "POST",
          `${warningPath(workspace)}/dismiss`,
          providerWarningAnswerSchema,
          { profile_id: warning.profileId, epoch: warning.epoch }
        )
      ),
      Effect.flatMap((answer) => {
        const newest = this.#changes.get(workspace) === changes;
        settled();
        if (this.#accountTurn !== turn) return Effect.void;
        const next = shown(answer.warning);
        if (newest) this.#set(workspace, next);
        // Something read since shows: this answer does not undo it, and the server says what holds.
        else if (!same(this.#warnings.get(workspace) ?? null, next))
          return this.#read(workspace);
        return Effect.void;
      }),
      Effect.ensuring(Effect.sync(settled))
    );
  }

  #topics(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((topic) => topic.topic === "providerWarning");
  }

  #changed(workspace: string): void {
    this.#changes.set(workspace, (this.#changes.get(workspace) ?? 0) + 1);
  }

  #set(workspace: string, warning: ProviderWarning | null): void {
    this.#changed(workspace);
    const before = this.#warnings.get(workspace);
    this.#warnings.set(workspace, warning);
    if (before !== undefined && same(before, warning)) return;
    for (const topic of this.#topics())
      if (topic.workspace === workspace) this.#ctx.kernel.store.invalidate(topic);
  }

  /** Reads a workspace's warning; a failed read leaves what is shown. */
  #read(workspace: string): Effect.Effect<void> {
    return Effect.suspend(() => {
      const running = this.#reading.get(workspace);
      if (running) {
        running.again = true;
        return Effect.void;
      }
      const mine = { again: true };
      this.#reading.set(workspace, mine);
      return Effect.gen({ self: this }, function* () {
        while (mine.again) {
          mine.again = false;
          yield* this.#readOnce(workspace);
        }
      }).pipe(
        Effect.ensuring(
          Effect.sync(() => {
            if (this.#reading.get(workspace) === mine) this.#reading.delete(workspace);
          })
        )
      );
    });
  }

  #readOnce(workspace: string): Effect.Effect<void> {
    const ctx = this.#ctx;
    return Effect.gen({ self: this }, function* () {
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      const turn = this.#accountTurn;
      const changes = this.#changes.get(workspace) ?? 0;
      this.#readAt.set(workspace, ctx.now());
      const answer = yield* ctx.api
        .request(
          account.value,
          "GET",
          warningPath(workspace),
          providerWarningAnswerSchema
        )
        .pipe(Effect.option);
      // Failed, or the account changed meanwhile: what shows stays.
      if (Option.isNone(answer) || this.#accountTurn !== turn) return;
      // Closed meanwhile, or that was answered: this may say what held before it, so it is read again.
      if ((this.#changes.get(workspace) ?? 0) !== changes) {
        const running = this.#reading.get(workspace);
        if (running) running.again = true;
        return;
      }
      const warning = shown(answer.value.warning);
      const closing =
        warning !== null && this.#closing.get(workspace)?.has(signOut(warning));
      this.#set(workspace, closing ? { ...warning, dismissed: true } : warning);
    });
  }
}
