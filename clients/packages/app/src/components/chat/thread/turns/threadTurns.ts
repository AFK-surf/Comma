import type { ReactNode } from "react";
import type { ResolvedConversationRef } from "@comma/core/chat";
import type { LocalFilePreviewLoader } from "../attachments/useLocalFilePreviews";
import type { ConversationTurn } from "../layout/conversationLayout";
import type { OutgoingPresentations } from "../outgoing/useOutgoingPresentations";
import type {
  ReplyChainState,
  ReplyLinePlace,
  RowRelationshipProps,
} from "../replies/messageRelationships";
import type { ResponseFeedback } from "./ConversationTurnEntries";

/** What every row of one thread renders with: its content source and its actions. */
type ThreadRowBindings = {
  groupId: string;
  live: boolean;
  onAnchorOutgoingTurn: (turnKey: string) => void;
  onDiscard: (clientRequestId: string) => void;
  onOpenConversationRef:
    | ((conversationRef: ResolvedConversationRef) => void)
    | undefined;
  onOutgoingAnimationComplete: (launchId: number) => void;
  onPreviewLocalFile: LocalFilePreviewLoader | undefined;
  onRetry: (clientRequestId: string) => void;
  workspaceId: string;
};

/** What the turn list renders. */
export type ThreadTurnsProps = {
  afterMessages: ReactNode;
  anchoredTailsFor: (turnKey: string) => ReactNode;
  conversationTurns: ConversationTurn[];
  historyBoundaryMessageId: string | undefined;
  lastTurnKey: string | undefined;
  /** The message or draft whose timestamp reads "New". */
  newTimestampId: string | undefined;
  /** Where a reply line runs down through the "New" timestamp's row, if one does. */
  newTimestampReplyLine: ReplyLinePlace | undefined;
  outgoing: Pick<
    OutgoingPresentations,
    "outgoingPresentationByTurnKey" | "outgoingTurnKeys"
  >;
  /** A row's reply-chain highlight, by its message. */
  replyChainState: (messageId?: string) => ReplyChainState;
  responseFeedback: ResponseFeedback | undefined;
  /** A row's place among its neighbours, by its message or draft. */
  rowRelationshipProps: (relationshipId: string | undefined) => RowRelationshipProps;
  rows: ThreadRowBindings;
  /** Suppresses the first entry's timestamp when an origin message above already opened the timestamp. */
  suppressFirstTimestamp?: boolean | undefined;
  visibleTurns: ConversationTurn[];
};
