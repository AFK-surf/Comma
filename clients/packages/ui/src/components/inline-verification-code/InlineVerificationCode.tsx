/* oxlint-disable jsx-a11y/prefer-tag-over-role -- the text of a <button> cannot be selected with the sentence around it. */
import { useEffect, useRef, useState, type PointerEvent, type MouseEvent } from "react";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "../../clock";
import { cx } from "../utils";

/** How long the word "Copied" stands in the digits' place. */
const COPIED_MS = 1200;
/** A press that moved this far selects the sentence instead of copying. */
const DRAG_PX = 5;

export interface InlineVerificationCodeProps {
  code: string;
  /** A newer code of the same service came: this one steps back, and still copies. */
  superseded?: boolean | undefined;
  /** Writes the code to the clipboard; rejects when it did not get there. */
  onCopy: (code: string) => Promise<void>;
  onCopied?: (() => void) | undefined;
  /** The write failed; the digits are selected, ready for the person's own copy. */
  onCopyFailed?: (() => void) | undefined;
  dataTestId?: string | undefined;
}

/**
 * A verification code as a word of its sentence: a press copies it, and dragging across it selects the text as
 * anywhere else.
 */
export function InlineVerificationCode({
  code,
  superseded = false,
  onCopy,
  onCopied,
  onCopyFailed,
  dataTestId,
}: InlineVerificationCodeProps) {
  const messages = useCommaMessages();
  const digits = useRef<HTMLSpanElement>(null);
  const pressedAt = useRef<{ x: number; y: number } | undefined>(undefined);
  const attempt = useRef(0);
  const flash = useRef<CancelUiTimer | undefined>(undefined);
  const [copied, setCopied] = useState(false);
  useEffect(
    () => () => {
      attempt.current += 1;
      flash.current?.();
    },
    []
  );

  const copy = async () => {
    const current = ++attempt.current;
    let written = true;
    try {
      await onCopy(code);
    } catch {
      written = false;
    }
    if (written) onCopied?.();
    // Gone meanwhile, or pressed again: the later press answers.
    if (current !== attempt.current) return;
    flash.current?.();
    flash.current = undefined;
    setCopied(written);
    if (written) {
      flash.current = uiClock.after(COPIED_MS, () => setCopied(false));
      return;
    }
    const selection = window.getSelection();
    if (digits.current && selection) selection.selectAllChildren(digits.current);
    onCopyFailed?.();
  };

  const half = code.length === 6 || code.length === 8 ? code.length / 2 : 0;
  const spelled = [...code].join(" ");
  return (
    <>
      <span
        aria-label={
          superseded
            ? messages.chat_code_copy_old({ code: spelled })
            : messages.chat_code_copy({ code: spelled })
        }
        className={cx(
          "comma-verification-code",
          superseded && "comma-verification-code--superseded"
        )}
        data-copied={copied || undefined}
        data-copied-label={messages.common_copied()}
        data-testid={dataTestId}
        onClick={(event: MouseEvent) => {
          const from = pressedAt.current;
          pressedAt.current = undefined;
          if (
            from &&
            Math.hypot(event.clientX - from.x, event.clientY - from.y) >= DRAG_PX
          )
            return;
          void copy();
        }}
        onKeyDown={(event) => {
          if (event.key !== "Enter" && event.key !== " ") return;
          event.preventDefault();
          if (!event.repeat) void copy();
        }}
        onPointerDown={(event: PointerEvent) => {
          pressedAt.current = { x: event.clientX, y: event.clientY };
        }}
        role="button"
        tabIndex={0}
      >
        <span className="comma-verification-code-digits" ref={digits}>
          {half ? (
            <>
              <span>{code.slice(0, half)}</span>
              <span className="comma-verification-code-second">{code.slice(half)}</span>
            </>
          ) : (
            code
          )}
        </span>
      </span>
      <span aria-live="polite" className="sr-only select-none">
        {copied ? messages.common_copied() : ""}
      </span>
    </>
  );
}
