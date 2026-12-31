// Reviews a sandbox's change to a repository snapshot of a Team Workspace's Task together and opens it as a pull
// request with the person's own GitHub account (`collaborations.previewRepoSnapshotPr`,
// `collaborations.createRepoSnapshotPr`). The diff is the server's, computed from the snapshot and the sandbox's files;
// what is opened is only what was reviewed (`proposalSha256`). The dialog always says the pull request is the
// person's own and may run the repository's CI, and asks them to confirm the files it cannot show whole before it opens.
//
// Bounds: one preview when the dialog opens, when the snapshot or change chosen changes and on each reload; one
// request when the person opens the pull request.
import type {
  RepoSnapshot,
  RepoSnapshotChanges,
  RepoSnapshotPrFile,
  RepoSnapshotPrPreview,
} from "@comma/core/contract";
import { useCall } from "@comma/core-client";
import { formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown, type DropdownItem } from "@comma/ui/components/dropdown";
import {
  ArrowRightIcon,
  BranchIcon,
  ChevronDownSmallIcon,
  ExclamationTriangleIcon,
  GithubBrandIcon,
  PullRequestIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { toast } from "@comma/ui/components/toast";
import { useEffect, useState } from "react";
import { Button as AriaButton } from "react-aria-components";
import {
  defaultRepoSnapshotBranch,
  repoSnapshotBranchProblem,
} from "@comma/core/repo-snapshot-branch";
import { openNativePlatformExternalUrl } from "../../../nativePlatformActions";
import { useCommaSettingsOverlay } from "../../settingsOverlay";
import {
  CodingFileName,
  CodingLineCounts,
  DiffBlock,
  codingFileStatus,
} from "./CodingSession";

type CommaMessages = ReturnType<typeof useCommaMessages>;

/** A refusal as the dialog words it, and what the person can do about it there. */
export type RepoSnapshotPrFailure = {
  text: string;
  /** `reload`: the diff is stale, read it again; `connect`: connect GitHub in Settings. */
  remedy: "reload" | "connect" | null;
};

const plain = (text: string): RepoSnapshotPrFailure => ({ text, remedy: null });

/** What a refused preview or pull request says, by the server's code and status. */
export function repoSnapshotPrFailure(
  messages: CommaMessages,
  failure: unknown,
  repo: string,
  /** The new branch the refused pull request asked for: `branch_exists` does not name it. */
  branch = ""
): RepoSnapshotPrFailure {
  const { code, status, detail } = (failure ?? {}) as {
    code?: string;
    status?: number;
    detail?: { branch?: unknown; limit_files?: unknown; message?: unknown };
  };
  switch (code) {
    case "proposal_changed":
      return { text: messages.repo_snapshot_pr_changed(), remedy: "reload" };
    case "base_sha_mismatch":
    case "snapshot_changed":
      return { text: messages.repo_snapshot_pr_snapshot_changed(), remedy: "reload" };
    case "github_not_connected":
      return { text: messages.repo_snapshot_pr_not_connected(), remedy: "connect" };
    case "github_reauthorization_required":
      return { text: messages.repo_snapshot_pr_reauthorize(), remedy: "connect" };
    case "branch_exists":
      return plain(
        messages.repo_snapshot_pr_branch_exists({
          branch: typeof detail?.branch === "string" ? detail.branch : branch,
        })
      );
    case "github_write_forbidden":
      return plain(messages.repo_snapshot_pr_write_forbidden({ repo }));
    case "workflow_files_not_allowed":
      return plain(messages.repo_snapshot_pr_workflows());
    case "base_ref_not_branch":
      return plain(messages.repo_snapshot_pr_base_not_branch());
    case "repository_not_found":
      return plain(messages.repo_snapshot_pr_repo_not_found({ repo }));
    case "task_closed":
      return plain(messages.repo_snapshot_pr_task_closed());
    case "changes_too_large":
      return plain(
        messages.repo_snapshot_pr_too_large({
          limit: String(
            typeof detail?.limit_files === "number" ? detail.limit_files : 500
          ),
        })
      );
    case "pull_request_failed":
      return typeof detail?.branch === "string"
        ? plain(messages.repo_snapshot_pr_partly_failed({ branch: detail.branch }))
        : plain(messages.repo_snapshot_pr_failed());
    case "invalid_changes":
      return plain(
        messages.repo_snapshot_pr_invalid_changes({
          reason: typeof detail?.message === "string" ? detail.message : "",
        })
      );
    case "no_changes":
      return plain(messages.repo_snapshot_pr_no_changes());
    case "changes_not_found":
      return plain(messages.repo_snapshot_pr_changes_not_found());
    case "github_failed":
      return plain(messages.repo_snapshot_pr_github_failed());
    default:
      if (status === 403 || status === 404)
        return plain(messages.repo_snapshot_pr_forbidden());
      if (status === 502) return plain(messages.repo_snapshot_pr_github_failed());
      return plain(messages.repo_snapshot_pr_failed());
  }
}

/** The Files section's row that opens the dialog: only where a snapshot and a sandbox's change are both there. */
export function RepoSnapshotPrEntry({
  groupId,
  conversationId,
  snapshots,
  changes,
  onOpened,
}: {
  groupId: string;
  conversationId: string;
  snapshots: readonly RepoSnapshot[];
  changes: readonly RepoSnapshotChanges[];
  onOpened: () => void;
}) {
  const messages = useCommaMessages();
  const [open, setOpen] = useState(false);
  if (snapshots.length === 0 || changes.length === 0) return null;
  return (
    <li>
      <AriaButton
        className="comma-task-panel-pill max-w-full min-w-0"
        data-interactive="true"
        data-testid="task-panel-snapshot-pr"
        onPress={() => setOpen(true)}
      >
        <span aria-hidden="true" className="comma-icon-slot size-4 shrink-0">
          <PullRequestIcon className="size-4 text-quaternary" />
        </span>
        <span className="truncate font-normal text-tertiary">
          {messages.repo_snapshot_pr_entry()}
        </span>
      </AriaButton>
      {open ? (
        <RepoSnapshotPrDialog
          changes={changes}
          conversationId={conversationId}
          groupId={groupId}
          onClose={() => setOpen(false)}
          onOpened={onOpened}
          snapshots={snapshots}
        />
      ) : null}
    </li>
  );
}

type PreviewState =
  | { state: "loading" }
  | { state: "ready"; value: RepoSnapshotPrPreview }
  | { state: "failed"; error: unknown };

export function RepoSnapshotPrDialog({
  groupId,
  conversationId,
  snapshots,
  changes,
  onClose,
  onOpened,
}: {
  groupId: string;
  conversationId: string;
  snapshots: readonly RepoSnapshot[];
  changes: readonly RepoSnapshotChanges[];
  onClose: () => void;
  onOpened: () => void;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const { openSettings } = useCommaSettingsOverlay();
  const [slug, setSlug] = useState(snapshots[0]?.slug);
  const [changesPath, setChangesPath] = useState(changes[0]?.changesPath);
  const snapshot = snapshots.find((s) => s.slug === slug) ?? snapshots[0];
  const change = changes.find((c) => c.changesPath === changesPath) ?? changes[0];
  const repo = snapshot ? `${snapshot.owner}/${snapshot.repo}` : "";
  // Each reload of the diff (a retry, or after the change moved).
  const [reads, setReads] = useState(0);
  const [preview, setPreview] = useState<PreviewState>({ state: "loading" });
  const [branch, setBranch] = useState<string | null>(null);
  const [title, setTitle] = useState("");
  const [body, setBody] = useState("");
  const [acknowledged, setAcknowledged] = useState(false);
  const [pending, setPending] = useState(false);
  // The last refusal of the pull request, as the server gave it.
  const [failure, setFailure] = useState<{ error: unknown; branch: string } | null>(
    null
  );

  // Read by what names the change, not by the objects: the Files section reads its list again after each of the
  // Worker's turns, and a review in progress must not start over for that.
  const slugNow = snapshot?.slug;
  const baseSha = snapshot?.baseSha;
  const changesNow = change?.changesPath;
  const deletedNow = change?.deletedPath ?? null;
  useEffect(() => {
    if (!slugNow || !baseSha || !changesNow) return undefined;
    let live = true;
    setPreview({ state: "loading" });
    setAcknowledged(false);
    setFailure(null);
    call("collaborations.previewRepoSnapshotPr", {
      group: groupId,
      task: conversationId,
      slug: slugNow,
      baseSha,
      changes: { changesPath: changesNow, deletedPath: deletedNow },
    }).then(
      (value) => live && setPreview({ state: "ready", value }),
      (error: unknown) => live && setPreview({ state: "failed", error })
    );
    return () => {
      live = false;
    };
  }, [baseSha, call, changesNow, conversationId, deletedNow, groupId, reads, slugNow]);

  const ready = preview.state === "ready" ? preview.value : null;
  const branchName =
    branch ?? (ready ? defaultRepoSnapshotBranch(ready.proposalSha256) : "");
  const branchProblem = ready
    ? repoSnapshotBranchProblem(branchName, ready.baseRef)
    : null;
  const unshown = ready?.unshown ?? [];
  const refusal = failure
    ? repoSnapshotPrFailure(messages, failure.error, repo, failure.branch)
    : null;
  const openable =
    !!ready &&
    !pending &&
    // A diff the change moved away from is never opened: it is read again first.
    refusal?.remedy !== "reload" &&
    branchProblem === null &&
    title.trim() !== "" &&
    (unshown.length === 0 || acknowledged);

  const close = () => {
    if (!pending) onClose();
  };
  const reload = () => setReads((n) => n + 1);
  const connect = () => {
    onClose();
    openSettings("plugins");
  };
  const submit = async () => {
    if (!openable || !snapshot || !change || !ready) return;
    setPending(true);
    setFailure(null);
    try {
      const made = await call("collaborations.createRepoSnapshotPr", {
        group: groupId,
        task: conversationId,
        slug: snapshot.slug,
        baseSha: snapshot.baseSha,
        changes: change,
        proposalSha256: ready.proposalSha256,
        branch: branchName,
        title: title.trim(),
        body,
      });
      toast.success(
        () => messages.repo_snapshot_pr_opened({ number: String(made.number) }),
        {
          actions: [
            {
              label: () => messages.repo_snapshot_pr_view(),
              onPress: () => void openNativePlatformExternalUrl(made.url),
            },
          ],
          testId: "repo-snapshot-pr-opened",
        }
      );
      onOpened();
      onClose();
    } catch (error) {
      setFailure({ error, branch: branchName });
    } finally {
      setPending(false);
    }
  };

  const snapshotItems: DropdownItem[] = snapshots.map((s) => ({
    id: s.slug,
    label: `${s.owner}/${s.repo}`,
    leading: <GithubBrandIcon className="size-4" />,
  }));
  const changeItems: DropdownItem[] = changes.map((c) => ({
    id: c.changesPath,
    label: c.changesPath.replace(`/task/${conversationId}/`, ""),
  }));

  return (
    <Dialog
      actions={[
        {
          label: messages.coding_pr_cancel(),
          hierarchy: "secondary-gray",
          disabled: pending,
          onPress: close,
        },
        {
          label: pending
            ? messages.repo_snapshot_pr_submitting()
            : messages.repo_snapshot_pr_submit(),
          hierarchy: "primary",
          disabled: !openable,
          onPress: () => void submit(),
        },
      ]}
      className="w-dialog-wide"
      isDismissable={!pending}
      isOpen
      onOpenChange={(isOpen) => {
        if (!isOpen) close();
      }}
      title={messages.repo_snapshot_pr_title()}
    >
      <div className="comma-snapshot-pr" data-testid="repo-snapshot-pr-dialog">
        {snapshots.length > 1 || changes.length > 1 ? (
          <div className="comma-snapshot-pr-sources">
            {snapshots.length > 1 ? (
              <Dropdown
                className="min-w-0 flex-1"
                disabled={pending}
                items={snapshotItems}
                label={messages.repo_snapshot_pr_snapshot()}
                onChange={setSlug}
                size="sm"
                {...(snapshot ? { value: snapshot.slug } : {})}
              />
            ) : null}
            {changes.length > 1 ? (
              <Dropdown
                className="min-w-0 flex-1"
                disabled={pending}
                items={changeItems}
                label={messages.repo_snapshot_pr_changes()}
                onChange={setChangesPath}
                size="sm"
                {...(change ? { value: change.changesPath } : {})}
              />
            ) : null}
          </div>
        ) : null}
        {snapshot ? (
          <div
            className="comma-snapshot-pr-target"
            data-testid="repo-snapshot-pr-target"
          >
            <span className="comma-snapshot-pr-target-repo">
              <GithubBrandIcon aria-hidden className="size-4 shrink-0" />
              <span className="truncate">{repo}</span>
            </span>
            <ArrowRightIcon aria-hidden className="size-4 shrink-0 text-quaternary" />
            <span className="comma-snapshot-pr-target-ref">
              <BranchIcon aria-hidden className="size-4 shrink-0 text-quaternary" />
              <span className="truncate">{ready?.baseRef ?? snapshot.ref}</span>
              <span className="comma-snapshot-pr-sha" title={snapshot.baseSha}>
                {(ready?.baseSha ?? snapshot.baseSha).slice(0, 7)}
              </span>
            </span>
            {ready ? (
              <span className="comma-snapshot-pr-target-totals">
                <span>
                  {messages.coding_changes_files({
                    count: formatNumber(ready.files.length, locale),
                  })}
                </span>
                <CodingLineCounts
                  additions={ready.additions}
                  deletions={ready.deletions}
                />
              </span>
            ) : null}
          </div>
        ) : null}
        <p
          className="comma-snapshot-pr-notice"
          data-testid="repo-snapshot-pr-ci-notice"
        >
          <span aria-hidden className="comma-snapshot-pr-notice-icon">
            <ExclamationTriangleIcon />
          </span>
          <span>
            <strong className="font-medium text-primary">
              {messages.repo_snapshot_pr_ci_notice_lead()}
            </strong>
            {messages.repo_snapshot_pr_ci_notice()}
          </span>
        </p>
        {preview.state === "loading" ? (
          <output className="comma-snapshot-pr-loading">
            <LoadingIndicator label={messages.repo_snapshot_pr_loading()} />
          </output>
        ) : preview.state === "failed" ? (
          <FailureNote
            failure={repoSnapshotPrFailure(messages, preview.error, repo)}
            messages={messages}
            onConnect={connect}
            onReload={reload}
            retry
            testId="repo-snapshot-pr-preview-failed"
          />
        ) : (
          <>
            <div
              className="comma-snapshot-pr-files"
              data-testid="repo-snapshot-pr-files"
            >
              {preview.value.files.map((file) => (
                <PreviewFile file={file} key={file.path} messages={messages} />
              ))}
            </div>
            {unshown.length > 0 ? (
              <div
                className="comma-snapshot-pr-unshown"
                data-testid="repo-snapshot-pr-unshown"
              >
                <p className="comma-snapshot-pr-unshown-title">
                  <span aria-hidden className="comma-snapshot-pr-notice-icon">
                    <ExclamationTriangleIcon />
                  </span>
                  {messages.repo_snapshot_pr_unshown_title()}
                </p>
                <ul className="comma-snapshot-pr-unshown-list">
                  {unshown.map((path) => (
                    <li key={path} title={path}>
                      {path}
                    </li>
                  ))}
                </ul>
                <Checkbox
                  checked={acknowledged}
                  disabled={pending}
                  label={messages.repo_snapshot_pr_unshown_ack()}
                  onChange={(event) => setAcknowledged(event.target.checked)}
                  size="sm"
                />
              </div>
            ) : null}
            <div className="comma-snapshot-pr-form">
              <InputField
                disabled={pending}
                {...(branchProblem === "invalid"
                  ? { errorMessage: messages.repo_snapshot_pr_branch_invalid() }
                  : branchProblem === "base"
                    ? {
                        errorMessage: messages.repo_snapshot_pr_branch_base({
                          base: preview.value.baseRef,
                        }),
                      }
                    : {})}
                fieldSize="sm"
                label={messages.repo_snapshot_pr_branch()}
                leadingIcon={<BranchIcon className="size-4 text-quaternary" />}
                maxLength={200}
                onChange={(event) => setBranch(event.target.value.trim())}
                value={branchName}
                className="comma-snapshot-pr-branch w-auto"
              />
              <InputField
                disabled={pending}
                fieldSize="sm"
                label={messages.coding_pr_field_title()}
                maxLength={256}
                onChange={(event) => setTitle(event.target.value)}
                placeholder={messages.repo_snapshot_pr_title_placeholder()}
                required
                value={title}
                className="comma-snapshot-pr-title w-auto"
              />
              <label className="comma-snapshot-pr-body">
                <span className="comma-snapshot-pr-label">
                  {messages.coding_pr_field_body()}
                </span>
                <textarea
                  className="comma-snapshot-pr-textarea"
                  onChange={(event) => setBody(event.target.value)}
                  placeholder={messages.coding_pr_body_placeholder()}
                  readOnly={pending}
                  value={body}
                />
              </label>
            </div>
          </>
        )}
        {refusal ? (
          <FailureNote
            failure={refusal}
            messages={messages}
            onConnect={connect}
            onReload={reload}
            retry={false}
            testId="repo-snapshot-pr-failure"
          />
        ) : null}
      </div>
    </Dialog>
  );
}

/**
 * A refusal, with what the person can do about it here: read the diff again (a stale diff, or a preview that failed:
 * `onReload`), or connect GitHub. Other refusals of the pull request are fixed in the form, then opened again.
 */
function FailureNote({
  failure,
  messages,
  onConnect,
  onReload,
  retry,
  testId,
}: {
  failure: RepoSnapshotPrFailure;
  messages: CommaMessages;
  onConnect: () => void;
  onReload: () => void;
  /** A failed preview: the read is tried again. */
  retry: boolean;
  testId: string;
}) {
  const action =
    failure.remedy === "connect" ? (
      <Button hierarchy="link-gray" onPress={onConnect} size="medium">
        {messages.repo_snapshot_connect()}
      </Button>
    ) : failure.remedy === "reload" || retry ? (
      <Button hierarchy="link-gray" onPress={onReload} size="medium">
        {failure.remedy === "reload"
          ? messages.repo_snapshot_pr_reload()
          : messages.common_retry()}
      </Button>
    ) : null;
  return (
    <p className="comma-snapshot-pr-failure" data-testid={testId} role="alert">
      <span>{failure.text}</span>
      {action}
    </p>
  );
}

/** One file of the change: its header, then the server's diff, or why it is not shown. */
function PreviewFile({
  file,
  messages,
}: {
  file: RepoSnapshotPrFile;
  messages: CommaMessages;
}) {
  const [open, setOpen] = useState(true);
  const slash = file.path.lastIndexOf("/");
  const name = slash === -1 ? file.path : file.path.slice(slash + 1);
  const status = codingFileStatus(messages, file.status);
  return (
    <section
      className="comma-coding-changes-file"
      data-open={open ? "true" : "false"}
      data-testid="repo-snapshot-pr-file"
    >
      <div className="comma-coding-changes-file-head">
        <button
          aria-expanded={open}
          aria-label={messages.coding_changes_fold_file({ name })}
          className="comma-coding-changes-fold"
          data-no-press-feedback
          onClick={() => setOpen((was) => !was)}
          type="button"
        >
          <ChevronDownSmallIcon />
        </button>
        <CodingFileName path={file.path} />
        {status ? <span className="comma-task-coding-status">{status}</span> : null}
        {file.binary ? (
          <span className="comma-snapshot-pr-tag">
            {messages.repo_snapshot_pr_binary()}
          </span>
        ) : file.truncated ? (
          <span className="comma-snapshot-pr-tag">
            {messages.repo_snapshot_pr_truncated()}
          </span>
        ) : null}
        {file.additions !== null && file.deletions !== null ? (
          <CodingLineCounts additions={file.additions} deletions={file.deletions} />
        ) : null}
      </div>
      {open ? (
        file.patch && !file.binary ? (
          <>
            <DiffBlock diff={file.patch} />
            {file.truncated ? (
              <p className="comma-coding-changes-omitted">
                {messages.repo_snapshot_pr_truncated_note()}
              </p>
            ) : null}
          </>
        ) : (
          <p className="comma-coding-changes-omitted">
            {file.binary
              ? messages.repo_snapshot_pr_binary_note()
              : messages.repo_snapshot_pr_truncated_note()}
          </p>
        )
      ) : null}
    </section>
  );
}
