import {
  useCall,
  useCoreIfAny,
  useTopic,
  type HomeLayoutValue,
  type HomeSpace,
  type HomeWidget,
} from "@comma/core-client";
import { uiClock } from "@comma/ui/clock";
import { useEffect, useMemo, useRef } from "react";
import { useHomeSpacesEnabled } from "../../homeSpacesFlag";
import {
  decodeSpaceTheme,
  encodeSpaceTheme,
  plainSpaceTheme,
  sameSpaceTheme,
} from "../theme/spaceThemeMath";
import {
  homeLayoutKey,
  unreadyHomeLayout,
  useHomeLayout,
  type HomeLayoutAdapter,
} from "./homeLayoutAdapter";
import {
  cleanSpaceName,
  deterministicHomeWidgetId,
  homeBuiltinId,
  homeBuiltinWidgets,
  homeDefaultSpaceId,
  isMaking,
  newWidgetId,
  type HomeBuiltinWidget,
  type HomeLayoutAction,
  type HomeLayoutState,
  type HomeSpaceRecord,
  type HomeWidgetAsk,
  type HomeWidgetRecord,
} from "./homeLayoutModel";
import { dynamicUiPartOf } from "./homeWidgetPage";
import { widgetAnswers, widgetAskLimit, type WidgetChat } from "./widgetRequest";

const UNNAMED_DEFAULT = "Home";
const USUAL_ICON = "home";

const builtinOf = (type: string | null | undefined): HomeBuiltinWidget | undefined =>
  homeBuiltinWidgets.find((builtin) => builtin === type);

const isOff = ({ phase }: Pick<HomeWidget, "phase">) =>
  phase === "archived" || phase === "done";

const isLoop = ({ kind }: Pick<HomeWidget, "kind">) =>
  kind === "loop_ui" || kind === "schedule_ui";

const isValidWidgetId = (id: string) => /^hwg_[0-9a-f-]{36}$/i.test(id);

const isUnsetTheme = ({ grain, intensity, mode, points }: HomeSpace["theme"]) =>
  mode === "auto" && points.length === 0 && intensity === 0 && grain === 0;

const writeTheme = (theme: HomeSpaceRecord["theme"]) => {
  const { points, ...rest } = encodeSpaceTheme(theme ?? plainSpaceTheme);
  return { ...rest, points: [...points] };
};

const parseAskedFromState = (
  state: Record<string, unknown> | undefined
): HomeWidgetAsk | undefined => {
  const raw = state?.asked;
  if (!raw || typeof raw !== "object") return undefined;
  const r = raw as Record<string, unknown>;
  if (
    typeof r.text !== "string" ||
    typeof r.sent !== "string" ||
    typeof r.request !== "string" ||
    typeof r.at !== "number"
  ) {
    return undefined;
  }
  // Legacy starter asks that waited for a calendar/mail connection are no longer supported.
  if (r.needs === "calendar" || r.needs === "mail") return undefined;
  return {
    text: r.text,
    sent: r.sent,
    request: r.request,
    at: r.at,
    ...(typeof r.conversationId === "string"
      ? { conversationId: r.conversationId }
      : {}),
    ...(typeof r.groupId === "string" ? { groupId: r.groupId } : {}),
    ...(r.failed === true ? { failed: true } : {}),
  };
};

interface ProjectedHomeLayout {
  readonly state: HomeLayoutState;
  readonly homeSpaceId: string;
  readonly rowsByShownId: ReadonlyMap<string, HomeWidget>;
  readonly refreshingIds: ReadonlySet<string>;
}

const EPHEMERAL_SEED_KEYS = new Set([
  "default:weather",
  "default:next_holiday",
  "app:monoid",
]);

export function isRealUiRef(raw: unknown, widgetId?: string): raw is string {
  return (
    typeof raw === "string" &&
    raw.length > 0 &&
    !raw.startsWith("hwg_") &&
    (!widgetId || raw !== widgetId)
  );
}

function isEphemeralSeededRow(row?: HomeWidget): boolean {
  if (!row) return false;
  if ((row.view_rev ?? 1) > 1 || isRealUiRef(row.ui_ref, row.id)) return false;
  const rawSeedKey = (row as { seed_key?: unknown }).seed_key;
  const candidates: unknown[] = [rawSeedKey, row.state_json?.seedKey];
  return candidates.some((k) => typeof k === "string" && EPHEMERAL_SEED_KEYS.has(k));
}

