import "@comma/ui/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { useRef, useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { DriveToolbar } from "../DriveToolbar";
import { DriveTransferPanel } from "../DriveTransferPanel";

afterEach(cleanup);

function AnchoredTransferHarness({ initialWidth }: { initialWidth?: number }) {
  const [open, setOpen] = useState(false);
  const [width, setWidth] = useState(initialWidth);
  const toggleRef = useRef<HTMLButtonElement | null>(null);

  return (
    <CommaI18nProvider locale="en">
      <div
        data-testid="drive-route"
        style={{ width: width === undefined ? "100%" : `${width}px` }}
      >
        <header className="flex h-11 items-center border-b border-primary px-xl">
          <DriveToolbar
            className="flex-1"
            device={false}
            devices={[]}
            localSyncEnabled={false}
            localSyncRoot=""
            onLocalSyncEnabledChange={() => undefined}
            onOpenLocalRoot={() => undefined}
            onOpenSyncHistory={() => undefined}
            onSelectDevice={() => undefined}
            onSelectVersionPolicy={() => undefined}
            onToggleTransfers={() => setOpen((current) => !current)}
            onUploadFiles={() => undefined}
            onUploadFolder={() => undefined}
            originDeviceId=""
            transferToggleRef={toggleRef}
            versionPolicy="newest"
            writable
          />
        </header>
        <button
          data-testid="shrink-container"
          onClick={() => setWidth(720)}
          type="button"
        >
          Shrink
        </button>
        <DriveTransferPanel
          anchorRef={toggleRef}
          onClose={() => setOpen(false)}
          onReveal={undefined}
          onRetry={() => undefined}
          open={open}
          revealActionLabel={undefined}
          transfers={[]}
        />
      </div>
    </CommaI18nProvider>
  );
}

describe("DriveTransferPanel browser anchoring", () => {
  it("anchors below and right-aligned to the Transfer button, and follows layout shifts", async () => {
    await page.viewport(1280, 800);
    render(<AnchoredTransferHarness />);

    const toggle = page.getByTestId("drive-transfer-toggle");
    await userEvent.click(toggle);

    const panel = page.getByTestId("drive-transfer-panel");
    await expect.element(panel).toBeVisible();

    const toggleEl = toggle.element();
    const panelEl = panel.element();
    expect(getComputedStyle(panelEl).position).toBe("fixed");

    await Promise.allSettled(
      panelEl.getAnimations().map((animation) => animation.finished)
    );
    const toggleRect = toggleEl.getBoundingClientRect();
    const panelRect = panelEl.getBoundingClientRect();
    expect(panelRect.width).toBeGreaterThanOrEqual(300);
    expect(Math.abs(panelRect.top - (toggleRect.bottom + 4))).toBeLessThanOrEqual(1);
    expect(Math.abs(panelRect.right - toggleRect.right)).toBeLessThanOrEqual(1);

    // Narrowing the Drive container (e.g. opening a right sidebar) moves the
    // Transfer button left; the open transfer panel follows it.
    const moved = new Promise<void>((resolve) => {
      const check = () => {
        const nextToggle = toggleEl.getBoundingClientRect();
        const nextPanel = panelEl.getBoundingClientRect();
        if (
          nextToggle.right < toggleRect.right - 200 &&
          Math.abs(nextPanel.right - nextToggle.right) <= 1
        ) {
          mutationObserver.disconnect();
          resizeObserver.disconnect();
          resolve();
        }
      };
      const mutationObserver = new MutationObserver(check);
      const resizeObserver = new ResizeObserver(check);
      mutationObserver.observe(panelEl, {
        attributeFilter: ["style"],
        attributes: true,
      });
      resizeObserver.observe(toggleEl);
      resizeObserver.observe(panelEl);
      check();
    });
    await userEvent.click(page.getByTestId("shrink-container"));
    await moved;

    const movedToggleRect = toggleEl.getBoundingClientRect();
    const movedPanelRect = panelEl.getBoundingClientRect();
    expect(movedToggleRect.right).toBeLessThan(toggleRect.right - 200);
    expect(Math.abs(movedPanelRect.right - movedToggleRect.right)).toBeLessThanOrEqual(
      1
    );
    expect(
      Math.abs(movedPanelRect.top - (movedToggleRect.bottom + 4))
    ).toBeLessThanOrEqual(1);
  });

  it("clamps horizontally within a narrow viewport", async () => {
    await page.viewport(400, 600);
    render(<AnchoredTransferHarness />);

    await userEvent.click(page.getByTestId("drive-transfer-toggle"));
    const panel = page.getByTestId("drive-transfer-panel");
    await expect.element(panel).toBeVisible();

    const rect = panel.element().getBoundingClientRect();
    expect(rect.left).toBeGreaterThanOrEqual(8);
    expect(rect.right).toBeLessThanOrEqual(392);
  });
});
