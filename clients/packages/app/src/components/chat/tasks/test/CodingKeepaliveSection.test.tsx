import { render, screen, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import userEvent from "@testing-library/user-event";
import { describe, expect, it } from "vitest";
import { CodingKeepaliveSection } from "../CodingKeepaliveSection";
import type { SandboxPlace } from "../CodingSession";

const readyPlace: SandboxPlace = {
  kind: "sandbox",
  repo: { owner: "acme", name: "app", baseRef: "main", branch: "feat/keepalive" },
  state: "ready",
};

const stoppedPlace: SandboxPlace = {
  kind: "sandbox",
  repo: { owner: "acme", name: "app", baseRef: "main", branch: "feat/keepalive" },
  state: "stopped",
};

const coding = { workspaceId: "ws_acme", taskId: "cnv_acme_1" };

describe("CodingKeepaliveSection", () => {
  it("hides completely when ineligible (Personal / Guest / Viewer)", async () => {
    const core = createScriptedCore({
      calls: (name) =>
        name === "coding.taskKeepalive"
          ? {
              active: false,
              keepaliveUntil: null,
              sandboxKind: "member_coding_sandbox",
              eligible: false,
              quota: null,
            }
          : null,
    });
    render(core.wrap(<CodingKeepaliveSection coding={coding} place={readyPlace} />));
    await waitFor(() => expect(core.sentTo("coding.taskKeepalive")).toHaveLength(1));
    expect(screen.queryByTestId("task-panel-coding-keepalive")).toBeNull();
  });

  it("queries and renders for an admin-enabled Personal (standard) workspace, but short-circuits Guest workspaces", async () => {
    const personalCore = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspaces"
          ? {
              status: "ready",
              activeWorkspaceId: "ws_acme",
              workspaces: [{ id: "ws_acme", name: "Personal", kind: "standard" }],
            }
          : undefined,
      calls: (name) =>
        name === "coding.taskKeepalive"
          ? {
              active: false,
              keepaliveUntil: null,
              sandboxKind: "member_coding_sandbox",
              eligible: true,
              quota: { limit: 1, occupied: 0 },
            }
          : null,
    });
    const { unmount } = render(
      personalCore.wrap(<CodingKeepaliveSection coding={coding} place={readyPlace} />)
    );
    expect(
      await screen.findByTestId("task-panel-keepalive-trigger")
    ).toBeInTheDocument();
    expect(personalCore.sentTo("coding.taskKeepalive")).toHaveLength(1);
    unmount();

    const guestCore = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspaces"
          ? {
              status: "ready",
              activeWorkspaceId: "ws_acme",
              workspaces: [{ id: "ws_acme", name: "Guest", kind: "guest" }],
            }
          : undefined,
      calls: () => ({
        active: false,
        keepaliveUntil: null,
        sandboxKind: "member_coding_sandbox",
        eligible: true,
        quota: { limit: 1, occupied: 0 },
      }),
    });
    render(
      guestCore.wrap(<CodingKeepaliveSection coding={coding} place={readyPlace} />)
    );
    await waitFor(() =>
      expect(screen.queryByTestId("task-panel-keepalive-trigger")).toBeNull()
    );
    expect(screen.queryByTestId("task-panel-coding-keepalive")).toBeNull();
  });

  it("shows disabled toggle and hint when organization limit is 0", async () => {
    const core = createScriptedCore({
      calls: (name) =>
        name === "coding.taskKeepalive"
          ? {
              active: false,
              keepaliveUntil: null,
              sandboxKind: "member_coding_sandbox",
              eligible: true,
              quota: { limit: 0, occupied: 0 },
            }
          : null,
    });
    render(core.wrap(<CodingKeepaliveSection coding={coding} place={readyPlace} />));
    expect(await screen.findByTestId("task-panel-keepalive-disabled")).toBeDisabled();
    expect(
      screen.getByTestId("task-panel-keepalive-disabled-hint")
    ).toBeInTheDocument();
  });

  it("opens confirmation dialog with 1/7/30 days, seat quota, remaining balance, $85.82 > $80 warning, and toggles/releases", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "coding.taskKeepalive") {
          return {
            active: false,
            keepaliveUntil: null,
            sandboxKind: "coding_sandbox",
            eligible: true,
            quota: { limit: 5, occupied: 2 },
            memberCapCredits: 80_000_000,
            memberRemainingCredits: 42_500_000,
          };
        }
        if (name === "coding.setTaskKeepalive") {
          return {
            keepaliveUntil: "2026-12-11T08:00:00Z",
            quota: { limit: 5, occupied: 3 },
          };
        }
        if (name === "coding.deleteTaskKeepalive") {
          return {
            keepaliveUntil: null,
            quota: { limit: 5, occupied: 2 },
          };
        }
        return null;
      },
    });

    render(core.wrap(<CodingKeepaliveSection coding={coding} place={readyPlace} />));
    const trigger = await screen.findByTestId("task-panel-keepalive-trigger");
    await user.click(trigger);

    expect(await screen.findByTestId("coding-keepalive-dialog")).toBeInTheDocument();
    expect(screen.getByRole("radio", { name: "1 day" })).toBeInTheDocument();
    expect(screen.getByRole("radio", { name: "7 days" })).toBeChecked();
    expect(screen.getByTestId("keepalive-estimated-until")).toBeInTheDocument();
    expect(screen.getByTestId("keepalive-seats-usage")).toHaveTextContent("2 / 5");
    expect(screen.getByTestId("keepalive-cost-estimate")).toHaveTextContent("$0.1192");
    expect(screen.getByTestId("keepalive-member-remaining")).toHaveTextContent(
      "$42.50"
    );
    expect(screen.getByTestId("keepalive-non-persistent")).toHaveTextContent(
      "isolated sandbox"
    );
    expect(screen.getByTestId("keepalive-member-cap-warning")).toHaveTextContent(
      "$85.82"
    );
    expect(screen.getByTestId("keepalive-member-cap-warning")).toHaveTextContent("$80");

    await user.click(screen.getByRole("radio", { name: "30 days" }));
    expect(screen.getByRole("radio", { name: "30 days" })).toBeChecked();
    expect(screen.getByTestId("keepalive-remaining-low-warning")).toBeInTheDocument();

    await user.click(screen.getByTestId("keepalive-confirm"));
    await waitFor(() =>
      expect(core.sentTo("coding.setTaskKeepalive")).toEqual([
        { workspaceId: "ws_acme", taskId: "cnv_acme_1", days: 30 },
      ])
    );

    expect(
      await screen.findByTestId("task-panel-coding-keepalive-active")
    ).toBeInTheDocument();

    await user.click(screen.getByTestId("task-panel-keepalive-release"));
    await waitFor(() =>
      expect(core.sentTo("coding.deleteTaskKeepalive")).toEqual([
        { workspaceId: "ws_acme", taskId: "cnv_acme_1" },
      ])
    );
    expect(
      await screen.findByTestId("task-panel-keepalive-trigger")
    ).toBeInTheDocument();
  });

  it("does not fabricate $80 warning when memberCapCredits is null and hides when sandbox stopped", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore({
      calls: (name) =>
        name === "coding.taskKeepalive"
          ? {
              active: true,
              keepaliveUntil: "2026-12-11T08:00:00Z",
              sandboxKind: "member_coding_sandbox",
              eligible: true,
              quota: { limit: 5, occupied: 1 },
              memberCapCredits: null,
              memberRemainingCredits: null,
            }
          : null,
    });

    const { rerender } = render(
      core.wrap(<CodingKeepaliveSection coding={coding} place={readyPlace} />)
    );
    const renew = await screen.findByTestId("task-panel-keepalive-renew");
    await user.click(renew);
    expect(screen.queryByTestId("keepalive-member-cap-warning")).toBeNull();
    expect(screen.getByTestId("keepalive-non-persistent")).toHaveTextContent(
      "/persist"
    );

    rerender(
      core.wrap(<CodingKeepaliveSection coding={coding} place={stoppedPlace} />)
    );
    expect(screen.queryByTestId("task-panel-coding-keepalive-active")).toBeNull();
  });

  it("computes estimated expiry from dialog open time after clock advances, not mount time", async () => {
    const startMs = Date.parse("2026-12-01T12:00:00Z");
    const clock = createVirtualUiClock({ start: startMs, frameMs: 16 });
    const restore = installUiClock(clock);
    const user = userEvent.setup();
    try {
      const core = createScriptedCore({
        calls: (name) =>
          name === "coding.taskKeepalive"
            ? {
                active: true,
                keepaliveUntil: "2026-12-06T12:00:00Z",
                sandboxKind: "member_coding_sandbox",
                eligible: true,
                quota: { limit: 5, occupied: 1 },
              }
            : null,
      });

      render(core.wrap(<CodingKeepaliveSection coding={coding} place={readyPlace} />));
      const renew = await screen.findByTestId("task-panel-keepalive-renew");

      clock.advance(2 * 86_400_000);
      await user.click(renew);

      expect(await screen.findByTestId("keepalive-estimated-until")).toHaveTextContent(
        "Dec 10"
      );
      expect(screen.queryByTestId("keepalive-shorten-warning")).toBeNull();
    } finally {
      restore();
    }
  });
});
