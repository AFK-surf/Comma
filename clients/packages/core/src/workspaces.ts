import { getWorkspaceCapabilities } from "./workspace-capabilities.ts";
// The account's workspaces (kept on the device, `doc` "workspaces") and its default workspace while it is provisioned
// (the `onboardingWorkspace` topic: every workspace-scoped call the onboarding makes answers `workspace_provisioning`
// until it is ready).
//
// Bound of the bootstrap: one loop per core while the topic is live, one `POST /v1/comma/me/bootstrap` in flight, one
// request per `retry_after_seconds` clamped to 1–10 s (10 s after a failure without an answer), nothing after `ready`
// or a terminal answer.
import {
  CoreError,
  Priority,
  topicKey,
  type Topic,
  type Value,
  type Watch,
} from "@comma/core-kernel";
import { Effect, Option, Result, Semaphore } from "effect";
import { z } from "zod";
import type { Account } from "./account.ts";
import { route } from "./api.ts";
import {
  pageSchema,
  type Workspace,
  workspaceBootstrapSchema,
  workspaceSchema,
} from "./comma/schemas.ts";
import {
  TOPICS,
  type OnboardingWorkspace,
  type ResolvedWorkspace,
  type WorkspaceSummary,
  type WorkspacesValue,
} from "./contract.ts";
import { API_LANE, type Ctx, Live } from "./ctx.ts";
import type { SessionLease } from "./host.ts";
import { signedOut } from "./session.ts";

export const WORKSPACES_DOC = "workspaces";
/** The account's meta key for the workspace the app works in (`workspace.select`). */
export const ACTIVE_WORKSPACE_META = "activeWorkspace";
/** Persisted kind ("standard" | "team") of `ACTIVE_WORKSPACE_META` for cold-start storage isolation before the list loads. */
export const ACTIVE_WORKSPACE_KIND_META = "activeWorkspaceKind";
/**
 * The account's meta key for the team workspace the app worked in when it left the list (`WorkspaceSummary`), kept
 * until another workspace is selected. While the selection still names it, nothing falls back to another workspace:
 * a message meant for the organization must not go to the person's own workspace.
 */
export const LOST_WORKSPACE_META = "lostWorkspace";
/**
 * The account's meta key for whether the server lets it create a Team Workspace (the Team Workspace feature flag,
 * `can_create_team_workspace` in the list's answer). A server that does not say lets it not.
 */
export const CAN_CREATE_TEAM_WORKSPACE_META = "canCreateTeamWorkspace";
/** Longest workspace id `workspace.select` keeps. */
const MAX_WORKSPACE_ID = 256;
/**
 * Longest a switch (`workspace.select`) waits for what the shown surfaces read of the new workspace before it switches
 * anyway: what is not ready by then loads after the switch, as it did before switches waited.
 */
export const SWITCH_PREPARE_MS = 1_500;
export const ONBOARDING_WORKSPACE: Topic = { topic: "onboardingWorkspace" };

const MAX_RETRY_S = 10;
/** Answers that a later bootstrap cannot change: the session is gone, or the account has no workspace it may use. */
const TERMINAL = new Set([401, 403, 404]);

const desktopFlagPatch = z.union([
  z.strictObject({ proactivity_enabled: z.boolean() }),
  z.strictObject({ point_to_ask_enabled: z.boolean() }),
  z.strictObject({ home_spaces_enabled: z.boolean() }),
]);

const desktopFlagsResponse = z.object({
  ok: z.literal(true),
  proactivity_enabled: z.boolean(),
  point_to_ask_enabled: z.boolean(),
  home_spaces_enabled: z.boolean().optional(),
});

const workspacesPageSchema = pageSchema(workspaceSchema).extend({
  can_create_team_workspace: z.boolean().optional().catch(undefined),
  proactivity_enabled: z.boolean().optional().catch(undefined),
  point_to_ask_enabled: z.boolean().optional().catch(undefined),
  home_spaces_enabled: z.boolean().optional().catch(undefined),
});

/** Whether a workspace can have plugins and the onboarding's calls: ready (or from before workspaces had a status). */
export function workspaceUsable(workspace: Pick<Workspace, "status">): boolean {
  return workspace.status === undefined || workspace.status === "ready";
}

