import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import {
  usePublishSettingsPageHistory,
  type SettingsPageHistory,
} from "./settingsOverlay";

/** A second-level page a category's own state shows, named by the state that owns it. */
type Subpage = { owner: string; page: string; state: unknown };

/** One page open Settings showed: a category, or a second-level page inside it. */
type TrailEntry = { category: string; subpage?: Subpage | undefined };

type Trail = {
  entries: readonly TrailEntry[];
  at: number;
  /** Counts the steps back and forward, which the owners of the pages answer. */
  steps: number;
};

type SettingsPageTrailValue = {
  trail: Trail;
  openCategory: (category: string, options?: { replace?: boolean }) => void;
  report: (
    owner: string,
    category: string,
    page: string | undefined,
    state: unknown
  ) => void;
};

const SettingsPageTrailContext = createContext<SettingsPageTrailValue | undefined>(
  undefined
);

const sameEntry = (a: TrailEntry | undefined, b: TrailEntry) =>
  a !== undefined &&
  a.category === b.category &&
  a.subpage?.owner === b.subpage?.owner &&
  a.subpage?.page === b.subpage?.page;

/**
 * The pages open Settings has shown, and where it is among them: its
 * categories and the second-level pages opened inside them. A page the user
 * opens drops those ahead, as a browser's history does. The window's back and
 * forward step through them while Settings shows.
 */
export function SettingsPageTrailProvider({
  children,
  initialCategory,
}: {
  children: ReactNode;
  initialCategory: string;
}) {
  const [trail, setTrail] = useState<Trail>(() => ({
    entries: [{ category: initialCategory }],
    at: 0,
    steps: 0,
  }));
  const push = useCallback((current: Trail, entry: TrailEntry): Trail => {
    return {
      ...current,
      entries: [...current.entries.slice(0, current.at + 1), entry],
      at: current.at + 1,
    };
  }, []);
  const openCategory = useCallback(
    (category: string, options?: { replace?: boolean }) =>
      setTrail((current) => {
        const shown = current.entries[current.at];
        if (shown?.category === category) return current;
        if (!options?.replace) return push(current, { category });
        const entries = [...current.entries];
        entries[current.at] = { category };
        return { ...current, entries };
      }),
    [push]
  );
  const report = useCallback(
    (owner: string, category: string, page: string | undefined, state: unknown) =>
      setTrail((current) => {
        const shown = current.entries[current.at];
        // A category's state settling while another shows is no navigation.
        if (!shown || shown.category !== category) return current;
        if (page === undefined && shown.subpage?.owner !== owner) return current;
        const entry: TrailEntry =
          page === undefined
            ? { category }
            : { category, subpage: { owner, page, state } };
        if (sameEntry(shown, entry)) {
          // Edits on the page showing are kept for a step back to it.
          if (shown.subpage) shown.subpage.state = state;
          return current;
        }
        // The page's own Back to the page before it is a step back: the page
        // left stays ahead, for forward.
        const before = current.entries[current.at - 1];
        if (sameEntry(before, entry)) {
          if (before?.subpage) before.subpage.state = state;
          return { ...current, at: current.at - 1 };
        }
        return push(current, entry);
      }),
    [push]
  );
  const step = useCallback(
    (by: -1 | 1) =>
      setTrail((current) => {
        const at = current.at + by;
        return at < 0 || at >= current.entries.length
          ? current
          : { ...current, at, steps: current.steps + 1 };
      }),
    []
  );
  const history = useMemo<SettingsPageHistory>(
    () => ({
      canGoBack: trail.at > 0,
      canGoForward: trail.at < trail.entries.length - 1,
      goBack: () => step(-1),
      goForward: () => step(1),
    }),
    [step, trail.at, trail.entries.length]
  );
  usePublishSettingsPageHistory(history);
  const value = useMemo(
    () => ({ openCategory, report, trail }),
    [openCategory, report, trail]
  );

  return (
    <SettingsPageTrailContext.Provider value={value}>
      {children}
    </SettingsPageTrailContext.Provider>
  );
}

/**
 * The category Settings shows; opening another is a step on the trail, and
 * `replace` renames the one showing without a step.
 */
export function useSettingsCategoryTrail(fallback: string) {
  const value = useContext(SettingsPageTrailContext);
  const [local, setLocal] = useState(fallback);
  const shown = value?.trail.entries[value.trail.at]?.category;
  const openCategory = value?.openCategory;
  const open = useCallback(
    (category: string) => {
      if (openCategory) openCategory(category);
      else setLocal(category);
    },
    [openCategory]
  );
  const replace = useCallback(
    (category: string) => {
      if (openCategory) openCategory(category, { replace: true });
      else setLocal(category);
    },
    [openCategory]
  );
  return [shown ?? local, open, replace] as const;
}

/**
 * Puts a category's second-level page on the Settings trail. `page` names the
 * page its state shows (undefined for the category's own rows); a page the
 * state opens or closes is a step on the trail. Back and forward hand the
 * state back through `restore`: the page's state as it was left, or undefined.
 * Outside Settings it does nothing.
 */
export function useSettingsSubpage<State>(
  category: string,
  owner: string,
  page: string | undefined,
  state: State | undefined,
  restore: (state: State | undefined) => void
) {
  const value = useContext(SettingsPageTrailContext);
  const restoreRef = useRef(restore);
  restoreRef.current = restore;
  const answeredSteps = useRef<number | undefined>(undefined);
  // The page a step asked for, until the state shows it: the state this
  // render shows is the one being left, not one to report.
  const asked = useRef<{ page: string | undefined } | undefined>(undefined);
  const trail = value?.trail;
  const steps = trail?.steps;
  const report = value?.report;

  useEffect(() => {
    if (!trail || steps === answeredSteps.current) return;
    answeredSteps.current = steps;
    asked.current = undefined;
    const shown = trail.entries[trail.at];
    if (!shown || shown.category !== category) return;
    const wanted = shown.subpage?.owner === owner ? shown.subpage : undefined;
    if (wanted?.page === page) return;
    asked.current = { page: wanted?.page };
    restoreRef.current(wanted?.state as State | undefined);
  }, [category, owner, page, steps, trail]);

  useEffect(() => {
    if (asked.current) {
      if (asked.current.page !== page) return;
      asked.current = undefined;
    }
    report?.(owner, category, page, state);
  }, [category, owner, page, report, state]);
}
