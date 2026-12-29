import { useLayoutEffect, useSyncExternalStore, type ReactNode } from "react";
import { useCommaAuth } from "../../AuthGate";
import { useActiveWorkspace } from "../../activeWorkspace";
import { SpaceChromeProvider } from "../../shell/SpaceChrome";
import {
  encodeSpaceTheme,
  plainSpaceTheme,
  type SpaceTheme,
} from "../theme/spaceThemeMath";
import {
  readSpaceTheme,
  useHomeLayout,
  useHomeLayoutLoaded,
} from "./homeLayoutAdapter";
import { homeDefaultSpace } from "./homeLayoutModel";
import { useReaderHomeLayout } from "./useReaderHomeLayout";
import { themeOf, useSpaceLook } from "./useSpaceTheme";

/**
 * The theme the window's chrome wears: the Space the reader is in, wherever
 * they are in the app. While Home shows, it says what is on its way or being
 * made, and that goes first.
 */
interface Worn {
  readonly scopeKey: string | null;
  readonly standing: SpaceTheme | undefined;
  readonly shown: SpaceTheme | undefined;
}

/** Account + workspace scoped key so switching accounts/workspaces never leaks colors. */
export const wornThemeStorageKey = (accountKey: string, workspaceId: string) =>
  `comma.home.worn-theme:${accountKey}:${workspaceId}`;

const readStanding = (scopeKey: string | null) => {
  if (!scopeKey) return undefined;
  try {
    return readSpaceTheme(globalThis.localStorage?.getItem(scopeKey) ?? null);
  } catch {
    return undefined;
  }
};

let worn: Worn = { scopeKey: null, standing: undefined, shown: undefined };
const listeners = new Set<() => void>();
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};
function wear(change: Partial<Worn>) {
  worn = { ...worn, ...change };
  for (const listener of listeners) listener();
}
const snapshot = () => worn.shown ?? worn.standing ?? plainSpaceTheme;

/** Current active Space's theme (including live preview/transition), readable by the app shell. */
export const useWornSpaceTheme = (): SpaceTheme =>
  useSyncExternalStore(subscribe, snapshot, snapshot);

/** Home shows a page in `theme`; the chrome around it goes with it. */
export function useShownSpaceTheme(active: boolean, theme: SpaceTheme) {
  useLayoutEffect(() => {
    if (active) wear({ shown: theme });
  }, [active, theme]);
  useLayoutEffect(
    () => (active ? () => wear({ shown: undefined }) : undefined),
    [active]
  );
}

export function WornSpaceChrome({ children }: { children: ReactNode }) {
  const theme = useSyncExternalStore(subscribe, snapshot, snapshot);
  const lookOf = useSpaceLook();
  return <SpaceChromeProvider value={lookOf(theme)}>{children}</SpaceChromeProvider>;
}

/** Follows the Space the reader is in, also while Home is not there. */
export function ActiveSpaceTheme() {
  const { isGuest = false, userId } = useCommaAuth();
  const workspaceId = useActiveWorkspace(!isGuest)?.workspace?.id;
  useLayoutEffect(() => {
    if (isGuest || !userId || !workspaceId) {
      if (worn.scopeKey !== null || worn.standing !== undefined) {
        wear({ scopeKey: null, standing: undefined });
      }
    }
  }, [isGuest, userId, workspaceId]);
  return !isGuest && userId && workspaceId ? (
    <StandingTheme userId={userId} workspaceId={workspaceId} />
  ) : null;
}

function StandingTheme({
  userId,
  workspaceId,
}: {
  userId: string;
  workspaceId: string;
}) {
  const scopeKey = wornThemeStorageKey(userId, workspaceId);
  const { layout } = useReaderHomeLayout(workspaceId, userId);
  const state = useHomeLayout(layout);
  const loaded = useHomeLayoutLoaded(layout);
  const theme = themeOf(
    state.spaces.find((space) => space.id === state.activeSpaceId) ??
      homeDefaultSpace(state)
  );
  useLayoutEffect(() => {
    if (worn.scopeKey !== scopeKey) {
      const cached = readStanding(scopeKey);
      wear({ scopeKey, standing: loaded ? theme : cached });
      if (!loaded) return;
    } else if (!loaded && worn.standing) {
      // Until Core finishes loading, what this workspace wore last is the best there is.
      return;
    } else {
      wear({ standing: theme });
    }
    try {
      globalThis.localStorage?.setItem(
        scopeKey,
        JSON.stringify(encodeSpaceTheme(theme))
      );
    } catch {
      // Storage off: the next start begins in Comma's own ground.
    }
  }, [loaded, scopeKey, theme]);
  return null;
}

/** Where Home draws the grounds of the Spaces on their way past each other: under the whole window. */
let layer: HTMLElement | null = null;
const setLayer = (node: HTMLElement | null) => {
  layer = node;
  for (const listener of listeners) listener();
};
export const SpaceGroundLayer = () => (
  <div className="comma-space-grounds" ref={setLayer} />
);
export const useSpaceGroundLayer = () =>
  useSyncExternalStore(
    subscribe,
    () => layer,
    () => null
  );
