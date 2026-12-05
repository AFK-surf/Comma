import type { CodingTaskKeepalive } from "@comma/core/contract";
import { useCall } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { CloudIcon } from "@comma/ui/components/icons";
import { keepaliveDate } from "@comma/ui/components/task-workspace";
import { toast } from "@comma/ui/components/toast";
import { useCallback, useEffect, useId, useState } from "react";
import { useActiveWorkspace, useWorkspaces } from "../../activeWorkspace";
import { useWindowAttended } from "../../useWindowAttended";
import {
  CodingKeepaliveDialog,
  keepaliveErrorMessage,
  notifyWorkspaceKeepaliveChanged,
  subscribeWorkspaceKeepaliveChanged,
  type KeepaliveDays,
} from "./CodingKeepaliveDialog";
import type { CodingPanelTarget, SandboxPlace } from "./CodingSession";

/**
 * Team Workspace Always-On sandbox toggle, confirmation dialog, and renewal/release controls for `TaskDetailsPanel`.
 * Reads `coding.taskKeepalive` for the exact Task (supporting both shared `member_coding_sandbox` and isolated
 * `coding_sandbox`), refreshes on sandbox state changes / window focus / workspace keepalive mutations, and is
 * completely hidden for Personal Workspaces, Guest Workspaces, and Viewers (`eligible !== true`).
 */
