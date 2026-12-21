// Importing one Feishu or Lark document into a Team Task together as a read-only snapshot. Both ways in end here: a
// link typed or pasted into the Task's message (`DocImportPrompt`, which brings its link) and the Task's Files
// (`TaskFilesSection`, where the link is pasted here). The dialog says, before anything is read, whose account reads
// the document and who can see the snapshot; only its confirm sends the import.
import { parseDocLink, type DocLink } from "@comma/core/doc-snapshots";
import { useCall } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { InputField } from "@comma/ui/components/input";
import {
  FeishuProviderLogo,
  LarkProviderLogo,
} from "@comma/ui/components/provider-brand-logos";
import { toast } from "@comma/ui/components/toast";
import { useNavigate } from "@tanstack/react-router";
import { useState } from "react";
import { docImportFailure } from "./docImportFailure";

/** A provider's mark, as the platform a snapshot or link comes from. */
export function DocProviderMark({
  provider,
  className,
}: {
  provider: DocLink["provider"];
  className?: string;
}) {
  return provider === "lark" ? (
    <LarkProviderLogo className={className} />
  ) : (
    <FeishuProviderLogo className={className} />
  );
}

export function DocImportDialog({
  groupId,
  conversationId,
  link,
  onClose,
  onImported,
}: {
  groupId: string;
  conversationId: string;
  /** The link the message holds; without it the dialog asks for one. */
  link?: DocLink | undefined;
  onClose: () => void;
  /** The snapshot is in the Task's folder: its Files read again. */
  onImported?: (() => void) | undefined;
}) {
  const m = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const navigate = useNavigate();
  const [typed, setTyped] = useState("");
  const [pending, setPending] = useState(false);
  const [failure, setFailure] = useState<{ message: string; connect: boolean }>();
  const chosen = link ?? parseDocLink(typed);
  const invalid = !link && typed.trim() !== "" && !chosen;

  const confirm = () => {
    if (!chosen || pending) return;
    setPending(true);
    setFailure(undefined);
    call("collaborations.importDocSnapshot", {
      group: groupId,
      task: conversationId,
      url: chosen.url,
    }).then(
      () => {
        setPending(false);
        toast.success(m.doc_import_done());
        onImported?.();
        onClose();
      },
      (error: unknown) => {
        setPending(false);
        setFailure(docImportFailure(error, m, locale));
      }
    );
  };

  return (
    <Dialog
      actions={[
        { hierarchy: "secondary-gray", label: m.doc_import_cancel(), onPress: onClose },
        {
          hierarchy: "primary",
          label: m.doc_import_confirm(),
          disabled: !chosen || pending,
          onPress: confirm,
        },
      ]}
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={m.doc_import_title()}
    >
      <div className="flex flex-col gap-lg" data-testid="doc-import-dialog">
        {link ? (
          <div className="comma-doc-import-link" data-testid="doc-import-link">
            <DocProviderMark className="size-4 shrink-0" provider={link.provider} />
            <span className="min-w-0 break-all text-sm text-primary">{link.url}</span>
          </div>
        ) : (
          <InputField
            aria-label={m.doc_import_link_label()}
            className="w-full"
            destructive={invalid}
            {...(invalid ? { errorMessage: m.doc_import_link_invalid() } : {})}
            label={m.doc_import_link_label()}
            leadingIcon={
              chosen ? (
                <DocProviderMark className="size-4" provider={chosen.provider} />
              ) : undefined
            }
            onChange={(event) => {
              setTyped(event.target.value);
              setFailure(undefined);
            }}
            placeholder={m.doc_import_link_placeholder()}
            type="url"
            value={typed}
          />
        )}
        <ul className="comma-doc-import-notice" data-testid="doc-import-notice">
          <li>{m.doc_import_notice_account()}</li>
          <li>{m.doc_import_notice_audience()}</li>
        </ul>
        {failure ? (
          <div
            className="comma-doc-import-failure"
            data-testid="doc-import-failure"
            role="alert"
          >
            <p className="m-0">{failure.message}</p>
            {failure.connect ? (
              <Button
                className="self-start"
                hierarchy="secondary-gray"
                onPress={() => {
                  onClose();
                  void navigate({ to: "/plugins" });
                }}
                size="medium"
              >
                {m.doc_import_error_connect()}
              </Button>
            ) : null}
          </div>
        ) : null}
      </div>
    </Dialog>
  );
}
