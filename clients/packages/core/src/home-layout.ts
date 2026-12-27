// Home Spaces & Home Widgets: reactive workspace layout (`homeLayout`) with local offline cache,
// SSE real-time sync across Electron/Web and Pion, and first-principles optimistic projection
// (`confirmed` server state + ordered `pending` mutations -> display state).
import { lazySchema } from "@comma/chat-contract";
import { CoreError, type Topic, type Value } from "@comma/core-kernel";
import { Effect, Semaphore } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import type {
  HomeLayoutValue,
  HomeSpace,
  HomeSpaceTheme,
  HomeWidget,
  HomeWidgetKind,
  HomeWidgetRecord,
  HomeWidgetSize,
} from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";
import { readEvents } from "./sse.ts";
import type { Workspaces } from "./workspaces.ts";

const homePath = (ws: string) => route`/v1/comma/workspaces/${ws}/home`;
const MAX_BACKOFF_MS = 15_000;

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

const homeWidgetSchema = lazySchema(() =>
  z.object({
    id: z.string(),
    workspace_id: z.string(),
    space_id: z.string(),
    kind: z.enum(["builtin", "loop_ui", "schedule_ui", "custom_ui"]).catch("custom_ui"),
    size: z.enum(["regular", "large"]).catch("regular"),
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
    source_conversation_id: z.string().nullable().optional(),
    source_message_id: z.string().nullable().optional(),
    builtin_type: z.string().nullable().optional(),
    state_json: z.record(z.string(), z.unknown()).optional().default({}),
    records: z.array(homeWidgetRecordSchema).optional().default([]),
    revision: z.number(),
    created_at: z.number(),
    updated_at: z.number(),
  })
);

