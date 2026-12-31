import type { ChatMessagePart } from "@comma/chat-contract";
import type { SpaceTheme } from "../theme/spaceThemeMath";
import {
  insertWidget,
  widgetPlaces,
  widgetRows,
  type HomeWidgetSize,
  type WidgetPlace,
} from "./widgetGrid";

/**
 * A reader's Home: their Spaces, and the widgets standing in each. Pure: who
 * keeps it (the workspace's store) is the adapter's part (coreHomeLayout.ts).
 *
 * The order of `spaces` is the order shown, and the order of a Space's
 * `widgets` is the order its rows are read in (widgetGrid.ts).
 */

export type HomeBuiltinWidget = "meetings" | "collabs";
export type HomeWidgetKind = "builtin" | "loop_ui" | "schedule_ui" | "custom_ui";
export type HomeDynamicUiPart = Extract<ChatMessagePart, { kind: "dynamic-ui" }>;

export interface HomeSpaceRecord {
  readonly id: string;
  /** Empty for the first Space until the reader names it. */
  readonly name: string;
  readonly icon?: string | undefined;
  readonly theme?: SpaceTheme | undefined;
  readonly isDefault: boolean;
}

export interface HomeWidgetAsk {
  readonly text: string;
  /** The chat message that asks for it, word for word. */
  readonly sent: string;
  /** The id that message is sent under (`clientRequestId`): what the chat and Home both know the request by. */
  readonly request: string;
  readonly at: number;
  /** The Task it was asked in, where the answer comes; Home's chat without it. */
  readonly conversationId?: string | undefined;
  /** The group of that Task: with it Home hears the answer while the Task is closed. */
  readonly groupId?: string | undefined;
  readonly failed?: boolean | undefined;
}

export interface HomeWidgetRecord {
  readonly id: string;
  readonly spaceId: string;
  readonly kind: HomeWidgetKind;
  readonly size: HomeWidgetSize;
  /** On the row of the Regular widget before it. */
  readonly beside?: boolean | undefined;
  readonly title?: string | undefined;
  readonly seedKey?: string | undefined;
  readonly viewRev?: number | undefined;
  readonly builtin?: HomeBuiltinWidget | undefined;
  /** The Loop's or schedule's Task conversation. */
  readonly loopId?: string | undefined;
  /** The backend `loop_id` when bound to a Loop (preserved for `pinWidget` write-back). */
  readonly boundLoopId?: string | undefined;
  /**
   * The page it shows: the store's own copy (`payload`), else the card of the
   * chat message it came with.
   */
  readonly ui?:
    | {
        readonly part: HomeDynamicUiPart;
        readonly groupId: string;
        readonly payload?: Readonly<Record<string, unknown>> | undefined;
      }
    | undefined;
  /** When the page was last new; absent where nobody has said. */
  readonly pageAt?: number | undefined;
  /** The chat message that asked for it. */
  readonly askedBy?: string | undefined;
  /**
   * What the reader asked Comma for. Without `ui` it is still being made, and
   * holds the place the page will take.
   */
  readonly asked?: HomeWidgetAsk | undefined;
  /** What the reader did in its page, as the store has it. */
  readonly answers?: Readonly<Record<string, unknown>> | undefined;
  /** The reader placed it or changed it: it shows also while it has nothing to say. */
  readonly kept?: boolean | undefined;
  /** Taken off Home. */
  readonly removedAt?: number | undefined;
}

/** Asked for, and its page is not there yet. */
export const isMaking = (widget: HomeWidgetRecord) =>
  widget.asked !== undefined && widget.ui === undefined;

export interface HomeLayoutState {
  readonly spaces: readonly HomeSpaceRecord[];
  readonly widgets: readonly HomeWidgetRecord[];
  readonly activeSpaceId: string;
  readonly workspaceId?: string | undefined;
  readonly dismissedLoopConversationIds?: readonly string[] | undefined;
}

export const homeSpaceLimit = 24;
export const homeSpaceWidgetLimit = 64;
export const homeSpaceNameLimit = 40;
export const homeDefaultSpaceId = "home";

/** Deterministic client-generated Space ID matching the backend `hsp_<uuid>` contract. */
export const newSpaceId = () => `hsp_${globalThis.crypto.randomUUID()}`;
/** Deterministic client-generated Widget ID matching the backend `hwg_<uuid>` contract. */
export const newWidgetId = () => `hwg_${globalThis.crypto.randomUUID()}`;

