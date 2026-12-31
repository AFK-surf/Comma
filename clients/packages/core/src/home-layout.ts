// Home Spaces & Home Widgets: reactive workspace layout (`homeLayout`) with local offline cache,
// SSE real-time sync across Electron/Web and Pion, and first-principles optimistic projection
// (`confirmed` server state + ordered `pending` mutations -> display state).
import { lazySchema } from "@comma/chat-contract";
import { CoreError, type Topic, type Value } from "@comma/core-kernel";
import type { CommaLocale } from "@comma/i18n";
import { Deferred, Effect, Fiber, Semaphore } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import type {
  HomeLayoutValue,
  HomeSpace,
  HomeSpaceTheme,
  HomeWidget,
  HomeWidgetKind,
  HomeWidgetPhase,
  HomeWidgetRecord,
  HomeWidgetSize,
} from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";
import { readEvents } from "./sse.ts";
import type { Workspaces } from "./workspaces.ts";

const homePath = (ws: string) => route`/v1/comma/workspaces/${ws}/home`;
const MAX_BACKOFF_MS = 15_000;
const RECORD_SAVE_THROTTLE_MS = 300;
const REFRESH_TIMEOUT_MS = 48_000;
const EMPTY_REFRESHING_IDS: readonly string[] = [];

const themePointSchema = z.object({
  x: z.number(),
  y: z.number(),
});

const homeSpaceThemeSchema = z.object({
  mode: z.enum(["auto", "light", "dark"]),
  points: z.array(themePointSchema),
  intensity: z.number(),
  grain: z.number(),
  preset: z.string().optional(),
});

const homeSpaceSchema = lazySchema(() =>
  z.object({
    id: z.string(),
    workspace_id: z.string(),
    name: z.string(),
    icon: z.string(),
    theme: homeSpaceThemeSchema,
    sort_order: z.number(),
    is_default: z.boolean(),
    revision: z.number(),
    created_at: z.number(),
    updated_at: z.number(),
  })
);

const homeWidgetRecordSchema = z.object({
  widget_id: z.string(),
  key: z.string(),
  value: z.unknown(),
  updated_at: z.number(),
  by: z.string(),
});

// Wire widget schema preserves `records === undefined` (field omitted on partial updates)
// distinct from `records: []` (explicitly cleared records).
const homeWidgetWireSchema = lazySchema(() =>
  z.object({
    id: z.string(),
    workspace_id: z.string(),
    space_id: z.string(),
    kind: z.enum(["builtin", "loop_ui", "schedule_ui", "custom_ui"]).catch("custom_ui"),
    size: z.preprocess(
      (v) => (v === "regular" ? "small" : v),
      z.enum(["small", "medium", "large"]).catch("small")
    ),
    sort_order: z.number(),
    col: z.number().optional().default(0),
    title: z.string(),
    icon: z.string().nullable().optional(),
    phase: z
      .enum(["working", "pinned", "done", "archived"])
      .optional()
      .default("pinned"),
    placement_owner: z.enum(["user", "agent"]).optional().default("user"),
    ui_ref: z.string().nullable().optional(),
    ui_payload: z.record(z.string(), z.unknown()).nullable().optional(),
    view_rev: z.number().optional().default(1),
    loop_id: z.string().nullable().optional(),
    schedule_id: z.string().nullable().optional(),
    source_loop_task_id: z.string().nullable().optional(),
    source_conversation_id: z.string().nullable().optional(),
    source_message_id: z.string().nullable().optional(),
    builtin_type: z.string().nullable().optional(),
    state_json: z.record(z.string(), z.unknown()).optional().default({}),
    records: z.array(homeWidgetRecordSchema).optional(),
    revision: z.number(),
    created_at: z.number(),
    updated_at: z.number(),
  })
);

type HomeWidgetWire = Omit<HomeWidget, "records"> & {
  records?: HomeWidgetRecord[] | undefined;
};

const normalizeWireWidget = (
  wire: HomeWidgetWire,
  fallbackRecords: HomeWidgetRecord[] = []
): HomeWidget => ({
  ...wire,
  records: wire.records !== undefined ? wire.records : fallbackRecords,
});

const layoutSnapshotSchema = lazySchema(() =>
  z.object({
    workspace_id: z.string(),
    revision: z.number(),
    spaces: z.array(homeSpaceSchema),
    widgets: z.array(homeWidgetWireSchema),
    dismissed_builtin_types: z.array(z.string()).optional().default([]),
    dismissed_loop_conversation_ids: z.array(z.string()).optional().default([]),
  })
);

const spaceResponseSchema = lazySchema(() => z.object({ space: homeSpaceSchema }));

const spacesResponseSchema = lazySchema(() =>
  z.object({ spaces: z.array(homeSpaceSchema) })
);

const deleteSpaceResponseSchema = lazySchema(() =>
  z.object({
    space_id: z.string(),
    moved_to_space_id: z.string(),
    moved_widget_ids: z.array(z.string()),
    revision: z.number(),
  })
);

const widgetResponseSchema = lazySchema(() =>
  z.object({ widget: homeWidgetWireSchema })
);

const widgetsResponseSchema = lazySchema(() =>
  z.object({ widgets: z.array(homeWidgetWireSchema) })
);

const widgetRecordsResponseSchema = lazySchema(() =>
  z.object({
    widget: homeWidgetWireSchema,
    records: z.array(homeWidgetRecordSchema),
  })
);

const deleteWidgetResponseSchema = lazySchema(() =>
  z.object({
    deleted: z.boolean(),
    widget_id: z.string(),
    revision: z.number().optional(),
  })
);

const refreshWidgetResponseSchema = lazySchema(() =>
  z.object({
    status: z.enum(["refreshed", "queued", "in_progress"]),
    mode: z.enum(["loop", "onboarding", "builtin", "background"]),
    deduped: z.boolean().optional().default(false),
    widget_id: z.string(),
    remaining_ms: z.number().int().positive().optional(),
    widget: homeWidgetWireSchema.optional(),
  })
);

const sseChangedEventSchema = lazySchema(() =>
  z
    .object({
      type: z.string(),
      workspace_id: z.string().optional(),
      space_id: z.string().optional(),
      widget_id: z.string().optional(),
      moved_to_space_id: z.string().optional(),
      moved_widget_ids: z.array(z.string()).optional(),
      revision: z.number().optional(),
      space: homeSpaceSchema.optional(),
      spaces: z.array(homeSpaceSchema).optional(),
      widget: homeWidgetWireSchema.optional(),
      widgets: z.array(homeWidgetWireSchema).optional(),
      records: z.array(homeWidgetRecordSchema).optional(),
    })
    .passthrough()
);

type CachedLayout = {
  locale: CommaLocale;
  workspaceId: string;
  revision: number;
  spaces: HomeSpace[];
  widgets: HomeWidget[];
  dismissedBuiltinTypes?: string[];
  dismissedLoopConversationIds?: string[];
};

type LayoutState = {
  spaces: HomeSpace[];
  widgets: HomeWidget[];
  dismissedBuiltinTypes: string[];
  dismissedLoopConversationIds: string[];
  activeSpaceId: string | null;
  revision: number;
};

type PendingMutation = {
  id: number;
  apply: (state: LayoutState) => LayoutState;
};

type Shown = {
  workspace: string;
  loaded: boolean;
  awaitingLocaleSnapshot: boolean;
  confirmed: LayoutState;
  pending: PendingMutation[];
  failure: "unavailable" | null;
};

type LocallyCommitted = {
  spaces: Map<string, HomeSpace>;
  widgets: Map<string, HomeWidget>;
};

type PendingRecordBatch = {
  entries: Record<string, unknown>;
  mutationIds: number[];
  deferred: Deferred.Deferred<HomeWidget, CoreError>;
};

const keyOf = (topic: Topic) => String(topic.workspace ?? "");
const widgetTombstoneKey = (id: string) => `widget:${id}`;
const spaceTombstoneKey = (id: string) => `space:${id}`;

const defaultSpaceId = (spaces: HomeSpace[]): string | null =>
  spaces.find((s) => s.is_default)?.id ?? spaces[0]?.id ?? null;

/** Select the adjacent Space in sort_order (next, else previous, else default) when the active Space is deleted. */
const neighborSpaceId = (
  spaces: readonly HomeSpace[],
  deletedSpaceId: string,
  remaining: HomeSpace[]
): string | null => {
  const index = spaces.findIndex((s) => s.id === deletedSpaceId);
  if (index >= 0) {
    return (
      remaining[index]?.id ?? remaining[index - 1]?.id ?? defaultSpaceId(remaining)
    );
  }
  return defaultSpaceId(remaining);
};

const sortSpaces = (spaces: HomeSpace[]): HomeSpace[] =>
  spaces.toSorted((a, b) => a.sort_order - b.sort_order || a.created_at - b.created_at);

const sortWidgets = (widgets: HomeWidget[]): HomeWidget[] =>
  widgets.toSorted(
    (a, b) =>
      a.sort_order - b.sort_order ||
      (a.col ?? 0) - (b.col ?? 0) ||
      a.created_at - b.created_at
  );

const loopConversationIdOf = (
  w: Pick<
    HomeWidget,
    | "kind"
    | "loop_id"
    | "schedule_id"
    | "source_loop_task_id"
    | "source_conversation_id"
  >
): string | null => {
  if (w.source_loop_task_id) return w.source_loop_task_id;
  return (w.kind === "loop_ui" ||
    w.kind === "schedule_ui" ||
    Boolean(w.loop_id) ||
    Boolean(w.schedule_id)) &&
    w.source_conversation_id
    ? w.source_conversation_id
    : null;
};

/** Without the widget. One of Home's own or a loop-bound widget is dismissed with it, or it would be placed again. */
const withoutWidget = (state: LayoutState, widgetId: string): LayoutState => {
  const removed = state.widgets.find((w) => w.id === widgetId);
  const type = removed?.builtin_type;
  const loopConvId = removed ? loopConversationIdOf(removed) : null;
  return {
    ...state,
    widgets: state.widgets.filter((w) => w.id !== widgetId),
    dismissedBuiltinTypes:
      type && !state.dismissedBuiltinTypes.includes(type)
        ? [...state.dismissedBuiltinTypes, type]
        : state.dismissedBuiltinTypes,
    dismissedLoopConversationIds:
      loopConvId && !state.dismissedLoopConversationIds.includes(loopConvId)
        ? [...state.dismissedLoopConversationIds, loopConvId]
        : state.dismissedLoopConversationIds,
  };
};

