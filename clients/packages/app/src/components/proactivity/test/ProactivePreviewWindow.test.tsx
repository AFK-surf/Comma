import { flush } from "@comma/test-utils/fake-clock";
import {
  createNativeStateBridgeMock,
  installNativeBridgeMock,
} from "@comma/test-utils/native-bridge";
import { render, screen } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import userEvent from "@testing-library/user-event";
import { expect, it, vi } from "vitest";
import { ProactivePreviewWindow } from "../ProactivePreviewWindow";

// The preview window's page over Main's own bridge: the draft Main holds, and its actions
// going back to Main. What each action sends is tested in ProactivePreviewWindowApp's tests.

it("shows the draft Main holds and sends its actions back over the window's bridge", async () => {
  const activePreview = createNativeStateBridgeMock(() => ({
    status: "open" as const,
    workspaceId: "ws_1",
    preview: {
      artifactKind: "prd" as const,
      draftId: "draft_1",
      draftRev: 3,
      rowGeneration: 1,
      rootKey: "root_q4",
      mailKey: "mail:q4",
      intentEpoch: "e7",
      title: "Q4 Review PRD",
      bodyMarkdown: "## Agreed scope\n\n1. Ship one PDF before 15:00.",
      evidenceRev: "ev_1",
      validUntilMs: testEpoch + 60_000,
      expiresAtMs: testEpoch + 3_600_000,
      snapshotAtMs: testEpoch,
      staleUnverified: false,
      discussionUpdated: false,
      contributingSources: [],
    },
  }));
  const applyProposal = vi.fn(async () => ({ ok: true, taskId: "task_1" }));
  installNativeBridgeMock({
    platform: "electron",
    proactivity: { activePreview, applyProposal },
  });
  const user = userEvent.setup();
  render(<ProactivePreviewWindow />);
  await flush();

  expect(activePreview.subscribe).toHaveBeenCalled();
  expect(
    document.querySelector('[data-slot="proactive-draft-preview"][data-state="open"]')
  ).not.toBeNull();
  expect(screen.getByText("Ship one PDF before 15:00.")).toBeInTheDocument();
  await user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await flush();
  expect(applyProposal).toHaveBeenCalledExactlyOnceWith({
    workspaceId: "ws_1",
    mailKey: "mail:q4",
    lane: "R",
    draftId: "draft_1",
    draftRev: 3,
    intentEpoch: "e7",
    target: { kind: "sandbox" },
  });
});
