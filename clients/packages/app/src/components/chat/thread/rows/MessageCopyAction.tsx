import type { ChatMessage } from "@comma/core/chat";
import { useCommaMessages } from "@comma/i18n/react";
import { CheckIcon, CopyIcon } from "@comma/ui/components/icons";
import { Tooltip } from "@comma/ui/components/tooltip";
import { copyWithFeedback } from "@comma/ui/components/toast";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { memo, useEffect, useRef, useState, type ReactNode } from "react";
import { Button as AriaButton } from "react-aria-components";
import { copyTextToClipboard } from "../inline/linkActions";
import { MessagePlatformBadge } from "../../MessagePlatformBadge";

export const MessageCopyAction = memo(function MessageCopyAction({
  ariaLabel,
  children,
  copyText,
  messageId,
  platform,
  screenApp,
}: {
  ariaLabel: string;
  /** Actions after Copy. */
  children?: ReactNode;
  copyText: string;
  messageId: string;
  platform?: string | undefined;
  screenApp?: ChatMessage["screenApp"] | undefined;
}) {
  const messagesApi = useCommaMessages();
  const [copied, setCopied] = useState(false);
  const copiedTimerRef = useRef<CancelUiTimer | undefined>(undefined);

  useEffect(
    () => () => {
      if (copiedTimerRef.current) {
        copiedTimerRef.current();
      }
    },
    []
  );

  const handleCopy = async () => {
    const copiedMessage = await copyWithFeedback(
      () => copyTextToClipboard(copyText),
      messagesApi,
      {
        copied: messagesApi.copy_message_title(),
        copiedDetail: messagesApi.copy_message_detail(),
      }
    );
    if (!copiedMessage) return;
    setCopied(true);
    if (copiedTimerRef.current) {
      copiedTimerRef.current();
    }
    copiedTimerRef.current = uiClock.after(800, () => {
      setCopied(false);
      copiedTimerRef.current = undefined;
    });
  };

  return (
    <div
      className="comma-chat-message-actions"
      data-testid={`chat-message-actions-${messageId}`}
    >
      <MessagePlatformBadge platform={platform} screenApp={screenApp} />
      <Tooltip content={messagesApi.common_copy()} placement="bottom">
        <AriaButton
          aria-label={copied ? messagesApi.chat_copied() : ariaLabel}
          className="comma-chat-message-action-button"
          data-no-press-feedback
          onPress={handleCopy}
          type="button"
        >
          <MessageCopyStateIcon copied={copied} />
        </AriaButton>
      </Tooltip>
      {children}
    </div>
  );
});

function MessageCopyStateIcon({ copied }: { copied: boolean }) {
  return (
    <span
      aria-hidden="true"
      className="t-icon-swap size-4"
      data-state={copied ? "b" : "a"}
      data-swap-blur="none"
    >
      <span className="t-icon inline-flex size-4" data-icon="a">
        <CopyIcon className="size-4" />
      </span>
      <span
        className="comma-chat-message-copy-success-icon t-icon inline-flex size-4"
        data-icon="b"
      >
        <CheckIcon className="size-4 text-fg-success-primary" />
      </span>
    </span>
  );
}
