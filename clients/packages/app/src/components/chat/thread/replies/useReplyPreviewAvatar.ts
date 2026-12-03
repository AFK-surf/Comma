import { useContext, useMemo } from "react";
import type { CommaConversationKind } from "@comma/core/api-schemas";
import { CommaAuthContext } from "../../../auth-context";
import { useProfileAvatarUrl } from "../../../useProfileAvatarUrl";
import type { ChatMessage } from "@comma/core/chat";
import type { MessageReply } from "./messageRelationships";

export function useReplyPreviewAvatar({
  conversationKind,
  defaultAssistantActorRole,
  messageById,
  replies,
}: {
  conversationKind: CommaConversationKind;
  defaultAssistantActorRole: ChatMessage["actorRole"];
  messageById: ReadonlyMap<string, ChatMessage>;
  replies: ReadonlyMap<string, MessageReply>;
}) {
  const auth = useContext(CommaAuthContext);
  // One profile image request per transcript, shared by all its user previews.
  const hasUserReplyPreview =
    defaultAssistantActorRole !== "router" &&
    [...replies.values()].some((reply) => {
      if (reply.presentation !== "preview") return false;
      const loadedTarget = messageById.get(reply.targetId);
      if (loadedTarget) return loadedTarget.role === "user";
      const source = messageById.get(reply.messageId);
      return (
        source?.replyPreview?.messageId === reply.targetId &&
        source.replyPreview.role === "user"
      );
    });
  const userAvatarUrl = useProfileAvatarUrl(
    hasUserReplyPreview ? auth?.avatarRevision : undefined
  );
  return useMemo(
    () =>
      auth
        ? {
            ...(userAvatarUrl ? { avatarUrl: userAvatarUrl } : {}),
            displayName: auth.userDisplayName,
            email: auth.userEmail,
            currentUserAlias: conversationKind === "user_chat",
            userId: auth.userId,
          }
        : undefined,
    [auth, conversationKind, userAvatarUrl]
  );
}
