import type { ChatVerificationCodePart } from "@comma/chat-contract";
import { useCommaMessages } from "@comma/i18n/react";
import { InlineVerificationCode } from "@comma/ui/components/inline-verification-code";
import { COPY_FEEDBACK_TOAST_ID, toast } from "@comma/ui/components/toast";
import { detectAppKeybindingPlatform } from "@comma/ui/components/settings-shortcut";
import { useContext } from "react";
import { copyTextToClipboard } from "./linkActions";
import { ProactiveReceiptContext } from "./proactiveReceipts";

/** The verification code an Agent's message names, in its place in the sentence. */
export function MessageVerificationCode({ part }: { part: ChatVerificationCodePart }) {
  const messages = useCommaMessages();
  const record = useContext(ProactiveReceiptContext);
  return (
    <InlineVerificationCode
      code={part.code}
      dataTestId="chat-verification-code"
      onCopied={() => record?.(part.messageId, "copied")}
      onCopy={copyTextToClipboard}
      onCopyFailed={() => {
        const touch = window.matchMedia?.("(pointer: coarse)").matches;
        toast.error(
          touch
            ? messages.chat_code_copy_failed_retry()
            : messages.chat_code_copy_failed_selected({
                shortcut:
                  detectAppKeybindingPlatform() === "macos" ? "\u2318C" : "Ctrl+C",
              }),
          { id: COPY_FEEDBACK_TOAST_ID, testId: "copy-feedback" }
        );
      }}
      superseded={part.superseded}
    />
  );
}
