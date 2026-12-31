// A Team Task together's Feishu and Lark document snapshots, in its Files: one row each with its platform, title and a
// read-only mark, which opens the snapshot as any of the Task's files. Its menu opens the document where it lives,
// refreshes the snapshot with the account's own sign-in, and removes it (its importer or the host, a closed Task's
// too). Below them, a quiet way to import one by its link (`DocImportDialog`) while the Task is open.
import type { TaskDocImports, TaskDocSnapshot, TaskFile } from "@comma/core-client";
import { useCall } from "@comma/core-client";
import { getLocale } from "@comma/i18n";
import { useCommaMessages } from "@comma/i18n/react";
import { Dialog } from "@comma/ui/components/dialog";
import {
  LoadingCircleIcon,
  LockIcon,
  MoreHorizontalIcon,
  PlusSmallIcon,
} from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  menuCompactClasses,
} from "@comma/ui/components/menu";
import { toast } from "@comma/ui/components/toast";
import { useNavigate } from "@tanstack/react-router";
import { Button as AriaButton } from "react-aria-components";
import { useState } from "react";
import { openNativePlatformExternalUrl } from "../../../nativePlatformActions";
import { DocImportDialog, DocProviderMark } from "./DocImportDialog";
import { docImportFailure } from "./docImportFailure";
import { noteDocSnapshotChange } from "./docSnapshotChanges";