export function toWorkspaceSummary(workspace: Workspace): WorkspaceSummary {
  return {
    id: workspace.id,
    groupId: workspace.group_id,
    name: workspace.name,
    ...(workspace.kind !== undefined ? { kind: workspace.kind } : {}),
    ...(workspace.org_id !== undefined ? { orgId: workspace.org_id } : {}),
    ...(workspace.org_name !== undefined ? { orgName: workspace.org_name } : {}),
    ...(workspace.org_slug != null ? { orgSlug: workspace.org_slug } : {}),
    ...(workspace.org_icon_url != null ? { orgIconUrl: workspace.org_icon_url } : {}),
    ...(workspace.org_icon_hash != null
      ? { orgIconHash: workspace.org_icon_hash }
      : {}),
    ...(workspace.org_role != null ? { orgRole: workspace.org_role } : {}),
    ...(workspace.org_status != null ? { orgStatus: workspace.org_status } : {}),
    ...(workspace.status !== undefined && workspace.status !== "ready"
      ? { status: workspace.status }
      : {}),
    ...(workspace.cft_connected !== undefined
      ? { cftConnected: workspace.cft_connected }
      : {}),
  };
}

/**
 * The topic as it reads `to` when it shows the workspace the app works in (`from`): its `workspace` or `prefer`
 * param, left empty (it follows that workspace) or naming `from` (a surface names the active workspace itself), names
 * `to`. Null for a topic of another workspace, of something within one, or without such a param.
 */
function switchedTopic(
  topic: Topic,
  from: string | undefined,
  to: string
): Topic | null {
  const params = TOPICS[topic.topic as keyof typeof TOPICS] as
    | Record<string, readonly [string, string]>
    | undefined;
  if (!params || topic.topic === "workspace") return null;
  // A topic that names more than its workspace (a conversation, a plugin, a Task) is of that thing, not the workspace.
  const own = Object.entries(params).filter(
    ([name]) => name !== "workspace" && name !== "prefer"
  );
  if (own.some(([, [, kept]]) => kept === "req")) return null;
  const names = (["workspace", "prefer"] as const).filter((name) => params[name]);
  // The param the topic names its workspace in, if any; else the first it may leave empty to follow the active one.
  const named = names.find((name) => String(topic[name] ?? "") !== "");
  if (named) return topic[named] === from ? { ...topic, [named]: to } : null;
  const follows = names.find((name) => params[name]![1] === "def");
  return follows ? { ...topic, [follows]: to } : null;
}

/**
 * Whether a topic has its answer: a value (or an error), not `status: "loading"`, and not one its source says still
 * waits (`Source.pending`).
 */
function settled(value: Value | undefined, pending: boolean): boolean {
  if (value === undefined || pending) return false;
  if (!("ok" in value)) return true;
  return (value.ok as { status?: unknown } | null)?.status !== "loading";
}

export class Workspaces {
  readonly #ctx: Ctx;
  readonly #live: Live;
  /** The last read of the list failed with this, while nothing was read before. */
  #listFailure: CoreError | null = null;
  #bootstrap: OnboardingWorkspace = { status: "preparing" };
  readonly #listeners = new Set<() => void>();
  #accountKey: string | null = null;
  #lease: SessionLease | null = null;
  #cachedList: Workspace[] | null = null;
  #cachedSummaries: WorkspaceSummary[] = [];
  /** When the last read of the list began (`ctx.now()`), null before the first. */
  #lastReadAt: number | null = null;
  // A list read started before the last successful write cannot roll back its flags.
  #desktopFlagsRevision = 0;
  #proactivityFor: Account | null = null;
  #pointToAskFor: Account | null = null;
  #homeSpacesFor: Account | null = null;
  /** A switch (`workspace.select`) under way: the workspace it goes to, and what reads that workspace meanwhile. */
  #switching: { workspace: string; watches: Watch[] } | null = null;

