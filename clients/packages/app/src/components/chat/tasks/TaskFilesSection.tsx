// A Task panel's Files: the files and images the Task's Agents attached to its Messages, newest first, as Comma's
// index lists them (`taskFiles.list`). A row opens the file in the sidebar's preview. The list is read when the
// section shows, after each of the Worker's turns, and when the window comes back to the front; a section with no
// files does not show. The heading, with its chevron, shows or hides the list. A long list folds as the Activity
// does: its newest rows, then a row that stands for the rest until pressed. A row's hover card previews the file
// (`TaskFilePreviewCard`), and its context menu acts on it (`useTaskFileMenu`). A Team Workspace's Task together lists
// its read-only repository snapshots and Feishu or Lark document snapshots first, one row each, and offers to import
// another (`RepoSnapshotDialog`, `TaskDocSnapshots`); its Files section shows even with no files, for that. Where a sandbox
// returned a change to a repository snapshot, a row under the repository snapshots opens its review and pull request
// (`RepoSnapshotPrDialog`).
//
// Bounds: one read of at most 200 files at a time; what the cards read is kept for the panel's Task
// (`TaskFilePreviewCache`).
import { formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  useCall,
  type RepoSnapshot,
  type TaskFile,
  type TaskFilesValue,
} from "@comma/core-client";
import {
  BranchIcon,
  ChevronDownSmallIcon,
  GithubBrandIcon,
  LoadingCircleIcon,
  LockIcon,
  MoreHorizontalIcon,
  PlusSmallIcon,
} from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { toast } from "@comma/ui/components/toast";
import { FileTypeIcon } from "@comma/ui/components/file-type-icon";
import { HoverCard } from "@comma/ui/components/hover-card";
import { Button } from "react-aria-components";
import { useCallback, useEffect, useId, useState } from "react";
import { formatAttachmentSize } from "../thread/attachments/attachmentLabels";
import { useReadTickets, useTurnEnds, useWindowReturns } from "./CodingSession";
import { RepoSnapshotDialog, repoSnapshotFailure } from "./RepoSnapshotDialog";
import { useDocSnapshotChanges } from "./docSnapshotChanges";
import { TaskDocImportEntry, TaskDocSnapshotRows } from "./TaskDocSnapshots";
import { RepoSnapshotPrEntry } from "./RepoSnapshotPrDialog";
import { useTaskFileMenu } from "./TaskFileMenu";
import {
  createTaskFilePreviewCache,
  releaseTaskFilePreviewCache,
  TaskFilePreviewCard,
} from "./TaskFilePreviewCard";

/** More files than this fold all but the newest five, as the Activity folds a long group. */
const FILE_FOLD = { above: 8, head: 5 };

