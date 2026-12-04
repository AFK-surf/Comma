import {
  createContext,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  type Dispatch,
  type MutableRefObject,
  type ReactNode,
  type SetStateAction,
} from "react";
import { unfilteredInbox, type InboxFilters } from "./inboxFilters";

type InboxFiltersState = readonly [
  InboxFilters,
  Dispatch<SetStateAction<InboxFilters>>,
];

type InboxFiltersContextValue = {
  state: InboxFiltersState;
  workspaceId: MutableRefObject<string | undefined>;
};

const InboxFiltersContext = createContext<InboxFiltersContextValue | undefined>(
  undefined
);

/**
 * The Inbox filters of one authenticated session. The rail unmounts when the
 * reader opens another page and remounts while a list reloads; the filters
 * stay until the reader clears them or the session ends.
 */
export function InboxFiltersProvider({ children }: { children: ReactNode }) {
  const [filters, setFilters] = useState(unfilteredInbox);
  const workspaceId = useRef<string | undefined>(undefined);
  const value = useMemo<InboxFiltersContextValue>(
    () => ({ state: [filters, setFilters] as const, workspaceId }),
    [filters]
  );
  return (
    <InboxFiltersContext.Provider value={value}>
      {children}
    </InboxFiltersContext.Provider>
  );
}

/**
 * The session's Inbox filters. Without a provider they fall back to state
 * local to the caller, which lasts only as long as it stays mounted. That
 * keeps mounts without a session, such as the e2e inbox-performance page,
 * working. A page in the app must sit under `InboxFiltersProvider`.
 */
export function useInboxFilters(): InboxFiltersState {
  const local = useState(unfilteredInbox);
  return useContext(InboxFiltersContext)?.state ?? local;
}

/**
 * Clears workspace-scoped filters (trigger rules) when the Inbox moves to a
 * different workspace, whether switched while open or while on another page.
 */
export function useResetInboxLoopRuleOnWorkspaceChange(
  workspaceId: string | undefined
): void {
  const context = useContext(InboxFiltersContext);
  const localWorkspaceId = useRef<string | undefined>(undefined);
  const previousWorkspaceId = context?.workspaceId ?? localWorkspaceId;
  const setFilters = context?.state[1];

  useEffect(() => {
    if (!workspaceId) return;
    const previous = previousWorkspaceId.current;
    previousWorkspaceId.current = workspaceId;
    if (!previous || previous === workspaceId) return;
    setFilters?.((current) =>
      current.loopRule === undefined ? current : { ...current, loopRule: undefined }
    );
  }, [previousWorkspaceId, setFilters, workspaceId]);
}