  constructor(ctx: Ctx) {
    this.#ctx = ctx;
    this.#live = new Live(ctx.runner);
    ctx.kernel.source("onboardingWorkspace", {
      start: () => this.#startBootstrap(),
      stop: (topic) => this.#live.stop(topic),
      compute: (): Value => ({ ok: this.onboarding() }),
    });
    // The workspace a surface works in: `prefer` when the account has it, else the one the app works in
    // (`workspace.select`), else its first. Read again when shown.
    ctx.kernel.source("workspace", {
      start: (topic) =>
        this.#live.run(topic, this.refresh(Priority.shown).pipe(Effect.ignore)),
      stop: (topic) => this.#live.stop(topic),
      compute: (topic): Value => ({ ok: this.#resolved(String(topic.prefer ?? "")) }),
    });
    ctx.kernel.source("workspaces", {
      start: (topic) =>
        this.#live.run(topic, this.refresh(Priority.shown).pipe(Effect.ignore)),
      stop: (topic) => this.#live.stop(topic),
      compute: (): Value => ({ ok: this.#workspacesValue() }),
    });
    // Both switches share a queue because every response replaces both values.
    const desktopWrites = Semaphore.makeUnsafe(1);
    ctx.kernel.calls({
      "workspace.updateDesktopFlags": {
        doing: true,
        run: (p) => {
          const patch = desktopFlagPatch.safeParse(p);
          if (!patch.success) throw CoreError.invalid("expected one desktop flag");
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              Effect.gen({ self: this }, function* () {
                if (ctx.session.current() !== account)
                  return yield* Effect.fail(signedOut());
                const flags = yield* ctx.api.request(
                  account,
                  "PUT",
                  "/v1/comma/me/desktop-flags",
                  desktopFlagsResponse,
                  patch.data
                );
                if (ctx.session.current() !== account)
                  return yield* Effect.fail(signedOut());
                this.#desktopFlagsRevision++;
                if (this.#setDesktopFlags(account, flags)) this.#changed();
                return null;
              }).pipe(desktopWrites.withPermits(1))
            )
          );
        },
      },
      // The workspace the app works in from now on, on every window of this device; kept with the account, so a
      // sign-out forgets it.
      "workspace.select": {
        run: (p) => {
          const workspace = (p as { workspace?: unknown } | null)?.workspace;
          if (
            typeof workspace !== "string" ||
            !workspace ||
            workspace.length > MAX_WORKSPACE_ID
          )
            throw CoreError.invalid("workspace is required");
          return ctx.session.account().pipe(
            Effect.flatMap((account) => {
              const list = this.list(account);
              if (list && !list.some((w) => w.id === workspace)) {
                return Effect.fail(
                  CoreError.invalid("workspace is not in active list")
                );
              }
              this.#switchTo(account, workspace);
              return Effect.succeed(null);
            })
          );
        },
      },
      // With `minIntervalMs` (a window coming to the front), nothing is read when the last read began that recently:
      // what another member changed (the org's name, icon or role) shows here without a push, one list read per
      // window focus at most every `minIntervalMs`.
      "workspace.refresh": {
        run: (p) => {
          const minIntervalMs = (p as { minIntervalMs?: unknown } | null)
            ?.minIntervalMs;
          if (
            minIntervalMs !== undefined &&
            (typeof minIntervalMs !== "number" ||
              !Number.isFinite(minIntervalMs) ||
              minIntervalMs < 0)
          )
            throw CoreError.invalid("minIntervalMs must be a non-negative number");
          if (
            minIntervalMs !== undefined &&
            this.#lastReadAt !== null &&
            ctx.now() - this.#lastReadAt < minIntervalMs
          )
            return Effect.succeed(null);
          return this.refresh(Priority.shown).pipe(Effect.as(null));
        },
      },
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key !== this.#accountKey) {
        // Another account (or none): nothing of the one before is shown or kept going.
        this.#accountKey = key;
        this.#pointToAskFor = null;
        this.#proactivityFor = null;
        this.#homeSpacesFor = null;
        this.#endSwitch();
        this.#listFailure = null;
        this.#bootstrap = { status: "preparing" };
        if (this.#live.live(ONBOARDING_WORKSPACE)) {
          this.#live.stop(ONBOARDING_WORKSPACE);
          this.#startBootstrap();
        }
      }
      const lease = ctx.session.lease();
      if (lease !== this.#lease) {
        this.#lease = lease;
        // One refresh on a new lease, including confirmation of a kept account. The list read started before
        // admission could not send a request. All live workspace views share the resulting account document.
        if (lease) this.#refreshIfShown();
      }
      this.#changed();
    });
  }

  /** Told after the list or the onboarding's workspace changed. */
  onChange(listener: () => void): void {
    this.#listeners.add(listener);
  }

  /**
   * A switch the person asked for, made in one step. Every shown topic of the workspace the app works in (one that
   * follows it, or names it) is first read for the new workspace, as the same topic with that workspace named: its
   * source loads what it keeps per workspace. Once each has an answer (or after `SWITCH_PREPARE_MS`), the
   * workspace the app works in changes, and every topic shows the new workspace in the same emission instead of one
   * surface after another with loading states between.
   *
   * Bound: one switch at a time (a later one replaces it), one watch per shown following topic while it waits.
   */
  #switchTo(account: Account, workspace: string): void {
    this.#endSwitch();
    if (
      account.meta<string>(ACTIVE_WORKSPACE_META) === workspace &&
      account.meta<WorkspaceSummary>(LOST_WORKSPACE_META) === null
    )
      return;
    // The workspace the app shows already (the first, never selected): only the selection is kept.
    const from = this.resolveForAccount(account, "")?.id;
    if (from === workspace) {
      this.select(account, workspace);
      return;
    }
    const store = this.#ctx.kernel.store;
    const pending = new Set<Watch>();
    const read = new Set<string>();
    // While the shown topics are gathered, one already answered does not make the switch before the rest are asked.
    let gathering = true;
    const switching = { workspace, watches: [] as Watch[] };
    const done = () => {
      if (this.#switching !== switching) return;
      this.#switching = null;
      if (!account.closed && this.#ctx.session.current() === account)
        this.select(account, workspace);
      // After the switch the topics that follow it keep what was read alive themselves.
      for (const watch of switching.watches) watch.drop();
    };
    const prepare = (topic: Topic) => {
      const key = topicKey(topic);
      if (read.has(key)) return;
      read.add(key);
      let answered = false;
      let watch: Watch | undefined;
      const check = () => {
        // Its source may answer as the watch starts it: that is checked once the watch is kept.
        if (answered || !watch || !settled(store.value(topic), store.pending(topic)))
          return;
        answered = true;
        pending.delete(watch);
        if (pending.size === 0 && !gathering) done();
      };
      watch = store.watch(topic, check);
      switching.watches.push(watch);
      pending.add(watch);
      check();
    };
    this.#switching = switching;
    for (const topic of store.liveTopics()) {
      const next = switchedTopic(topic, from, workspace);
      if (next && store.subscribed(topic)) prepare(next);
    }
    gathering = false;
    if (pending.size === 0) {
      done();
      return;
    }
    this.#ctx.runner.fork(
      Effect.sleep(SWITCH_PREPARE_MS).pipe(Effect.andThen(Effect.sync(done)))
    );
  }

  /** Drops a switch under way without making it (another switch, or a direct selection, replaces it). */
  #endSwitch(): void {
    const switching = this.#switching;
    this.#switching = null;
    for (const watch of switching?.watches ?? []) watch.drop();
  }

  /** Makes `workspace` the one the app works in for `account` (`workspace.select` checks it is in the list first). */
  select(account: Account, workspace: string): void {
    if (this.#switching?.workspace !== workspace) this.#endSwitch();
    const wasLost = account.meta<WorkspaceSummary>(LOST_WORKSPACE_META) !== null;
    const changed = account.meta<string>(ACTIVE_WORKSPACE_META) !== workspace;
    const selectedWs = this.list(account)?.find((w) => w.id === workspace);
    if (wasLost) account.setMeta(LOST_WORKSPACE_META, null);
    if (changed) account.setMeta(ACTIVE_WORKSPACE_META, workspace);
    if (selectedWs)
      account.setMeta(
        ACTIVE_WORKSPACE_KIND_META,
        selectedWs.kind === "team" ? "team" : "standard"
      );
    if (wasLost || changed) this.#changed();
  }

  /** The workspace a surface works in for `prefer` (none: the one the app works in), as the `workspace` topic says it. */
  resolve(prefer: string): ResolvedWorkspace {
    return this.#resolved(prefer);
  }

  /**
   * Resolves a workspace for `account`: `prefer` when present in the active list (returning null under `strict` if an
   * explicit `prefer` is absent so writes never fall back to another domain), else the selected active workspace, else
   * the first workspace in the list. Returns `undefined` when the workspace list has not been loaded yet.
   */
  resolveForAccount(
    account: Account,
    prefer = "",
    opts?: { strict?: boolean }
  ): Workspace | null | undefined {
    const list = this.list(account);
    if (!list) return undefined;
    return this.#pick(account, list, prefer, opts?.strict === true);
  }

  /**
   * The workspace the person has chosen for `account`, including a workspace switch still preloading
   * (`#switching`), or `undefined` when the workspace list has not loaded yet. Returns `null` when the
   * active workspace is lost and no switch away from it is in flight.
   */
  targetForAccount(account: Account): Workspace | null | undefined {
    const list = this.list(account);
    if (!list) return undefined;
    if (this.#switching && this.#ctx.session.current() === account) {
      const switching = list.find((w) => w.id === this.#switching!.workspace);
      if (switching) return switching;
    }
    return this.#pick(account, list, "", false);
  }

  /**
   * The team workspace the app worked in, gone from the account's list, while the selection still names it; null
   * otherwise. Every resolution without a matching `prefer` is then null instead of another workspace.
   */
  lost(account: Account): WorkspaceSummary | null {
    const list = this.list(account);
    return list ? this.#lostIn(account, list) : null;
  }

  /** Like `lost(account)`, but returns null once the person has initiated a switch to a valid workspace. */
  lostTarget(account: Account): WorkspaceSummary | null {
    if (this.#switching && this.#ctx.session.current() === account) {
      const list = this.list(account);
      if (list?.some((w) => w.id === this.#switching!.workspace)) return null;
    }
    return this.lost(account);
  }

  #lostIn(account: Account, list: readonly Workspace[]): WorkspaceSummary | null {
    const lost = account.meta<WorkspaceSummary>(LOST_WORKSPACE_META);
    if (!lost?.id || account.meta<string>(ACTIVE_WORKSPACE_META) !== lost.id)
      return null;
    return list.some((w) => w.id === lost.id) ? null : lost;
  }

  #pick(
    account: Account,
    list: readonly Workspace[],
    prefer: string,
    strict: boolean
  ): Workspace | null {
    if (prefer) {
      const matched = list.find((w) => w.id === prefer);
      if (matched) return matched;
      if (strict) return null;
    }
    const active = account.meta<string>(ACTIVE_WORKSPACE_META) ?? "";
    if (active) {
      const matchedActive = list.find((w) => w.id === active);
      if (matchedActive) return matchedActive;
      if (this.#lostIn(account, list)) return null;
    }
    return list[0] ?? null;
  }

  /**
   * Before a new list is kept: when the workspace the app works in is a team workspace the new list no longer has,
   * the selection keeps naming it and the account remembers it as lost (`LOST_WORKSPACE_META`).
   */
  #noteLost(
    account: Account,
    before: readonly Workspace[] | null,
    after: readonly Workspace[]
  ): void {
    if (!before) return;
    const current = this.#pick(account, before, "", false);
    if (
      !current ||
      getWorkspaceCapabilities(current).has("autoRecoverWorkspace") ||
      after.some((w) => w.id === current.id)
    )
      return;
    account.setMeta(ACTIVE_WORKSPACE_META, current.id);
    account.setMeta(LOST_WORKSPACE_META, toWorkspaceSummary(current));
  }

  #setDesktopFlags(
    account: Account,
    flags: {
      proactivity_enabled?: boolean | undefined;
      point_to_ask_enabled?: boolean | undefined;
      home_spaces_enabled?: boolean | undefined;
    }
  ): boolean {
    const proactivity = flags.proactivity_enabled === true ? account : null;
    const pointToAsk = flags.point_to_ask_enabled === true ? account : null;
    const homeSpaces = flags.home_spaces_enabled === true ? account : null;
    if (
      this.#proactivityFor === proactivity &&
      this.#pointToAskFor === pointToAsk &&
      this.#homeSpacesFor === homeSpaces
    )
      return false;
    this.#proactivityFor = proactivity;
    this.#pointToAskFor = pointToAsk;
    this.#homeSpacesFor = homeSpaces;
    return true;
  }

  #workspacesValue(): WorkspacesValue {
    const account = this.#ctx.session.current();
    const list = account ? this.list(account) : null;
    if (!list) {
      return {
        status: this.#listFailure ? "error" : "loading",
        activeWorkspaceId: null,
        workspaces: [],
      };
    }
    const resolved = this.resolveForAccount(account!, "");
    if (this.#cachedList !== list) {
      this.#cachedList = list;
      this.#cachedSummaries = list.map(toWorkspaceSummary);
    }
    const lost = resolved ? null : this.#lostIn(account!, list);
    return {
      status: "ready",
      activeWorkspaceId: resolved?.id ?? null,
      workspaces: this.#cachedSummaries,
      canCreateTeamWorkspace:
        account!.meta<boolean>(CAN_CREATE_TEAM_WORKSPACE_META) === true,
      pointToAskEnabled: true as const,
      ...(this.#proactivityFor === account
        ? { proactivityEnabled: true as const }
        : {}),
      ...(this.#homeSpacesFor === account ? { homeSpacesEnabled: true as const } : {}),
      ...(lost ? { lost } : {}),
    };
  }

  #resolved(prefer: string): ResolvedWorkspace {
    const account = this.#ctx.session.current();
    const active = account?.meta<string>(ACTIVE_WORKSPACE_META) ?? "";
    const selected = prefer ? {} : { selected: active !== "" };
    const list = account ? this.list(account) : null;
    if (!list)
      return {
        status: this.#listFailure ? "error" : "loading",
        workspace: null,
        ...selected,
      };
    const workspace = this.#pick(account!, list, prefer, false);
    const lost = workspace ? null : this.#lostIn(account!, list);
    return {
      status: "ready",
      workspace: workspace ? toWorkspaceSummary(workspace) : null,
      ...selected,
      ...(lost ? { lost } : {}),
    };
  }

  #changed(): void {
    const { store } = this.#ctx.kernel;
    store.invalidate(ONBOARDING_WORKSPACE);
    for (const topic of store.liveTopics())
      if (topic.topic === "workspace" || topic.topic === "workspaces")
        store.invalidate(topic);
    for (const listener of this.#listeners) listener();
  }

  #refreshIfShown(): void {
    const shown = this.#ctx.kernel.store
      .liveTopics()
      .find((topic) => topic.topic === "workspace" || topic.topic === "workspaces");
    if (shown)
      this.#live.run(shown, this.refresh(Priority.shown, true).pipe(Effect.ignore));
  }