const SHA256_K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
  0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
  0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
  0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
  0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
  0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
  0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
  0xc67178f2,
]);

function sha256Bytes(input: string): Uint8Array {
  const bytes = new TextEncoder().encode(input);
  const bitLen = bytes.length * 8;
  const padLen = ((bytes.length + 9 + 63) >> 6) << 6;
  const buf = new Uint8Array(padLen);
  buf.set(bytes);
  buf[bytes.length] = 0x80;
  const view = new DataView(buf.buffer);
  view.setUint32(padLen - 8, Math.floor(bitLen / 0x1_0000_0000), false);
  view.setUint32(padLen - 4, bitLen >>> 0, false);

  let h0 = 0x6a09e667;
  let h1 = 0xbb67ae85;
  let h2 = 0x3c6ef372;
  let h3 = 0xa54ff53a;
  let h4 = 0x510e527f;
  let h5 = 0x9b05688c;
  let h6 = 0x1f83d9ab;
  let h7 = 0x5be0cd19;
  const w = new Uint32Array(64);

  for (let offset = 0; offset < padLen; offset += 64) {
    for (let i = 0; i < 16; i += 1) {
      w[i] = view.getUint32(offset + i * 4, false);
    }
    for (let i = 16; i < 64; i += 1) {
      const s0 =
        ((w[i - 15]! >>> 7) | (w[i - 15]! << 25)) ^
        ((w[i - 15]! >>> 18) | (w[i - 15]! << 14)) ^
        (w[i - 15]! >>> 3);
      const s1 =
        ((w[i - 2]! >>> 17) | (w[i - 2]! << 15)) ^
        ((w[i - 2]! >>> 19) | (w[i - 2]! << 13)) ^
        (w[i - 2]! >>> 10);
      w[i] = (w[i - 16]! + s0 + w[i - 7]! + s1) >>> 0;
    }
    let a = h0;
    let b = h1;
    let c = h2;
    let d = h3;
    let e = h4;
    let f = h5;
    let g = h6;
    let h = h7;
    for (let i = 0; i < 64; i += 1) {
      const S1 =
        ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
      const ch = (e & f) ^ (~e & g);
      const temp1 = (h + S1 + ch + SHA256_K[i]! + w[i]!) >>> 0;
      const S0 =
        ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const temp2 = (S0 + maj) >>> 0;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) >>> 0;
    }
    h0 = (h0 + a) >>> 0;
    h1 = (h1 + b) >>> 0;
    h2 = (h2 + c) >>> 0;
    h3 = (h3 + d) >>> 0;
    h4 = (h4 + e) >>> 0;
    h5 = (h5 + f) >>> 0;
    h6 = (h6 + g) >>> 0;
    h7 = (h7 + h) >>> 0;
  }

  const out = new Uint8Array(32);
  const outView = new DataView(out.buffer);
  outView.setUint32(0, h0, false);
  outView.setUint32(4, h1, false);
  outView.setUint32(8, h2, false);
  outView.setUint32(12, h3, false);
  outView.setUint32(16, h4, false);
  outView.setUint32(20, h5, false);
  outView.setUint32(24, h6, false);
  outView.setUint32(28, h7, false);
  return out;
}

/**
 * Deterministic SHA-256 UUID v5 for auto-discovered `builtin` and `loop` widgets,
 * identical to the server and Pion clients (`hwg_xxxxxxxx-xxxx-5xxx-8xxx-xxxxxxxxxxxx`).
 */