const isTombstoned = (
  deletedRevisions: ReadonlyMap<string, number> | undefined,
  tombstoneKey: string,
  revision: number
): boolean => {
  const deletedRev = deletedRevisions?.get(tombstoneKey);
  return deletedRev !== undefined && revision <= deletedRev;
};

const canAcceptSpace = (
  spaces: readonly HomeSpace[],
  incoming: Pick<HomeSpace, "id" | "revision">,
  deletedRevisions?: ReadonlyMap<string, number>,
  lastSnapshotRevision = 0
): boolean => {
  if (
    isTombstoned(deletedRevisions, spaceTombstoneKey(incoming.id), incoming.revision)
  ) {
    return false;
  }
  const existing = spaces.find((s) => s.id === incoming.id);
  if (existing) {
    return incoming.revision >= existing.revision;
  }
  if (lastSnapshotRevision > 0 && incoming.revision <= lastSnapshotRevision) {
    return false;
  }
  return true;
};

const mergeSpaceByRevision = (
  spaces: HomeSpace[],
  incoming: HomeSpace,
  deletedRevisions?: ReadonlyMap<string, number>,
  lastSnapshotRevision = 0
): HomeSpace[] => {
  if (!canAcceptSpace(spaces, incoming, deletedRevisions, lastSnapshotRevision)) {
    return spaces;
  }
  return sortSpaces([...spaces.filter((s) => s.id !== incoming.id), incoming]);
};

const mergeSpacesByRevision = (
  spaces: HomeSpace[],
  incomingList: HomeSpace[],
  deletedRevisions?: ReadonlyMap<string, number>,
  lastSnapshotRevision = 0
): HomeSpace[] => {
  const byId = new Map(
    incomingList
      .filter((s) => canAcceptSpace(spaces, s, deletedRevisions, lastSnapshotRevision))
      .map((s) => [s.id, s])
  );
  const updated = spaces.map((s) => {
    const fresh = byId.get(s.id);
    return fresh && fresh.revision >= s.revision ? fresh : s;
  });
  const existingIds = new Set(spaces.map((s) => s.id));
  for (const s of byId.values()) {
    if (!existingIds.has(s.id)) updated.push(s);
  }
  return sortSpaces(updated);
};

const canAcceptWidget = (
  widgets: readonly HomeWidget[],
  incoming: Pick<HomeWidgetWire, "id" | "revision">,
  deletedRevisions?: ReadonlyMap<string, number>,
  lastSnapshotRevision = 0
): boolean => {
  if (
    isTombstoned(deletedRevisions, widgetTombstoneKey(incoming.id), incoming.revision)
  ) {
    return false;
  }
  const existing = widgets.find((w) => w.id === incoming.id);
  if (existing) {
    return incoming.revision >= existing.revision;
  }
  if (lastSnapshotRevision > 0 && incoming.revision <= lastSnapshotRevision) {
    return false;
  }
  return true;
};

const mergeWidgetByRevision = (
  widgets: HomeWidget[],
  incoming: HomeWidgetWire,
  overrideRecords?: HomeWidgetRecord[],
  deletedRevisions?: ReadonlyMap<string, number>,
  lastSnapshotRevision = 0
): HomeWidget[] => {
  if (!canAcceptWidget(widgets, incoming, deletedRevisions, lastSnapshotRevision)) {
    return widgets;
  }
  const existing = widgets.find((w) => w.id === incoming.id);
  const records =
    overrideRecords !== undefined
      ? overrideRecords
      : incoming.records !== undefined
        ? incoming.records
        : (existing?.records ?? []);
  const merged: HomeWidget = {
    ...incoming,
    records,
  };
  return sortWidgets([...widgets.filter((w) => w.id !== merged.id), merged]);
};

const mergeWidgetsByRevision = (
  widgets: HomeWidget[],
  incomingList: HomeWidgetWire[],
  deletedRevisions?: ReadonlyMap<string, number>
): HomeWidget[] => {
  const byId = new Map(
    incomingList
      .filter(
        (w) => !isTombstoned(deletedRevisions, widgetTombstoneKey(w.id), w.revision)
      )
      .map((w) => [w.id, w])
  );
  return sortWidgets(
    widgets.map((w) => {
      const fresh = byId.get(w.id);
      if (!fresh || fresh.revision < w.revision) return w;
      return {
        ...fresh,
        records: fresh.records !== undefined ? fresh.records : w.records,
      };
    })
  );
};

const isAuthRevoked = (err: unknown): boolean => {
  const status =
    err && typeof err === "object" && "status" in err
      ? (err as { status?: unknown }).status
      : undefined;
  return status === 401 || status === 403 || status === 404;
};

const projectState = (shown: Shown): LayoutState => {
  let state = shown.confirmed;
  for (const mutation of shown.pending) {
    state = mutation.apply(state);
  }
  return state;
};

export class HomeLayout {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces;
  readonly #live: Live;
  readonly #shown = new Map<string, Shown>();
  // Single FIFO serial write queue per workspace.
  readonly #workspaceQueues = new Map<string, Semaphore.Semaphore>();
  // Deletion tombstones per workspace (`widget:<id>` / `space:<id>` -> revision).
  readonly #deletedRevisions = new Map<string, Map<string, number>>();
  // Highest full-snapshot revision applied per workspace; absent entities at <= this rev stay absent.
  readonly #lastSnapshotRevision = new Map<string, number>();
  // Dismissed builtin high-water marks per workspace (`builtin_type` -> revision).
  readonly #dismissedBuiltinRevisions = new Map<string, Map<string, number>>();
  readonly #dismissedLoopRevisions = new Map<string, Map<string, number>>();
  // Entities committed by local writes so an older in-flight SSE snapshot never drops them.
  readonly #locallyCommitted = new Map<string, LocallyCommitted>();
  readonly #refreshing = new Map<string, Set<string>>();
  readonly #refreshSnapshot = new Map<string, readonly string[]>();
  readonly #refreshTimers = new Map<string, Fiber.Fiber<void, never>>();
  // Coalesced tail record saves (`${ws}:${widgetId}` -> batch).
  readonly #pendingRecordSaves = new Map<string, PendingRecordBatch>();
  readonly #lastRecordFlushAt = new Map<string, number>();
  readonly #inFlightCreates = new Set<string>();
  #accountKey: string | null = null;
  #tempSeq = 0;
  #locale: CommaLocale;