  /** Re-reads the list when a live team stream says the org's projected profile changed. */
  orgChanged(): void {
    this.#refreshIfShown();
  }

  /** The workspaces as last read; null when they never were. */
  list(account: Account): Workspace[] | null {
    return account.doc<Workspace[]>(WORKSPACES_DOC)?.value ?? null;
  }

  /**
   * Resolves a workspace synchronously from SQLite cache when available; only awaits `refresh()` when the account's
   * workspace list has not been read yet, or when a specific non-empty `prefer` id is missing from the cached list.
   */
  resolveOrRefresh(
    account: Account,
    prefer = "",
    priority: number = Priority.shown,
    opts?: { strict?: boolean }
  ): Effect.Effect<Workspace | null> {
    const known = this.list(account);
    if (known && (!prefer || known.some((w) => w.id === prefer))) {
      return Effect.succeed(this.resolveForAccount(account, prefer, opts) ?? null);
    }
    return this.refresh(priority).pipe(
      Effect.ignore,
      Effect.map(() => this.resolveForAccount(account, prefer, opts) ?? null)
    );
  }

  listFailure(): CoreError | null {
    return this.#listFailure;
  }

  /**
   * Reads the list again, one read at a time: asked while one runs, it waits for that one, and with `again` (a new
   * lease, which the read under way may have gone out without) it reads once more after.
   */
  refresh(
    priority: number = Priority.shown,
    again = false
  ): Effect.Effect<void, CoreError> {
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.tap(() => Effect.sync(() => (this.#lastReadAt = ctx.now()))),
      Effect.map((account) => ({ account, revision: this.#desktopFlagsRevision })),
      Effect.flatMap(({ account, revision }) =>
        ctx.scheduler.ask(
          API_LANE,
          `${account.dbName}:${WORKSPACES_DOC}`,
          priority,
          ctx.api
            .request(account, "GET", "/v1/comma/workspaces", workspacesPageSchema)
            .pipe(
              Effect.tap((page) =>
                Effect.sync(() => {
                  this.#noteLost(account, this.list(account), page.data);
                  const canCreate = page.can_create_team_workspace === true;
                  const createChanged =
                    account.meta<boolean>(CAN_CREATE_TEAM_WORKSPACE_META) !== canCreate;
                  if (createChanged)
                    account.setMeta(CAN_CREATE_TEAM_WORKSPACE_META, canCreate);
                  const flagsChanged =
                    revision === this.#desktopFlagsRevision &&
                    ctx.session.current() === account &&
                    this.#setDesktopFlags(account, page);
                  if (
                    account.putDoc(WORKSPACES_DOC, page.data, ctx.now()) ||
                    createChanged ||
                    flagsChanged
                  ) {
                    this.#listFailure = null;
                    this.#changed();
                  }
                })
              ),
              Effect.tapError((error) =>
                Effect.sync(() => {
                  if (
                    revision === this.#desktopFlagsRevision &&
                    ctx.session.current() === account &&
                    this.#setDesktopFlags(account, {})
                  )
                    this.#changed();
                  if (account.closed || account.doc(WORKSPACES_DOC)) return;
                  this.#listFailure = error;
                  this.#changed();
                })
              ),
              Effect.asVoid
            ),
          again
        )
      )
    );
  }

  onboarding(): OnboardingWorkspace {
    return this.#bootstrap;
  }

  #setBootstrap(next: OnboardingWorkspace): void {
    this.#bootstrap = next;
    this.#changed();
  }

  #startBootstrap(): void {
    const ctx = this.#ctx;
    this.#live.run(
      ONBOARDING_WORKSPACE,
      Effect.gen({ self: this }, function* () {
        let restoreSaved = true;
        for (;;) {
          let delayS = MAX_RETRY_S;
          // With no one signed in it waits: a session that comes starts it again.
          const account = yield* ctx.session.account().pipe(Effect.option);
          if (Option.isNone(account)) return;
          // Read the saved workspace after the account database opens, including a cold offline launch.
          if (restoreSaved) {
            restoreSaved = false;
            const known = account.value.meta<string>("onboardingWorkspace");
            if (known && this.#bootstrap.status === "preparing")
              this.#setBootstrap({ status: "ready", workspaceId: known });
          }
          const answer = yield* Effect.result(
            ctx.api.request(
              account.value,
              "POST",
              route`/v1/comma/me/bootstrap`,
              workspaceBootstrapSchema,
              {}
            )
          );
          if (account.value.closed) return;
          if (Result.isSuccess(answer)) {
            const result = answer.success;
            if (result.status === "ready") {
              account.value.setMeta("onboardingWorkspace", result.workspace.id);
              this.#setBootstrap({ status: "ready", workspaceId: result.workspace.id });
              return;
            }
            this.#setBootstrap({ status: "preparing" });
            delayS = Math.min(Math.max(result.retry_after_seconds, 1), MAX_RETRY_S);
          } else {
            const error = answer.failure;
            if (error.status !== undefined && TERMINAL.has(error.status)) {
              this.#setBootstrap({ status: "unavailable" });
              return;
            }
            // No answer at all: say so, and keep trying until the network is back.
            if (error.status === undefined && this.#bootstrap.status !== "ready")
              this.#setBootstrap({ status: "preparing", unreachable: true });
          }
          yield* Effect.sleep(delayS * 1000);
        }
      })
    );
  }
}

export { CoreError };
