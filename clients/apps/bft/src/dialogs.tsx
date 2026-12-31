import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { useEffect, useState, type ReactNode } from "react";
import { BftApiError, BftUnauthenticatedError, csrfRejectedCode } from "./api";
import { messages } from "./messages";

const t = messages.common;

/**
 * What to tell the reader after a failed write: the server's own localized
 * message when it sent one, a reload hint when the CSRF token was refused,
 * and a generic line otherwise.
 */
export function writeErrorMessage(error: unknown): string | undefined {
  // The browser is already leaving for /login.
  if (error instanceof BftUnauthenticatedError) return undefined;
  if (error instanceof BftApiError) {
    if (error.code === csrfRejectedCode) return t.reloadRequired;
    if (error.code && error.code !== "invalid_response") return error.message;
  }
  return t.writeFailed;
}

const englishVerbPrefixes: readonly [RegExp, string][] = [
  [/^Turn off(?:\s+|$)/, "Turning off"],
  [/^Turn on(?:\s+|$)/, "Turning on"],
  [/^Remove(?:\s+|$)/, "Removing"],
  [/^Delete(?:\s+|$)/, "Deleting"],
  [/^Withdraw(?:\s+|$)/, "Withdrawing"],
  [/^Revoke(?:\s+|$)/, "Revoking"],
  [/^Rotate(?:\s+|$)/, "Rotating"],
  [/^Archive(?:\s+|$)/, "Archiving"],
  [/^Unlink(?:\s+|$)/, "Unlinking"],
  [/^Unbind(?:\s+|$)/, "Unbinding"],
  [/^Disconnect(?:\s+|$)/, "Disconnecting"],
  [/^Release(?:\s+|$)/, "Releasing"],
  [/^Disable(?:\s+|$)/, "Disabling"],
  [/^Cancel(?:\s+|$)/, "Cancelling"],
  [/^Approve(?:\s+|$)/, "Approving"],
  [/^End(?:\s+|$)/, "Ending"],
  [/^Change(?:\s+|$)/, "Changing"],
  [/^Resend(?:\s+|$)/, "Resending"],
  [/^Reset(?:\s+|$)/, "Resetting"],
  [/^Start(?:\s+|$)/, "Starting"],
  [/^Create(?:\s+|$)/, "Creating"],
  [/^Continue(?:\s+|$)/, "Continuing"],
  [/^Skip(?:\s+|$)/, "Skipping"],
  [/^Use(?:\s+|$)/, "Using"],
  [/^Stop(?:\s+|$)/, "Stopping"],
  [/^Require(?:\s+|$)/, "Requiring"],
  [/^Switch(?:\s+|$)/, "Switching"],
];

/** Derives a verb-preserving busy label from a confirmation button's action text. */
export function busyActionLabel(confirmLabel: string): string {
  const trimmed = confirmLabel.trim().replace(/…$/, "");
  if (!trimmed) return t.working;
  for (const [pattern, gerund] of englishVerbPrefixes) {
    const match = pattern.exec(trimmed);
    if (match) {
      const rest = trimmed.slice(match[0].length);
      return rest ? `${gerund} ${rest}…` : `${gerund}…`;
    }
  }
  if (/^[\u4e00-\u9fff]/.test(trimmed)) {
    return trimmed.startsWith("正在") ? `${trimmed}…` : `正在${trimmed}…`;
  }
  return `${trimmed}…`;
}

/** A confirmation built on the shared dialog; stays open while the write runs. */
export function ConfirmDialog({
  title,
  description,
  confirmLabel,
  cancelLabel,
  busyLabel,
  destructive = false,
  busy,
  error,
  onConfirm,
  onClose,
  children,
}: {
  title: string;
  description: string;
  confirmLabel: string;
  cancelLabel?: string;
  busyLabel?: string;
  destructive?: boolean;
  busy: boolean;
  error: string | undefined;
  onConfirm: () => void;
  onClose: () => void;
  children?: ReactNode;
}) {
  return (
    <Dialog
      actions={[
        {
          label: cancelLabel ?? t.cancel,
          hierarchy: "secondary-gray",
          onPress: onClose,
          disabled: busy,
        },
        {
          label: busy ? (busyLabel ?? busyActionLabel(confirmLabel)) : confirmLabel,
          hierarchy: destructive ? "destructive" : "primary",
          onPress: onConfirm,
          disabled: busy,
        },
      ]}
      description={description}
      isDismissable={!busy}
      isOpen
      onOpenChange={(open) => {
        if (!open && !busy) onClose();
      }}
      title={title}
    >
      {children}
      <DialogError message={error} />
    </Dialog>
  );
}

export function DialogError({ message }: { message: string | undefined }) {
  return message ? (
    <p className="bft-dialog-error" role="alert">
      {message}
    </p>
  ) : null;
}

/**
 * Copies `text`; the label confirms for two seconds. `children` names what is
 * copied where the button does not sit beside its own label.
 */
export function CopyButton({
  text,
  label,
  children = t.copy,
}: {
  text: string;
  label: string;
  children?: string;
}) {
  const [state, setState] = useState<"idle" | "copied" | "failed">("idle");

  useEffect(() => {
    if (state === "idle") return undefined;
    const timer = window.setTimeout(() => setState("idle"), 2000);
    return () => window.clearTimeout(timer);
  }, [state]);

  const copy = () => {
    const clipboard = navigator.clipboard as Clipboard | undefined;
    if (!clipboard) {
      setState("failed");
      return;
    }
    clipboard.writeText(text).then(
      () => setState("copied"),
      () => setState("failed")
    );
  };

  return (
    <span className="bft-copy">
      <Button aria-label={label} hierarchy="secondary-gray" onPress={copy} size="small">
        {state === "copied" ? t.copied : children}
      </Button>
      {state === "failed" ? (
        <span className="bft-copy-failed" role="alert">
          {t.copyFailed}
        </span>
      ) : null}
    </span>
  );
}

/** A shell command or prompt, wrapped so nothing scrolls sideways. */
export function CodeBlock({ text, label }: { text: string; label: string }) {
  return (
    <pre aria-label={label} className="bft-code">
      <code>{text}</code>
    </pre>
  );
}