function isEphemeralSeededWidget(w: HomeWidgetRecord, row?: HomeWidget): boolean {
  const effectiveViewRev = row?.view_rev ?? w.viewRev ?? 1;
  const rawUiRef = row?.ui_ref ?? w.ui?.part.uiRef;
  const widgetId = row?.id ?? w.id;
  if (effectiveViewRev > 1 || isRealUiRef(rawUiRef, widgetId)) return false;
  const candidates: unknown[] = [
    w.seedKey,
    (row as { seed_key?: unknown } | undefined)?.seed_key,
    row?.state_json?.seedKey,
    (w.ui?.payload?.state as Record<string, unknown> | undefined)?.seedKey,
  ];
  return candidates.some((k) => typeof k === "string" && EPHEMERAL_SEED_KEYS.has(k));
}

/**
 * Pure projection of `@comma/core`'s `homeLayout` topic into the view's
 * `HomeLayoutState`. `@comma/core` is the single source of truth for optimistic
 * state, FIFO write ordering, SSE reconciliation, and record coalescing.
 */
export function projectHomeLayoutValue(
  value: HomeLayoutValue | undefined
): ProjectedHomeLayout {
  if (!value || !value.loaded) {
    return {
      state: {
        spaces: [{ id: homeDefaultSpaceId, name: "", isDefault: true }],
        widgets: [],
        activeSpaceId: homeDefaultSpaceId,
      },
      homeSpaceId: homeDefaultSpaceId,
      rowsByShownId: new Map(),
      refreshingIds: new Set(),
    };
  }

  const homeSpaceId =
    value.spaces.find((space) => space.is_default)?.id ??
    value.spaces[0]?.id ??
    homeDefaultSpaceId;
  const shownSpaceId = (id: string) => (id === homeSpaceId ? homeDefaultSpaceId : id);

  const spaces: HomeSpaceRecord[] = value.spaces.map((space) => ({
    id: shownSpaceId(space.id),
    name: space.is_default && space.name === UNNAMED_DEFAULT ? "" : space.name,
    isDefault: space.is_default,
    ...(isUnsetTheme(space.theme) ? {} : { theme: decodeSpaceTheme(space.theme) }),
    ...(space.icon && space.icon !== USUAL_ICON ? { icon: space.icon } : {}),
  }));

  const rowsByShownId = new Map<string, HomeWidget>();
  const widgets: HomeWidgetRecord[] = value.widgets.map((row) => {
    const builtin = builtinOf(row.builtin_type);
    const own = builtin && homeBuiltinId(builtin);
    const id = own && !rowsByShownId.has(own) ? own : row.id;
    rowsByShownId.set(id, row);

    const ui = dynamicUiPartOf(row);
    const asked =
      row.phase === "working" && !ui
        ? (parseAskedFromState(row.state_json) ?? {
            text: row.title ?? "",
            sent: row.title ?? "",
            request: row.id,
            at: row.created_at,
            ...(row.source_conversation_id
              ? { conversationId: row.source_conversation_id }
              : {}),
          })
        : undefined;
    const answers = row.records.filter(({ value: v }) => v !== null);
    const removedAt = isOff(row)
      ? typeof row.state_json.removed_at === "number"
        ? row.state_json.removed_at
        : row.updated_at
      : undefined;

    const hasLoopBinding =
      isLoop(row) || Boolean(row.loop_id) || Boolean(row.schedule_id);
    const loopId =
      row.source_loop_task_id ||
      (hasLoopBinding && row.source_conversation_id
        ? row.source_conversation_id
        : isLoop(row) && row.loop_id
          ? row.loop_id
          : undefined);
    const boundLoopId = row.loop_id ?? undefined;
    const rawRowSeedKey = (row as { seed_key?: unknown }).seed_key;
    const seedKey =
      typeof rawRowSeedKey === "string" && rawRowSeedKey.length > 0
        ? rawRowSeedKey
        : typeof row.state_json?.seedKey === "string" &&
            row.state_json.seedKey.length > 0
          ? row.state_json.seedKey
          : undefined;

    return {
      id,
      spaceId: shownSpaceId(row.space_id),
      kind: row.kind,
      size: row.size,
      ...(row.title ? { title: row.title } : {}),
      ...(seedKey ? { seedKey } : {}),
      viewRev: row.view_rev,
      ...(row.col === 1 ? { beside: true } : {}),
      ...(builtin ? { builtin } : {}),
      ...(loopId ? { loopId } : {}),
      ...(boundLoopId ? { boundLoopId } : {}),
      ...(row.source_message_id ? { askedBy: row.source_message_id } : {}),
      ...(ui ? { ui } : {}),
      ...(ui && row.view_rev <= 1 ? { pageAt: row.created_at } : {}),
      ...(asked ? { asked } : {}),
      ...(answers.length > 0
        ? {
            answers: Object.fromEntries(answers.map(({ key, value: v }) => [key, v])),
          }
        : {}),
      ...(row.state_json.kept === true ? { kept: true } : {}),
      ...(removedAt !== undefined ? { removedAt } : {}),
    };
  });

  for (const type of value.dismissedBuiltinTypes) {
    const builtin = builtinOf(type);
    if (!builtin || rowsByShownId.has(homeBuiltinId(builtin))) continue;
    widgets.push({
      id: homeBuiltinId(builtin),
      spaceId: homeDefaultSpaceId,
      kind: "builtin",
      size: "large",
      builtin,
      removedAt: 0,
    });
  }

  const activeRaw = value.activeSpaceId
    ? shownSpaceId(value.activeSpaceId)
    : homeDefaultSpaceId;
  const activeSpaceId = spaces.some((s) => s.id === activeRaw)
    ? activeRaw
    : (spaces.find((s) => s.isDefault)?.id ?? spaces[0]?.id ?? homeDefaultSpaceId);

  return {
    state: {
      spaces:
        spaces.length > 0
          ? spaces
          : [{ id: homeDefaultSpaceId, name: "", isDefault: true }],
      widgets,
      activeSpaceId,
      ...(value.workspace ? { workspaceId: value.workspace } : {}),
      dismissedLoopConversationIds: value.dismissedLoopConversationIds ?? [],
    },
    homeSpaceId,
    rowsByShownId,
    refreshingIds: (() => {
      const raw = value.refreshingWidgetIds;
      if (!raw || raw.length === 0) return new Set<string>();
      const set = new Set<string>();
      for (const realId of raw) {
        let matched = false;
        for (const [shownId, row] of rowsByShownId) {
          if (row.id === realId) {
            set.add(shownId);
            matched = true;
          }
        }
        if (!matched) set.add(realId);
      }
      return set;
    })(),
  };
}