export function TaskFilesSection({
  closed = false,
  conversationId,
  groupId,
  onAttachFile,
  onOpenFile,
  working,
}: {
  /** The Task is closed (cancelled or archived): no document is imported or refreshed in it. */
  closed?: boolean | undefined;
  conversationId: string;
  groupId: string;
  /** Adds a file to this chat's message by reference. */
  onAttachFile?: ((file: TaskFile) => unknown) | undefined;
  onOpenFile: (file: TaskFile) => void;
  /** The Task's Agent works now: its files are read again once it is done. */
  working?: boolean | undefined;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const tickets = useReadTickets();
  const turnEnds = useTurnEnds(working);
  const windowReturns = useWindowReturns();
  const docChanges = useDocSnapshotChanges(groupId, conversationId);
  const task = `${groupId}:${conversationId}`;
  // What was read, for the Task it was read for: another Task's never shows while this one's is read.
  const [read, setRead] = useState<{ task: string; value: TaskFilesValue }>();
  const [open, setOpen] = useState(true);
  const [all, setAll] = useState(false);
  // The first row the fold row gave way to takes its focus.
  const [focusIndex, setFocusIndex] = useState<number>();
  useEffect(() => {
    if (focusIndex !== undefined) setFocusIndex(undefined);
  }, [focusIndex]);
  const listId = useId();
  const [previews] = useState(createTaskFilePreviewCache);
  useEffect(() => () => releaseTaskFilePreviewCache(previews), [previews]);
  const fileMenu = useTaskFileMenu({ groupId, onAttachFile });
  const [importing, setImporting] = useState(false);
  // The snapshots being refreshed or removed now, by slug.
  const [busy, setBusy] = useState<ReadonlySet<string>>(new Set());

  const load = useCallback(() => {
    const ticket = tickets.take();
    call("taskFiles.list", { group: groupId, conversation: conversationId }).then(
      (value) => {
        if (!tickets.current(ticket)) return;
        // A failed read keeps the files already shown.
        setRead((current) =>
          value.status === "error" &&
          current?.task === task &&
          current.value.status === "ready"
            ? current
            : { task, value }
        );
      },
      () => undefined
    );
  }, [call, conversationId, groupId, task, tickets]);
  useEffect(load, [load, turnEnds, windowReturns, docChanges]);

  const value = read?.task === task ? read.value : undefined;
  const repoSnapshots = value?.repoSnapshots;
  const docImports = value?.docImports;
  if (
    !value ||
    (value.status === "ready" &&
      value.files.length === 0 &&
      !repoSnapshots &&
      // A Team Task together offers to import a document while it is open, so its section shows without files.
      (!docImports || (closed && docImports.snapshots.length === 0)))
  )
    return null;

  const snapshotAction = (
    snapshot: RepoSnapshot,
    run: () => Promise<unknown>,
    done: string,
    failure: (error: unknown) => string
  ) => {
    setBusy((current) => new Set(current).add(snapshot.slug));
    run()
      .then(
        () => toast.success(done, { id: `repo-snapshot-${snapshot.slug}` }),
        (error: unknown) =>
          toast.error(failure(error), {
            id: `repo-snapshot-${snapshot.slug}`,
            testId: "repo-snapshot-action-failed",
          })
      )
      .finally(() => {
        setBusy((current) => {
          const next = new Set(current);
          next.delete(snapshot.slug);
          return next;
        });
        load();
      });
  };
  const refreshSnapshot = (snapshot: RepoSnapshot) =>
    snapshotAction(
      snapshot,
      () =>
        call("collaborations.importRepoSnapshot", {
          group: groupId,
          task: conversationId,
          owner: snapshot.owner,
          repo: snapshot.repo,
          ref: snapshot.ref,
        }),
      messages.task_panel_snapshot_refreshed({ name: snapshotName(snapshot) }),
      (error) => repoSnapshotFailure(messages, error)
    );
  const removeSnapshot = (snapshot: RepoSnapshot) =>
    snapshotAction(
      snapshot,
      () =>
        call("collaborations.deleteRepoSnapshot", {
          group: groupId,
          task: conversationId,
          slug: snapshot.slug,
        }),
      messages.task_panel_snapshot_removed({ name: snapshotName(snapshot) }),
      () => messages.task_panel_snapshot_remove_failed()
    );

  const { files } = value;
  const folded = !all && files.length > FILE_FOLD.above;
  const shown = folded ? files.slice(0, FILE_FOLD.head) : files;
  const hidden = files.length - shown.length;
  const listed = value.status === "ready";
  return (
    <section className="comma-task-panel-section" data-testid="task-panel-files">
      <h2 className="comma-task-panel-heading">
        {listed ? (
          <Button
            {...(open ? { "aria-controls": listId } : {})}
            aria-expanded={open}
            className="comma-task-panel-files-toggle"
            data-testid="task-panel-files-toggle"
            onPress={() => setOpen((current) => !current)}
          >
            {messages.task_panel_files()}
            <ChevronDownSmallIcon aria-hidden />
          </Button>
        ) : (
          messages.task_panel_files()
        )}
      </h2>
      {listed ? (
        open ? (
          <ul className="flex flex-col gap-xs" id={listId}>
            {repoSnapshots?.snapshots.map((snapshot) => {
              const name = snapshotName(snapshot);
              const updating = busy.has(snapshot.slug);
              const size = formatAttachmentSize(snapshot.sizeBytes, locale);
              return (
                <li
                  className="comma-task-panel-snapshot"
                  data-testid="task-panel-snapshot"
                  key={snapshot.slug}
                >
                  <Button
                    aria-label={messages.task_panel_snapshot_open({ name })}
                    className="comma-task-panel-pill"
                    data-interactive="true"
                    data-menu-open={
                      fileMenu.openOn === snapshot.file.path ? "true" : undefined
                    }
                    onContextMenu={(event) => fileMenu.open(event, snapshot.file)}
                    onPress={() => onOpenFile(snapshot.file)}
                  >
                    <span aria-hidden className="comma-task-panel-snapshot-glyph">
                      {updating ? (
                        <LoadingCircleIcon className="size-4 text-quaternary motion-safe:animate-spin" />
                      ) : (
                        <GithubBrandIcon className="size-4" />
                      )}
                    </span>
                    <span className="comma-task-panel-snapshot-text">
                      <span className="comma-task-panel-snapshot-title">
                        <span className="truncate" title={name}>
                          {name}
                        </span>
                        {size ? (
                          <span className="shrink-0 font-normal text-quaternary">
                            {size}
                          </span>
                        ) : null}
                      </span>
                      <span className="comma-task-panel-snapshot-meta">
                        <span className="comma-task-panel-snapshot-fact">
                          <BranchIcon aria-hidden />
                          <span className="truncate" title={snapshot.ref}>
                            {snapshot.ref}
                          </span>
                        </span>
                        <span
                          className="comma-task-panel-snapshot-sha"
                          title={snapshot.baseSha}
                        >
                          {snapshot.baseSha.slice(0, 7)}
                        </span>
                        <span className="comma-task-panel-snapshot-fact">
                          <LockIcon aria-hidden />
                          {messages.task_panel_snapshot_read_only()}
                        </span>
                      </span>
                    </span>
                  </Button>
                  <MenuTrigger>
                    <Button
                      aria-label={messages.task_panel_snapshot_actions({ name })}
                      className="comma-task-coding-more"
                      data-testid="task-panel-snapshot-menu"
                      isDisabled={updating}
                    >
                      <MoreHorizontalIcon />
                    </Button>
                    <MenuPopover placement="bottom end">
                      <Menu
                        aria-label={messages.task_panel_snapshot_actions({ name })}
                        onAction={(id) =>
                          id === "remove"
                            ? removeSnapshot(snapshot)
                            : refreshSnapshot(snapshot)
                        }
                      >
                        <MenuItem id="refresh">
                          {messages.task_panel_snapshot_refresh()}
                        </MenuItem>
                        {snapshot.removable ? (
                          <MenuItem id="remove">
                            {messages.task_panel_snapshot_remove()}
                          </MenuItem>
                        ) : null}
                      </Menu>
                    </MenuPopover>
                  </MenuTrigger>
                </li>
              );
            })}
            {repoSnapshots ? (
              <RepoSnapshotPrEntry
                changes={repoSnapshots.changes ?? []}
                conversationId={conversationId}
                groupId={groupId}
                onOpened={load}
                snapshots={repoSnapshots.snapshots}
              />
            ) : null}
            {docImports ? (
              <TaskDocSnapshotRows
                closed={closed}
                conversationId={conversationId}
                groupId={groupId}
                imports={docImports}
                onOpenFile={onOpenFile}
              />
            ) : null}
            {shown.map((file, index) => {
              const size = formatAttachmentSize(file.size, locale);
              return (
                <li key={file.path ?? `${file.message_id}:${file.index}`}>
                  <HoverCard
                    content={
                      <TaskFilePreviewCard
                        file={file}
                        groupId={groupId}
                        cache={previews}
                      />
                    }
                    // The panel is the window's trailing column: the card opens over the chat beside it.
                    placement="start top"
                    pointerOnly
                  >
                    <Button
                      aria-label={messages.task_panel_file_open({
                        name: file.file_name,
                      })}
                      className="comma-task-panel-pill max-w-full min-w-0"
                      data-interactive="true"
                      data-menu-open={
                        fileMenu.openOn ===
                        (file.path ?? `${file.message_id}:${file.index}`)
                          ? "true"
                          : undefined
                      }
                      data-testid="task-panel-file"
                      onContextMenu={(event) => fileMenu.open(event, file)}
                      onPress={() => onOpenFile(file)}
                      ref={index === focusIndex ? focusOnMount : undefined}
                    >
                      <FileTypeIcon
                        className="size-4"
                        fileName={file.file_name}
                        mimeType={file.mime_type ?? undefined}
                      />
                      <span className="truncate" title={file.file_name}>
                        {file.file_name}
                      </span>
                      {size ? (
                        <span className="shrink-0 font-normal text-quaternary">
                          {size}
                        </span>
                      ) : null}
                    </Button>
                  </HoverCard>
                </li>
              );
            })}
            {hidden > 0 ? (
              <li data-fold="true">
                <Button
                  className="comma-task-panel-pill max-w-full min-w-0"
                  data-interactive="true"
                  data-testid="task-panel-files-more"
                  onPress={() => {
                    setAll(true);
                    setFocusIndex(shown.length);
                  }}
                >
                  <span aria-hidden="true" className="comma-icon-slot size-4 shrink-0">
                    <MoreHorizontalIcon className="size-3.5 text-quaternary" />
                  </span>
                  <span className="truncate font-normal text-tertiary">
                    {messages.task_panel_files_more({
                      count: hidden,
                      formattedCount: formatNumber(hidden, locale),
                    })}
                  </span>
                </Button>
              </li>
            ) : null}
            {repoSnapshots ? (
              <li>
                <Button
                  className="comma-task-panel-pill max-w-full min-w-0"
                  data-interactive="true"
                  data-testid="task-panel-snapshot-import"
                  onPress={() => setImporting(true)}
                >
                  <span aria-hidden="true" className="comma-icon-slot size-4 shrink-0">
                    <PlusSmallIcon className="size-3.5 text-quaternary" />
                  </span>
                  <span className="truncate font-normal text-tertiary">
                    {messages.task_panel_snapshot_import()}
                  </span>
                </Button>
              </li>
            ) : null}
            {docImports && !closed ? (
              <li>
                <TaskDocImportEntry conversationId={conversationId} groupId={groupId} />
              </li>
            ) : null}
          </ul>
        ) : null
      ) : (
        <p
          className="comma-task-panel-muted"
          data-testid="task-panel-files-unavailable"
        >
          {value.status === "indexing"
            ? messages.task_panel_files_indexing()
            : messages.task_panel_files_failed()}
        </p>
      )}
      {fileMenu.menu}
      {importing && repoSnapshots ? (
        <RepoSnapshotDialog
          conversationId={conversationId}
          groupId={groupId}
          onClose={() => setImporting(false)}
          onImported={load}
          workspaceId={repoSnapshots.workspaceId}
        />
      ) : null}
    </section>
  );
}

const snapshotName = (snapshot: RepoSnapshot) => `${snapshot.owner}/${snapshot.repo}`;

function focusOnMount(node: HTMLElement | null) {
  node?.focus();
}