export function deterministicHomeWidgetId(
  workspaceId: string,
  kind: "builtin" | "loop",
  key: string
): string {
  const hash = sha256Bytes(`comma:home_widget:${workspaceId}:${kind}:${key}`);
  const b = hash.slice(0, 16);
  b[6] = (b[6]! & 0x0f) | 0x50;
  b[8] = (b[8]! & 0x3f) | 0x80;
  const hex = Array.from(b, (v) => v.toString(16).padStart(2, "0")).join("");
  return `hwg_${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

export const emptyHomeLayout: HomeLayoutState = {
  spaces: [{ id: homeDefaultSpaceId, name: "", isDefault: true }],
  widgets: [],
  activeSpaceId: homeDefaultSpaceId,
};

/** The first Space, which stays: the greeting's, and where widgets of a deleted one go. */
export const homeDefaultSpace = (state: Pick<HomeLayoutState, "spaces">) =>
  state.spaces.find((space) => space.isDefault) ?? state.spaces[0]!;

/**
 * `shown`: the widgets the Space shows now, those Home placed by itself among
 * them. The first change to a Space writes them down as seen, so what the
 * reader did not touch does not move.
 */
type Shown = { readonly shown?: readonly HomeWidgetRecord[] | undefined };

export type HomeLayoutAction =
  | {
      readonly type: "space.create";
      readonly id: string;
      readonly name: string;
      readonly icon?: string | undefined;
      readonly theme?: SpaceTheme | undefined;
    }
  | {
      readonly type: "space.update";
      readonly id: string;
      readonly name?: string | undefined;
      readonly icon?: string | null | undefined;
      readonly theme?: SpaceTheme | null | undefined;
    }
  | { readonly type: "space.activate"; readonly id: string }
  | { readonly type: "space.move"; readonly id: string; readonly index: number }
  /** Its widgets go to the end of the first Space. */
  | { readonly type: "space.delete"; readonly id: string }
  /** Takes a deletion back: the Space, and the widgets that stood in it. */
  | {
      readonly type: "space.restore";
      readonly space: HomeSpaceRecord;
      readonly index: number;
      readonly places: readonly WidgetPlace[];
    }
  /**
   * These widgets stand in this Space, in this order and size: a move, a new
   * size, a widget come from another Space or put back after it was removed.
   */
  | (Shown & {
      readonly type: "widgets.arrange";
      readonly spaceId: string;
      readonly places: readonly WidgetPlace[];
      /** Set only by Undo of a removed widget so concurrency merge knows to re-pin it. */
      readonly restore?: HomeWidgetRecord | undefined;
    })
  /** A widget new to Home, on top of its Space, or under all of it (`last`). */
  | (Shown & {
      readonly type: "widget.add";
      readonly widget: HomeWidgetRecord;
      readonly last?: boolean | undefined;
    })
  | (Shown & {
      readonly type: "widget.remove";
      readonly id: string;
      readonly at: number;
    })
  /** Comma made the page the widget was waiting for. */
  | {
      readonly type: "widget.made";
      readonly id: string;
      readonly ui: NonNullable<HomeWidgetRecord["ui"]>;
      readonly askedBy?: string | undefined;
    }
  /**
   * Comma put its page on Home by itself, as `by`: it takes the place held for
   * it, or that of the same page pinned from here.
   */
  | { readonly type: "widget.taken"; readonly id: string; readonly by: string }
  /** It could not be made. A failure of an earlier `request` than the one that stands says nothing. */
  | {
      readonly type: "widget.failed";
      readonly id: string;
      readonly request: string;
    }
  /** It is asked for now, as a request of its own: again, or once what it waited for is there. */
  | {
      readonly type: "widget.ask";
      readonly id: string;
      readonly at: number;
      readonly request: string;
    };

export const cleanSpaceName = (name: string) =>
  Array.from(name.replace(/\s+/g, " ").trim()).slice(0, homeSpaceNameLimit).join("");

const standsIn = (spaceId: string) => (widget: HomeWidgetRecord) =>
  widget.spaceId === spaceId && widget.removedAt === undefined;

/** Nothing more can stand in this Space. */
export const homeSpaceIsFull = ({ widgets }: HomeLayoutState, spaceId: string) =>
  widgets.filter(standsIn(spaceId)).length >= homeSpaceWidgetLimit;

/** The state with every widget of `shown` written down, in the order shown. */
function writeDown(state: HomeLayoutState, { shown }: Shown): HomeLayoutState {
  if (!shown?.length) return state;
  const known = new Set(state.widgets.map((widget) => widget.id));
  const missing = shown.filter((widget) => !known.has(widget.id));
  return missing.length ? { ...state, widgets: [...state.widgets, ...missing] } : state;
}

function arrange(
  state: HomeLayoutState,
  spaceId: string,
  places: readonly WidgetPlace[]
): HomeLayoutState {
  if (!state.spaces.some((space) => space.id === spaceId)) return state;
  const known = new Map(state.widgets.map((widget) => [widget.id, widget]));
  const listed = new Set<string>();
  const arranged: HomeWidgetRecord[] = [];
  for (const { beside, id, size } of places) {
    const widget = known.get(id);
    if (!widget || listed.has(id)) continue;
    listed.add(id);
    const { beside: _, removedAt: __, ...rest } = widget;
    arranged.push({
      ...rest,
      spaceId,
      size,
      ...(beside ? { beside } : {}),
      // Only what the reader moved, sized or put back is theirs to keep.
      ...(widget.kept ||
      widget.spaceId !== spaceId ||
      widget.size !== size ||
      widget.removedAt !== undefined
        ? { kept: true }
        : {}),
    });
  }
  // A widget of the Space that is not listed (removed, or with nothing to say
  // now) keeps its place after the one it followed.
  let before: string | undefined;
  for (const widget of state.widgets) {
    if (widget.spaceId !== spaceId) continue;
    if (!listed.has(widget.id)) {
      let at = arranged.findIndex((item) => item.id === before) + 1;
      while (arranged[at]?.beside) at += 1;
      const { beside: _, ...rest } = widget;
      arranged.splice(at, 0, rest);
    }
    before = widget.id;
  }
  if (arranged.filter(standsIn(spaceId)).length > homeSpaceWidgetLimit) return state;
  return {
    ...state,
    widgets: [
      ...state.widgets.filter(
        (widget) => widget.spaceId !== spaceId && !listed.has(widget.id)
      ),
      ...arranged,
    ],
  };
}

export function reduceHomeLayout(
  state: HomeLayoutState,
  action: HomeLayoutAction
): HomeLayoutState {
  switch (action.type) {
    case "space.create": {
      const name = cleanSpaceName(action.name);
      if (!name || state.spaces.length >= homeSpaceLimit) return state;
      if (state.spaces.some((space) => space.id === action.id)) return state;
      const space: HomeSpaceRecord = {
        id: action.id,
        name,
        isDefault: false,
        ...(action.icon ? { icon: action.icon } : {}),
        ...(action.theme ? { theme: action.theme } : {}),
      };
      return { ...state, spaces: [...state.spaces, space], activeSpaceId: space.id };
    }
    case "space.update": {
      const index = state.spaces.findIndex((space) => space.id === action.id);
      const before = state.spaces[index];
      if (!before) return state;
      const name =
        action.name === undefined ? before.name : cleanSpaceName(action.name);
      // Only the first Space does without a name: it shows the greeting.
      if (!name && !before.isDefault) return state;
      const icon = action.icon === undefined ? before.icon : action.icon;
      const theme = action.theme === undefined ? before.theme : action.theme;
      return {
        ...state,
        spaces: state.spaces.with(index, {
          id: before.id,
          name,
          isDefault: before.isDefault,
          ...(icon ? { icon } : {}),
          ...(theme ? { theme } : {}),
        }),
      };
    }
    case "space.activate":
      return action.id === state.activeSpaceId ||
        !state.spaces.some((space) => space.id === action.id)
        ? state
        : { ...state, activeSpaceId: action.id };
    case "space.move": {
      const moved = state.spaces.find((space) => space.id === action.id);
      if (!moved) return state;
      const spaces = state.spaces
        .filter((space) => space !== moved)
        .toSpliced(Math.max(0, action.index), 0, moved);
      return spaces.every((space, index) => space === state.spaces[index])
        ? state
        : { ...state, spaces };
    }
    case "space.delete": {
      const index = state.spaces.findIndex((space) => space.id === action.id);
      const deleted = state.spaces[index];
      const home = homeDefaultSpace(state);
      if (!deleted || deleted === home) return state;
      const spaces = state.spaces.toSpliced(index, 1);
      return {
        spaces,
        // The Space beside it takes its place: the next one, else the one before.
        activeSpaceId:
          state.activeSpaceId === deleted.id
            ? (spaces[index] ?? spaces[index - 1]!).id
            : state.activeSpaceId,
        widgets: [
          ...state.widgets.filter((widget) => widget.spaceId !== deleted.id),
          ...state.widgets
            .filter((widget) => widget.spaceId === deleted.id)
            .map((widget) => ({ ...widget, spaceId: home.id })),
        ],
      };
    }
    case "space.restore": {
      const { index, places, space } = action;
      if (state.spaces.length >= homeSpaceLimit) return state;
      if (state.spaces.some((item) => item.id === space.id)) return state;
      return arrange(
        {
          ...state,
          spaces: state.spaces.toSpliced(index, 0, space),
          activeSpaceId: space.id,
        },
        space.id,
        places
      );
    }
    case "widgets.arrange":
      return arrange(writeDown(state, action), action.spaceId, action.places);
    case "widget.add": {
      const { widget } = action;
      const known = writeDown(state, action);
      const there = known.widgets.find((item) => item.id === widget.id);
      if (there && standsIn(widget.spaceId)(there)) return state;
      const { beside: _, removedAt: __, ...added } = widget;
      const others = known.widgets.filter((item) => item !== there);
      const beneath = others.filter(standsIn(widget.spaceId));
      if (beneath.length >= homeSpaceWidgetLimit) return state;
      return arrange(
        { ...known, widgets: [...others, { ...added, kept: true }] },
        widget.spaceId,
        widgetPlaces(
          action.last
            ? [...widgetRows(beneath), [widget]]
            : insertWidget(widgetRows(beneath), widget)
        )
      );
    }
    case "widget.remove": {
      const known = writeDown(state, action);
      const index = known.widgets.findIndex((widget) => widget.id === action.id);
      const widget = known.widgets[index];
      if (!widget || widget.removedAt !== undefined) return state;
      // Nothing was made yet: there is no page to keep.
      if (isMaking(widget))
        return { ...known, widgets: known.widgets.toSpliced(index, 1) };
      return {
        ...known,
        widgets: known.widgets.with(index, { ...widget, removedAt: action.at }),
      };
    }
    case "widget.made": {
      const index = state.widgets.findIndex((widget) => widget.id === action.id);
      const widget = state.widgets[index];
      if (!widget?.asked || widget.ui) return state;
      const { asked, ...rest } = widget;
      const { askedBy, ui } = action;
      return {
        ...state,
        widgets: state.widgets.with(index, {
          ...rest,
          title: ui.part.title ?? widget.title ?? asked.text,
          ui,
          ...(askedBy ? { askedBy } : {}),
        }),
      };
    }
    case "widget.taken": {
      const held = state.widgets.find((widget) => widget.id === action.id);
      if (!held || held.removedAt !== undefined || held.id === action.by) return state;
      if (!state.widgets.some((widget) => widget.id === action.by)) return state;
      const { spaceId } = held;
      const without = {
        ...state,
        // One being made is on this device alone.
        widgets: isMaking(held)
          ? state.widgets.filter((widget) => widget !== held)
          : state.widgets.map((widget) =>
              widget === held ? { ...held, removedAt: 0 } : widget
            ),
      };
      const standing = state.widgets.filter(
        (widget) => widget.id !== action.by && standsIn(spaceId)(widget)
      );
      return arrange(
        without,
        spaceId,
        widgetPlaces(widgetRows(standing)).map((place) =>
          place.id === held.id ? { ...place, id: action.by } : place
        )
      );
    }
    case "widget.failed":
    case "widget.ask": {
      const index = state.widgets.findIndex((widget) => widget.id === action.id);
      const widget = state.widgets[index];
      if (!widget?.asked || widget.ui) return state;
      const { at, request } = action.type === "widget.ask" ? action : widget.asked;
      if (action.type === "widget.failed" && request !== action.request) return state;
      // An old failure is over.
      const { failed: _, ...rest } = widget.asked;
      // Home asks again in its own chat: the answer comes there, not in the Task.
      const { conversationId: ___, groupId: ____, ...own } = rest;
      const asked = action.type === "widget.ask" ? own : rest;
      return {
        ...state,
        widgets: state.widgets.with(index, {
          ...widget,
          asked: {
            ...asked,
            at,
            request,
            ...(action.type === "widget.failed" ? { failed: true } : {}),
          },
        }),
      };
    }
  }
}

/** What Home may place by itself: a Loop or schedule running now. */
export interface HomeLoopSource {
  readonly id: string;
  readonly scheduled: boolean;
}

/** In the order Home places them; the Loops it finds come after. */
export const homeBuiltinWidgets: readonly HomeBuiltinWidget[] = ["meetings", "collabs"];
export const homeBuiltinId = (builtin: HomeBuiltinWidget) => `builtin-${builtin}`;

export const homeBuiltinWidget = (
  builtin: HomeBuiltinWidget,
  spaceId: string,
  workspaceId = ""
): HomeWidgetRecord => ({
  id: workspaceId
    ? deterministicHomeWidgetId(workspaceId, "builtin", builtin)
    : homeBuiltinId(builtin),
  spaceId,
  kind: "builtin",
  size: "large",
  builtin,
});

export const homeLoopWidget = (
  loop: HomeLoopSource,
  spaceId: string,
  workspaceId = ""
): HomeWidgetRecord => ({
  id: workspaceId
    ? deterministicHomeWidgetId(workspaceId, "loop", loop.id)
    : `loop-${loop.id}`,
  spaceId,
  kind: loop.scheduled ? "schedule_ui" : "loop_ui",
  size: "small",
  loopId: loop.id,
});

/** How many Loops come to Home by themselves; more are a Tasks page's matter. */
const loopsPlaced = 6;

/**
 * The widgets of each Space: those written down, then, in the first Space,
 * what Home places by itself (its own widgets and the running Loops the reader
 * neither placed nor removed). A Loop that is gone and left no page is not
 * shown.
 */
export function resolveHomeWidgets(
  state: HomeLayoutState,
  loops: readonly HomeLoopSource[]
): ReadonlyMap<string, readonly HomeWidgetRecord[]> {
  const bySpace = new Map<string, HomeWidgetRecord[]>(
    state.spaces.map((space) => [space.id, []])
  );
  const running = new Set(loops.map((loop) => loop.id));
  const known = new Set<string>(state.dismissedLoopConversationIds ?? []);
  for (const widget of state.widgets) {
    known.add(widget.id);
    if (widget.builtin !== undefined) {
      known.add(homeBuiltinId(widget.builtin));
      if (state.workspaceId) {
        known.add(
          deterministicHomeWidgetId(state.workspaceId, "builtin", widget.builtin)
        );
      }
    }
    if (widget.loopId !== undefined) known.add(widget.loopId);
    if (widget.boundLoopId !== undefined) known.add(widget.boundLoopId);
    if (widget.ui?.part.originTaskId) known.add(widget.ui.part.originTaskId);
    if (widget.removedAt !== undefined) continue;
    if (widget.loopId !== undefined && !widget.ui && !running.has(widget.loopId))
      continue;
    bySpace.get(widget.spaceId)?.push(widget);
  }
  const home = homeDefaultSpace(state);
  const placed = bySpace.get(home.id);
  if (placed) {
    const ws = state.workspaceId ?? "";
    const own = homeBuiltinWidgets.map((builtin) =>
      homeBuiltinWidget(builtin, home.id, ws)
    );
    const arrivals = loops
      .filter((loop) => !known.has(loop.id))
      .map((loop) => homeLoopWidget(loop, home.id, ws))
      .slice(0, loopsPlaced);
    placed.push(
      ...own.filter(
        (widget) => !known.has(widget.id) && !known.has(homeBuiltinId(widget.builtin!))
      ),
      ...arrivals
    );
  }
  return bySpace;
}

/**
 * Builtin and Loop candidates for "Ready to add +" that are not already placed
 * in any Space — deduplicated by id, builtin type, and orthogonal loopId.
 */
export function readyHomeWidgets(
  placedWidgets: readonly HomeWidgetRecord[],
  spaceId: string,
  loops: readonly HomeLoopSource[],
  workspaceId = ""
): HomeWidgetRecord[] {
  const placedIds = new Set(placedWidgets.map((w) => w.id));
  const placedBuiltins = new Set(
    placedWidgets
      .map((w) => w.builtin)
      .filter((b): b is HomeBuiltinWidget => b !== undefined)
  );
  const placedLoops = new Set<string>();
  for (const w of placedWidgets) {
    if (w.loopId) placedLoops.add(w.loopId);
    if (w.boundLoopId) placedLoops.add(w.boundLoopId);
    if (w.ui?.part.originTaskId) placedLoops.add(w.ui.part.originTaskId);
  }
  return [
    ...homeBuiltinWidgets.map((builtin) =>
      homeBuiltinWidget(builtin, spaceId, workspaceId)
    ),
    ...loops.map((loop) => homeLoopWidget(loop, spaceId, workspaceId)),
  ].filter(
    (widget) =>
      !placedIds.has(widget.id) &&
      (widget.builtin === undefined || !placedBuiltins.has(widget.builtin)) &&
      (widget.loopId === undefined || !placedLoops.has(widget.loopId))
  );
}
