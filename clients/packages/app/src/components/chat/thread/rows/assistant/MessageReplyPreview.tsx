import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { toast } from "@comma/ui/components/toast";
import { memo, useContext, useState } from "react";
import { meetingExcerpt } from "@comma/i18n";
import type { ChatReplyPreview } from "@comma/chat-contract";
import type { ChatMessage } from "@comma/core/chat";
import { CommaAuthContext } from "../../../../auth-context";
import { usePersonName } from "../../../../people/usePersonName";
import { replyExcerpt } from "../../replies/replyExcerpt";
import {
  ThreadDefaultActorRoleContext,
  ThreadReplyActionsContext,
  ThreadWorkerNameContext,
} from "../../threadContexts";
import { MessageAvatar } from "../MessageAvatar";
import { useRouterThreadHost } from "../../../../router-threads/routerThreadHost";

// Memoized: inside a streaming row it would otherwise render for every
// revision of text it does not show.
export const MessageReplyPreview = memo(function MessageReplyPreview({
  preferQuestion = false,
  preview,
  sourceId,
  target,
  targetId,
  threadRootId,
  variant = "assistant",
}: {
  /** Prefer a question card's prompt over surrounding prose when citing that card. */
  preferQuestion?: boolean | undefined;
  /** Compact server excerpt used when `target` is outside the loaded window. */
  preview?: ChatReplyPreview | undefined;
  sourceId: string;
  /** Absent when the target is not loaded in this transcript. */
  target: ChatMessage | undefined;
  targetId: string;
  /** The Router thread the quoting message belongs to: in a Router chat, pressing the quote opens that thread. */
  threadRootId?: string | undefined;
  variant?: "assistant" | "user" | undefined;
}) {
  const threadHost = useRouterThreadHost();
  const openThread = threadRootId && threadHost ? threadHost.open : undefined;
  const context = useContext(ThreadReplyActionsContext);
  const defaultRole = useContext(ThreadDefaultActorRoleContext);
  const collaborative = Boolean(useContext(ThreadWorkerNameContext));
  const auth = useContext(CommaAuthContext);
  const locale = useCommaLocale();
  const messagesApi = useCommaMessages();
  const [loading, setLoading] = useState(false);
  const avatarSource = target ?? preview;
  const showAvatar = variant !== "user" && defaultRole !== "router";
  const otherWriter =
    avatarSource?.role === "user" &&
    avatarSource.createdBy &&
    avatarSource.createdBy !== "current" &&
    avatarSource.createdBy !== auth?.userId
      ? avatarSource.createdBy
      : undefined;
  const guestWriter = otherWriter?.startsWith("guest:") ?? false;
  const namedWriter = guestWriter || Boolean(avatarSource?.authorName);
  const resolvedOtherName =
    usePersonName(namedWriter ? undefined : otherWriter) ?? avatarSource?.authorName;
  const authorLabel =
    avatarSource?.role === "user"
      ? otherWriter
        ? (resolvedOtherName ?? messagesApi.people_member_unnamed())
        : collaborative
          ? messagesApi.people_member_you_tag()
          : undefined
      : undefined;
  const text = target
    ? replyExcerpt(target, messagesApi, { preferQuestion })
    : preview
      ? meetingExcerpt(preview.text, locale) ||
        preview.attachmentName?.trim() ||
        messagesApi.chat_reply_attachment()
      : context?.canLoad
        ? messagesApi.chat_reply_load_earlier()
        : messagesApi.chat_reply_unavailable();
  return (
    <button
      className="comma-chat-reply-preview"
      type="button"
      data-reply-preview-target={targetId}
      data-reply-preview-variant={variant === "user" ? "user" : undefined}
      data-preview-avatar-hidden={!showAvatar || undefined}
      aria-label={messagesApi.chat_reply_view({
        message: authorLabel ? `${authorLabel}: ${text}` : text,
      })}
      disabled={loading || (!openThread && !target && !context?.canLoad)}
      aria-busy={loading || undefined}
      onPointerEnter={(event) => {
        if (
          event.pointerType !== "touch" &&
          window.matchMedia("(hover: hover) and (pointer: fine)").matches
        )
          context?.hover(sourceId);
      }}
      onPointerLeave={() => context?.leave(sourceId)}
      onFocus={(event) => {
        if (event.currentTarget.matches(":focus-visible")) context?.hover(sourceId);
      }}
      onBlur={() => context?.leave(sourceId)}
      onClick={async () => {
        if (openThread && threadRootId) {
          openThread(threadRootId, { intent: "browse", messageId: sourceId });
          return;
        }
        setLoading(true);
        try {
          await context?.reveal(targetId, sourceId);
        } catch (error) {
          if (!(error instanceof DOMException && error.name === "AbortError")) {
            toast.error(messagesApi.chat_reply_load_failed());
          }
        } finally {
          setLoading(false);
        }
      }}
    >
      {showAvatar ? (
        <MessageAvatar
          createdBy={avatarSource?.createdBy}
          displayName={authorLabel}
          actorRole={
            avatarSource && avatarSource.role !== "user"
              ? (avatarSource.actorRole ?? defaultRole)
              : undefined
          }
          system={avatarSource?.actorType === "system"}
          user={avatarSource?.role === "user"}
          unavailable={!avatarSource}
          preview
        />
      ) : null}
      <span className="comma-chat-reply-preview-bubble">
        {authorLabel ? (
          <span className="comma-chat-reply-preview-author">{authorLabel}</span>
        ) : null}
        <span className="comma-chat-reply-preview-text">{text}</span>
      </span>
    </button>
  );
});
