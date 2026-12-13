// Task-first onboarding cards (`onboardingTasks`) & desktop computer context reporting:
// fetches concrete candidate tasks for the workspace (derived from the member's computer clues when a desktop
// has reported them, otherwise a task-first starter set), and refreshes whenever plugins change or the desktop
// reports a fresh snapshot.
//
// Bounds: one read in flight per workspace+locale; at most 8 cached entries.
import { lazySchema } from "@comma/chat-contract";
import type { Topic, Value } from "@comma/core-kernel";
import { Effect, Option, Result } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import type {
  OnboardingComputerContextInput,
  OnboardingTasksValue,
} from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";

const MAX_KEPT = 8;

const requiredPluginSchema = lazySchema(() =>
  z.object({
    id: z.string(),
    name: z.string(),
    brand: z.string(),
    installed: z.boolean(),
  })
);

const taskCardSchema = lazySchema(() =>
  z.object({
    id: z.string(),
    title: z.string(),
    reason: z.string().nullable().optional(),
    prompt: z.string(),
    brand: z.string(),
    required_plugins: z.array(requiredPluginSchema),
  })
);

const onboardingTasksResponseSchema = lazySchema(() =>
  z.object({
    source: z.enum(["computer", "starter"]),
    device_name: z.string().nullable().optional(),
    observed_at: z.number().nullable().optional(),
    tasks: z.array(taskCardSchema),
  })
);

const reportResponseSchema = lazySchema(() =>
  z.object({
    ok: z.boolean(),
    observed_at: z.number(),
  })
);

const keyOf = (topic: Topic) =>
  `${String(topic.workspace)} ${String(topic.locale ?? "")}`;

export class OnboardingTasks {
  readonly #ctx: Ctx;
  readonly #live: Live;
  readonly #kept = new Map<string, OnboardingTasksValue>();
  #accountKey: string | null = null;

  constructor(ctx: Ctx) {
    this.#ctx = ctx;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;

    kernel.source("onboardingTasks", {
      start: (topic) => {
        this.#live.run(topic, this.#read(topic));
      },
      stop: (topic) => {
        this.#live.stop(topic);
        this.#evict();
      },
      compute: (topic): Value => ({
        ok: this.#kept.get(keyOf(topic)) ?? null,
      }),
      evictAfterMs: 0,
    });

    kernel.calls({
      "onboarding.reportComputerContext": {
        run: (params) => {
          const input = (params ?? {}) as Partial<OnboardingComputerContextInput>;
          const workspace = input.workspace;
          if (typeof workspace !== "string" || !workspace) {
            return Effect.succeed({ ok: false, observedAt: null });
          }
          return Effect.gen({ self: this }, function* () {
            const account = yield* ctx.session.account().pipe(Effect.option);
            if (Option.isNone(account)) return { ok: false, observedAt: null };
            const body = {
              device_name: input.deviceName ?? null,
              platform: input.platform ?? null,
              installed_apps: input.installedApps ?? [],
              active_repos: (input.activeRepos ?? []).map((r) => ({
                name: r.name,
                branch: r.branch ?? null,
                remote_host: r.remoteHost ?? null,
                updated_at: r.updatedAt ?? null,
              })),
              recent_docs: (input.recentDocs ?? []).map((d) => ({
                name: d.name,
                ext: d.ext ?? null,
                updated_at: d.updatedAt ?? null,
              })),
            };
            const res = yield* ctx.api
              .request(
                account.value,
                "PUT",
                route`/v1/comma/workspaces/${workspace}/onboarding/computer-context`,
                reportResponseSchema,
                body
              )
              .pipe(Effect.result);
            if (Result.isFailure(res)) return { ok: false, observedAt: null };
            this.#refreshWorkspace(workspace);
            return { ok: res.success.ok, observedAt: res.success.observed_at };
          });
        },
      },
    });

    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#kept.clear();
      for (const topic of this.#shown()) {
        this.#live.stop(topic);
        kernel.store.invalidate(topic);
        this.#live.run(topic, this.#read(topic));
      }
    });
  }

  #shown(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((t) => t.topic === "onboardingTasks");
  }

  #refreshWorkspace(workspace: string): void {
    const live = new Set(this.#shown().map(keyOf));
    for (const key of this.#kept.keys()) {
      if (key.startsWith(`${workspace} `) && !live.has(key)) {
        this.#kept.delete(key);
      }
    }
    for (const topic of this.#shown()) {
      if (String(topic.workspace) !== workspace) continue;
      this.#live.stop(topic);
      this.#live.run(topic, this.#read(topic));
    }
  }

  #read(topic: Topic): Effect.Effect<void> {
    const ctx = this.#ctx;
    const key = keyOf(topic);
    const workspace = String(topic.workspace);
    const locale = String(topic.locale ?? "");
    const query = locale ? `?${new URLSearchParams({ locale })}` : "";

    return Effect.gen({ self: this }, function* () {
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      const res = yield* ctx.api
        .request(
          account.value,
          "GET",
          `${route`/v1/comma/workspaces/${workspace}/onboarding/tasks`}${query}`,
          onboardingTasksResponseSchema
        )
        .pipe(Effect.result);
      if (Result.isSuccess(res)) {
        const payload = res.success;
        const value: OnboardingTasksValue = {
          source: payload.source,
          deviceName: payload.device_name ?? null,
          observedAt: payload.observed_at ?? null,
          tasks: payload.tasks.map((t) => ({
            id: t.id,
            title: t.title,
            reason: t.reason ?? null,
            prompt: t.prompt,
            brand: t.brand,
            requiredPlugins: t.required_plugins.map((p) => ({
              id: p.id,
              name: p.name,
              brand: p.brand,
              installed: p.installed,
            })),
          })),
        };
        this.#kept.delete(key);
        this.#kept.set(key, value);
        this.#evict();
        ctx.kernel.store.invalidate(topic);
      }
    });
  }

  #evict(): void {
    if (this.#kept.size <= MAX_KEPT) return;
    const live = new Set(this.#shown().map(keyOf));
    for (const key of this.#kept.keys()) {
      if (this.#kept.size <= MAX_KEPT) break;
      if (!live.has(key)) this.#kept.delete(key);
    }
  }
}