  constructor(ctx: Ctx, workspaces: Workspaces, locale: () => CommaLocale) {
    this.#locale = locale();
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;

    kernel.source("homeLayout", {
      start: (topic) => {
        const shown = this.#initShown(String(topic.workspace ?? ""));
        this.#shown.set(keyOf(topic), shown);
        this.#live.run(topic, this.#keep(topic));
      },
      stop: (topic) => {
        this.#live.stop(topic);
        const stoppedKey = keyOf(topic);
        this.#shown.delete(stoppedKey);
        const ws = String(topic.workspace ?? "");
        if (ws && !this.#topicsForWorkspace(ws).some((t) => keyOf(t) !== stoppedKey)) {
          this.#clearAllRefresh(ws);
        }
      },
      compute: (topic): Value => ({ ok: this.#value(topic) }),
    });

    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#locale = locale();
      this.#workspaceQueues.clear();
      this.#deletedRevisions.clear();
      this.#lastSnapshotRevision.clear();
      this.#dismissedBuiltinRevisions.clear();
      this.#dismissedLoopRevisions.clear();
      this.#locallyCommitted.clear();
      this.#pendingRecordSaves.clear();
      this.#lastRecordFlushAt.clear();
      this.#inFlightCreates.clear();
      for (const timer of this.#refreshTimers.values()) {
        Effect.runFork(Fiber.interrupt(timer));
      }
      this.#refreshTimers.clear();
      this.#refreshing.clear();
      this.#refreshSnapshot.clear();
      for (const topic of this.#topics()) {
        this.#live.stop(topic);
        this.#shown.set(keyOf(topic), this.#initShown(String(topic.workspace ?? "")));
        kernel.store.invalidate(topic);
        this.#live.run(topic, this.#keep(topic));
      }
    });

    kernel.calls({
      "homeLayout.selectSpace": {
        run: (p) =>
          Effect.sync(() => {
            const { workspace, spaceId } = (p ?? {}) as {
              workspace?: unknown;
              spaceId?: unknown;
            };
            if (typeof workspace !== "string" || !workspace)
              throw CoreError.invalid("workspace is required");
            if (typeof spaceId !== "string" || !spaceId)
              throw CoreError.invalid("spaceId is required");
            const account = ctx.session.current();
            if (account) {
              account.putDoc(`homeLayout:activeSpace:${workspace}`, spaceId, ctx.now());
            }
            for (const topic of this.#topicsForWorkspace(workspace)) {
              const shown = this.#shown.get(keyOf(topic));
              if (!shown) continue;
              const projected = projectState(shown);
              if (projected.spaces.some((s) => s.id === spaceId)) {
                shown.confirmed = { ...shown.confirmed, activeSpaceId: spaceId };
                ctx.kernel.store.invalidate(topic);
              }
            }
            return null;
          }),
      },

      "homeLayout.createSpace": {
        run: (p) => {
          const raw = (p ?? {}) as {
            workspace?: unknown;
            id?: unknown;
            name?: unknown;
            icon?: unknown;
            theme?: HomeSpaceTheme;
          };
          const ws = this.#requireString(raw.workspace, "workspace");
          const name = this.#requireString(raw.name, "name").trim();
          if (!name) throw CoreError.invalid("name is required");
          const clientId =
            typeof raw.id === "string" && raw.id.trim() ? raw.id.trim() : undefined;
          const createDedupeKey = `createSpace:${ws}:${clientId ?? name}`;
          const tempId = clientId ?? `tmp_hsp_${ctx.now()}_${++this.#tempSeq}`;
          const now = ctx.now();
          const snapRevAtStart = this.#lastSnapshotRevision.get(ws) ?? 0;
          const optimistic: HomeSpace = {
            id: tempId,
            workspace_id: ws,
            name,
            icon:
              typeof raw.icon === "string" && raw.icon.trim()
                ? raw.icon.trim()
                : "home",
            theme: raw.theme ?? {
              mode: "auto",
              points: [],
              intensity: 0,
              grain: 0,
            },
            sort_order: this.#nextSpaceOrder(ws),
            is_default: false,
            revision: 1,
            created_at: now,
            updated_at: now,
          };

          return this.#runOptimistic(
            ws,
            (state) => ({
              ...state,
              spaces: sortSpaces([
                ...state.spaces.filter((s) => s.id !== tempId),
                optimistic,
              ]),
              activeSpaceId: optimistic.id,
            }),
            (account) =>
              ctx.api
                .request(
                  account,
                  "POST",
                  `${homePath(ws)}/spaces`,
                  spaceResponseSchema,
                  {
                    ...(clientId ? { id: clientId } : {}),
                    name,
                    ...(typeof raw.icon === "string" ? { icon: raw.icon } : {}),
                    ...(raw.theme ? { theme: raw.theme } : {}),
                  }
                )
                .pipe(Effect.map((r) => r.space)),
            (confirmed, created) => {
              const withoutTemp =
                tempId !== created.id
                  ? confirmed.spaces.filter((s) => s.id !== tempId)
                  : confirmed.spaces;
              const tombstones = this.#deletedRevisions.get(ws);
              const lastSnapRev = this.#lastSnapshotRevision.get(ws) ?? 0;
              const effectiveSnapRev = lastSnapRev > snapRevAtStart ? lastSnapRev : 0;
              if (!canAcceptSpace(withoutTemp, created, tombstones, effectiveSnapRev)) {
                const activeSpaceId =
                  confirmed.activeSpaceId === tempId
                    ? withoutTemp.some((s) => s.id === created.id)
                      ? created.id
                      : defaultSpaceId(withoutTemp)
                    : confirmed.activeSpaceId;
                return {
                  ...confirmed,
                  spaces: withoutTemp,
                  activeSpaceId,
                  revision: Math.max(confirmed.revision, created.revision),
                };
              }
              this.#clearTombstoneIfNewer(
                ws,
                spaceTombstoneKey(created.id),
                created.revision
              );
              this.#recordCommittedSpace(ws, created);
              return {
                ...confirmed,
                spaces: mergeSpaceByRevision(
                  withoutTemp,
                  created,
                  tombstones,
                  effectiveSnapRev
                ),
                activeSpaceId: created.id,
                revision: Math.max(confirmed.revision, created.revision),
              };
            },
            { dedupeCreateKey: createDedupeKey }
          );
        },
      },

      "homeLayout.updateSpace": {
        run: (p) => {
          const raw = (p ?? {}) as {
            workspace?: unknown;
            spaceId?: unknown;
            patch?: {
              name?: string;
              icon?: string;
              theme?: HomeSpaceTheme;
              sortOrder?: number;
            };
          };
          const ws = this.#requireString(raw.workspace, "workspace");
          const spaceId = this.#requireString(raw.spaceId, "spaceId");
          const patch = raw.patch ?? {};
          const body: Record<string, unknown> = {};
          if (patch.name !== undefined) body.name = patch.name;
          if (patch.icon !== undefined) body.icon = patch.icon;
          if (patch.theme !== undefined) body.theme = patch.theme;
          if (patch.sortOrder !== undefined) body.sort_order = patch.sortOrder;
          const now = ctx.now();

          return this.#runOptimistic(
            ws,
            (state) => ({
              ...state,
              spaces: sortSpaces(
                state.spaces.map((s) =>
                  s.id === spaceId
                    ? {
                        ...s,
                        ...(patch.name !== undefined ? { name: patch.name } : {}),
                        ...(patch.icon !== undefined ? { icon: patch.icon } : {}),
                        ...(patch.theme !== undefined ? { theme: patch.theme } : {}),
                        ...(patch.sortOrder !== undefined
                          ? { sort_order: patch.sortOrder }
                          : {}),
                        updated_at: now,
                      }
                    : s
                )
              ),
            }),
            (account) =>
              ctx.api
                .request(
                  account,
                  "PATCH",
                  `${homePath(ws)}/spaces/${encodeURIComponent(spaceId)}`,
                  spaceResponseSchema,
                  body
                )
                .pipe(Effect.map((r) => r.space)),
            (confirmed, updated) => {
              const spaces = mergeSpaceByRevision(
                confirmed.spaces,
                updated,
                this.#deletedRevisions.get(ws),
                this.#lastSnapshotRevision.get(ws) ?? 0
              );
              const merged = spaces.find(
                (s) => s.id === updated.id && s.revision === updated.revision
              );
              if (merged) this.#recordCommittedSpace(ws, merged);
              return {
                ...confirmed,
                spaces,
                revision: Math.max(confirmed.revision, updated.revision),
              };
            }
          );
        },
      },

