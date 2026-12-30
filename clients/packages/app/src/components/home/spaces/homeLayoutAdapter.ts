import { useSyncExternalStore } from "react";
import { decodeSpaceTheme } from "../theme/spaceThemeMath";
import {
  emptyHomeLayout,
  reduceHomeLayout,
  type HomeLayoutAction,
  type HomeLayoutState,
} from "./homeLayoutModel";

/**
 * Who keeps a reader's Home layout. The view reads `state` and sends actions;
 * it does not know where they go.
 */
export interface HomeLayoutAdapter {
  /**
   * Whose Home it is, is known. Where it is not there is nothing to keep a
   * change in: the view offers none, and one that comes all the same is refused.
   */
  readonly ready: boolean;
  state(): HomeLayoutState;
  /** What the store says is known; until then `state` says nothing of the reader. */
  loaded(): boolean;
  dispatch(action: HomeLayoutAction): void;
  /** What the reader did in a widget's page, all of it: it goes where Comma reads it. */
  keepAnswers(id: string, answers: Readonly<Record<string, unknown>>): void;
  /** Triggers a silent in-place refresh for a widget (no main chat message). */
  refreshWidget?(id: string): Promise<void>;
  /** Widget IDs currently refreshing in place. */
  refreshingIds?(): ReadonlySet<string>;
  subscribe(listener: () => void): () => void;
  /** Hears of a change that could not be kept, after it was taken back. */
  onRefused(listener: () => void): () => void;
}

const unreadyRefusals = new Set<() => void>();
/** Home before its reader or workspace is known. It keeps nothing, and says so. */
export const unreadyHomeLayout: HomeLayoutAdapter = {
  ready: false,
  state: () => emptyHomeLayout,
  loaded: () => false,
  dispatch(action) {
    if (reduceHomeLayout(emptyHomeLayout, action) === emptyHomeLayout) return;
    for (const listener of unreadyRefusals) listener();
  },
  keepAnswers: () => {},
  subscribe: () => () => {},
  onRefused(listener) {
    unreadyRefusals.add(listener);
    return () => void unreadyRefusals.delete(listener);
  },
};

/** One that lasts as long as it is held: for a Home shown on its own, without a store. */
export function createMemoryHomeLayout(
  initial: HomeLayoutState = emptyHomeLayout
): HomeLayoutAdapter {
  let state = initial;
  const listeners = new Set<() => void>();
  return {
    ready: true,
    state: () => state,
    loaded: () => true,
    dispatch(action) {
      const next = reduceHomeLayout(state, action);
      if (next === state) return;
      state = next;
      for (const listener of listeners) listener();
    },
    keepAnswers: () => {},
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    onRefused: () => () => {},
  };
}

/** A theme kept by itself; none for text that is not one. */
export function readSpaceTheme(text: string | null) {
  try {
    return text ? decodeSpaceTheme(JSON.parse(text)) : undefined;
  } catch {
    return undefined;
  }
}

/** One reader's Home in one workspace. */
export const homeLayoutKey = (workspaceId: string, userId: string) =>
  `comma.home.layout:${workspaceId}:${userId}`;

const emptyRefreshingIds: ReadonlySet<string> = new Set();

export function useHomeLayout(adapter: HomeLayoutAdapter): HomeLayoutState {
  return useSyncExternalStore(adapter.subscribe, adapter.state, adapter.state);
}
export const useHomeLayoutLoaded = (adapter: HomeLayoutAdapter) =>
  useSyncExternalStore(adapter.subscribe, adapter.loaded, adapter.loaded);
export function useHomeRefreshingIds(adapter: HomeLayoutAdapter): ReadonlySet<string> {
  const getSnapshot = () => adapter.refreshingIds?.() ?? emptyRefreshingIds;
  return useSyncExternalStore(adapter.subscribe, getSnapshot, getSnapshot);
}
