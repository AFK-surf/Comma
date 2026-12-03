import type { CodingKeepalive } from "@comma/core";
import { useCall } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { SandboxKeepaliveBar } from "@comma/ui/components/task-workspace";
import { toast } from "@comma/ui/components/toast";
import { useEffect, useRef, useState, type ReactElement } from "react";

/** A keepalive as read for one workspace: an answer for another one is never shown. */
interface Shown {
  workspaceId: string;
  keepalive: CodingKeepalive;
}

/**
 * The person's shared sandbox keepalive above their Tasks: one `coding.keepalive` read when the workspace shown
 * changes, nothing while no lease holds the sandbox. Stop releases every lease (`coding.releaseKeepalive`).
 */
export function SandboxKeepaliveNotice({
  workspaceId,
}: {
  workspaceId: string | undefined;
}): ReactElement | null {
  const call = useCall();
  const messages = useCommaMessages();
  const [shown, setShown] = useState<Shown | null>(null);
  const [stopping, setStopping] = useState(false);
  const current = useRef(workspaceId);
  current.current = workspaceId;

  useEffect(() => {
    if (!workspaceId) return;
    let live = true;
    call("coding.keepalive", { workspaceId })
      .then((keepalive) => {
        if (live) setShown({ workspaceId, keepalive });
      })
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [call, workspaceId]);

  const keepalive = shown && shown.workspaceId === workspaceId ? shown.keepalive : null;
  if (!workspaceId || !keepalive?.active || !keepalive.until) return null;

  const stop = () => {
    const asked = workspaceId;
    setStopping(true);
    call("coding.releaseKeepalive", { workspaceId: asked })
      .then((released) => {
        if (current.current === asked)
          setShown({ workspaceId: asked, keepalive: released });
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

  return (
    <SandboxKeepaliveBar onStop={stop} stopping={stopping} until={keepalive.until} />
  );
}
