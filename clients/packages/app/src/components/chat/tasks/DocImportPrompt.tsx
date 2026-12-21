// Above the input of a Team Task together, while the message being written holds a Feishu or Lark document link: one
// quiet line names the link and offers to import it as a read-only snapshot, and a close. Importing goes through the
// dialog that says whose account reads it and who sees it (`DocImportDialog`); the message itself is left as it is.
import { findDocLink, type DocLink } from "@comma/core/doc-snapshots";
import { useCall, type TaskDocImportAccess } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { XIcon } from "@comma/ui/components/icons";
import { useCallback, useEffect, useMemo, useState } from "react";
import {
  useComposerDraftSelector,
  type ComposerDraftSource,
} from "../composer/conversationDraft";
import { DocImportDialog, DocProviderMark } from "./DocImportDialog";

export function DocImportPrompt({
  conversationId,
  groupId,
  link,
  onDismiss,
  onImported,
}: {
  conversationId: string;
  groupId: string;
  link: DocLink;
  /** Closes the prompt for this link. */
  onDismiss: () => void;
  onImported?: (() => void) | undefined;
}) {
  const m = useCommaMessages();
  const [confirming, setConfirming] = useState(false);
  return (
    <output className="comma-chat-pr-prompt" data-testid="doc-import-prompt">
      <DocProviderMark
        className="comma-chat-pr-prompt-glyph"
        provider={link.provider}
      />
      <span className="comma-chat-pr-prompt-text comma-doc-import-prompt-text">
        <span className="shrink-0">
          {link.provider === "lark"
            ? m.doc_import_prompt_lark()
            : m.doc_import_prompt_feishu()}
        </span>
        <span className="min-w-0 truncate text-tertiary" title={link.url}>
          {link.url}
        </span>
      </span>
      <span className="comma-chat-pr-prompt-actions">
        <Button
          data-testid="doc-import-prompt-import"
          hierarchy="secondary-gray"
          onPress={() => setConfirming(true)}
          size="small"
        >
          {m.doc_import_action()}
        </Button>
        <button
          aria-label={m.doc_import_prompt_dismiss()}
          className="comma-chat-pr-prompt-close"
          data-testid="doc-import-prompt-dismiss"
          onClick={onDismiss}
          type="button"
        >
          <XIcon />
        </button>
      </span>
      {confirming ? (
        <DocImportDialog
          conversationId={conversationId}
          groupId={groupId}
          link={link}
          onClose={() => setConfirming(false)}
          onImported={() => {
            onImported?.();
            onDismiss();
          }}
        />
      ) : null}
    </output>
  );
}

/**
 * Whether the account may import document snapshots into this Task: a Team Workspace's Task together it hosts or
 * joined (the core says, `collaborations.docImportAccess`). Asked again when the account's part in the Task is known
 * (`role`); undefined for any other Task.
 */
export function useDocImportAccess(
  groupId: string | undefined,
  conversationId: string | undefined,
  role: "host" | "member" | undefined
): TaskDocImportAccess | undefined {
  const call = useCall();
  const task =
    groupId && conversationId && role ? `${groupId}:${conversationId}` : null;
  const [read, setRead] = useState<{
    task: string;
    access: TaskDocImportAccess | null;
  }>();
  useEffect(() => {
    if (!task || !groupId || !conversationId) return;
    let current = true;
    call("collaborations.docImportAccess", {
      group: groupId,
      task: conversationId,
    }).then(
      (access) => {
        if (current) setRead({ task, access });
      },
      () => undefined
    );
    return () => {
      current = false;
    };
  }, [call, conversationId, groupId, role, task]);
  return read && read.task === task ? (read.access ?? undefined) : undefined;
}

/**
 * The document link the message being written holds, read from the draft as it changes: only a different link renders
 * the view again, never a keystroke elsewhere in the message. A link the person closed the prompt for stays closed
 * until the message names another.
 */
export function useDraftDocLink(draftSource: ComposerDraftSource, enabled: boolean) {
  const url = useComposerDraftSelector(draftSource, (draft) =>
    enabled ? (findDocLink(draft)?.url ?? null) : null
  );
  const [dismissed, setDismissed] = useState<string | null>(null);
  const link = useMemo(() => (url ? findDocLink(url) : null), [url]);
  const dismiss = useCallback(() => setDismissed(url), [url]);
  return { link: link && link.url !== dismissed ? link : null, dismiss };
}