export function CodingKeepaliveSection({
  coding,
  place,
  shown = true,
  working,
}: {
  coding: CodingPanelTarget;
  place: SandboxPlace;
  shown?: boolean | undefined;
  working?: boolean | undefined;
}) {
  const call = useCall();
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const workspaces = useWorkspaces();
  const activeWorkspace = useActiveWorkspace();
  const attended = useWindowAttended();

  const knownWorkspace =
    workspaces?.status === "ready"
      ? workspaces.workspaces.find((w) => w.id === coding.workspaceId)
      : activeWorkspace?.status === "ready" &&
          activeWorkspace.workspace?.id === coding.workspaceId
        ? activeWorkspace.workspace
        : undefined;

  const definitelyNonTeam =
    knownWorkspace !== undefined && knownWorkspace.kind !== "team";

  const [status, setStatus] = useState<CodingTaskKeepalive | null>(null);
  const [loadedKey, setLoadedKey] = useState<string | null>(null);
  const [dialogOpen, setDialogOpen] = useState(false);
  const [busy, setBusy] = useState(false);

  const scopeKey = `${coding.workspaceId}:${coding.taskId}`;
  const syncId = useId();

  const refresh = useCallback(() => {
    if (definitelyNonTeam || !shown) return;
    let active = true;
    void call("coding.taskKeepalive", {
      workspaceId: coding.workspaceId,
      taskId: coding.taskId,
    })
      .then((res) => {
        if (active) {
          setStatus(res);
          setLoadedKey(scopeKey);
        }
      })
      .catch(() => undefined);
    return () => {
      active = false;
    };
  }, [call, coding.taskId, coding.workspaceId, definitelyNonTeam, scopeKey, shown]);

  useEffect(() => refresh(), [refresh, place.state, working, attended]);

  useEffect(() => {
    if (definitelyNonTeam) return;
    return subscribeWorkspaceKeepaliveChanged(coding.workspaceId, syncId, () => {
      refresh();
    });
  }, [coding.workspaceId, definitelyNonTeam, refresh, syncId]);

  if (definitelyNonTeam) return null;
  if (loadedKey !== scopeKey || !status?.eligible) return null;

  const running = place.state === "ready" || place.state === "starting";
  const taskActive = Boolean(running && status.active && status.keepaliveUntil);
  if (!taskActive && !running) return null;

  const quota = status.quota ?? null;
  const untilDate =
    taskActive && status.keepaliveUntil
      ? keepaliveDate(status.keepaliveUntil, locale)
      : null;

  const openDialog = () => {
    setDialogOpen(true);
    refresh();
  };

  const handleConfirm = (days: KeepaliveDays) => {
    setBusy(true);
    void call("coding.setTaskKeepalive", {
      workspaceId: coding.workspaceId,
      taskId: coding.taskId,
      days,
    })
      .then((res) => {
        setStatus((prev) =>
          prev
            ? {
                ...prev,
                active: Boolean(res.keepaliveUntil),
                keepaliveUntil: res.keepaliveUntil,
                ...(res.quota !== undefined ? { quota: res.quota } : {}),
              }
            : prev
        );
        setDialogOpen(false);
        notifyWorkspaceKeepaliveChanged(coding.workspaceId, syncId);
        const formatted = res.keepaliveUntil
          ? keepaliveDate(res.keepaliveUntil, locale)
          : null;
        toast.success(
          taskActive
            ? messages.sandbox_keepalive_renewed({ date: formatted ?? "" })
            : messages.sandbox_keepalive_enabled({ date: formatted ?? "" })
        );
      })
      .catch((error: unknown) => {
        toast.error(
          keepaliveErrorMessage(
            messages,
            error,
            taskActive
              ? messages.sandbox_keepalive_renew_failed()
              : messages.sandbox_keepalive_enable_failed(),
            quota?.limit
          )
        );
        refresh();
      })
      .finally(() => setBusy(false));
  };

  const handleRelease = () => {
    setBusy(true);
    void call("coding.deleteTaskKeepalive", {
      workspaceId: coding.workspaceId,
      taskId: coding.taskId,
    })
      .then((res) => {
        setStatus((prev) =>
          prev
            ? {
                ...prev,
                active: false,
                keepaliveUntil: null,
                ...(res.quota !== undefined ? { quota: res.quota } : {}),
              }
            : prev
        );
        notifyWorkspaceKeepaliveChanged(coding.workspaceId, syncId);
        toast.success(messages.sandbox_keepalive_stopped());
      })
      .catch(() => {
        toast.error(messages.sandbox_keepalive_stop_failed());
      })
      .finally(() => setBusy(false));
  };

  return (
    <>
      {taskActive && untilDate ? (
        <div
          className="comma-task-panel-row flex-wrap gap-xs"
          data-testid="task-panel-coding-keepalive-active"
        >
          <span className="comma-task-panel-pill min-w-0">
            <CloudIcon className="size-5 shrink-0 text-quaternary" />
            <span className="truncate">
              {messages.sandbox_keepalive_until_label({ date: untilDate })}
            </span>
          </span>
          <span className="flex shrink-0 items-center gap-xs">
            <Button
              data-testid="task-panel-keepalive-renew"
              hierarchy="secondary-gray"
              isDisabled={busy}
              onPress={openDialog}
              size="xs"
            >
              {messages.sandbox_keepalive_renew()}
            </Button>
            <Button
              data-testid="task-panel-keepalive-release"
              hierarchy="secondary-gray"
              isDisabled={busy}
              onPress={handleRelease}
              size="xs"
            >
              {messages.sandbox_keepalive_release()}
            </Button>
          </span>
        </div>
      ) : quota?.limit === 0 ? (
        <>
          <div
            className="comma-task-panel-row"
            data-testid="task-panel-coding-keepalive"
          >
            <button
              className="comma-task-panel-pill min-w-0"
              data-testid="task-panel-keepalive-disabled"
              disabled
              type="button"
            >
              <CloudIcon className="size-5 shrink-0 text-quaternary" />
              <span className="truncate">
                {messages.sandbox_keepalive_toggle_label()}
              </span>
            </button>
          </div>
          <p
            className="comma-task-panel-muted"
            data-testid="task-panel-keepalive-disabled-hint"
          >
            {messages.sandbox_keepalive_disabled_no_quota()}
          </p>
        </>
      ) : (
        <div className="comma-task-panel-row" data-testid="task-panel-coding-keepalive">
          <button
            className="comma-task-panel-pill min-w-0"
            data-interactive="true"
            data-testid="task-panel-keepalive-trigger"
            disabled={busy}
            onClick={openDialog}
            type="button"
          >
            <CloudIcon className="size-5 shrink-0 text-quaternary" />
            <span className="truncate">
              {messages.sandbox_keepalive_toggle_label()}
            </span>
          </button>
        </div>
      )}

      {dialogOpen ? (
        <CodingKeepaliveDialog
          busy={busy}
          currentUntil={taskActive ? status.keepaliveUntil : null}
          isOpen
          isRenewal={taskActive}
          memberCapCredits={status.memberCapCredits}
          memberRemainingCredits={status.memberRemainingCredits}
          onClose={() => setDialogOpen(false)}
          onConfirm={handleConfirm}
          quota={quota}
          sandboxKind={status.sandboxKind}
        />
      ) : null}
    </>
  );
}
