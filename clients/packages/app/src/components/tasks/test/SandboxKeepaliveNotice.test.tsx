import { CoreError } from "@comma/core-client";
import { act, render, screen, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { toast } from "@comma/ui/components/toast";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { SandboxKeepaliveNotice } from "../SandboxKeepaliveNotice";

const held = (taskCount: number) => ({
  active: true,
  until: "2026-12-31T08:00:00Z",
  taskCount,
  taskIds: Array.from({ length: Math.min(taskCount, 200) }, (_, i) => `cnv_${i}`),
});
const none = { active: false, until: null, taskCount: 0, taskIds: [] };

describe("SandboxKeepaliveNotice", () => {
  it("shows the keepalive, however many Tasks hold one, and releases it", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore({
      calls: (name) =>
        name === "coding.keepalive"
          ? held(250)
          : name === "coding.releaseKeepalive"
            ? { ...none, released: 250 }
            : null,
    });
    render(core.wrap(<SandboxKeepaliveNotice workspaceId="ws_a" />));
    expect(await screen.findByTestId("sandbox-keepalive-bar")).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Stop keepalive" }));
    await waitFor(() =>
      expect(screen.queryByTestId("sandbox-keepalive-bar")).toBeNull()
    );
    expect(core.sentTo("coding.releaseKeepalive")).toEqual([{ workspaceId: "ws_a" }]);
  });

  it("shows nothing while no lease holds the sandbox", async () => {
    const core = createScriptedCore({
      calls: (name) => (name === "coding.keepalive" ? none : null),
    });
    render(core.wrap(<SandboxKeepaliveNotice workspaceId="ws_a" />));
    await waitFor(() => expect(core.sentTo("coding.keepalive")).toHaveLength(1));
    expect(screen.queryByTestId("sandbox-keepalive-bar")).toBeNull();
  });

  it("does not show one workspace's keepalive in another", async () => {
    const answers: ((value: unknown) => void)[] = [];
    const core = createScriptedCore({
      calls: (name, params) => {
        if (name !== "coding.keepalive") return null;
        return (params as { workspaceId: string }).workspaceId === "ws_a"
          ? new Promise((resolve) => {
              answers.push(resolve);
            })
          : none;
      },
    });
    const { rerender } = render(
      core.wrap(<SandboxKeepaliveNotice workspaceId="ws_a" />)
    );
    rerender(core.wrap(<SandboxKeepaliveNotice workspaceId="ws_b" />));
    await waitFor(() => expect(core.sentTo("coding.keepalive")).toHaveLength(2));
    await act(async () => answers[0]?.(held(1)));
    expect(screen.queryByTestId("sandbox-keepalive-bar")).toBeNull();
  });

  it("shows Renew for eligible Team Workspace, opens dialog, and renews", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore({
      calls: (name) =>
        name === "coding.keepalive"
          ? {
              ...held(1),
              eligible: true,
              quota: { limit: 5, occupied: 1 },
            }
          : name === "coding.setTaskKeepalive"
            ? {
                keepaliveUntil: "2027-01-07T08:00:00Z",
                quota: { limit: 5, occupied: 1 },
              }
            : null,
    });
    render(core.wrap(<SandboxKeepaliveNotice workspaceId="ws_a" />));
    const renew = await screen.findByRole("button", { name: "Renew" });
    await user.click(renew);
    expect(await screen.findByTestId("coding-keepalive-dialog")).toBeInTheDocument();
    await user.click(screen.getByTestId("keepalive-confirm"));
    await waitFor(() =>
      expect(core.sentTo("coding.setTaskKeepalive")).toEqual([
        { workspaceId: "ws_a", taskId: "cnv_0", days: 7 },
      ])
    );
  });

  it("submits Renew to backend without stale local block and displays CoreError.detail.limit", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "coding.keepalive") {
          return {
            ...held(1),
            eligible: true,
            quota: { limit: 5, occupied: 1 },
          };
        }
        if (name === "coding.setTaskKeepalive") {
          return Promise.reject(
            new CoreError({
              code: "keepalive_limit_reached",
              message: "limit",
              status: 409,
              detail: { error: "keepalive_limit_reached", limit: 1 },
            })
          );
        }
        return null;
      },
    });
    const toastError = vi.spyOn(toast, "error");
    try {
      render(core.wrap(<SandboxKeepaliveNotice workspaceId="ws_a" />));
      const renew = await screen.findByRole("button", { name: "Renew" });
      await user.click(renew);
      expect(await screen.findByTestId("keepalive-target-task")).toHaveTextContent(
        "cnv_0"
      );
      await user.click(screen.getByTestId("keepalive-confirm"));
      await waitFor(() =>
        expect(core.sentTo("coding.setTaskKeepalive")).toEqual([
          { workspaceId: "ws_a", taskId: "cnv_0", days: 7 },
        ])
      );
      await waitFor(() =>
        expect(toastError).toHaveBeenCalledWith(
          expect.stringContaining("Organization always-on seat limit reached (1)"),
          expect.anything()
        )
      );
    } finally {
      toastError.mockRestore();
    }
  });

  it("uses locked task keepaliveUntil instead of workspace summary when another task is renewed to 30 days", async () => {
    const clock = createVirtualUiClock({
      start: Date.parse("2026-12-04T12:00:00Z"),
      frameMs: 16,
    });
    const restore = installUiClock(clock);
    const user = userEvent.setup();
    try {
      let keepaliveReads = 0;
      const pendingTaskKeepalive: { resolve?: (value: unknown) => void } = {};
      const core = createScriptedCore({
        calls: (name, args) => {
          if (name === "coding.keepalive") {
            keepaliveReads += 1;
            return {
              active: true,
              until:
                keepaliveReads === 1 ? "2026-12-10T12:00:00Z" : "2027-01-10T12:00:00Z",
              taskCount: 2,
              taskIds: ["cnv_a", "cnv_b"],
              eligible: true,
              quota: { limit: 5, occupied: 2 },
              memberCapCredits: null,
              memberRemainingCredits: null,
            };
          }
          if (
            name === "coding.taskKeepalive" &&
            (args as { taskId?: string } | undefined)?.taskId === "cnv_a"
          ) {
            return new Promise((resolve) => {
              pendingTaskKeepalive.resolve = resolve;
            });
          }
          return null;
        },
      });

      render(core.wrap(<SandboxKeepaliveNotice workspaceId="ws_a" />));
      const renew = await screen.findByRole("button", { name: "Renew" });
      await user.click(renew);

      expect(await screen.findByTestId("keepalive-target-task")).toHaveTextContent(
        "cnv_a"
      );
      await waitFor(() =>
        expect(core.sentTo("coding.taskKeepalive")).toEqual([
          { workspaceId: "ws_a", taskId: "cnv_a" },
        ])
      );
      await waitFor(() => expect(keepaliveReads).toBeGreaterThanOrEqual(2));
      expect(await screen.findByText(/until Jan 10/)).toBeInTheDocument();
      expect(screen.getByTestId("keepalive-current-until")).toHaveTextContent("Dec 10");
      expect(screen.queryByTestId("keepalive-shorten-warning")).toBeNull();

      pendingTaskKeepalive.resolve?.({
        active: true,
        keepaliveUntil: "2026-12-10T12:00:00Z",
        sandboxKind: "member_coding_sandbox",
        eligible: true,
        quota: { limit: 5, occupied: 2 },
        memberCapCredits: null,
        memberRemainingCredits: null,
      });
      await waitFor(() =>
        expect(screen.getByTestId("keepalive-current-until")).toHaveTextContent(
          "Dec 10"
        )
      );
      expect(screen.queryByTestId("keepalive-shorten-warning")).toBeNull();
    } finally {
      restore();
    }
  });
});
