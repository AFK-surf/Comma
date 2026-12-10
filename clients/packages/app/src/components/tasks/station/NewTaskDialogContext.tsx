import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useState,
  type ReactNode,
} from "react";
import { useCall } from "@comma/core-client";
import { useActiveWorkspaceId } from "../../activeWorkspace";
import { useCommaAuth, useIsGuestSession } from "../../auth-context";
import { readNewTaskChoice } from "./newTaskChoice";
import {
  dismissTaskToasts,
  NewStationTaskDialog,
  SANDBOX,
} from "./NewStationTaskDialog";

type NewTaskCreated = { conversationId: string; groupId: string };

type NewTaskOpenOptions = {
  onCreated?: (task: NewTaskCreated) => void;
  requestTo?: string;
};

type NewTaskDialogContextValue = {
  /** A Task can be made now: the app works in a workspace. */
  available: boolean;
  /**
   * Opens the New Task panel on any page: in `workspace` when a page names the
   * one it shows, else in the workspace the app works in. With `requestTo` (a
   * request target's grant) it opens as a New request to it.
   */
  open: (workspace?: string, options?: NewTaskOpenOptions) => void;
};

const NewTaskDialogContext = createContext<NewTaskDialogContextValue | null>(null);

/**
 * Hosts the New Task panel for the whole window, so the Tasks page's button,
 * the New Task shortcut and the application menu open the same panel. A guest
 * Session has no Tasks: it never opens.
 */
export function NewTaskDialogProvider({ children }: { children: ReactNode }) {
  const guest = useIsGuestSession();
  const workspace = useActiveWorkspaceId(!guest);
  const [openIn, setOpenIn] = useState<{
    workspace: string;
    onCreated?: (task: NewTaskCreated) => void;
    requestTo?: string;
    initialText?: string;
  }>();
  const { userId } = useCommaAuth();
  // Another account is current: the toasts of the last one's Tasks go.
  useEffect(() => dismissTaskToasts, [userId]);
  const available = !guest && !!workspace;
  const call = useCall();
  // Where the person last made a Code Task here, its repositories are read once the app works in the workspace, not
  // when the panel opens. Anyone else costs GitHub no request.
  useEffect(() => {
    if (available && workspace && readNewTaskChoice(workspace)?.machine === SANDBOX)
      void call("coding.prefetchRepos", { workspaceId: workspace }).catch(
        () => undefined
      );
  }, [available, call, workspace]);
  const open = useCallback(
    (shown?: string, options?: NewTaskOpenOptions) => {
      const target = guest ? undefined : (shown ?? workspace);
      if (!target) return;
      setOpenIn({ workspace: target, ...options });
    },
    [guest, workspace]
  );
  const value = useMemo(() => ({ available, open }), [available, open]);
  return (
    <NewTaskDialogContext.Provider value={value}>
      {children}
      {openIn ? (
        <NewStationTaskDialog
          // Opened again for another target, it starts over.
          key={`${openIn.workspace}\t${openIn.requestTo ?? ""}\t${openIn.initialText ?? ""}`}
          onClose={() => setOpenIn(undefined)}
          initialText={openIn.initialText}
          onCreated={openIn.onCreated}
          onEditFailed={(text) =>
            setOpenIn({ workspace: openIn.workspace, initialText: text })
          }
          requestTo={openIn.requestTo}
          workspace={openIn.workspace}
        />
      ) : null}
    </NewTaskDialogContext.Provider>
  );
}

const unavailable: NewTaskDialogContextValue = {
  available: false,
  open: () => {},
};

/** The window's New Task panel; outside the provider it is never available. */
export function useNewTaskDialog(): NewTaskDialogContextValue {
  return useContext(NewTaskDialogContext) ?? unavailable;
}
