import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { useRouter } from "@tanstack/react-router";
import { useTopic } from "@comma/core-client";
import {
  usePersonalMeetingBotEnabled,
  useWorkspacePreference,
} from "../activeWorkspace";
import { openTaskTarget } from "../tasks/openTaskTarget";
import { PersonalMeetingJoinDialog } from "./PersonalMeetingJoinDialog";

interface PersonalMeetingJoinContextValue {
  openJoinDialog: () => void;
}

const PersonalMeetingJoinContext =
  createContext<PersonalMeetingJoinContextValue | null>(null);

export function PersonalMeetingJoinProvider({ children }: { children: ReactNode }) {
  const [open, setOpen] = useState(false);
  const router = useRouter({ warn: false });
  const flagEnabled = usePersonalMeetingBotEnabled();
  const prefer = useWorkspacePreference();
  const { value } = useTopic(
    flagEnabled && prefer !== undefined ? { topic: "personalMeetings", prefer } : null
  );
  const seenRequestRef = useRef(value?.joinRequestId ?? 0);

  useEffect(() => {
    if (!flagEnabled) {
      setOpen(false);
      return;
    }
    const reqId = value?.joinRequestId ?? 0;
    if (reqId > seenRequestRef.current) {
      seenRequestRef.current = reqId;
      if (value?.supported) setOpen(true);
    }
  }, [flagEnabled, value?.joinRequestId, value?.supported]);

  const openJoinDialog = useCallback(() => {
    if (!flagEnabled) return;
    setOpen(true);
  }, [flagEnabled]);

  const handleOpenTask = useCallback(
    (target: { workspaceId: string; groupId: string; conversationId: string }) => {
      if (!router) return;
      void router.navigate(openTaskTarget(target));
    },
    [router]
  );

  return (
    <PersonalMeetingJoinContext.Provider value={{ openJoinDialog }}>
      {children}
      <PersonalMeetingJoinDialog
        open={open}
        onOpenChange={setOpen}
        onOpenTask={handleOpenTask}
      />
    </PersonalMeetingJoinContext.Provider>
  );
}

export function useOptionalPersonalMeetingJoin() {
  return useContext(PersonalMeetingJoinContext);
}
