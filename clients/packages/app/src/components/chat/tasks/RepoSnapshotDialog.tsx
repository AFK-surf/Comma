// Imports a read-only snapshot of a GitHub repository into a Team Workspace's Task together
// (`collaborations.importRepoSnapshot`). The person chooses one of the repositories and branches their own Team
// Workspace's GitHub account reaches (`coding.repos`, `coding.branches`), reads what the import shares, and confirms.
// Without a GitHub connection the dialog says so and opens Settings › Plugins to connect one.
//
// Bounds: one read of the repositories when the dialog opens, one of a repository's branches when it is chosen.
import type { CodingRepo } from "@comma/core/contract";
import { useCall } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown, type DropdownItem } from "@comma/ui/components/dropdown";
import { BranchIcon, GithubBrandIcon, LockIcon } from "@comma/ui/components/icons";
import { useEffect, useState } from "react";
import { useCommaSettingsOverlay } from "../../settingsOverlay";

type CommaMessages = ReturnType<typeof useCommaMessages>;

const repoKey = (repo: Pick<CodingRepo, "owner" | "name">) =>
  `${repo.owner}/${repo.name}`;

/** What a refused import or refresh says, by the server's code and status. */
export function repoSnapshotFailure(messages: CommaMessages, failure: unknown): string {
  const { code, status } = (failure ?? {}) as { code?: string; status?: number };
  if (code === "github_not_connected") return messages.repo_snapshot_not_connected();
  if (code === "github_reauthorization_required")
    return messages.repo_snapshot_reauthorize();
  if (code === "repository_too_large" || status === 413)
    return messages.repo_snapshot_too_large();
  if (code === "repository_not_found" || status === 422)
    return messages.repo_snapshot_not_found();
  if (status === 400) return messages.repo_snapshot_invalid();
  if (status === 403 || status === 404) return messages.repo_snapshot_forbidden();
  if (code === "github_failed" || status === 502)
    return messages.repo_snapshot_github_failed();
  return messages.repo_snapshot_failed();
}