export function TaskDocSnapshotRows({
  conversationId,
  groupId,
  imports,
  closed,
  onOpenFile,
}: {
  conversationId: string;
  groupId: string;
  imports: TaskDocImports;
  /** The Task is closed: nothing is imported or refreshed in it, but a snapshot can still be removed. */
  closed: boolean;
  onOpenFile: (file: TaskFile) => void;
}) {
  const m = useCommaMessages();

  const call = useCall();
  const navigate = useNavigate();
  const [removing, setRemoving] = useState<TaskDocSnapshot>();
  const [busy, setBusy] = useState<string>();
  const changed = () => noteDocSnapshotChange(groupId, conversationId);

  const refresh = (snapshot: TaskDocSnapshot) => {
    if (!snapshot.sourceUrl) return;
    setBusy(snapshot.slug);
    call("collaborations.importDocSnapshot", {
      group: groupId,
      task: conversationId,
      url: snapshot.sourceUrl,
    }).then(
      () => {
        setBusy(undefined);
        toast.success(m.doc_import_refreshed());
        changed();
      },
      (error: unknown) => {
        setBusy(undefined);
        const failure = () => docImportFailure(error, m, getLocale());
        toast.error(() => m.doc_import_refresh_failed(), {
          description: () => failure().message,
          ...(failure().connect
            ? {
                actions: [
                  {
                    label: () => m.doc_import_error_connect(),
                    onPress: () => void navigate({ to: "/plugins" }),
                  },
                ],
              }
            : {}),
        });
      }
    );
  };

  const remove = (snapshot: TaskDocSnapshot) => {
    setRemoving(undefined);
    setBusy(snapshot.slug);
    call("collaborations.deleteDocSnapshot", {
      group: groupId,
      task: conversationId,
      slug: snapshot.slug,
    }).then(
      () => {
        setBusy(undefined);
        toast.success(m.doc_snapshot_removed());
        changed();
      },
      () => {
        setBusy(undefined);
        toast.error(m.doc_snapshot_remove_failed());
      }
    );
  };

  return (
    <>
      {imports.snapshots.map((snapshot) => {
        const title = snapshot.title ?? m.doc_snapshot_untitled();
        return (
          <li
            className="comma-task-panel-snapshot"
            data-testid="task-panel-doc-snapshot"
            key={snapshot.slug}
          >
            <AriaButton
              aria-label={m.doc_snapshot_open({ title })}
              className="comma-task-panel-pill"
              data-interactive="true"
              onPress={() => onOpenFile(snapshot.file)}
            >
              <span aria-hidden className="comma-task-panel-snapshot-glyph">
                {busy === snapshot.slug ? (
                  <LoadingCircleIcon className="size-4 text-quaternary motion-safe:animate-spin" />
                ) : (
                  <DocProviderMark className="size-4" provider={snapshot.provider} />
                )}
              </span>
              <span className="comma-task-panel-snapshot-text">
                <span className="comma-task-panel-snapshot-title">
                  <span className="truncate" title={title}>
                    {title}
                  </span>
                </span>
                <span className="comma-task-panel-snapshot-meta">
                  <span className="comma-task-panel-snapshot-fact">
                    {snapshot.provider === "lark"
                      ? m.doc_snapshot_provider_lark()
                      : m.doc_snapshot_provider_feishu()}
                  </span>
                  <span className="comma-task-panel-snapshot-fact">
                    <LockIcon aria-hidden />
                    {m.doc_snapshot_read_only()}
                  </span>
                </span>
              </span>
            </AriaButton>
            <MenuTrigger>
              <AriaButton
                aria-label={m.doc_snapshot_menu({ title })}
                className="comma-task-coding-more"
                data-testid="task-panel-doc-snapshot-menu"
                isDisabled={busy === snapshot.slug}
              >
                <MoreHorizontalIcon />
              </AriaButton>
              <MenuPopover placement="bottom end">
                <Menu
                  aria-label={m.doc_snapshot_menu({ title })}
                  className={menuCompactClasses}
                >
                  <MenuItem id="view" onAction={() => onOpenFile(snapshot.file)}>
                    {m.doc_snapshot_view()}
                  </MenuItem>
                  {snapshot.sourceUrl ? (
                    <MenuItem
                      id="source"
                      onAction={() =>
                        void openNativePlatformExternalUrl(snapshot.sourceUrl!).catch(
                          () => undefined
                        )
                      }
                    >
                      {snapshot.provider === "lark"
                        ? m.doc_snapshot_source_lark()
                        : m.doc_snapshot_source_feishu()}
                    </MenuItem>
                  ) : null}
                  {!closed && snapshot.sourceUrl ? (
                    <MenuItem
                      id="refresh"
                      isDisabled={busy === snapshot.slug}
                      onAction={() => refresh(snapshot)}
                    >
                      {m.doc_snapshot_refresh()}
                    </MenuItem>
                  ) : null}
                  {snapshot.removable ? (
                    <>
                      <MenuSeparator />
                      <MenuItem
                        id="remove"
                        isDisabled={busy === snapshot.slug}
                        onAction={() => setRemoving(snapshot)}
                        tone="destructive"
                      >
                        {m.doc_snapshot_remove()}
                      </MenuItem>
                    </>
                  ) : null}
                </Menu>
              </MenuPopover>
            </MenuTrigger>
          </li>
        );
      })}
      {removing ? (
        <Dialog
          actions={[
            {
              hierarchy: "secondary-gray",
              label: m.doc_snapshot_remove_keep(),
              onPress: () => setRemoving(undefined),
            },
            {
              hierarchy: "destructive",
              label: m.doc_snapshot_remove_confirm(),
              onPress: () => remove(removing),
            },
          ]}
          description={m.doc_snapshot_remove_description()}
          isOpen
          onOpenChange={(open) => {
            if (!open) setRemoving(undefined);
          }}
          title={
            removing.title?.trim()
              ? m.doc_snapshot_remove_title_named({ title: removing.title.trim() })
              : m.doc_snapshot_remove_title()
          }
        />
      ) : null}
    </>
  );
}

/** The Files' quiet way to import a document by its link, while the Task is open. */
export function TaskDocImportEntry({
  conversationId,
  groupId,
}: {
  conversationId: string;
  groupId: string;
}) {
  const m = useCommaMessages();
  const [open, setOpen] = useState(false);
  return (
    <>
      <AriaButton
        className="comma-task-panel-pill max-w-full min-w-0"
        data-interactive="true"
        data-testid="task-panel-doc-import"
        onPress={() => setOpen(true)}
      >
        <span aria-hidden="true" className="comma-icon-slot size-4 shrink-0">
          <PlusSmallIcon className="size-3.5 text-quaternary" />
        </span>
        <span className="truncate font-normal text-tertiary">
          {m.doc_import_open()}
        </span>
      </AriaButton>
      {open ? (
        <DocImportDialog
          conversationId={conversationId}
          groupId={groupId}
          onClose={() => setOpen(false)}
          onImported={() => noteDocSnapshotChange(groupId, conversationId)}
        />
      ) : null}
    </>
  );
}
