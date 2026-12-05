import type { CodingKeepalive } from "@comma/core";
import { useCall } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  SandboxKeepaliveBar,
  keepaliveDate,
} from "@comma/ui/components/task-workspace";
import { toast } from "@comma/ui/components/toast";
import {
  useCallback,
  useEffect,
  useId,
  useRef,
  useState,
  type ReactElement,
} from "react";
import {
  CodingKeepaliveDialog,
  keepaliveErrorMessage,
  notifyWorkspaceKeepaliveChanged,
  subscribeWorkspaceKeepaliveChanged,
  type KeepaliveDays,
} from "../chat/tasks/CodingKeepaliveDialog";

/** A keepalive as read for one workspace: an answer for another one is never shown. */
interface Shown {
  workspaceId: string;
  keepalive: CodingKeepalive;
}

/**
 * The person's shared sandbox keepalive above their Tasks: one `coding.keepalive` read when the workspace shown
 * changes, nothing while no lease holds the sandbox. Stop releases every lease (`coding.releaseKeepalive`). For
 * eligible Team Workspace managers, Renew opens the shared confirmation dialog (`CodingKeepaliveDialog`) so long
 * leases are never accidentally shortened, and stays synchronized with `CodingKeepaliveSection`.
 */
export function SandboxKeepaliveNotice({
  workspaceId,
}: {
  workspaceId: string | undefined;
}): ReactElement | null {
  const call = useCall();
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const [shown, setShown] = useState<Shown | null>(null);
  const [stopping, setStopping] = useState(false);
  const [renewing, setRenewing] = useState(false);
  const [dialogOpen, setDialogOpen] = useState(false);
  const [renewTaskId, setRenewTaskId] = useState<string | null>(null);
  const [renewTaskUntil, setRenewTaskUntil] = useState<string | null>(null);
  const current = useRef(workspaceId);
  current.current = workspaceId;
  const renewTaskIdRef = useRef(renewTaskId);
  renewTaskIdRef.current = renewTaskId;
  const syncId = useId();

  const refresh = useCallback(() => {
    if (!workspaceId) return;
    let live = true;
    void call("coding.keepalive", { workspaceId })
      .then((keepalive) => {
        if (!live) return;
        setShown({ workspaceId, keepalive });
        const target = renewTaskIdRef.current;
        if (target && (!keepalive.active || !keepalive.taskIds.includes(target))) {
          setDialogOpen(false);
          setRenewTaskId(null);
          setRenewTaskUntil(null);
        }
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [call, workspaceId]);

  useEffect(() => refresh(), [refresh]);

  useEffect(() => {
    if (!dialogOpen || !workspaceId || !renewTaskId) {
      setRenewTaskUntil(null);
      return;
    }
    let live = true;
    void call("coding.taskKeepalive", { workspaceId, taskId: renewTaskId })
      .then((taskKeepalive) => {
        if (!live) return;
        if (taskKeepalive && "keepaliveUntil" in taskKeepalive) {
          setRenewTaskUntil(taskKeepalive.keepaliveUntil ?? null);
        }
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [call, dialogOpen, renewTaskId, workspaceId]);

  useEffect(() => {
    if (!workspaceId) return;
    return subscribeWorkspaceKeepaliveChanged(workspaceId, syncId, () => {
      refresh();
    });
  }, [refresh, syncId, workspaceId]);

  const keepalive = shown && shown.workspaceId === workspaceId ? shown.keepalive : null;
  if (!workspaceId || !keepalive?.active || !keepalive.until) return null;

  const stop = () => {
    const asked = workspaceId;
    setStopping(true);
    call("coding.releaseKeepalive", { workspaceId: asked })
      .then((released) => {
        if (current.current === asked)
          setShown({ workspaceId: asked, keepalive: released });
        notifyWorkspaceKeepaliveChanged(asked, syncId);
        toast.success(messages.sandbox_keepalive_stopped(), {
          id: "comma-sandbox-keepalive-stopped",
        });
      })
      .catch(() =>
        toast.error(messages.sandbox_keepalive_stop_failed(), {
          id: "comma-sandbox-keepalive-stop-failed",
        })
      )
      .finally(() => setStopping(false));
  };

  const canRenew = Boolean(keepalive.eligible && keepalive.taskIds.length > 0);

  const openRenewDialog = () => {
    const taskId = keepalive.taskIds[0] ?? null;
    if (!taskId) return;
    setRenewTaskId(taskId);
    setRenewTaskUntil(keepalive.until);
    setDialogOpen(true);
    refresh();
  };

  const confirmRenew = (days: KeepaliveDays) => {
    const taskId = renewTaskId;
    if (!taskId) return;
    const asked = workspaceId;
    setRenewing(true);
    call("coding.setTaskKeepalive", { workspaceId: asked, taskId, days })
      .then((result) => {
        setDialogOpen(false);
        setRenewTaskId(null);
        setRenewTaskUntil(null);
        if (current.current === asked) refresh();
        notifyWorkspaceKeepaliveChanged(asked, syncId);
        const formatted = result.keepaliveUntil
          ? keepaliveDate(result.keepaliveUntil, locale)
          : null;
        toast.success(messages.sandbox_keepalive_renewed({ date: formatted ?? "" }), {
          id: "comma-sandbox-keepalive-renewed",
        });
      })
      .catch((error: unknown) => {
        toast.error(
          keepaliveErrorMessage(
            messages,
            error,
            messages.sandbox_keepalive_renew_failed(),
            keepalive.quota?.limit
          ),
          { id: "comma-sandbox-keepalive-renew-failed" }
        );
        refresh();
      })
      .finally(() => setRenewing(false));
  };

  return (
    <>
      <SandboxKeepaliveBar
        onRenew={canRenew ? openRenewDialog : undefined}
        onStop={stop}
        renewing={renewing}
        stopping={stopping}
        until={keepalive.until}
      />
      {dialogOpen && renewTaskId ? (
        <CodingKeepaliveDialog
          busy={renewing}
          currentUntil={renewTaskUntil}
          isOpen
          isRenewal
          memberCapCredits={keepalive.memberCapCredits}
          memberRemainingCredits={keepalive.memberRemainingCredits}
          onClose={() => {
            setDialogOpen(false);
            setRenewTaskId(null);
            setRenewTaskUntil(null);
          }}
          onConfirm={confirmRenew}
          quota={keepalive.quota}
          sandboxKind="member_coding_sandbox"
          targetTaskId={renewTaskId}
        />
      ) : null}
    </>
  );
}