      "homeLayout.deleteSpace": {
        run: (p) => {
          const raw = (p ?? {}) as { workspace?: unknown; spaceId?: unknown };
          const ws = this.#requireString(raw.workspace, "workspace");
          const spaceId = this.#requireString(raw.spaceId, "spaceId");

          const applyDelete = (state: LayoutState): LayoutState => {
            const nextSpaces = state.spaces.filter((s) => s.id !== spaceId);
            const defId = defaultSpaceId(nextSpaces);
            let nextWidgets = state.widgets;
            if (defId) {
              const maxOrder = state.widgets
                .filter((w) => w.space_id === defId)
                .reduce((m, w) => Math.max(m, w.sort_order), -1);
              let nextOrder = maxOrder + 1;
              nextWidgets = sortWidgets(
                state.widgets.map((w) =>
                  w.space_id === spaceId
                    ? { ...w, space_id: defId, sort_order: nextOrder++ }
                    : w
                )
              );
            }
            return {
              ...state,
              spaces: nextSpaces,
              widgets: nextWidgets,
              activeSpaceId:
                state.activeSpaceId === spaceId
                  ? neighborSpaceId(state.spaces, spaceId, nextSpaces)
                  : state.activeSpaceId,
            };
          };

          return this.#runOptimistic(
            ws,
            applyDelete,
            (account) =>
              ctx.api.request(
                account,
                "DELETE",
                `${homePath(ws)}/spaces/${encodeURIComponent(spaceId)}`,
                deleteSpaceResponseSchema
              ),
            (confirmed, res) =>
              this.#applySpaceDeleted(ws, confirmed, {
                spaceId,
                movedToSpaceId: res.moved_to_space_id,
                movedWidgetIds: res.moved_widget_ids,
                revision: res.revision,
              })
          ).pipe(Effect.as(null));
        },
      },

      "homeLayout.reorderSpaces": {
        run: (p) => {
          const raw = (p ?? {}) as { workspace?: unknown; spaceIds?: unknown };
          const ws = this.#requireString(raw.workspace, "workspace");
          if (
            !Array.isArray(raw.spaceIds) ||
            !raw.spaceIds.every((id) => typeof id === "string")
          )
            throw CoreError.invalid("spaceIds must be a string array");
          const spaceIds = raw.spaceIds as string[];
          const rank = new Map(spaceIds.map((id, idx) => [id, idx]));

          return this.#runOptimistic(
            ws,
            (state) => ({
              ...state,
              spaces: sortSpaces(
                state.spaces.map((s) =>
                  rank.has(s.id) ? { ...s, sort_order: rank.get(s.id)! } : s
                )
              ),
            }),
            (account) =>
              ctx.api
                .request(
                  account,
                  "POST",
                  `${homePath(ws)}/spaces/reorder`,
                  spacesResponseSchema,
                  { space_ids: spaceIds }
                )
                .pipe(Effect.map((r) => r.spaces)),
            (confirmed, spaces) => {
              let rev = confirmed.revision;
              for (const s of spaces) {
                rev = Math.max(rev, s.revision);
              }
              const mergedSpaces = mergeSpacesByRevision(
                confirmed.spaces,
                spaces,
                this.#deletedRevisions.get(ws),
                this.#lastSnapshotRevision.get(ws) ?? 0
              );
              for (const s of spaces) {
                const merged = mergedSpaces.find(
                  (item) => item.id === s.id && item.revision === s.revision
                );
                if (merged) this.#recordCommittedSpace(ws, merged);
              }
              return {
                ...confirmed,
                spaces: mergedSpaces,
                revision: rev,
              };
            }
          );
        },
      },

      "homeLayout.pinWidget": {
        run: (p) => {
          const raw = (p ?? {}) as {
            workspace?: unknown;
            id?: string;
            spaceId?: string;
            kind?: HomeWidgetKind;
            size?: HomeWidgetSize;
            sortOrder?: number;
            col?: number;
            title?: string;
            icon?: string;
            phase?: HomeWidgetPhase;
            uiRef?: string;
            uiPayload?: Record<string, unknown>;
            loopId?: string;
            scheduleId?: string;
            sourceConversationId?: string;
            sourceMessageId?: string;
            builtinType?: string;
            stateJson?: Record<string, unknown>;
          };
          const ws = this.#requireString(raw.workspace, "workspace");
          const kind = raw.kind ?? "custom_ui";
          const clientId =
            typeof raw.id === "string" && raw.id.trim() ? raw.id.trim() : undefined;
          const tempId = clientId ?? `tmp_hwg_${ctx.now()}_${++this.#tempSeq}`;
          const now = ctx.now();
          const snapRevAtStart = this.#lastSnapshotRevision.get(ws) ?? 0;

          const body: Record<string, unknown> = { kind };
          if (clientId) body.id = clientId;
          if (raw.spaceId) body.space_id = raw.spaceId;
          if (raw.size) body.size = raw.size;
          if (raw.sortOrder !== undefined) body.sort_order = raw.sortOrder;
          if (raw.col !== undefined) body.col = raw.col;
          if (raw.title !== undefined) body.title = raw.title;
          if (raw.icon !== undefined) body.icon = raw.icon;
          if (raw.phase !== undefined) body.phase = raw.phase;
          if (raw.uiRef !== undefined) body.ui_ref = raw.uiRef;
          if (raw.uiPayload !== undefined) body.ui_payload = raw.uiPayload;
          if (raw.loopId !== undefined) body.loop_id = raw.loopId;
          if (raw.scheduleId !== undefined) body.schedule_id = raw.scheduleId;
          if (raw.sourceConversationId !== undefined)
            body.source_conversation_id = raw.sourceConversationId;
          if (raw.sourceMessageId !== undefined)
            body.source_message_id = raw.sourceMessageId;
          if (raw.builtinType !== undefined) body.builtin_type = raw.builtinType;
          if (raw.stateJson !== undefined) body.state_json = raw.stateJson;

          return this.#runOptimistic(
            ws,
            (state) => {
              const targetSpace =
                raw.spaceId ?? state.activeSpaceId ?? defaultSpaceId(state.spaces);
              if (!targetSpace) return state;
              const targetOrder = raw.sortOrder ?? 0;
              const targetCol = raw.col ?? 0;
              const targetSize = raw.size ?? "small";
              const occupied = new Set<string>(
                targetSize === "medium" || targetSize === "large"
                  ? [`${targetOrder}:0`, `${targetOrder}:1`]
                  : [`${targetOrder}:${targetCol}`]
              );
              const existingInSpace = sortWidgets(
                state.widgets.filter(
                  (w) => w.space_id === targetSpace && w.id !== tempId
                )
              );
              const shiftedById = new Map<string, number>();
              for (const w of existingInSpace) {
                let order = w.sort_order;
                const cols =
                  w.size === "medium" || w.size === "large" ? [0, 1] : [w.col ?? 0];
                while (cols.some((c) => occupied.has(`${order}:${c}`))) {
                  order += 1;
                }
                for (const c of cols) occupied.add(`${order}:${c}`);
                if (order !== w.sort_order) shiftedById.set(w.id, order);
              }
              const optimistic: HomeWidget = {
                id: tempId,
                workspace_id: ws,
                space_id: targetSpace,
                kind,
                size: targetSize,
                sort_order: targetOrder,
                col: targetCol,
                title: raw.title ?? "Widget",
                icon: raw.icon ?? null,
                phase: raw.phase ?? "pinned",
                placement_owner: "user",
                ui_ref: raw.uiRef ?? null,
                ui_payload: raw.uiPayload ?? null,
                view_rev: 1,
                loop_id: raw.loopId ?? null,
                schedule_id: raw.scheduleId ?? null,
                source_conversation_id: raw.sourceConversationId ?? null,
                source_message_id: raw.sourceMessageId ?? null,
                builtin_type: raw.builtinType ?? null,
                state_json: raw.stateJson ?? {},
                records: [],
                revision: 1,
                created_at: now,
                updated_at: now,
              };
              return {
                ...state,
                widgets: sortWidgets([
                  ...state.widgets
                    .filter((w) => w.id !== tempId)
                    .map((w) => {
                      const next = shiftedById.get(w.id);
                      return next !== undefined ? { ...w, sort_order: next } : w;
                    }),
                  optimistic,
                ]),
                dismissedBuiltinTypes: raw.builtinType
                  ? state.dismissedBuiltinTypes.filter((t) => t !== raw.builtinType)
                  : state.dismissedBuiltinTypes,
                dismissedLoopConversationIds: raw.sourceConversationId
                  ? state.dismissedLoopConversationIds.filter(
                      (id) => id !== raw.sourceConversationId
                    )
                  : state.dismissedLoopConversationIds,
              };
            },
            (account) =>
              ctx.api
                .request(
                  account,
                  "POST",
                  `${homePath(ws)}/widgets`,
                  widgetResponseSchema,
                  body
                )
                .pipe(Effect.map((r) => normalizeWireWidget(r.widget))),
            (confirmed, created) => {
              const withoutTemp =
                tempId !== created.id
                  ? confirmed.widgets.filter((w) => w.id !== tempId)
                  : confirmed.widgets;
              const tombstones = this.#deletedRevisions.get(ws);
              const lastSnapRev = this.#lastSnapshotRevision.get(ws) ?? 0;
              const effectiveSnapRev = lastSnapRev > snapRevAtStart ? lastSnapRev : 0;
              if (
                !canAcceptWidget(withoutTemp, created, tombstones, effectiveSnapRev)
              ) {
                return {
                  ...confirmed,
                  widgets: withoutTemp,
                  revision: Math.max(confirmed.revision, created.revision),
                };
              }
              this.#clearTombstoneIfNewer(
                ws,
                widgetTombstoneKey(created.id),
                created.revision
              );
              this.#recordCommittedWidget(ws, created);
              const restoredBuiltin = created.builtin_type ?? raw.builtinType;
              if (restoredBuiltin) {
                this.#clearDismissedBuiltinIfNewer(
                  ws,
                  restoredBuiltin,
                  created.revision
                );
              }
              const restoredLoop =
                loopConversationIdOf(created) ?? raw.sourceConversationId;
              if (restoredLoop) {
                this.#clearDismissedLoopIfNewer(ws, restoredLoop, created.revision);
              }
              return {
                ...confirmed,
                widgets: mergeWidgetByRevision(
                  withoutTemp,
                  created,
                  created.records,
                  tombstones,
                  effectiveSnapRev
                ),
                dismissedBuiltinTypes: restoredBuiltin
                  ? confirmed.dismissedBuiltinTypes.filter((t) => t !== restoredBuiltin)
                  : confirmed.dismissedBuiltinTypes,
                dismissedLoopConversationIds: restoredLoop
                  ? confirmed.dismissedLoopConversationIds.filter(
                      (id) => id !== restoredLoop
                    )
                  : confirmed.dismissedLoopConversationIds,
                revision: Math.max(confirmed.revision, created.revision),
              };
            }
          );
        },
      },

      "homeLayout.updateWidget": {
        run: (p) => {
          const raw = (p ?? {}) as {
            workspace?: unknown;
            widgetId?: unknown;
            patch?: {
              title?: string;
              icon?: string | null;
              phase?: HomeWidgetPhase;
              size?: HomeWidgetSize;
              spaceId?: string;
              sortOrder?: number;
              col?: number;
              uiRef?: string;
              uiPayload?: Record<string, unknown>;
              stateJson?: Record<string, unknown>;
              baseViewRev?: number;
            };
          };
          const ws = this.#requireString(raw.workspace, "workspace");
          const widgetId = this.#requireString(raw.widgetId, "widgetId");
          const patch = raw.patch ?? {};
          const body: Record<string, unknown> = {};
          if (patch.title !== undefined) body.title = patch.title;
          if (patch.icon !== undefined) body.icon = patch.icon;
          if (patch.phase !== undefined) body.phase = patch.phase;
          if (patch.size !== undefined) body.size = patch.size;
          if (patch.spaceId !== undefined) body.space_id = patch.spaceId;
          if (patch.sortOrder !== undefined) body.sort_order = patch.sortOrder;
          if (patch.col !== undefined) body.col = patch.col;
          if (patch.uiRef !== undefined) body.ui_ref = patch.uiRef;
          if (patch.uiPayload !== undefined) body.ui_payload = patch.uiPayload;
          if (patch.stateJson !== undefined) body.state_json = patch.stateJson;
          if (patch.baseViewRev !== undefined) body.base_view_rev = patch.baseViewRev;
          const now = ctx.now();

          return this.#runOptimistic(
            ws,
            (state) => ({
              ...state,
              widgets: sortWidgets(
                state.widgets.map((w) =>
                  w.id === widgetId
                    ? {
                        ...w,
                        ...(patch.title !== undefined ? { title: patch.title } : {}),
                        ...(patch.icon !== undefined ? { icon: patch.icon } : {}),
                        ...(patch.phase !== undefined ? { phase: patch.phase } : {}),
                        ...(patch.size !== undefined ? { size: patch.size } : {}),
                        ...(patch.spaceId !== undefined
                          ? { space_id: patch.spaceId }
                          : {}),
                        ...(patch.sortOrder !== undefined
                          ? { sort_order: patch.sortOrder }
                          : {}),
                        ...(patch.col !== undefined ? { col: patch.col } : {}),
                        ...(patch.uiRef !== undefined ? { ui_ref: patch.uiRef } : {}),
                        ...(patch.uiPayload !== undefined
                          ? { ui_payload: patch.uiPayload }
                          : {}),
                        ...(patch.stateJson !== undefined
                          ? { state_json: patch.stateJson }
                          : {}),
                        updated_at: now,
                      }
                    : w
                )
              ),
            }),
            (account) =>
              ctx.api
                .request(
                  account,
                  "PATCH",
                  `${homePath(ws)}/widgets/${encodeURIComponent(widgetId)}`,
                  widgetResponseSchema,
                  body
                )
                .pipe(Effect.map((r) => r.widget)),
            (confirmed, updated) => {
              const widgets = mergeWidgetByRevision(
                confirmed.widgets,
                updated,
                undefined,
                this.#deletedRevisions.get(ws),
                this.#lastSnapshotRevision.get(ws) ?? 0
              );
              const merged = widgets.find((w) => w.id === updated.id);
              if (merged) this.#recordCommittedWidget(ws, merged);
              return {
                ...confirmed,
                widgets,
                revision: Math.max(confirmed.revision, updated.revision),
              };
            }
          ).pipe(
            Effect.map((wire) => {
              const existing = this.#findConfirmedWidget(ws, wire.id);
              return normalizeWireWidget(wire, existing?.records ?? []);
            })
          );
        },
      },

      "homeLayout.removeWidget": {
        run: (p) => {
          const raw = (p ?? {}) as { workspace?: unknown; widgetId?: unknown };
          const ws = this.#requireString(raw.workspace, "workspace");
          const widgetId = this.#requireString(raw.widgetId, "widgetId");

          return this.#runOptimistic(
            ws,
            (state) => withoutWidget(state, widgetId),
            (account) =>
              ctx.api.request(
                account,
                "DELETE",
                `${homePath(ws)}/widgets/${encodeURIComponent(widgetId)}`,
                deleteWidgetResponseSchema
              ),
            (confirmed, res) =>
              this.#applyWidgetDeleted(ws, confirmed, {
                widgetId,
                revision: res.revision,
              })
          ).pipe(Effect.as(null));
        },
      },

      "homeLayout.refreshWidget": {
        run: (p) => {
          const raw = (p ?? {}) as { workspace?: unknown; widgetId?: unknown };
          const ws = this.#requireString(raw.workspace, "workspace");
          const widgetId = this.#requireString(raw.widgetId, "widgetId");

          return ctx.session.account().pipe(
            Effect.flatMap((account) => {
              this.#markRefreshing(ws, widgetId);
              return ctx.api
                .request(
                  account,
                  "POST",
                  `${homePath(ws)}/widgets/${encodeURIComponent(widgetId)}/refresh`,
                  refreshWidgetResponseSchema,
                  { body: {} }
                )
                .pipe(
                  Effect.tapError(() =>
                    Effect.sync(() => {
                      this.#clearRefreshing(ws, widgetId);
                    })
                  ),
                  Effect.flatMap((res) => {
                    if (res.status === "refreshed" && res.widget) {
                      const wire = res.widget;
                      const existing = this.#topicsForWorkspace(ws)
                        .map((t) =>
                          this.#shown
                            .get(keyOf(t))
                            ?.confirmed.widgets.find((w) => w.id === wire.id)
                        )
                        .find((w) => w !== undefined);
                      const normalized = normalizeWireWidget(
                        wire,
                        existing?.records ?? []
                      );
                      this.#applyRefreshedWidget(account, ws, normalized);
                      this.#clearRefreshing(ws, widgetId);
                      return Effect.succeed({
                        status: res.status as "refreshed" | "queued" | "in_progress",
                        mode: res.mode,
                        deduped: res.deduped,
                        widget_id: res.widget_id,
                        widget: normalized,
                      });
                    }
                    const base = {
                      status: res.status as "refreshed" | "queued" | "in_progress",
                      mode: res.mode,
                      deduped: res.deduped,
                      widget_id: res.widget_id,
                    };
                    if (res.status === "refreshed") {
                      this.#clearRefreshing(ws, widgetId);
                      return Effect.succeed(base);
                    }
                    // If a fast SSE widget.updated already cleared #refreshing before
                    // HTTP 202 returned, do not arm an orphan timeout fiber.
                    if (!this.#refreshing.get(ws)?.has(widgetId)) {
                      return Effect.succeed(base);
                    }
                    const timeoutMs =
                      typeof res.remaining_ms === "number" && res.remaining_ms > 0
                        ? Math.min(res.remaining_ms, REFRESH_TIMEOUT_MS)
                        : REFRESH_TIMEOUT_MS;
                    return this.#scheduleRefreshTimeout(ws, widgetId, timeoutMs).pipe(
                      Effect.as(base)
                    );
                  })
                );
            })
          );
        },
      },

      "homeLayout.reorderWidgets": {
        run: (p) => {
          const raw = (p ?? {}) as {
            workspace?: unknown;
            items?: Array<{
              id: string;
              spaceId: string;
              sortOrder: number;
              col?: number;
              size?: HomeWidgetSize;
            }>;
          };
          const ws = this.#requireString(raw.workspace, "workspace");
          if (!Array.isArray(raw.items))
            throw CoreError.invalid("items must be an array");
          const items = raw.items;
          const byId = new Map(items.map((item) => [item.id, item]));

          return this.#runOptimistic(
            ws,
            (state) => ({
              ...state,
              widgets: sortWidgets(
                state.widgets.map((w) => {
                  const update = byId.get(w.id);
                  if (!update) return w;
                  return {
                    ...w,
                    space_id: update.spaceId,
                    sort_order: update.sortOrder,
                    ...(update.col !== undefined ? { col: update.col } : {}),
                    ...(update.size !== undefined ? { size: update.size } : {}),
                  };
                })
              ),
            }),
            (account) =>
              ctx.api
                .request(
                  account,
                  "POST",
                  `${homePath(ws)}/widgets/reorder`,
                  widgetsResponseSchema,
                  {
                    items: items.map((item) => ({
                      id: item.id,
                      space_id: item.spaceId,
                      sort_order: item.sortOrder,
                      ...(item.col !== undefined ? { col: item.col } : {}),
                      ...(item.size !== undefined ? { size: item.size } : {}),
                    })),
                  }
                )
                .pipe(Effect.map((r) => r.widgets)),
            (confirmed, updatedWidgets) => {
              let rev = confirmed.revision;
              for (const w of updatedWidgets) rev = Math.max(rev, w.revision);
              const widgets = mergeWidgetsByRevision(
                confirmed.widgets,
                updatedWidgets,
                this.#deletedRevisions.get(ws)
              );
              for (const w of updatedWidgets) {
                const merged = widgets.find((item) => item.id === w.id);
                if (merged) this.#recordCommittedWidget(ws, merged);
              }
              return {
                ...confirmed,
                widgets,
                revision: rev,
              };
            }
          ).pipe(
            Effect.map((wires) =>
              wires.map((w) =>
                normalizeWireWidget(
                  w,
                  this.#findConfirmedWidget(ws, w.id)?.records ?? []
                )
              )
            )
          );
        },
      },

      "homeLayout.saveWidgetState": {
        run: (p) => {
          const raw = (p ?? {}) as {
            workspace?: unknown;
            widgetId?: unknown;
            records?: Record<string, unknown>;
            stateJson?: Record<string, unknown>;
          };
          const ws = this.#requireString(raw.workspace, "workspace");
          const widgetId = this.#requireString(raw.widgetId, "widgetId");
          const entries = raw.records ?? raw.stateJson;
          if (!entries || typeof entries !== "object" || Array.isArray(entries)) {
            throw CoreError.invalid("records or stateJson object is required");
          }
          return this.#saveWidgetStateQueued(ws, widgetId, entries);
        },
      },
    });
  }

  #saveWidgetStateQueued(
    ws: string,
    widgetId: string,
    entries: Record<string, unknown>
  ): Effect.Effect<HomeWidget, CoreError> {
    const ctx = this.#ctx;
    const now = ctx.now();
    const mutationId = ++this.#tempSeq;
    const pendingEntry: PendingMutation = {
      id: mutationId,
      apply: (state) => ({
        ...state,
        widgets: state.widgets.map((w) => {
          if (w.id !== widgetId) return w;
          const recordMap = new Map<string, HomeWidgetRecord>(
            w.records.map((r) => [r.key, r])
          );
          for (const [k, v] of Object.entries(entries)) {
            if (v === null) {
              recordMap.delete(k);
            } else {
              recordMap.set(k, {
                widget_id: widgetId,
                key: k,
                value: v,
                updated_at: now,
                by: "user",
              });
            }
          }
          return {
            ...w,
            state_json: { ...w.state_json, ...entries },
            records: [...recordMap.values()],
            updated_at: now,
          };
        }),
      }),
    };

    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        Effect.gen({ self: this }, function* () {
          // Apply optimistic update immediately on every call.
          for (const topic of this.#topicsForWorkspace(ws)) {
            const shown = this.#shown.get(keyOf(topic));
            if (shown) {
              shown.pending.push(pendingEntry);
              ctx.kernel.store.invalidate(topic);
            }
          }

          const batchKey = `${ws}:${widgetId}`;
          const deferred = yield* Deferred.make<HomeWidget, CoreError>();
          const existingBatch = this.#pendingRecordSaves.get(batchKey);
          if (existingBatch) {
            // Tail-coalesce into the unstarted batch for this widget.
            existingBatch.entries = { ...existingBatch.entries, ...entries };
            existingBatch.mutationIds.push(mutationId);
            return yield* Deferred.await(existingBatch.deferred);
          }

          const batch: PendingRecordBatch = {
            entries: { ...entries },
            mutationIds: [mutationId],
            deferred,
          };
          this.#pendingRecordSaves.set(batchKey, batch);

          const clearBatchPending = () => {
            const ids = new Set(batch.mutationIds);
            for (const topic of this.#topicsForWorkspace(ws)) {
              const shown = this.#shown.get(keyOf(topic));
              if (shown) {
                shown.pending = shown.pending.filter((m) => !ids.has(m.id));
                ctx.kernel.store.invalidate(topic);
              }
            }
          };

          const lastFlush = this.#lastRecordFlushAt.get(batchKey);
          const waitMs =
            lastFlush !== undefined
              ? Math.max(0, RECORD_SAVE_THROTTLE_MS - (ctx.now() - lastFlush))
              : 0;
          if (waitMs > 0) {
            yield* Effect.sleep(waitMs);
          }

          const sem = this.#workspaceQueue(ws);
          return yield* sem.withPermits(1)(
            Effect.gen({ self: this }, function* () {
              // Detach batch before sending so subsequent writes start a fresh batch.
              if (this.#pendingRecordSaves.get(batchKey) === batch) {
                this.#pendingRecordSaves.delete(batchKey);
              }

              // If the widget was deleted (tombstoned) before this queued PUT runs,
              // drop the write without sending it so the deleted card never resurrects.
              if (this.#deletedRevisions.get(ws)?.has(widgetTombstoneKey(widgetId))) {
                clearBatchPending();
                const err = new CoreError("not_found", "widget deleted", 404);
                yield* Deferred.fail(batch.deferred, err);
                return yield* Effect.fail(err);
              }

              const result = yield* ctx.api
                .request(
                  account,
                  "PUT",
                  `${homePath(ws)}/widgets/${encodeURIComponent(widgetId)}/records`,
                  widgetRecordsResponseSchema,
                  { records: batch.entries }
                )
                .pipe(
                  Effect.map((r) => ({ ok: true as const, res: r })),
                  Effect.catch((err) => Effect.succeed({ ok: false as const, err }))
                );

              this.#lastRecordFlushAt.set(batchKey, ctx.now());

              if (!result.ok) {
                clearBatchPending();
                yield* Deferred.fail(batch.deferred, result.err);
                return yield* Effect.fail(result.err);
              }

              const { widget: wireWidget, records } = result.res;
              const mergedWidget = normalizeWireWidget(wireWidget, records);
              const ids = new Set(batch.mutationIds);
              for (const topic of this.#topicsForWorkspace(ws)) {
                const shown = this.#shown.get(keyOf(topic));
                if (!shown) continue;
                const widgets = mergeWidgetByRevision(
                  shown.confirmed.widgets,
                  wireWidget,
                  records,
                  this.#deletedRevisions.get(ws),
                  this.#lastSnapshotRevision.get(ws) ?? 0
                );
                const committed = widgets.find((w) => w.id === wireWidget.id);
                if (committed) this.#recordCommittedWidget(ws, committed);
                shown.confirmed = {
                  ...shown.confirmed,
                  widgets,
                  revision: Math.max(shown.confirmed.revision, wireWidget.revision),
                };
                shown.pending = shown.pending.filter((m) => !ids.has(m.id));
                this.#persistCache(account, ws, shown);
                ctx.kernel.store.invalidate(topic);
              }

              yield* Deferred.succeed(batch.deferred, mergedWidget);
              return mergedWidget;
            })
          );
        })
      )
    );
  }

  setLocale(locale: CommaLocale, force = false): void {
    if (!force && this.#locale === locale) return;
    this.#locale = locale;
    for (const topic of this.#topics()) {
      const shown = this.#shown.get(keyOf(topic));
      if (!shown) continue;
      this.#live.stop(topic);
      this.#ctx.session.current()?.deleteDoc(`homeLayout:${shown.workspace}`);
      // Keep pending writes and revision guards while replacing the localized projection.
      shown.awaitingLocaleSnapshot = true;
      shown.failure = null;
      this.#ctx.kernel.store.invalidate(topic);
      this.#live.run(topic, this.#keep(topic));
    }
  }

  #initShown(workspace: string): Shown {
    const confirmed: LayoutState = {
      spaces: [],
      widgets: [],
      dismissedBuiltinTypes: [],
      dismissedLoopConversationIds: [],
      activeSpaceId: null,
      revision: 0,
    };
    const shown: Shown = {
      workspace,
      loaded: false,
      awaitingLocaleSnapshot: false,
      confirmed,
      pending: [],
      failure: null,
    };
    const account = this.#ctx.session.current();
    if (account) {
      const ws = workspace || this.#workspaces.resolveForAccount(account, "")?.id || "";
      if (ws) {
        shown.workspace = ws;
        const cached = account.doc<CachedLayout>(`homeLayout:${ws}`)?.value;
        if (
          cached?.locale === this.#locale &&
          Array.isArray(cached.spaces) &&
          Array.isArray(cached.widgets)
        ) {
          shown.loaded = true;
          confirmed.spaces = sortSpaces(cached.spaces);
          confirmed.widgets = sortWidgets(cached.widgets);
          confirmed.dismissedBuiltinTypes = cached.dismissedBuiltinTypes ?? [];
          confirmed.dismissedLoopConversationIds =
            cached.dismissedLoopConversationIds ?? [];
          confirmed.revision = cached.revision ?? 0;
        }
        const savedActive = account.doc<string>(`homeLayout:activeSpace:${ws}`)?.value;
        confirmed.activeSpaceId =
          savedActive && confirmed.spaces.some((s) => s.id === savedActive)
            ? savedActive
            : defaultSpaceId(confirmed.spaces);
      }
    }
    return shown;
  }

  #keep(topic: Topic): Effect.Effect<void, never> {
    const ctx = this.#ctx;
    const key = keyOf(topic);
    const headers: [string, string][] = [["accept-language", this.#locale]];

    return Effect.gen({ self: this }, function* () {
      let backoff = 1_000;
      for (;;) {
        const account = ctx.session.current();
        const shown = this.#shown.get(key);
        if (!account || !shown) return;

        const ws =
          shown.workspace || this.#workspaces.resolveForAccount(account, "")?.id || "";
        if (!ws) {
          yield* Effect.sleep(1_000);
          continue;
        }
        shown.workspace = ws;

        let stopLoop = false;
        yield* Effect.scoped(
          Effect.gen({ self: this }, function* () {
            const body = yield* ctx.api.stream(
              account,
              `${homePath(ws)}/events`,
              undefined,
              headers
            );
            backoff = 1_000;
            yield* readEvents(body, (value, event) =>
              Effect.sync(() => {
                // Never drop SSE snapshot frames; `#applySnapshot` merges safely with
                // locally committed higher revisions, tombstones, and pending mutations.
                this.#handleSseFrame(topic, account, ws, value, event);
              })
            );
          })
        ).pipe(
          Effect.catch((streamErr) =>
            Effect.gen({ self: this }, function* () {
              if (isAuthRevoked(streamErr)) {
                this.#clearForRevokedAccess(topic, account, ws);
                stopLoop = true;
                return;
              }
              const fetched = yield* ctx.api
                .request(
                  account,
                  "GET",
                  `${homePath(ws)}/layout`,
                  layoutSnapshotSchema,
                  undefined,
                  undefined,
                  headers
                )
                .pipe(
                  Effect.map((value) => ({ ok: true as const, value })),
                  Effect.catch((fetchErr) =>
                    Effect.succeed({ ok: false as const, err: fetchErr })
                  )
                );
              if (fetched.ok) {
                this.#applySnapshot(topic, account, ws, fetched.value);
                shown.failure = null;
              } else if (isAuthRevoked(fetched.err)) {
                this.#clearForRevokedAccess(topic, account, ws);
                stopLoop = true;
              } else if (!shown.loaded) {
                shown.failure = "unavailable";
                ctx.kernel.store.invalidate(topic);
              }
            })
          )
        );

        if (stopLoop) return;
        yield* Effect.sleep(backoff);
        backoff = Math.min(backoff * 2, MAX_BACKOFF_MS);
      }
    });
  }

  #handleSseFrame(
    topic: Topic,
    account: ReturnType<Ctx["session"]["current"]> & object,
    ws: string,
    value: unknown,
    event: string | undefined
  ): void {
    const shown = this.#shown.get(keyOf(topic));
    if (!shown) return;

    if (event === "snapshot") {
      const parsed = layoutSnapshotSchema.safeParse(value);
      if (parsed.success) {
        this.#applySnapshot(topic, account, ws, parsed.data);
      }
      return;
    }

    const parsed = sseChangedEventSchema.safeParse(value);
    if (!parsed.success) return;
    const ev = parsed.data;
    const rev = ev.revision ?? 0;
    const tombstones = this.#deletedRevisions.get(ws);
    const lastSnapRev = this.#lastSnapshotRevision.get(ws) ?? 0;
    let next = shown.confirmed;

    if (ev.type === "space.created" || ev.type === "space.updated") {
      if (ev.space) {
        if (ev.type === "space.created") {
          this.#clearTombstoneIfNewer(
            ws,
            spaceTombstoneKey(ev.space.id),
            ev.space.revision
          );
        }
        next = {
          ...next,
          spaces: mergeSpaceByRevision(next.spaces, ev.space, tombstones, lastSnapRev),
        };
      }
    } else if (ev.type === "space.deleted" && ev.space_id) {
      next = this.#applySpaceDeleted(ws, next, {
        spaceId: ev.space_id,
        movedToSpaceId: ev.moved_to_space_id,
        movedWidgetIds: ev.moved_widget_ids,
        revision: ev.revision,
      });
    } else if (ev.type === "spaces.reordered" && ev.spaces) {
      next = {
        ...next,
        spaces: mergeSpacesByRevision(next.spaces, ev.spaces, tombstones, lastSnapRev),
      };
    } else if (
      ev.type === "widget.created" ||
      ev.type === "widget.updated" ||
      ev.type === "widget.state_updated" ||
      ev.type === "widget.ui_refreshed"
    ) {
      const updatedId = ev.widget?.id ?? ev.widget_id;
      if (updatedId && ev.type !== "widget.created") {
        this.#clearRefreshing(ws, updatedId);
      }
      if (ev.widget) {
        if (ev.type === "widget.created") {
          this.#clearTombstoneIfNewer(
            ws,
            widgetTombstoneKey(ev.widget.id),
            ev.widget.revision
          );
        }
        if (canAcceptWidget(next.widgets, ev.widget, tombstones, lastSnapRev)) {
          const restoredBuiltin =
            ev.type === "widget.created" ? ev.widget.builtin_type : null;
          if (restoredBuiltin) {
            this.#clearDismissedBuiltinIfNewer(ws, restoredBuiltin, ev.widget.revision);
          }
          const evLoop =
            ev.type === "widget.created" ? loopConversationIdOf(ev.widget) : null;
          if (evLoop) {
            this.#clearDismissedLoopIfNewer(ws, evLoop, ev.widget.revision);
          }
          next = {
            ...next,
            widgets: mergeWidgetByRevision(
              next.widgets,
              ev.widget,
              ev.records,
              tombstones,
              lastSnapRev
            ),
            ...(restoredBuiltin
              ? {
                  dismissedBuiltinTypes: next.dismissedBuiltinTypes.filter(
                    (t) => t !== restoredBuiltin
                  ),
                }
              : {}),
            ...(evLoop
              ? {
                  dismissedLoopConversationIds:
                    next.dismissedLoopConversationIds.filter((id) => id !== evLoop),
                }
              : {}),
          };
        }
      }
    } else if (ev.type === "widget.refresh_settled" && ev.widget_id) {
      this.#clearRefreshing(ws, ev.widget_id);
      return;
    } else if (ev.type === "widget.deleted" && ev.widget_id) {
      this.#clearRefreshing(ws, ev.widget_id);
      next = this.#applyWidgetDeleted(ws, next, {
        widgetId: ev.widget_id,
        revision: ev.revision,
      });
    } else if (ev.type === "widgets.reordered" && ev.widgets) {
      next = {
        ...next,
        widgets: mergeWidgetsByRevision(next.widgets, ev.widgets, tombstones),
      };
    }

    shown.confirmed = { ...next, revision: Math.max(next.revision, rev) };
    shown.loaded = true;
    shown.failure = null;
    this.#persistCache(account, ws, shown);
    this.#ctx.kernel.store.invalidate(topic);
  }

  #applySnapshot(
    topic: Topic,
    account: ReturnType<Ctx["session"]["current"]> & object,
    ws: string,
    snapshot: {
      workspace_id: string;
      revision: number;
      spaces: HomeSpace[];
      widgets: HomeWidgetWire[];
      dismissed_builtin_types?: string[];
      dismissed_loop_conversation_ids?: string[];
    }
  ): void {
    const shown = this.#shown.get(keyOf(topic));
    if (!shown) return;

    // Watermark gate: drop regressive snapshots whose top-level numeric revision trails confirmed.
    if (
      shown.loaded &&
      !shown.awaitingLocaleSnapshot &&
      typeof snapshot.revision === "number" &&
      snapshot.revision < shown.confirmed.revision
    ) {
      return;
    }

    const tombstones = this.#deletedRevisions.get(ws);
    this.#lastSnapshotRevision.set(
      ws,
      Math.max(this.#lastSnapshotRevision.get(ws) ?? 0, snapshot.revision)
    );
    // Filter out entities that were deleted locally at a revision >= snapshot.revision.
    let spaces = sortSpaces(
      snapshot.spaces.filter(
        (s) =>
          !isTombstoned(
            tombstones,
            spaceTombstoneKey(s.id),
            Math.max(s.revision, snapshot.revision)
          )
      )
    );
    let widgets = sortWidgets(
      snapshot.widgets
        .filter(
          (w) =>
            !isTombstoned(
              tombstones,
              widgetTombstoneKey(w.id),
              Math.max(w.revision, snapshot.revision)
            )
        )
        .map((w) => normalizeWireWidget(w))
    );

    const committed = this.#locallyCommitted.get(ws);
    // At equal entity revisions, prefer the new reader's localized title and button request.
    const incomingRevisions = new Map(
      widgets.map((widget) => [widget.id, widget.revision])
    );
    const newerWidget = (widget: HomeWidget) =>
      widget.revision > snapshot.revision &&
      widget.revision > (incomingRevisions.get(widget.id) ?? -1);
    // A concurrent write can advance the watermark before the new reader's first frame.
    let maxRevision = Math.max(snapshot.revision, shown.confirmed.revision);
    if (shown.awaitingLocaleSnapshot && snapshot.revision < shown.confirmed.revision) {
      for (const space of shown.confirmed.spaces) {
        if (space.revision > snapshot.revision)
          spaces = mergeSpaceByRevision(spaces, space, tombstones);
      }
      for (const widget of shown.confirmed.widgets) {
        if (newerWidget(widget))
          widgets = mergeWidgetByRevision(widgets, widget, widget.records, tombstones);
      }
    }
    shown.awaitingLocaleSnapshot = false;
    if (committed) {
      for (const [id, space] of committed.spaces) {
        if (space.revision > snapshot.revision) {
          spaces = mergeSpaceByRevision(spaces, space, tombstones);
          maxRevision = Math.max(maxRevision, space.revision);
        } else {
          committed.spaces.delete(id);
        }
      }
      for (const [id, widget] of committed.widgets) {
        if (newerWidget(widget)) {
          widgets = mergeWidgetByRevision(widgets, widget, widget.records, tombstones);
          maxRevision = Math.max(maxRevision, widget.revision);
        } else {
          committed.widgets.delete(id);
        }
      }
    }

    // Prune tombstones superseded by a strictly newer snapshot.
    if (tombstones) {
      for (const [tKey, delRev] of tombstones) {
        if (delRev < snapshot.revision) {
          tombstones.delete(tKey);
        }
      }
    }

    let activeSpaceId = shown.confirmed.activeSpaceId;
    if (!activeSpaceId || !spaces.some((s) => s.id === activeSpaceId)) {
      const savedActive = account.doc<string>(`homeLayout:activeSpace:${ws}`)?.value;
      activeSpaceId =
        savedActive && spaces.some((s) => s.id === savedActive)
          ? savedActive
          : defaultSpaceId(spaces);
    }

    const dismissedSet = new Set(snapshot.dismissed_builtin_types ?? []);
    const dismissedBuiltins = this.#dismissedBuiltinRevisions.get(ws);
    if (dismissedBuiltins) {
      for (const [builtinType, dismissedRev] of dismissedBuiltins) {
        if (dismissedRev >= snapshot.revision) {
          dismissedSet.add(builtinType);
        } else {
          dismissedBuiltins.delete(builtinType);
        }
      }
    }

    const dismissedLoopSet = new Set(snapshot.dismissed_loop_conversation_ids ?? []);
    const dismissedLoops = this.#dismissedLoopRevisions.get(ws);
    if (dismissedLoops) {
      for (const [loopConvId, dismissedRev] of dismissedLoops) {
        if (dismissedRev >= snapshot.revision) {
          dismissedLoopSet.add(loopConvId);
        } else {
          dismissedLoops.delete(loopConvId);
        }
      }
    }

    this.#reconcileRefreshingOnSnapshot(ws, shown.confirmed.widgets, widgets);
    shown.confirmed = {
      spaces,
      widgets,
      dismissedBuiltinTypes: [...dismissedSet],
      dismissedLoopConversationIds: [...dismissedLoopSet],
      activeSpaceId,
      revision: maxRevision,
    };
    shown.loaded = true;
    shown.failure = null;
    this.#persistCache(account, ws, shown);
    this.#ctx.kernel.store.invalidate(topic);
  }

  #workspaceQueue(ws: string): Semaphore.Semaphore {
    let sem = this.#workspaceQueues.get(ws);
    if (!sem) {
      sem = Semaphore.makeUnsafe(1);
      this.#workspaceQueues.set(ws, sem);
    }
    return sem;
  }

  #recordTombstone(ws: string, key: string, revision: number): void {
    let map = this.#deletedRevisions.get(ws);
    if (!map) {
      map = new Map();
      this.#deletedRevisions.set(ws, map);
    }
    map.set(key, Math.max(map.get(key) ?? 0, revision));
    const committed = this.#locallyCommitted.get(ws);
    if (committed) {
      if (key.startsWith("widget:")) {
        committed.widgets.delete(key.slice("widget:".length));
      } else if (key.startsWith("space:")) {
        committed.spaces.delete(key.slice("space:".length));
      }
    }
  }

  #clearTombstoneIfNewer(ws: string, key: string, revision: number): void {
    const map = this.#deletedRevisions.get(ws);
    if (!map) return;
    const delRev = map.get(key);
    if (delRev !== undefined && revision > delRev) {
      map.delete(key);
    }
  }

  #recordDismissedBuiltin(ws: string, builtinType: string, revision: number): void {
    let map = this.#dismissedBuiltinRevisions.get(ws);
    if (!map) {
      map = new Map();
      this.#dismissedBuiltinRevisions.set(ws, map);
    }
    map.set(builtinType, Math.max(map.get(builtinType) ?? 0, revision));
  }

  #clearDismissedBuiltinIfNewer(
    ws: string,
    builtinType: string,
    revision: number
  ): void {
    const map = this.#dismissedBuiltinRevisions.get(ws);
    if (!map) return;
    const dismissedRev = map.get(builtinType);
    if (dismissedRev !== undefined && revision > dismissedRev) {
      map.delete(builtinType);
    }
  }

  #recordDismissedLoop(ws: string, loopConvId: string, revision: number): void {
    let map = this.#dismissedLoopRevisions.get(ws);
    if (!map) {
      map = new Map();
      this.#dismissedLoopRevisions.set(ws, map);
    }
    map.set(loopConvId, Math.max(map.get(loopConvId) ?? 0, revision));
  }

  #clearDismissedLoopIfNewer(ws: string, loopConvId: string, revision: number): void {
    const map = this.#dismissedLoopRevisions.get(ws);
    if (!map) return;
    const dismissedRev = map.get(loopConvId);
    if (dismissedRev !== undefined && revision > dismissedRev) {
      map.delete(loopConvId);
    }
  }

  #recordCommittedSpace(ws: string, space: HomeSpace): void {
    let committed = this.#locallyCommitted.get(ws);
    if (!committed) {
      committed = { spaces: new Map(), widgets: new Map() };
      this.#locallyCommitted.set(ws, committed);
    }
    const prev = committed.spaces.get(space.id);
    if (!prev || space.revision >= prev.revision) {
      committed.spaces.set(space.id, space);
    }
  }

  #recordCommittedWidget(ws: string, widget: HomeWidget): void {
    let committed = this.#locallyCommitted.get(ws);
    if (!committed) {
      committed = { spaces: new Map(), widgets: new Map() };
      this.#locallyCommitted.set(ws, committed);
    }
    const prev = committed.widgets.get(widget.id);
    if (!prev || widget.revision >= prev.revision) {
      committed.widgets.set(widget.id, widget);
    }
  }

  #findConfirmedWidget(ws: string, widgetId: string): HomeWidget | undefined {
    for (const topic of this.#topicsForWorkspace(ws)) {
      const found = this.#shown
        .get(keyOf(topic))
        ?.confirmed.widgets.find((w) => w.id === widgetId);
      if (found) return found;
    }
    return undefined;
  }

  #runOptimistic<R>(
    ws: string,
    applyOptimistic: (state: LayoutState) => LayoutState,
    request: (
      account: ReturnType<Ctx["session"]["current"]> & object
    ) => Effect.Effect<R, CoreError>,
    commitConfirmed: (confirmed: LayoutState, result: R) => LayoutState,
    opts?: { dedupeCreateKey?: string }
  ): Effect.Effect<R, CoreError> {
    const ctx = this.#ctx;
    const dedupeCreateKey = opts?.dedupeCreateKey;

    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        Effect.gen({ self: this }, function* () {
          if (dedupeCreateKey) {
            if (this.#inFlightCreates.has(dedupeCreateKey)) {
              return yield* Effect.fail(CoreError.invalid("create already in flight"));
            }
            this.#inFlightCreates.add(dedupeCreateKey);
          }

          const mutationId = ++this.#tempSeq;
          const pendingEntry: PendingMutation = {
            id: mutationId,
            apply: applyOptimistic,
          };

          const topics = this.#topicsForWorkspace(ws);
          for (const topic of topics) {
            const shown = this.#shown.get(keyOf(topic));
            if (shown) {
              shown.pending.push(pendingEntry);
              ctx.kernel.store.invalidate(topic);
            }
          }

          const removePending = (shown: Shown) => {
            shown.pending = shown.pending.filter((m) => m.id !== mutationId);
          };

          const sem = this.#workspaceQueue(ws);
          return yield* sem
            .withPermits(1)(request(account))
            .pipe(
              Effect.tap((res) =>
                Effect.sync(() => {
                  for (const topic of this.#topicsForWorkspace(ws)) {
                    const shown = this.#shown.get(keyOf(topic));
                    if (shown) {
                      shown.confirmed = commitConfirmed(shown.confirmed, res);
                      removePending(shown);
                      this.#persistCache(account, ws, shown);
                      ctx.kernel.store.invalidate(topic);
                    }
                  }
                })
              ),
              Effect.tapError(() =>
                Effect.sync(() => {
                  for (const topic of this.#topicsForWorkspace(ws)) {
                    const shown = this.#shown.get(keyOf(topic));
                    if (shown) {
                      removePending(shown);
                      ctx.kernel.store.invalidate(topic);
                    }
                  }
                })
              ),
              Effect.ensuring(
                Effect.sync(() => {
                  if (dedupeCreateKey) {
                    this.#inFlightCreates.delete(dedupeCreateKey);
                  }
                })
              )
            );
        })
      )
    );
  }

  #applySpaceDeleted(
    ws: string,
    state: LayoutState,
    params: {
      spaceId: string;
      movedToSpaceId?: string | undefined;
      movedWidgetIds?: string[] | undefined;
      revision?: number | undefined;
    }
  ): LayoutState {
    const { spaceId, movedToSpaceId, movedWidgetIds, revision } = params;
    const existingSpace = state.spaces.find((s) => s.id === spaceId);
    if (revision !== undefined && existingSpace && existingSpace.revision > revision) {
      return state;
    }
    const delRev = revision ?? existingSpace?.revision ?? 0;
    if (delRev > 0) {
      this.#recordTombstone(ws, spaceTombstoneKey(spaceId), delRev);
    }
    const nextSpaces = state.spaces.filter((s) => s.id !== spaceId);
    let nextWidgets = state.widgets;
    if (movedToSpaceId && Array.isArray(movedWidgetIds)) {
      const qualifyingIds = movedWidgetIds.filter((wid) => {
        const w = state.widgets.find((item) => item.id === wid);
        return (
          w !== undefined &&
          w.space_id === spaceId &&
          (revision === undefined || w.revision < revision)
        );
      });
      if (qualifyingIds.length > 0) {
        const movedSet = new Set(qualifyingIds);
        let nextOrder =
          state.widgets
            .filter((w) => w.space_id === movedToSpaceId && !movedSet.has(w.id))
            .reduce((m, w) => Math.max(m, w.sort_order), -1) + 1;
        const orderById = new Map<string, number>();
        for (const wid of qualifyingIds) {
          orderById.set(wid, nextOrder++);
        }
        nextWidgets = sortWidgets(
          state.widgets.map((w) =>
            orderById.has(w.id)
              ? { ...w, space_id: movedToSpaceId, sort_order: orderById.get(w.id)! }
              : w
          )
        );
      }
    }
    return {
      ...state,
      spaces: nextSpaces,
      widgets: nextWidgets,
      activeSpaceId:
        state.activeSpaceId === spaceId
          ? neighborSpaceId(state.spaces, spaceId, nextSpaces)
          : state.activeSpaceId,
      revision: Math.max(state.revision, revision ?? 0),
    };
  }

  #applyWidgetDeleted(
    ws: string,
    state: LayoutState,
    params: { widgetId: string; revision?: number | undefined }
  ): LayoutState {
    const { widgetId, revision } = params;
    const existing = state.widgets.find((w) => w.id === widgetId);
    if (revision !== undefined && existing && existing.revision > revision) {
      return state;
    }
    const delRev = revision ?? existing?.revision ?? 0;
    if (delRev > 0) {
      this.#recordTombstone(ws, widgetTombstoneKey(widgetId), delRev);
      if (existing?.builtin_type) {
        this.#recordDismissedBuiltin(ws, existing.builtin_type, delRev);
      }
      const existingLoop = existing ? loopConversationIdOf(existing) : null;
      if (existingLoop) {
        this.#recordDismissedLoop(ws, existingLoop, delRev);
      }
    }
    return {
      ...withoutWidget(state, widgetId),
      revision: Math.max(state.revision, revision ?? 0),
    };
  }

  #clearForRevokedAccess(
    topic: Topic,
    account: ReturnType<Ctx["session"]["current"]> & object,
    ws: string
  ): void {
    const shown = this.#shown.get(keyOf(topic));
    if (!shown) return;
    shown.confirmed = {
      spaces: [],
      widgets: [],
      dismissedBuiltinTypes: [],
      dismissedLoopConversationIds: [],
      activeSpaceId: null,
      revision: 0,
    };
    shown.pending = [];
    shown.loaded = false;
    this.#clearAllRefresh(ws);
    shown.failure = "unavailable";
    this.#deletedRevisions.delete(ws);
    this.#lastSnapshotRevision.delete(ws);
    this.#dismissedBuiltinRevisions.delete(ws);
    this.#dismissedLoopRevisions.delete(ws);
    this.#locallyCommitted.delete(ws);
    account.deleteDoc(`homeLayout:${ws}`);
    account.deleteDoc(`homeLayout:activeSpace:${ws}`);
    this.#ctx.kernel.store.invalidate(topic);
  }

  #persistCache(
    account: ReturnType<Ctx["session"]["current"]> & object,
    ws: string,
    shown: Shown
  ): void {
    // Never overwrite local persistence cache with partial state before initial load completes.
    if (!shown.loaded || shown.awaitingLocaleSnapshot) return;
    const state = shown.confirmed;
    const now = this.#ctx.now();
    account.putDoc(
      `homeLayout:${ws}`,
      {
        locale: this.#locale,
        workspaceId: ws,
        revision: state.revision,
        spaces: state.spaces,
        widgets: state.widgets,
        dismissedBuiltinTypes: state.dismissedBuiltinTypes,
        dismissedLoopConversationIds: state.dismissedLoopConversationIds,
      },
      now
    );
    if (state.activeSpaceId) {
      account.putDoc(`homeLayout:activeSpace:${ws}`, state.activeSpaceId, now);
    }
  }

  #nextSpaceOrder(ws: string): number {
    for (const topic of this.#topicsForWorkspace(ws)) {
      const shown = this.#shown.get(keyOf(topic));
      if (shown) {
        const state = projectState(shown);
        return state.spaces.reduce((m, s) => Math.max(m, s.sort_order), -1) + 1;
      }
    }
    return 0;
  }

  #topics(): Topic[] {
    return this.#ctx.kernel.store.liveTopics().filter((t) => t.topic === "homeLayout");
  }

  #topicsForWorkspace(ws: string): Topic[] {
    return this.#topics().filter((t) => {
      const shown = this.#shown.get(keyOf(t));
      return shown?.workspace === ws || String(t.workspace ?? "") === ws;
    });
  }

  #value(topic: Topic): HomeLayoutValue {
    const shown = this.#shown.get(keyOf(topic));
    if (!shown) {
      return {
        workspace: null,
        loaded: false,
        spaces: [],
        widgets: [],
        dismissedBuiltinTypes: [],
        dismissedLoopConversationIds: [],
        activeSpaceId: null,
        revision: 0,
        failure: null,
      };
    }
    const state = projectState(shown);
    const refreshingWidgetIds = shown.workspace
      ? (this.#refreshSnapshot.get(shown.workspace) ?? EMPTY_REFRESHING_IDS)
      : EMPTY_REFRESHING_IDS;
    return {
      workspace: shown.workspace || null,
      loaded: shown.loaded,
      spaces: state.spaces,
      widgets: state.widgets,
      dismissedBuiltinTypes: state.dismissedBuiltinTypes,
      dismissedLoopConversationIds: state.dismissedLoopConversationIds,
      activeSpaceId: state.activeSpaceId,
      revision: state.revision,
      failure: shown.failure,
      refreshingWidgetIds,
    };
  }

  #markRefreshing(ws: string, widgetId: string): void {
    let set = this.#refreshing.get(ws);
    if (!set) {
      set = new Set<string>();
      this.#refreshing.set(ws, set);
    }
    if (set.has(widgetId)) return;
    set.add(widgetId);
    this.#refreshSnapshot.set(ws, [...set]);
    this.#invalidateWorkspace(ws);
  }

  #clearRefreshing(ws: string, widgetId: string): void {
    const timerKey = `${ws}:${widgetId}`;
    const timer = this.#refreshTimers.get(timerKey);
    if (timer) {
      this.#refreshTimers.delete(timerKey);
      Effect.runFork(Fiber.interrupt(timer));
    }
    const set = this.#refreshing.get(ws);
    if (!set || !set.delete(widgetId)) return;
    if (set.size === 0) {
      this.#refreshing.delete(ws);
      this.#refreshSnapshot.delete(ws);
    } else {
      this.#refreshSnapshot.set(ws, [...set]);
    }
    this.#invalidateWorkspace(ws);
  }

  #clearAllRefresh(ws: string): void {
    const set = this.#refreshing.get(ws);
    if (!set) return;
    for (const wid of set) {
      const timerKey = `${ws}:${wid}`;
      const timer = this.#refreshTimers.get(timerKey);
      if (timer) {
        this.#refreshTimers.delete(timerKey);
        Effect.runFork(Fiber.interrupt(timer));
      }
    }
    this.#refreshing.delete(ws);
    this.#refreshSnapshot.delete(ws);
  }

  #reconcileRefreshingOnSnapshot(
    ws: string,
    prevWidgets: readonly HomeWidget[],
    nextWidgets: readonly HomeWidget[]
  ): void {
    const set = this.#refreshing.get(ws);
    if (!set || set.size === 0) return;
    const prevById = new Map<string, HomeWidget>();
    for (const w of prevWidgets) prevById.set(w.id, w);
    const nextById = new Map<string, HomeWidget>();
    for (const w of nextWidgets) nextById.set(w.id, w);
    for (const wid of set) {
      const next = nextById.get(wid);
      if (!next) {
        this.#clearRefreshing(ws, wid);
        continue;
      }
      const prev = prevById.get(wid);
      if (prev && (next.revision > prev.revision || next.view_rev > prev.view_rev)) {
        this.#clearRefreshing(ws, wid);
      }
    }
  }

  #scheduleRefreshTimeout(
    ws: string,
    widgetId: string,
    timeoutMs: number = REFRESH_TIMEOUT_MS
  ): Effect.Effect<void> {
    const timerKey = `${ws}:${widgetId}`;
    const existing = this.#refreshTimers.get(timerKey);
    if (existing) {
      this.#refreshTimers.delete(timerKey);
      Effect.runFork(Fiber.interrupt(existing));
    }
    return Effect.forkDetach(
      Effect.sleep(timeoutMs).pipe(
        Effect.andThen(
          Effect.sync(() => {
            this.#refreshTimers.delete(timerKey);
            this.#clearRefreshing(ws, widgetId);
          })
        )
      )
    ).pipe(
      Effect.tap((fiber) =>
        Effect.sync(() => {
          this.#refreshTimers.set(timerKey, fiber);
        })
      ),
      Effect.asVoid
    );
  }

  #applyRefreshedWidget(
    account: ReturnType<Ctx["session"]["current"]> & object,
    ws: string,
    widget: HomeWidget
  ): void {
    const tombstones = this.#deletedRevisions.get(ws);
    const lastSnapRev = this.#lastSnapshotRevision.get(ws) ?? 0;
    for (const topic of this.#topicsForWorkspace(ws)) {
      const shown = this.#shown.get(keyOf(topic));
      if (!shown) continue;
      shown.confirmed = {
        ...shown.confirmed,
        widgets: mergeWidgetByRevision(
          shown.confirmed.widgets,
          widget,
          widget.records,
          tombstones,
          lastSnapRev
        ),
        revision: Math.max(shown.confirmed.revision, widget.revision),
      };
      this.#persistCache(account, ws, shown);
      this.#ctx.kernel.store.invalidate(topic);
    }
  }

  #invalidateWorkspace(ws: string): void {
    for (const topic of this.#topicsForWorkspace(ws)) {
      this.#ctx.kernel.store.invalidate(topic);
    }
  }

  #requireString(value: unknown, field: string): string {
    if (typeof value !== "string" || !value) {
      throw CoreError.invalid(`${field} is required`);
    }
    return value;
  }
}
