import type { ChatThreadSummary } from "@comma/chat-contract";
import type { ChatMessage } from "@comma/core/chat";
import { formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { createContext, memo, useContext } from "react";
import { formatCompactRelative } from "../inbox/InboxGroup";
import type { RouterThreadHost } from "./routerThreadHost";
import { ThreadParticipants } from "./ThreadParticipants";

/**
 * What a Router chat transcript gives its thread bars: the host that opens threads, and the thread the Router is
 * writing a reply into right now (its draft's root). Absent in a Task's transcript, which keeps every message.
 */
export const RouterThreadBarContext = createContext<
  { host: RouterThreadHost; streamingRootId: string | undefined } | undefined
>(undefined);

/**
 * Under a Router chat root that has replies while they are folded out of the chat: how many, when, and whether one
 * is unread, waiting for an answer, or being written now. Pressing it opens the thread. A Router chat has only the
 * Router and the reader in it, so it names no one; a chat with collaborators shows who replied (`showParticipants`).
 */
export const ThreadReplyBar = memo(function ThreadReplyBar({
  active = false,
  align,
  onOpen,
  rootMessageId,
  showParticipants = false,
  streaming = false,
  summary,
}: {
  /** The thread is the one open beside the chat. */
  active?: boolean;
  align: "start" | "end";
  onOpen: () => void;
  /** Root message id when the first reply is streaming before a summary exists. */
  rootMessageId?: string | undefined;
  /** Who replied, as avatars: for a chat with people other than the reader and the Router in it. */
  showParticipants?: boolean;
  streaming?: boolean;
  summary?: ChatThreadSummary | undefined;
}) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const hasReplies = summary !== undefined && summary.replyCount > 0;
  const resolvedRootId = summary?.rootMessageId ?? rootMessageId;
  const replies = hasReplies
    ? messages.router_thread_replies({
        count: summary.replyCount,
        formattedCount: formatNumber(summary.replyCount, locale),
      })
    : undefined;
  const time = hasReplies
    ? formatCompactRelative(summary.lastReplyAt, locale, uiClock.now())
    : undefined;
  const unread = hasReplies && summary.unread && !summary.muted && !streaming;
  const status = streaming
    ? messages.router_thread_streaming()
    : summary?.hasPendingCard
      ? messages.router_thread_pending_card()
      : undefined;
  // The bar's name says what it shows: the time only where it shows it, then its states, once each.
  const showsTime = hasReplies && !unread && !streaming;
  const parts: string[] = [
    replies && time
      ? showsTime
        ? messages.router_thread_bar_label({ replies, time })
        : messages.router_thread_bar_label_count({ replies })
      : messages.router_thread_open(),
  ];
  if (status) parts.push(status);
  if (unread) parts.push(messages.router_thread_unread());
  const label = new Intl.ListFormat(locale, { style: "short", type: "unit" }).format(
    parts
  );
  return (
    <div
      className="comma-thread-reply-bar-row"
      data-align={align}
      data-testid="thread-reply-bar-row"
    >
      <button
        aria-label={label}
        aria-pressed={active}
        className="comma-thread-reply-bar"
        data-active={active ? "true" : undefined}
        data-root-message-id={resolvedRootId}
        data-testid="thread-reply-bar"
        data-unread={unread ? "true" : undefined}
        onClick={onOpen}
        type="button"
      >
        <span className="comma-thread-reply-bar-line">
          {hasReplies ? (
            <>
              {showParticipants ? (
                <ThreadParticipants
                  className="comma-thread-participants-compact"
                  participants={summary.participants}
                />
              ) : null}
              <span className="comma-thread-reply-bar-count">{replies}</span>
              {/* Unread says so in words instead of when; a reply being written says that. */}
              {showsTime ? (
                <span className="comma-thread-reply-bar-time">{time}</span>
              ) : null}
            </>
          ) : null}
          {status ? (
            <span
              className="comma-thread-reply-bar-status"
              data-kind={streaming ? "streaming" : "pending"}
            >
              {status}
            </span>
          ) : null}
          {unread ? (
            <span className="comma-thread-reply-bar-unread-mark">
              <span aria-hidden className="comma-thread-reply-bar-unread" />
              {messages.router_thread_unread()}
            </span>
          ) : null}
        </span>
      </button>
    </div>
  );
});

/**
 * The thread bar under one transcript row, where the Router chat folds replies: rendered beside a root with
 * replies, or while the Router is streaming its very first reply, under a Router thread host (Home, the floating Router).
 */
export function TranscriptThreadReplyBar({ message }: { message: ChatMessage }) {
  const bar = useContext(RouterThreadBarContext);
  const host = bar?.host;
  const streamingRoot = bar?.streamingRootId;
  const summary = message.threadSummary;
  if (!host || !host.folded) return null;
  const rootMessageId = summary?.rootMessageId ?? message.messageId;
  const hasReplies = summary !== undefined && summary.replyCount > 0;
  const streaming = streamingRoot === rootMessageId;
  if (!hasReplies && !streaming) return null;
  return (
    <ThreadReplyBar
      active={host.request?.rootMessageId === rootMessageId}
      align={message.role === "user" ? "end" : "start"}
      onOpen={() => host.open(rootMessageId, { intent: "browse" })}
      rootMessageId={rootMessageId}
      streaming={streaming}
      summary={hasReplies ? summary : undefined}
    />
  );
}
