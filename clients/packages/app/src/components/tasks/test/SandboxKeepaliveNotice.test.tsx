import { act, render, screen, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import userEvent from "@testing-library/user-event";
import { describe, expect, it } from "vitest";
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
});
