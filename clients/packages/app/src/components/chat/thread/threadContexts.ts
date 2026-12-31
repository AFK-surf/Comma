import { createContext } from "react";
import type { ConversationFileSource } from "../../../runtime-files/fileSources";
import type { UserAvatarProps } from "../../UserAvatar";
import type { ChatMessage, ChatWorkerSession } from "@comma/core/chat";

export type ThreadFileSource = {
  groupId: string;
  conversationId: string;
  open?: ((source: ConversationFileSource) => void) | undefined;
};

type ThreadUserAvatar = Pick<UserAvatarProps, "avatarUrl" | "displayName" | "email"> & {
  currentUserAlias: boolean;
  userId?: string | undefined;
};

export type ThreadReplyActions = {
  hover: (messageId: string) => void;
  leave: (messageId: string) => void;
  reveal: (messageId: string, sourceId: string) => Promise<void>;
  canLoad: boolean;
};

export const ThreadFileSourceContext = createContext<ThreadFileSource | undefined>(
  undefined
);
export const ThreadDefaultActorRoleContext =
  createContext<ChatMessage["actorRole"]>(undefined);
/** In a Task: the maker of the model its Worker runs, whose mark stands for the Worker's messages. */
export const ThreadWorkerVendorContext = createContext<string | undefined>(undefined);
/** What a Task's Worker is called over its messages where it is not "Worker": in a Task together, Comma. */
export const ThreadWorkerNameContext = createContext<string | undefined>(undefined);
export type ThreadWorkerSessionIdentity = Pick<
  ChatWorkerSession,
  "participantId" | "slot" | "label" | "isPrimary" | "runtime" | "model"
>;

/** Active worker sessions on a multi-session Task, for per-message participantId attribution. */
export const ThreadWorkerSessionsContext = createContext<
  readonly ThreadWorkerSessionIdentity[] | undefined
>(undefined);
export const ThreadUserAvatarContext = createContext<ThreadUserAvatar | undefined>(
  undefined
);
// Only identity-stable reply actions travel by context. Each row gets its own
// place in the thread as props (RowRelationshipProps), so a transcript-wide
// layout rebuild re-renders only the rows whose own place changed.
export const ThreadReplyActionsContext = createContext<ThreadReplyActions | undefined>(
  undefined
);

/**
 * Sends a message of the account's own Router chat or Task into a Team Workspace's Task together (the dialog opens);
 * absent where nothing can be sent from (a Task together itself, another person's Group, no Team Workspace).
 */
export type ThreadForward = (message: ChatMessage, source: ThreadFileSource) => void;
export const ThreadForwardContext = createContext<ThreadForward | undefined>(undefined);

/**
 * Slice 1 natural "Edit in Whiteboard" entry for AI-generated images and videos
 * in Task conversations (and External Guest workspaces).
 */
export interface ThreadWhiteboardOpenTarget {
  kind: "image" | "video";
  groupId: string;
  conversationId: string;
  messageId: string;
  attachmentIndex: number;
  fileName: string;
  mimeType?: string | undefined;
  size?: number | undefined;
  blobUuid?: string | null | undefined;
  durationMs?: number | undefined;
  posterPath?: string | undefined;
  video?: HTMLVideoElement | null | undefined;
  resolve?: ((signal?: AbortSignal) => Promise<Blob>) | undefined;
}

export interface ThreadWhiteboardMediaCheckTarget {
  kind: "image" | "video";
  groupId: string;
  conversationId: string;
  messageId: string;
  attachmentIndex: number;
  fileName: string;
  mimeType?: string | undefined;
  blobUuid?: string | null | undefined;
}

export type ThreadWhiteboardOpenFn = ((target: ThreadWhiteboardOpenTarget) => void) & {
  /** Optional per-attachment gate (e.g. External Guest hides "Open in Whiteboard" for unpinned `/task/...` files). */
  canOpenMedia?: (target: ThreadWhiteboardMediaCheckTarget) => boolean;
};
export const ThreadWhiteboardOpenContext = createContext<
  ThreadWhiteboardOpenFn | undefined
>(undefined);

/** Looks up the user message ID for a given `clientRequestId` in the current thread without triggering re-renders. */
export const ThreadRequestMessageIdContext = createContext<
  ((clientRequestId: string) => string | undefined) | undefined
>(undefined);

/**
 * Keeps a message of the transcript mounted while something in it plays, until
 * the returned release. Absent where messages are never unmounted by scrolling.
 */
export const ThreadKeepMessageMountedContext = createContext<
  ((messageId: string) => () => void) | undefined
>(undefined);

export const ComposerDocksVeiledContext = createContext(false);

/** The row under a widget that its host's own actions stand in; the widget puts its proposal's action there. */
export const WidgetActionsRowContext = createContext<HTMLElement | null>(null);