/** What the store takes of one record entry (`SalixStore.HomeWidgets`). */
const RECORD_KEY_LIMIT = 128;
const RECORD_VALUE_LIMIT = 16 * 1024;
const RECORD_ENTRY_LIMIT = 256;

const fitsRecord = (key: string, value: unknown): boolean =>
  key !== "" &&
  key === key.trim() &&
  [...key].length <= RECORD_KEY_LIMIT &&
  new TextEncoder().encode(JSON.stringify(value)).length <= RECORD_VALUE_LIMIT;

const normalizeUiPayload = (raw: unknown): Record<string, unknown> | undefined =>
  raw && typeof raw === "object" && !Array.isArray(raw)
    ? (raw as Record<string, unknown>)
    : undefined;

const reconcileWidgetPlaces = (
  spaceId: string,
  orderedEntries: readonly {
    readonly realId: string;
    readonly size: HomeWidget["size"];
    readonly beside: boolean;
  }[]
) => {
  const items: Array<{
    id: string;
    spaceId: string;
    sortOrder: number;
    col: number;
    size: HomeWidget["size"];
  }> = [];
  let lastOrder = -1;
  let lastCol = 0;
  let lastSize: HomeWidget["size"] = "large";
  for (const entry of orderedEntries) {
    const beside =
      entry.beside &&
      entry.size === "small" &&
      lastCol === 0 &&
      lastSize === "small" &&
      lastOrder >= 0;
    const sortOrder = beside ? lastOrder : lastOrder + 1;
    const col = beside ? 1 : 0;
    items.push({
      id: entry.realId,
      spaceId,
      sortOrder,
      col,
      size: entry.size,
    });
    lastOrder = sortOrder;
    lastCol = col;
    lastSize = entry.size;
  }
  return items;
};

const stateJsonForWidget = (
  widget: HomeWidgetRecord,
  existing: Record<string, unknown> = {}
): Record<string, unknown> => {
  const { kept: _, removed_at: __, asked: ___, ...rest } = existing;
  return {
    ...rest,
    ...(widget.kept ? { kept: true } : {}),
    ...(widget.removedAt !== undefined ? { removed_at: widget.removedAt } : {}),
    ...(widget.asked && !widget.ui ? { asked: widget.asked } : {}),
    ...(widget.ui && !widget.ui.payload
      ? { part: widget.ui.part, group_id: widget.ui.groupId }
      : {}),
  };
};

/**
 * Direct `@comma/core` adapter for a workspace's Home Spaces.
 * Zero secondary optimistic state, zero diff syncer, zero `sending` lock:
 * every dispatch invokes `@comma/core` `homeLayout.*` directly.
 */
