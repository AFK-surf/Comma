import { useTopicSelect } from "@comma/core-client";
import { classifyMeetingMessage } from "../thread/rows/meetingMessageCopy";
import { forwardPreview, type ChatMessage } from "@comma/core/chat";
import { useCommaMessages } from "@comma/i18n/react";
import { PeopleGroupIcon } from "@comma/ui/components/icons";
import { Tooltip } from "@comma/ui/components/tooltip";
import {
  memo,
  useCallback,
  useContext,
  useMemo,
  useState,
  type ReactNode,
} from "react";
import { Button as AriaButton } from "react-aria-components";
import {
  ThreadFileSourceContext,
  ThreadForwardContext,
  type ThreadFileSource,
} from "../thread/threadContexts";
import {
  ForwardToCollaborationDialog,
  type ForwardSource,
} from "./ForwardToCollaborationDialog";

/**
 * Whether a message of `workspaceId`'s Group `groupId` can be sent into a Task together: the Group is the account's
 * own Workspace's (its Router chat and Tasks, never a Task together, which runs in a Group of its own), and a Team
 * Workspace is there to send into (the Workspace itself, or from the person's own Workspace one of theirs).
 */
function useCanForwardFrom(workspaceId: string, groupId: string): boolean {
  return useTopicSelect({ topic: "workspaces" }, (value) => {
    const list = value?.workspaces ?? [];
    const from = list.find((workspace) => workspace.id === workspaceId);
    if (!from || from.groupId !== groupId || from.kind === "guest") return false;
    return from.kind === "team" || list.some((workspace) => workspace.kind === "team");
  });
}

/** Gives a thread's rows "Send to collaboration…" where it applies, and shows its dialog. */
export function MessageForwarding({
  children,
  groupId,
  workspaceId,
}: {
  children: ReactNode;
  groupId: string;
  workspaceId: string;
}) {
  const allowed = useCanForwardFrom(workspaceId, groupId);
  const [source, setSource] = useState<ForwardSource | null>(null);
  const open = useCallback(
    (message: ChatMessage, from: ThreadFileSource) => {
      const preview = forwardPreview(message);
      if (!preview) return;
      setSource({
        workspaceId,
        groupId: from.groupId,
        conversationId: from.conversationId,
        messageId: message.messageId,
        preview,
      });
    },
    [workspaceId]
  );
  const close = useCallback(() => setSource(null), []);
  return (
    <ThreadForwardContext.Provider value={allowed ? open : undefined}>
      {children}
      {source ? <ForwardToCollaborationDialog onClose={close} source={source} /> : null}
    </ThreadForwardContext.Provider>
  );
}

/**
 * Opens the send of `message` into a Task together, or undefined where it cannot go: a surface without it, a system
 * line, a message still sending, one that carries nothing that would arrive.
 */
export function useMessageForward(
  message: ChatMessage | undefined
): (() => void) | undefined {
  const forward = useContext(ThreadForwardContext);
  const source = useContext(ThreadFileSourceContext);
  const sendable = useMemo(
    () =>
      Boolean(
        message &&
        forward &&
        source &&
        classifyMeetingMessage(message) !== "recording_instructions" &&
        forwardPreview(message)
      ),
    [forward, message, source]
  );
  return useMemo(
    () =>
      sendable && message && forward && source
        ? () => forward(message, source)
        : undefined,
    [forward, message, sendable, source]
  );
}

/** The message's "Send to collaboration…" beside its Copy. */
export const MessageForwardButton = memo(function MessageForwardButton({
  onPress,
}: {
  onPress: () => void;
}) {
  const m = useCommaMessages();
  return (
    <Tooltip content={m.chat_forward_collaboration()} placement="bottom">
      <AriaButton
        aria-label={m.chat_forward_collaboration()}
        className="comma-chat-message-action-button"
        data-no-press-feedback
        data-testid="chat-message-forward"
        onPress={onPress}
        type="button"
      >
        <PeopleGroupIcon aria-hidden className="size-4" />
      </AriaButton>
    </Tooltip>
  );
});
