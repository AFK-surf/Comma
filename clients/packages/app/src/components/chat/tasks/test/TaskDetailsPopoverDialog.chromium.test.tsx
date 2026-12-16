import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { CommaConversation } from "@comma/core/api-schemas";
import type { TaskFilesValue } from "@comma/core-client";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { OverlayPortalProvider } from "@comma/ui/components/portal";
import { useCallback, useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { TaskDetailsPopover } from "../TaskDetailsPopover";

afterEach(cleanup);

const locale = initializeCommaI18n(["en"]);

const conversation = {
  group_id: "grp_host",
  id: "cnv_1",
  kind: "agent_task",
  labels: [],
  status: "running",
  title: "Review release build",
} as unknown as CommaConversation;

const taskFiles: TaskFilesValue = {
  status: "ready",
  files: [
    {
      conversation_id: "cnv_1",
      task_title: "Review release build",
      message_id: "msg_1",
      seq: 1,
      index: 0,
      type: "file",
      file_name: "preview.html",
      mime_type: "text/html",
      size: 27_648,
      created_at: 0,
      path: "/task/cnv_1/preview.html",
    },
  ],
  nextCursor: null,
  repoSnapshots: { workspaceId: "wsp_own", snapshots: [] },
};

/**
 * Finds the outermost ancestor of `node` inside `portalHost` that establishes a
 * z-indexed stacking context. Comparing these ancestors reflects actual browser
 * paint order even when React Aria marks the lower overlay `inert` (which skips
 * `document.elementFromPoint` hit-testing while still painting the lower overlay
 * on top when its `z-index` is higher).
 */
function findPortalStackingLayer(
  node: Element,
  portalHost: Element
): { element: HTMLElement; zIndex: number } {
  let layer: { element: HTMLElement; zIndex: number } | null = null;
  let current: Element | null = node;
  while (current && current !== portalHost) {
    if (current instanceof HTMLElement) {
      const style = getComputedStyle(current);
      const parsed = Number(style.zIndex);
      if (style.position !== "static" && Number.isFinite(parsed)) {
        layer = { element: current, zIndex: parsed };
      }
    }
    current = current.parentElement;
  }
  expect(layer).not.toBeNull();
  return layer!;
}

function paintsAbove(
  upper: { element: HTMLElement; zIndex: number },
  lower: { element: HTMLElement; zIndex: number }
): boolean {
  if (upper.zIndex !== lower.zIndex) return upper.zIndex > lower.zIndex;
  return Boolean(
    lower.element.compareDocumentPosition(upper.element) &
    Node.DOCUMENT_POSITION_FOLLOWING
  );
}

function PopoverDialogStage() {
  const [portalHost, setPortalHost] = useState<HTMLDivElement | null>(null);
  const getPortalHost = useCallback(() => portalHost, [portalHost]);
  const [core] = useState(() =>
    createScriptedCore({
      calls: (name) => {
        if (name === "taskFiles.list") return taskFiles;
        if (name === "coding.repos") {
          return [
            {
              owner: "acme",
              name: "web-app",
              defaultBranch: "main",
              private: true,
            },
            {
              owner: "acme",
              name: "docs-site",
              defaultBranch: "main",
              private: false,
            },
          ];
        }
        if (name === "coding.branches") return ["main", "release/1.0"];
        return null;
      },
      values: (topic) => (topic.topic === "marks" ? { marks: {} } : undefined),
    })
  );

  return (
    <CommaI18nProvider locale={locale}>
      {core.wrap(
        <OverlayPortalProvider getContainer={getPortalHost}>
          <div
            style={{
              display: "grid",
              gridTemplateColumns: "480px 1fr",
              height: "100vh",
              width: "100vw",
              background: "var(--color-bg-primary)",
            }}
          >
            <div
              style={{
                display: "flex",
                justifyContent: "flex-end",
                alignItems: "flex-start",
                padding: "12px 16px",
                borderRight: "1px solid var(--color-border-secondary)",
              }}
            >
              <TaskDetailsPopover
                conversation={conversation}
                groupId="grp_host"
                onOpenFile={vi.fn()}
                run={{
                  place: { kind: "salix" },
                  vendor: "anthropic",
                  model: { kind: "catalog", name: "Opus 5.5" },
                }}
              />
            </div>
            <div style={{ background: "var(--color-bg-secondary)" }} />
          </div>
          <div data-testid="portal-host" ref={setPortalHost} />
        </OverlayPortalProvider>
      )}
    </CommaI18nProvider>
  );
}

describe("TaskDetailsPopover dialog stacking", () => {
  it("paints RepoSnapshotDialog above TaskDetailsPopover and keeps dropdowns above the dialog", async () => {
    await page.viewport(1080, 720);
    render(<PopoverDialogStage />);

    const toggle = page.getByTestId("task-panel-toggle");
    await expect.element(toggle).toBeVisible();
    await userEvent.click(toggle);

    const popoverLocator = page.getByTestId("task-panel-popover");
    await expect.element(popoverLocator).toBeVisible();
    const importButton = page.getByTestId("task-panel-snapshot-import");
    await expect.element(importButton).toBeVisible();
    await userEvent.click(importButton);

    const dialogBodyLocator = page.getByTestId("repo-snapshot-dialog");
    await expect.element(dialogBodyLocator).toBeVisible();

    const portalHost = document.querySelector<HTMLElement>(
      '[data-testid="portal-host"]'
    )!;
    const popover = document.querySelector<HTMLElement>(
      '[data-testid="task-panel-popover"]'
    )!;
    const dialogBody = document.querySelector<HTMLElement>(
      '[data-testid="repo-snapshot-dialog"]'
    )!;
    const dialogSurface = dialogBody.closest("[role='dialog']");
    expect(dialogSurface).not.toBeNull();

    const popoverRect = popover.getBoundingClientRect();
    const dialogRect = dialogSurface!.getBoundingClientRect();

    // The folded Task details popover overlaps the centered dialog horizontally.
    const overlapLeft = Math.max(popoverRect.left, dialogRect.left);
    const overlapRight = Math.min(popoverRect.right, dialogRect.right);
    const overlapTop = Math.max(popoverRect.top, dialogRect.top);
    const overlapBottom = Math.min(popoverRect.bottom, dialogRect.bottom);
    expect(overlapRight - overlapLeft).toBeGreaterThan(20);
    expect(overlapBottom - overlapTop).toBeGreaterThan(20);

    const popoverLayer = findPortalStackingLayer(popover, portalHost);
    const dialogLayer = findPortalStackingLayer(dialogSurface!, portalHost);
    expect(paintsAbove(dialogLayer, popoverLayer)).toBe(true);

    // Dropdowns opened from inside the dialog still stack and hit-test above the dialog.
    const repoTrigger = page.getByRole("button", { name: /acme\/web-app/ });
    await expect.element(repoTrigger).toBeVisible();
    await userEvent.click(repoTrigger);

    const listboxLocator = page.getByRole("listbox");
    await expect.element(listboxLocator).toBeVisible();
    const listbox = document.querySelector<HTMLElement>('[role="listbox"]')!;
    const dropdownLayer = findPortalStackingLayer(listbox, portalHost);
    expect(paintsAbove(dropdownLayer, dialogLayer)).toBe(true);

    const listRect = listbox.getBoundingClientRect();
    const listHit = document.elementFromPoint(
      listRect.left + listRect.width / 2,
      listRect.top + listRect.height / 2
    );
    expect(listHit).not.toBeNull();
    expect(listbox.contains(listHit)).toBe(true);
  });
});