export function useReaderHomeLayout(
  workspaceId: string | null | undefined,
  userId: string | null | undefined
): { layout: HomeLayoutAdapter; key: string } {
  const client = useCoreIfAny();
  const call = useCall();
  const enabled = useHomeSpacesEnabled();
  const key = homeLayoutKey(workspaceId ?? "", userId ?? "");
  const active = Boolean(enabled && client && workspaceId && userId);

  const { value } = useTopic(
    active && workspaceId ? { topic: "homeLayout", workspace: workspaceId } : null
  );

  const projected = useMemo(() => projectHomeLayoutValue(value), [value]);
  const latestRef = useRef<{
    value: HomeLayoutValue | undefined;
    projected: ProjectedHomeLayout;
    workspaceId: string;
    call: ReturnType<typeof useCall>;
  }>({
    value,
    projected,
    workspaceId: workspaceId ?? "",
    call,
  });
  latestRef.current = {
    value,
    projected,
    workspaceId: workspaceId ?? "",
    call,
  };

  const listenersRef = useRef(new Set<() => void>());
  const refusalsRef = useRef(new Set<() => void>());

  // Notify subscribers whenever Core's projected value changes.
  useEffect(() => {
    for (const listener of listenersRef.current) listener();
  }, [projected, value?.loaded]);

  const layout = useMemo<HomeLayoutAdapter>(() => {
    if (!active || !workspaceId) return unreadyHomeLayout;

    const notifyRefused = () => {
      for (const listener of refusalsRef.current) listener();
    };

    const storedSpaceId = (shownId: string) =>
      shownId === homeDefaultSpaceId
        ? latestRef.current.projected.homeSpaceId
        : shownId;

    const storedWidgetId = (shownId: string, widget?: HomeWidgetRecord) => {
      const row = latestRef.current.projected.rowsByShownId.get(shownId);
      if (row) return row.id;
      if (isValidWidgetId(shownId)) return shownId;
      const ws = latestRef.current.workspaceId;
      const builtin =
        widget?.builtin ?? homeBuiltinWidgets.find((b) => homeBuiltinId(b) === shownId);
      if (builtin) return deterministicHomeWidgetId(ws, "builtin", builtin);
      if (widget && isLoop(widget) && widget.loopId) {
        return deterministicHomeWidgetId(ws, "loop", widget.loopId);
      }
      if (shownId.startsWith("loop-")) {
        return deterministicHomeWidgetId(ws, "loop", shownId.slice("loop-".length));
      }
      return newWidgetId();
    };

    const runCall = <P extends Record<string, unknown>>(
      name: Parameters<ReturnType<typeof useCall>>[0],
      params: P,
      opts?: { ignore404?: boolean }
    ) => {
      const ws = latestRef.current.workspaceId;
      return latestRef.current
        .call(name, { workspace: ws, ...params } as never)
        .catch((error: unknown) => {
          if (
            opts?.ignore404 &&
            (error as { status?: number } | null)?.status === 404
          ) {
            return null;
          }
          notifyRefused();
          return null;
        });
    };

    return {
      ready: true,
      state: () => latestRef.current.projected.state,
      loaded: () => latestRef.current.value?.loaded === true,
      dispatch(action: HomeLayoutAction) {
        const { value: currentVal, projected: cur } = latestRef.current;
        if (!currentVal?.loaded) {
          if (currentVal?.failure) notifyRefused();
          return;
        }

        switch (action.type) {
          case "space.activate": {
            void latestRef.current
              .call("homeLayout.selectSpace", {
                workspace: latestRef.current.workspaceId,
                spaceId: storedSpaceId(action.id),
              })
              .catch(() => {});
            return;
          }

          case "space.create": {
            const name = cleanSpaceName(action.name);
            if (!name) return;
            void runCall("homeLayout.createSpace", {
              id: action.id,
              name,
              ...(action.icon ? { icon: action.icon } : {}),
              theme: writeTheme(action.theme),
            });
            return;
          }

          case "space.update": {
            const existing = cur.state.spaces.find((s) => s.id === action.id);
            if (!existing) return;
            const patch: Record<string, unknown> = {};
            if (action.name !== undefined) {
              const cleaned = cleanSpaceName(action.name);
              if (!cleaned && !existing.isDefault) return;
              if (cleaned !== existing.name) {
                patch.name = cleaned || UNNAMED_DEFAULT;
              }
            }
            if (action.icon !== undefined && action.icon !== existing.icon) {
              patch.icon = action.icon ?? USUAL_ICON;
            }
            if (action.theme !== undefined) {
              const nextTheme = action.theme ?? undefined;
              const same =
                nextTheme && existing.theme
                  ? sameSpaceTheme(nextTheme, existing.theme)
                  : nextTheme === existing.theme;
              if (!same) patch.theme = writeTheme(nextTheme);
            }
            if (Object.keys(patch).length === 0) return;
            void runCall("homeLayout.updateSpace", {
              spaceId: storedSpaceId(action.id),
              patch,
            });
            return;
          }

          case "space.move": {
            const targetId = storedSpaceId(action.id);
            const ids = currentVal.spaces.map((s) => s.id);
            if (!ids.includes(targetId)) return;
            const reordered = ids
              .filter((id) => id !== targetId)
              .toSpliced(Math.max(0, action.index), 0, targetId);
            if (reordered.every((id, i) => id === ids[i])) return;
            void runCall("homeLayout.reorderSpaces", { spaceIds: reordered });
            return;
          }

          case "space.delete": {
            const targetId = storedSpaceId(action.id);
            if (targetId === cur.homeSpaceId) return;
            void runCall("homeLayout.deleteSpace", { spaceId: targetId });
            return;
          }

          case "space.restore": {
            const { space, index, places } = action;
            const ws = latestRef.current.workspaceId;
            void (async () => {
              const created = await runCall("homeLayout.createSpace", {
                id: space.id,
                name: space.name || UNNAMED_DEFAULT,
                ...(space.icon ? { icon: space.icon } : {}),
                theme: writeTheme(space.theme),
              });
              if (!created) return;

              // Restore space order if needed.
              const latestSpaces = latestRef.current.value?.spaces ?? [];
              const existingIds = latestSpaces.map((s) => s.id);
              const withoutNew = existingIds.filter((id) => id !== space.id);
              const targetOrder = withoutNew.toSpliced(
                Math.max(0, Math.min(index, withoutNew.length)),
                0,
                space.id
              );
              if (targetOrder.some((id, i) => id !== existingIds[i])) {
                await runCall("homeLayout.reorderSpaces", { spaceIds: targetOrder });
              }

              // Concurrency merge: only move widgets that are STILL alive in latest Core state.
              const latestVal = latestRef.current.value;
              const latestRows = latestRef.current.projected.rowsByShownId;
              const aliveIds = new Set(
                (latestVal?.widgets ?? []).filter((w) => !isOff(w)).map((w) => w.id)
              );
              const items: Array<{
                id: string;
                spaceId: string;
                sortOrder: number;
                col: number;
                size: HomeWidget["size"];
              }> = [];
              let lastOrder = -1;
              let lastCol = 0;
              let lastSize: HomeWidget["size"] = "large";
              for (const place of places) {
                const row = latestRows.get(place.id);
                if (!row || !aliveIds.has(row.id)) continue;
                const beside =
                  place.beside === true &&
                  place.size === "small" &&
                  lastCol === 0 &&
                  lastSize === "small" &&
                  lastOrder >= 0;
                const sortOrder = beside ? lastOrder : lastOrder + 1;
                const col = beside ? 1 : 0;
                items.push({
                  id: row.id,
                  spaceId: space.id,
                  sortOrder,
                  col,
                  size: place.size,
                });
                lastOrder = sortOrder;
                lastCol = col;
                lastSize = place.size;
              }
              if (items.length > 0) {
                await runCall("homeLayout.reorderWidgets", { items });
              }
              void latestRef.current
                .call("homeLayout.selectSpace", { workspace: ws, spaceId: space.id })
                .catch(() => {});
            })();
            return;
          }

          case "widget.add": {
            const { widget, last } = action;
            const targetSpace = storedSpaceId(widget.spaceId);
            const id = storedWidgetId(widget.id, widget);
            const phase = isMaking(widget) ? "working" : "pinned";
            const spaceWidgets = currentVal.widgets.filter(
              (w) => w.space_id === targetSpace && !isOff(w)
            );
            const maxOrder = spaceWidgets.reduce(
              (m, w) => Math.max(m, w.sort_order),
              -1
            );
            const sortOrder = last ? maxOrder + 1 : 0;
            const loopIdToWrite = widget.boundLoopId;

            const rawUiRef = widget.ui?.part.uiRef;
            const validUiRef = isRealUiRef(rawUiRef, id) ? rawUiRef : undefined;
            const rawState = stateJsonForWidget(widget);
            const isEphemeralSeeded = isEphemeralSeededWidget(
              widget,
              cur.rowsByShownId.get(widget.id)
            );

            void (async () => {
              const pinned = await runCall("homeLayout.pinWidget", {
                id,
                spaceId: targetSpace,
                kind: widget.kind,
                size: widget.size,
                sortOrder,
                col: 0,
                title: widget.title ?? "Widget",
                phase,
                ...(validUiRef ? { uiRef: validUiRef } : {}),
                ...(isEphemeralSeeded
                  ? {}
                  : { uiPayload: normalizeUiPayload(widget.ui?.payload) }),
                ...(loopIdToWrite ? { loopId: loopIdToWrite } : {}),
                sourceConversationId: widget.loopId ?? widget.ui?.part.conversationId,
                sourceMessageId: widget.askedBy,
                builtinType: widget.builtin,
                stateJson: isEphemeralSeeded ? {} : rawState,
              });
              // If inserted at the top of a non-empty space, re-read the latest widgets after
              // `await pinWidget` so concurrent additions/deletions are preserved cleanly.
              if (pinned && !last) {
                const latestWidgets = (latestRef.current.value?.widgets ?? []).filter(
                  (w) => w.space_id === targetSpace && !isOff(w) && w.id !== id
                );
                if (latestWidgets.length > 0) {
                  const items = reconcileWidgetPlaces(targetSpace, [
                    { realId: id, size: widget.size, beside: false },
                    ...latestWidgets.map((w) => ({
                      realId: w.id,
                      size: w.size,
                      beside: w.col === 1,
                    })),
                  ]);
                  await runCall("homeLayout.reorderWidgets", { items });
                }
              }
            })();
            return;
          }

          case "widget.remove": {
            const row = cur.rowsByShownId.get(action.id);
            if (row) {
              void runCall(
                "homeLayout.removeWidget",
                { widgetId: row.id },
                { ignore404: true }
              );
              return;
            }
            const shownWidget = action.shown?.find((w) => w.id === action.id);
            // Builtin auto-placed by Home (not yet in store): pin with deterministic UUID then DELETE so server dismisses it.
            const builtin =
              shownWidget?.builtin ??
              homeBuiltinWidgets.find((b) => homeBuiltinId(b) === action.id);
            if (builtin) {
              const id = storedWidgetId(action.id, shownWidget);
              void (async () => {
                await runCall("homeLayout.pinWidget", {
                  id,
                  spaceId: cur.homeSpaceId,
                  kind: "builtin",
                  size: "large",
                  builtinType: builtin,
                  phase: "pinned",
                });
                await runCall(
                  "homeLayout.removeWidget",
                  { widgetId: id },
                  { ignore404: true }
                );
              })();
              return;
            }
            // Loop auto-placed by Home (not yet in store): pin with deterministic UUID then DELETE so server records dismissal.
            if (shownWidget && isLoop(shownWidget) && shownWidget.loopId) {
              const id = storedWidgetId(action.id, shownWidget);
              void (async () => {
                await runCall("homeLayout.pinWidget", {
                  id,
                  spaceId: cur.homeSpaceId,
                  kind: shownWidget.kind,
                  size: shownWidget.size,
                  title: shownWidget.title ?? "Loop",
                  sourceConversationId: shownWidget.loopId,
                  ...(shownWidget.boundLoopId
                    ? { loopId: shownWidget.boundLoopId }
                    : {}),
                  phase: "pinned",
                });
                await runCall(
                  "homeLayout.removeWidget",
                  { widgetId: id },
                  { ignore404: true }
                );
              })();
            }
            return;
          }

          case "widgets.arrange": {
            const targetSpace = storedSpaceId(action.spaceId);
            const aliveByShownId = new Map<string, HomeWidget>();
            for (const [shownId, row] of cur.rowsByShownId) {
              if (!isOff(row)) aliveByShownId.set(shownId, row);
            }

            // Explicit Undo restore or auto-placed builtin/loop not yet in store.
            const toPin: HomeWidgetRecord[] = [];
            const toUnarchive: HomeWidget[] = [];
            if (action.restore) {
              const existingRow = cur.rowsByShownId.get(action.restore.id);
              if (existingRow && isOff(existingRow)) {
                toUnarchive.push(existingRow);
                aliveByShownId.set(action.restore.id, existingRow);
              } else if (!existingRow) {
                toPin.push(action.restore);
              }
            }
            if (action.shown) {
              const placeIds = new Set(action.places.map((p) => p.id));
              for (const w of action.shown) {
                if (
                  placeIds.has(w.id) &&
                  !cur.rowsByShownId.has(w.id) &&
                  !toPin.some((p) => p.id === w.id) &&
                  (w.kind === "builtin" ||
                    w.kind === "loop_ui" ||
                    w.kind === "schedule_ui")
                ) {
                  toPin.push(w);
                }
              }
            }

            // Concurrency merge: filter `places` to surviving widgets (+ explicit restore/auto-placed)
            // and append any newly arrived alive widgets in `targetSpace` not present in `places`.
            const pinIds = new Set(toPin.map((w) => w.id));
            const pinByShownId = new Map(toPin.map((w) => [w.id, w]));
            const freshRealIds = new Map<string, string>();
            const resolveRealId = (shownId: string) => {
              const existing = freshRealIds.get(shownId);
              if (existing) return existing;
              const id = storedWidgetId(shownId, pinByShownId.get(shownId));
              freshRealIds.set(shownId, id);
              return id;
            };
            const listedRealIds = new Set<string>();
            const orderedEntries: Array<{
              realId: string;
              size: HomeWidget["size"];
              beside: boolean;
            }> = [];

            for (const place of action.places) {
              const row = aliveByShownId.get(place.id);
              if (row) {
                if (listedRealIds.has(row.id)) continue;
                listedRealIds.add(row.id);
                orderedEntries.push({
                  realId: row.id,
                  size: place.size,
                  beside: place.beside === true,
                });
              } else if (pinIds.has(place.id)) {
                const realId = resolveRealId(place.id);
                if (listedRealIds.has(realId)) continue;
                listedRealIds.add(realId);
                orderedEntries.push({
                  realId,
                  size: place.size,
                  beside: place.beside === true,
                });
              }
              // Else: remotely deleted while drag/undo was pending — never resurrect!
            }

            // Append widgets that arrived in `targetSpace` during the drag.
            for (const row of currentVal.widgets) {
              if (
                row.space_id === targetSpace &&
                !isOff(row) &&
                !listedRealIds.has(row.id)
              ) {
                listedRealIds.add(row.id);
                orderedEntries.push({
                  realId: row.id,
                  size: row.size,
                  beside: row.col === 1,
                });
              }
            }

            const items = reconcileWidgetPlaces(targetSpace, orderedEntries);

            void (async () => {
              for (const w of toPin) {
                const id = resolveRealId(w.id);
                const place = items.find((item) => item.id === id);
                const loopIdToWrite = w.boundLoopId;
                const rawUiRef = w.ui?.part.uiRef;
                const validUiRef = isRealUiRef(rawUiRef, id) ? rawUiRef : undefined;
                const rawState = stateJsonForWidget(w);
                const isEphemeralSeeded = isEphemeralSeededWidget(
                  w,
                  cur.rowsByShownId.get(w.id)
                );
                await runCall("homeLayout.pinWidget", {
                  id,
                  spaceId: targetSpace,
                  kind: w.kind,
                  size: place?.size ?? w.size,
                  sortOrder: place?.sortOrder,
                  col: place?.col,
                  title: w.title,
                  phase: "pinned",
                  ...(validUiRef ? { uiRef: validUiRef } : {}),
                  ...(isEphemeralSeeded
                    ? {}
                    : { uiPayload: normalizeUiPayload(w.ui?.payload) }),
                  ...(loopIdToWrite ? { loopId: loopIdToWrite } : {}),
                  sourceConversationId: w.loopId ?? w.ui?.part.conversationId,
                  sourceMessageId: w.askedBy,
                  builtinType: w.builtin,
                  stateJson: isEphemeralSeeded ? {} : rawState,
                });
              }
              for (const row of toUnarchive) {
                const { removed_at: _, ...restState } = row.state_json;
                const unarchiveState = isEphemeralSeededRow(row)
                  ? { kept: true }
                  : { ...restState, kept: true };
                await runCall("homeLayout.updateWidget", {
                  widgetId: row.id,
                  patch: {
                    phase: "pinned",
                    stateJson: unarchiveState,
                  },
                });
              }
              if (items.length > 0) {
                await runCall("homeLayout.reorderWidgets", { items });
              }
            })();
            return;
          }

          case "widget.made": {
            const row = cur.rowsByShownId.get(action.id);
            // If `home.widget.pin(widget_id)` already filled the row in-place, nothing to do.
            if (!row || row.phase !== "working") return;
            const { asked: _, ...restState } = row.state_json;
            const uiPayload = normalizeUiPayload(action.ui.payload);
            void runCall("homeLayout.updateWidget", {
              widgetId: row.id,
              patch: {
                phase: "pinned",
                title: action.ui.part.title ?? row.title,
                uiRef: action.ui.part.uiRef,
                ...(uiPayload ? { uiPayload } : {}),
                stateJson: {
                  ...restState,
                  kept: true,
                  part: action.ui.part,
                  group_id: action.ui.groupId,
                },
              },
            });
            return;
          }

          case "widget.failed": {
            const row = cur.rowsByShownId.get(action.id);
            if (!row || row.phase !== "working") return;
            const asked = parseAskedFromState(row.state_json);
            if (!asked || asked.request !== action.request || asked.failed) return;
            void runCall("homeLayout.updateWidget", {
              widgetId: row.id,
              patch: {
                stateJson: {
                  ...row.state_json,
                  asked: { ...asked, failed: true },
                },
              },
            });
            return;
          }

          case "widget.ask": {
            const row = cur.rowsByShownId.get(action.id);
            if (!row || row.phase !== "working") return;
            const asked = parseAskedFromState(row.state_json);
            if (!asked) return;
            const { failed: _, conversationId: ___, groupId: ____, ...rest } = asked;
            void runCall("homeLayout.updateWidget", {
              widgetId: row.id,
              patch: {
                stateJson: {
                  ...row.state_json,
                  asked: { ...rest, at: action.at, request: action.request },
                },
              },
            });
            return;
          }

          case "widget.taken":
            // Server-side `phase: "working"` + `home.widget.pin(widget_id)` fills in-place.
            return;
        }
      },
      keepAnswers(id, answers) {
        const currentVal = latestRef.current.value;
        if (!currentVal?.loaded) return;
        const widgetId = storedWidgetId(id);
        const entries = Object.entries(answers)
          .slice(0, RECORD_ENTRY_LIMIT)
          .filter(([k, v]) => v !== undefined && fitsRecord(k, v));
        if (entries.length === 0) return;
        void latestRef.current
          .call("homeLayout.saveWidgetState", {
            workspace: latestRef.current.workspaceId,
            widgetId,
            records: Object.fromEntries(entries),
          })
          .catch(() => {});
      },
      async refreshWidget(id) {
        const currentVal = latestRef.current.value;
        if (!currentVal?.loaded) return;
        const widgetId = storedWidgetId(id);
        await latestRef.current.call("homeLayout.refreshWidget", {
          workspace: latestRef.current.workspaceId,
          widgetId,
        });
      },
      refreshingIds() {
        return latestRef.current.projected.refreshingIds;
      },
      subscribe(listener) {
        listenersRef.current.add(listener);
        return () => void listenersRef.current.delete(listener);
      },
      onRefused(listener) {
        refusalsRef.current.add(listener);
        return () => void refusalsRef.current.delete(listener);
      },
    };
  }, [active, workspaceId]);

  return { layout, key };
}