const layoutSnapshotSchema = lazySchema(() =>
  z.object({
    workspace_id: z.string(),
    revision: z.number(),
    spaces: z.array(homeSpaceSchema),
    widgets: z.array(homeWidgetSchema),
    dismissed_builtin_types: z.array(z.string()).optional().default([]),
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

const widgetResponseSchema = lazySchema(() => z.object({ widget: homeWidgetSchema }));

const widgetsResponseSchema = lazySchema(() =>
  z.object({ widgets: z.array(homeWidgetSchema) })
);

const widgetRecordsResponseSchema = lazySchema(() =>
  z.object({
    widget: homeWidgetSchema,
    records: z.array(homeWidgetRecordSchema),
  })
);

const deleteWidgetResponseSchema = lazySchema(() =>
  z.object({
    deleted: z.boolean(),
    widget_id: z.string(),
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
      widget: homeWidgetSchema.optional(),
      widgets: z.array(homeWidgetSchema).optional(),
      records: z.array(homeWidgetRecordSchema).optional(),
    })
    .passthrough()
);

type CachedLayout = {
  workspaceId: string;
  revision: number;
  spaces: HomeSpace[];
  widgets: HomeWidget[];
  dismissedBuiltinTypes?: string[];
};

type LayoutState = {
  spaces: HomeSpace[];
  widgets: HomeWidget[];
  dismissedBuiltinTypes: string[];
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
  confirmed: LayoutState;
  pending: PendingMutation[];
  failure: "unavailable" | null;
};

const keyOf = (topic: Topic) => String(topic.workspace ?? "");

const defaultSpaceId = (spaces: HomeSpace[]): string | null =>
  spaces.find((s) => s.is_default)?.id ?? spaces[0]?.id ?? null;

const sortSpaces = (spaces: HomeSpace[]): HomeSpace[] =>
  spaces.toSorted((a, b) => a.sort_order - b.sort_order || a.created_at - b.created_at);

const sortWidgets = (widgets: HomeWidget[]): HomeWidget[] =>
  widgets.toSorted(
    (a, b) =>
      a.sort_order - b.sort_order ||
      (a.col ?? 0) - (b.col ?? 0) ||
      a.created_at - b.created_at
  );

const mergeSpaceByRevision = (
  spaces: HomeSpace[],
  incoming: HomeSpace
): HomeSpace[] => {
  const existing = spaces.find((s) => s.id === incoming.id);
  if (existing && existing.revision > incoming.revision) {
    return spaces;
  }
  return sortSpaces([...spaces.filter((s) => s.id !== incoming.id), incoming]);
};

const mergeSpacesByRevision = (
  spaces: HomeSpace[],
  incomingList: HomeSpace[]
): HomeSpace[] => {
  const byId = new Map(incomingList.map((s) => [s.id, s]));
  const updated = spaces.map((s) => {
    const fresh = byId.get(s.id);
    return fresh && fresh.revision >= s.revision ? fresh : s;
  });
  const existingIds = new Set(spaces.map((s) => s.id));
  for (const s of incomingList) {
    if (!existingIds.has(s.id)) updated.push(s);
  }
  return sortSpaces(updated);
};

const mergeWidgetByRevision = (
  widgets: HomeWidget[],
  incoming: HomeWidget,
  overrideRecords?: HomeWidgetRecord[]
): HomeWidget[] => {
  const existing = widgets.find((w) => w.id === incoming.id);
  if (existing && existing.revision > incoming.revision) {
    return widgets;
  }
  const merged: HomeWidget = {
    ...incoming,
    records:
      overrideRecords ??
      (incoming.records.length > 0 ? incoming.records : (existing?.records ?? [])),
  };
  return sortWidgets([...widgets.filter((w) => w.id !== merged.id), merged]);
};

const mergeWidgetsByRevision = (
  widgets: HomeWidget[],
  incomingList: HomeWidget[]
): HomeWidget[] => {
  const byId = new Map(incomingList.map((w) => [w.id, w]));
  return sortWidgets(
    widgets.map((w) => {
      const fresh = byId.get(w.id);
      if (!fresh || fresh.revision < w.revision) return w;
      return {
        ...fresh,
        records: fresh.records.length > 0 ? fresh.records : w.records,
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
  readonly #mutationSeq = new Map<string, number>();
  readonly #entityLocks = new Map<string, Semaphore.Semaphore>();
  readonly #inFlightCreates = new Set<string>();
  #accountKey: string | null = null;
  #tempSeq = 0;

  constructor(ctx: Ctx, workspaces: Workspaces) {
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
        this.#shown.delete(keyOf(topic));
      },
      compute: (topic): Value => ({ ok: this.#value(topic) }),
    });

    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#mutationSeq.clear();
      this.#entityLocks.clear();
      this.#inFlightCreates.clear();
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
            `space:${ws}:${tempId}`,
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
            (confirmed, created) => ({
              ...confirmed,
              spaces: sortSpaces([
                ...confirmed.spaces.filter(
                  (s) => s.id !== tempId && s.id !== created.id
                ),
                created,
              ]),
              activeSpaceId: created.id,
              revision: Math.max(confirmed.revision, created.revision),
            }),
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
            `space:${ws}:${spaceId}`,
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
            (confirmed, updated) => ({
              ...confirmed,
              spaces: mergeSpaceByRevision(confirmed.spaces, updated),
              revision: Math.max(confirmed.revision, updated.revision),
            })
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
                state.activeSpaceId === spaceId ? defId : state.activeSpaceId,
            };
          };

          return this.#runOptimistic(
            ws,
            `space:${ws}:${spaceId}`,
            applyDelete,
            (account) =>
              ctx.api
                .request(
                  account,
                  "DELETE",
                  `${homePath(ws)}/spaces/${encodeURIComponent(spaceId)}`,
                  deleteSpaceResponseSchema
                )
                .pipe(Effect.as(null)),
            (confirmed) => applyDelete(confirmed)
          );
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
            `spaces:reorder:${ws}`,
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
              for (const s of spaces) rev = Math.max(rev, s.revision);
              return {
                ...confirmed,
                spaces: mergeSpacesByRevision(confirmed.spaces, spaces),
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
            phase?: "working" | "pinned" | "done";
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
            `widget:${ws}:${tempId}`,
            (state) => {
              const targetSpace =
                raw.spaceId ?? state.activeSpaceId ?? defaultSpaceId(state.spaces);
              if (!targetSpace) return state;
              const nextOrder =
                state.widgets
                  .filter((w) => w.space_id === targetSpace)
                  .reduce((m, w) => Math.max(m, w.sort_order), -1) + 1;
              const optimistic: HomeWidget = {
                id: tempId,
                workspace_id: ws,
                space_id: targetSpace,
                kind,
                size: raw.size ?? "regular",
                sort_order: raw.sortOrder ?? nextOrder,
                col: raw.col ?? 0,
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
                  ...state.widgets.filter((w) => w.id !== tempId),
                  optimistic,
                ]),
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
                .pipe(Effect.map((r) => r.widget)),
            (confirmed, created) => ({
              ...confirmed,
              widgets: sortWidgets([
                ...confirmed.widgets.filter(
                  (w) => w.id !== tempId && w.id !== created.id
                ),
                created,
              ]),
              revision: Math.max(confirmed.revision, created.revision),
            })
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
              phase?: "working" | "pinned" | "done";
              size?: HomeWidgetSize;
              spaceId?: string;
              sortOrder?: number;
              col?: number;
              uiRef?: string;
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
          if (patch.stateJson !== undefined) body.state_json = patch.stateJson;
          if (patch.baseViewRev !== undefined) body.base_view_rev = patch.baseViewRev;
          const now = ctx.now();

          return this.#runOptimistic(
            ws,
            `widget:${ws}:${widgetId}`,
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
            (confirmed, updated) => ({
              ...confirmed,
              widgets: mergeWidgetByRevision(confirmed.widgets, updated),
              revision: Math.max(confirmed.revision, updated.revision),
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
            `widget:${ws}:${widgetId}`,
            (state) => ({
              ...state,
              widgets: state.widgets.filter((w) => w.id !== widgetId),
            }),
            (account) =>
              ctx.api
                .request(
                  account,
                  "DELETE",
                  `${homePath(ws)}/widgets/${encodeURIComponent(widgetId)}`,
                  deleteWidgetResponseSchema
                )
                .pipe(Effect.as(null)),
            (confirmed) => ({
              ...confirmed,
              widgets: confirmed.widgets.filter((w) => w.id !== widgetId),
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
            `widgets:reorder:${ws}`,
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
              return {
                ...confirmed,
                widgets: mergeWidgetsByRevision(confirmed.widgets, updatedWidgets),
                revision: rev,
              };
            }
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
          const now = ctx.now();

          return this.#runOptimistic(
            ws,
            `widget:records:${ws}:${widgetId}`,
            (state) => ({
              ...state,
              widgets: state.widgets.map((w) => {
                if (w.id !== widgetId) return w;
                const recordMap = new Map<string, HomeWidgetRecord>(
                  w.records.map((r) => [r.key, r])
                );
                for (const [k, v] of Object.entries(entries)) {
                  recordMap.set(k, {
                    widget_id: widgetId,
                    key: k,
                    value: v,
                    updated_at: now,
                    by: "user",
                  });
                }
                return {
                  ...w,
                  state_json: { ...w.state_json, ...entries },
                  records: [...recordMap.values()],
                  updated_at: now,
                };
              }),
            }),
            (account) =>
              ctx.api
                .request(
                  account,
                  "PUT",
                  `${homePath(ws)}/widgets/${encodeURIComponent(widgetId)}/records`,
                  widgetRecordsResponseSchema,
                  { records: entries }
                )
                .pipe(Effect.map((r) => r.widget)),
            (confirmed, updated) => ({
              ...confirmed,
              widgets: mergeWidgetByRevision(confirmed.widgets, updated),
              revision: Math.max(confirmed.revision, updated.revision),
            })
          );
        },
      },
    });
  }

  #initShown(workspace: string): Shown {
    const confirmed: LayoutState = {
      spaces: [],
      widgets: [],
      dismissedBuiltinTypes: [],
      activeSpaceId: null,
      revision: 0,
    };
    const shown: Shown = {
      workspace,
      loaded: false,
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
        if (cached && Array.isArray(cached.spaces) && Array.isArray(cached.widgets)) {
          shown.loaded = true;
          confirmed.spaces = sortSpaces(cached.spaces);
          confirmed.widgets = sortWidgets(cached.widgets);
          confirmed.dismissedBuiltinTypes = cached.dismissedBuiltinTypes ?? [];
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
        const seqBefore = this.#mutationSeq.get(ws) ?? 0;
        yield* Effect.scoped(
          Effect.gen({ self: this }, function* () {
            const body = yield* ctx.api.stream(account, `${homePath(ws)}/events`);
            backoff = 1_000;
            yield* readEvents(body, (value, event) =>
              Effect.sync(() => {
                if (
                  (this.#mutationSeq.get(ws) ?? 0) !== seqBefore &&
                  event === "snapshot"
                ) {
                  return;
                }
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
                .request(account, "GET", `${homePath(ws)}/layout`, layoutSnapshotSchema)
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
    let next = shown.confirmed;

    if (ev.type === "space.created" || ev.type === "space.updated") {
      if (ev.space) {
        next = {
          ...next,
          spaces: mergeSpaceByRevision(next.spaces, ev.space),
        };
      }
    } else if (ev.type === "space.deleted" && ev.space_id) {
      const nextSpaces = next.spaces.filter((s) => s.id !== ev.space_id);
      let nextWidgets = next.widgets;
      if (ev.moved_to_space_id && Array.isArray(ev.moved_widget_ids)) {
        const targetSpaceId = ev.moved_to_space_id;
        const movedSet = new Set(ev.moved_widget_ids);
        let nextOrder =
          next.widgets
            .filter((w) => w.space_id === targetSpaceId && !movedSet.has(w.id))
            .reduce((m, w) => Math.max(m, w.sort_order), -1) + 1;
        const orderById = new Map<string, number>();
        for (const wid of ev.moved_widget_ids) {
          orderById.set(wid, nextOrder++);
        }
        nextWidgets = sortWidgets(
          next.widgets.map((w) =>
            orderById.has(w.id)
              ? { ...w, space_id: targetSpaceId, sort_order: orderById.get(w.id)! }
              : w
          )
        );
      }
      next = {
        ...next,
        spaces: nextSpaces,
        widgets: nextWidgets,
        activeSpaceId:
          next.activeSpaceId === ev.space_id
            ? defaultSpaceId(nextSpaces)
            : next.activeSpaceId,
      };
    } else if (ev.type === "spaces.reordered" && ev.spaces) {
      next = { ...next, spaces: mergeSpacesByRevision(next.spaces, ev.spaces) };
    } else if (
      ev.type === "widget.created" ||
      ev.type === "widget.updated" ||
      ev.type === "widget.state_updated" ||
      ev.type === "widget.ui_refreshed"
    ) {
      if (ev.widget) {
        next = {
          ...next,
          widgets: mergeWidgetByRevision(next.widgets, ev.widget, ev.records),
        };
      }
    } else if (ev.type === "widget.deleted" && ev.widget_id) {
      next = {
        ...next,
        widgets: next.widgets.filter((w) => w.id !== ev.widget_id),
      };
    } else if (ev.type === "widgets.reordered" && ev.widgets) {
      next = {
        ...next,
        widgets: mergeWidgetsByRevision(next.widgets, ev.widgets),
      };
    }

    shown.confirmed = { ...next, revision: Math.max(next.revision, rev) };
    shown.loaded = true;
    shown.failure = null;
    this.#persistCache(account, ws, shown.confirmed);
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
      widgets: HomeWidget[];
      dismissed_builtin_types?: string[];
    }
  ): void {
    const shown = this.#shown.get(keyOf(topic));
    if (!shown) return;

    const spaces = sortSpaces(snapshot.spaces);
    let activeSpaceId = shown.confirmed.activeSpaceId;
    if (!activeSpaceId || !spaces.some((s) => s.id === activeSpaceId)) {
      const savedActive = account.doc<string>(`homeLayout:activeSpace:${ws}`)?.value;
      activeSpaceId =
        savedActive && spaces.some((s) => s.id === savedActive)
          ? savedActive
          : defaultSpaceId(spaces);
    }

    // An authoritative server snapshot always replaces confirmed state so
    // deletions or reconnects never leave stale cards behind.
    shown.confirmed = {
      spaces,
      widgets: sortWidgets(snapshot.widgets),
      dismissedBuiltinTypes: snapshot.dismissed_builtin_types ?? [],
      activeSpaceId,
      revision: snapshot.revision,
    };
    shown.loaded = true;
    shown.failure = null;
    this.#persistCache(account, ws, shown.confirmed);
    this.#ctx.kernel.store.invalidate(topic);
  }

  #entitySemaphore(key: string): Semaphore.Semaphore {
    let sem = this.#entityLocks.get(key);
    if (!sem) {
      sem = Semaphore.makeUnsafe(1);
      this.#entityLocks.set(key, sem);
    }
    return sem;
  }

  #runOptimistic<R>(
    ws: string,
    entityKey: string,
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

          const seq = (this.#mutationSeq.get(ws) ?? 0) + 1;
          this.#mutationSeq.set(ws, seq);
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

          const sem = this.#entitySemaphore(entityKey);
          return yield* sem
            .withPermits(1)(request(account))
            .pipe(
              Effect.tap((res) =>
                Effect.sync(() => {
                  for (const topic of topics) {
                    const shown = this.#shown.get(keyOf(topic));
                    if (shown) {
                      shown.confirmed = commitConfirmed(shown.confirmed, res);
                      removePending(shown);
                      this.#persistCache(account, ws, shown.confirmed);
                      ctx.kernel.store.invalidate(topic);
                    }
                  }
                })
              ),
              Effect.tapError(() =>
                Effect.sync(() => {
                  for (const topic of topics) {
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
      activeSpaceId: null,
      revision: 0,
    };
    shown.pending = [];
    shown.loaded = false;
    shown.failure = "unavailable";
    account.deleteDoc(`homeLayout:${ws}`);
    account.deleteDoc(`homeLayout:activeSpace:${ws}`);
    this.#ctx.kernel.store.invalidate(topic);
  }

  #persistCache(
    account: ReturnType<Ctx["session"]["current"]> & object,
    ws: string,
    state: LayoutState
  ): void {
    const now = this.#ctx.now();
    account.putDoc(
      `homeLayout:${ws}`,
      {
        workspaceId: ws,
        revision: state.revision,
        spaces: state.spaces,
        widgets: state.widgets,
        dismissedBuiltinTypes: state.dismissedBuiltinTypes,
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
        activeSpaceId: null,
        revision: 0,
        failure: null,
      };
    }
    const state = projectState(shown);
    return {
      workspace: shown.workspace || null,
      loaded: shown.loaded,
      spaces: state.spaces,
      widgets: state.widgets,
      dismissedBuiltinTypes: state.dismissedBuiltinTypes,
      activeSpaceId: state.activeSpaceId,
      revision: state.revision,
      failure: shown.failure,
    };
  }

  #requireString(value: unknown, field: string): string {
    if (typeof value !== "string" || !value) {
      throw CoreError.invalid(`${field} is required`);
    }
    return value;
  }
}