export function RepoSnapshotDialog({
  groupId,
  conversationId,
  workspaceId,
  onClose,
  onImported,
}: {
  groupId: string;
  conversationId: string;
  /** The person's own Team Workspace, whose GitHub account lists and imports. */
  workspaceId: string;
  onClose: () => void;
  onImported: () => void;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const { openSettings } = useCommaSettingsOverlay();
  const [repos, setRepos] = useState<CodingRepo[] | null>(null);
  const [reposFailed, setReposFailed] = useState(false);
  const [notConnected, setNotConnected] = useState(false);
  const [repo, setRepo] = useState<string>();
  const [branches, setBranches] = useState<string[] | null>(null);
  const [branchesFailed, setBranchesFailed] = useState(false);
  // Each retry of a failed read of the branches.
  const [branchesTry, setBranchesTry] = useState(0);
  const [branch, setBranch] = useState<string>();
  const [pending, setPending] = useState(false);
  const [failure, setFailure] = useState<string>();

  useEffect(() => {
    let live = true;
    call("coding.repos", { workspaceId }).then(
      (answer) => live && setRepos(answer),
      (error: unknown) => {
        if (!live) return;
        if ((error as { code?: string }).code === "github_not_connected")
          setNotConnected(true);
        else setReposFailed(true);
      }
    );
    return () => {
      live = false;
    };
  }, [call, workspaceId]);

  const chosenRepo = repos?.find((r) => repoKey(r) === repo) ?? repos?.[0];
  useEffect(() => {
    setBranches(null);
    setBranchesFailed(false);
    if (!chosenRepo) return undefined;
    let live = true;
    call("coding.branches", {
      workspaceId,
      owner: chosenRepo.owner,
      name: chosenRepo.name,
    }).then(
      (answer) => live && setBranches(answer),
      () => {
        if (!live) return;
        setBranches([]);
        setBranchesFailed(true);
      }
    );
    return () => {
      live = false;
    };
  }, [branchesTry, call, chosenRepo, workspaceId]);

  const branchNames = [
    ...new Set(
      [chosenRepo?.defaultBranch, ...(branches ?? [])].filter((b): b is string => !!b)
    ),
  ];
  const chosenBranch = branch && branchNames.includes(branch) ? branch : branchNames[0];

  const close = () => {
    if (!pending) onClose();
  };
  const connect = () => {
    onClose();
    openSettings("plugins");
  };
  const confirm = async () => {
    if (!chosenRepo || !chosenBranch || pending) return;
    setPending(true);
    setFailure(undefined);
    try {
      await call("collaborations.importRepoSnapshot", {
        group: groupId,
        task: conversationId,
        owner: chosenRepo.owner,
        repo: chosenRepo.name,
        ref: chosenBranch,
      });
      onImported();
      onClose();
    } catch (error) {
      if ((error as { code?: string }).code === "github_not_connected")
        setNotConnected(true);
      else setFailure(repoSnapshotFailure(messages, error));
    } finally {
      setPending(false);
    }
  };

  if (notConnected)
    return (
      <Dialog
        actions={[
          {
            label: messages.settings_profile_cancel(),
            hierarchy: "secondary-gray",
            onPress: onClose,
          },
          {
            label: messages.repo_snapshot_connect(),
            hierarchy: "primary",
            onPress: connect,
          },
        ]}
        description={messages.repo_snapshot_not_connected()}
        isOpen
        onOpenChange={(open) => {
          if (!open) onClose();
        }}
        title={messages.repo_snapshot_title()}
      />
    );

  const repoItems: DropdownItem[] = (repos ?? []).map((r) => ({
    id: repoKey(r),
    label: repoKey(r),
    leading: <GithubBrandIcon className="size-4" />,
  }));
  const branchItems: DropdownItem[] = branchNames.map((b) => ({
    id: b,
    label: b,
    leading: <BranchIcon className="size-4" />,
  }));
  return (
    <Dialog
      actions={[
        {
          label: messages.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          disabled: pending,
          onPress: close,
        },
        {
          label: pending
            ? messages.repo_snapshot_importing()
            : messages.repo_snapshot_confirm(),
          hierarchy: "primary",
          disabled: pending || !chosenRepo || !chosenBranch,
          onPress: () => void confirm(),
        },
      ]}
      description={messages.repo_snapshot_description()}
      isDismissable={!pending}
      isOpen
      onOpenChange={(open) => {
        if (!open) close();
      }}
      title={messages.repo_snapshot_title()}
    >
      <div className="flex flex-col gap-lg" data-testid="repo-snapshot-dialog">
        <Dropdown
          className="w-full"
          disabled={pending || repoItems.length === 0}
          items={repoItems}
          label={messages.coding_repo()}
          loading={repos === null && !reposFailed}
          onChange={(next) => {
            setRepo(next);
            setBranch(undefined);
          }}
          placeholder={
            reposFailed
              ? messages.repo_snapshot_repos_failed()
              : repos?.length === 0
                ? messages.coding_repo_none()
                : messages.coding_repo()
          }
          size="sm"
          {...(chosenRepo ? { value: repoKey(chosenRepo) } : {})}
          virtualized={repoItems.length > 50}
        />
        <Dropdown
          className="w-full"
          disabled={pending || branchItems.length === 0}
          items={branchItems}
          label={messages.repo_snapshot_branch()}
          loading={!!chosenRepo && branches === null}
          onChange={setBranch}
          placeholder={messages.repo_snapshot_branch()}
          size="sm"
          {...(chosenBranch ? { value: chosenBranch } : {})}
        />
        {branchesFailed ? (
          <p
            className="-mt-md flex flex-wrap items-center gap-x-sm text-sm text-error-primary"
            data-testid="repo-snapshot-branches-failed"
            role="alert"
          >
            {messages.repo_snapshot_branches_failed()}
            <Button
              hierarchy="link-gray"
              onPress={() => setBranchesTry((n) => n + 1)}
              size="medium"
            >
              {messages.common_retry()}
            </Button>
          </p>
        ) : null}
        <p
          className="flex gap-sm rounded-lg bg-secondary px-lg py-md text-sm text-secondary"
          data-testid="repo-snapshot-notice"
        >
          <span className="comma-icon-slot flex h-5 shrink-0 items-center">
            <LockIcon aria-hidden className="size-4 text-quaternary" />
          </span>
          <span>{messages.repo_snapshot_notice()}</span>
        </p>
        {failure ? (
          <p
            className="text-sm text-error-primary"
            data-testid="repo-snapshot-failure"
            role="alert"
          >
            {failure}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}