/** Gives each widget being made its page as soon as the chat has it, or converges it on Turn end. */
export function useWidgetAnswers(
  layout: HomeLayoutAdapter,
  chat: WidgetChat & {
    groupId: string | undefined;
    conversationId?: string | undefined;
  }
) {
  const { widgets } = useHomeLayout(layout);
  const {
    activeTaskIds,
    assistantDraft,
    awaitingReply,
    conversationId,
    errorKind,
    groupId,
    locallyAwaitingReply,
    messages,
    pending,
    reply,
    taskTurnFailed,
  } = chat;
  const making = useMemo(
    () =>
      widgets.filter(
        (widget) => isMaking(widget) && widget.asked?.conversationId === conversationId
      ),
    [conversationId, widgets]
  );
  // Each answer is given once: a page the store refused is asked for again by the reader.
  const given = useRef(new Set<string>());
  useEffect(() => {
    if (!groupId || making.length === 0) return undefined;
    const settle = () => {
      const seen = {
        activeTaskIds,
        assistantDraft,
        awaitingReply,
        conversationId,
        errorKind,
        groupId,
        locallyAwaitingReply,
        messages,
        pending,
        reply,
        taskTurnFailed,
      };
      for (const action of widgetAnswers(widgets, seen, uiClock.now())) {
        if (action.type === "widget.made") {
          const asked = making.find(({ id }) => id === action.id)?.asked;
          const once = `${action.id}:${asked?.request}`;
          if (given.current.has(once)) continue;
          given.current.add(once);
        }
        layout.dispatch(action);
      }
    };
    settle();
    const waiting = making.filter(({ asked }) => !asked?.failed);
    if (waiting.length === 0) return undefined;
    const due = Math.min(...waiting.map((widget) => widget.asked!.at + widgetAskLimit));
    return uiClock.after(Math.max(0, due - uiClock.now()), settle);
  }, [
    activeTaskIds,
    assistantDraft,
    awaitingReply,
    conversationId,
    errorKind,
    groupId,
    layout,
    locallyAwaitingReply,
    making,
    messages,
    pending,
    reply,
    taskTurnFailed,
    widgets,
  ]);
}
