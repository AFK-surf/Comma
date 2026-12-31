import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { ChatTaskRun } from "@comma/chat-contract";
import type { DevicesValue, ModelsValue, ShownDevice } from "@comma/core/contract";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { OverlayPortalProvider } from "@comma/ui/components/portal";
import { useCallback, useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { TaskRunDialog } from "../TaskRunDialog";

afterEach(cleanup);

const locale = initializeCommaI18n(["en"]);
const WORKSPACE = "wsp_run_icon";

const macbook: ShownDevice = {
  device_id: "dev_mac",
  name: "dev-macbook.local",
  alias: "dev-macbook.local",
  status: "connected",
  allows_operations: true,
  tasks_readiness: "ready",
  task_models: { codex: ["gpt-6.2-astra"] },
  device_runtimes: [],
};

const platformRun: ChatTaskRun = {
  place: { kind: "salix" },
  vendor: "comma",
  model: { kind: "platform" },
};

function TaskRunStage() {
  const [portalHost, setPortalHost] = useState<HTMLDivElement | null>(null);
  const getPortalHost = useCallback(() => portalHost, [portalHost]);
  const [core] = useState(() =>
    createScriptedCore({
      values: (topic): ModelsValue | DevicesValue | undefined =>
        topic.topic === "devices"
          ? {
              workspace: WORKSPACE,
              devices: [macbook],
              cloud: null,
              hasMore: false,
              loading: false,
              failed: false,
              checks: {},
            }
          : topic.topic === "models"
            ? {
                workspace: WORKSPACE,
                catalog: { sources: {}, models: [] },
                presets: [],
                profiles: [],
                moreProfiles: false,
                cloudTaskModels: [],
                sandboxTaskRuns: [],
                models: [
                  {
                    id: "gpt-6.1-terra",
                    name: "GPT-6.1 Terra",
                    vendor: "openai",
                    efforts: [],
                    routes: {},
                    serving: ["prf_1"],
                  },
                  {
                    id: "gpt-6.2-astra",
                    name: "GPT-6.2 Astra",
                    vendor: "openai",
                    efforts: [],
                    routes: {},
                    serving: ["prf_1"],
                  },
                ],
                agents: null,
                error: false,
              }
            : undefined,
    })
  );

  return (
    <CommaI18nProvider locale={locale}>
      {core.wrap(
        <div
          style={{
            width: "100vw",
            height: "100vh",
            background: "var(--color-bg-primary)",
            color: "var(--color-text-primary)",
          }}
        >
          <OverlayPortalProvider getContainer={getPortalHost}>
            <TaskRunDialog
              onClose={vi.fn()}
              onSwitch={vi.fn(async () => undefined)}
              run={platformRun}
              workspaceId={WORKSPACE}
            />
            <div data-testid="portal-host" ref={setPortalHost} />
          </OverlayPortalProvider>
        </div>
      )}
    </CommaI18nProvider>
  );
}

describe("TaskRunDialog modal and picker layout", () => {
  it("renders primary-ink marks, aligns Now and Switch to rows, and opens a compact below-trigger menu with uniform insets", async () => {
    await page.viewport(800, 740);
    render(<TaskRunStage />);

    const dialogTitle = document.querySelector<HTMLElement>("[role='dialog'] h2")!;
    const primaryInk = getComputedStyle(dialogTitle).color;

    const currentMark = document.querySelector<HTMLElement>(
      '[data-testid="task-run-current"] [data-model-vendor="comma"]'
    )!;
    expect(currentMark).not.toBeNull();
    expect(getComputedStyle(currentMark).color).toBe(primaryInk);
    expect(getComputedStyle(currentMark).borderTopWidth).toBe("0px");

    const currentWell = currentMark.parentElement!;
    const trigger = page.getByRole("button", { name: /Switch to/ });
    await expect.element(trigger).toBeVisible();
    const triggerEl = trigger.element();
    expect(currentWell.getBoundingClientRect().height).toBeCloseTo(
      triggerEl.getBoundingClientRect().height,
      1
    );

    const triggerRect = triggerEl.getBoundingClientRect();
    await userEvent.click(trigger);

    const listbox = page.getByRole("listbox");
    await expect.element(listbox).toBeVisible();
    for (const anim of document.getAnimations()) anim.finish();

    const popover = document.querySelector<HTMLElement>(
      '[data-slot="dropdown-popover"]'
    )!;
    const popoverRect = popover.getBoundingClientRect();
    // Opens cleanly below the trigger without covering it or colliding with its label.
    expect(popoverRect.top).toBeGreaterThanOrEqual(triggerRect.bottom + 2);
    expect(popoverRect.width).toBeCloseTo(triggerRect.width, 1);

    const commaOptionMark = popover.querySelector<HTMLElement>(
      '[data-model-vendor="comma"]'
    )!;
    const openaiOptionMark = popover.querySelector<HTMLElement>(
      '[data-model-vendor="openai"]'
    )!;
    expect(commaOptionMark).not.toBeNull();
    expect(openaiOptionMark).not.toBeNull();
    expect(getComputedStyle(commaOptionMark).color).toBe(primaryInk);
    expect(getComputedStyle(commaOptionMark).color).toBe(
      getComputedStyle(openaiOptionMark).color
    );
    expect(getComputedStyle(commaOptionMark).borderTopWidth).toBe("0px");

    const firstRow = popover.querySelector<HTMLElement>(
      '[data-slot="dropdown-option-content"]'
    )!;
    expect(getComputedStyle(firstRow).color).toBe(primaryInk);
    expect(firstRow.getBoundingClientRect().height).toBeCloseTo(28, 1);

    // Uniform 6px inset on left, right, and bottom of the last option row inside the menu shell.
    const allRows = popover.querySelectorAll<HTMLElement>(
      '[data-slot="dropdown-option-content"]'
    );
    const lastRow = allRows[allRows.length - 1]!;
    const lastRowRect = lastRow.getBoundingClientRect();
    const surface = popover;
    const surfaceRect = surface.getBoundingClientRect();
    const borderW = Number.parseFloat(getComputedStyle(surface).borderLeftWidth);
    const leftInset = lastRowRect.left - (surfaceRect.left + borderW);
    const rightInset = surfaceRect.right - borderW - lastRowRect.right;
    const bottomInset = surfaceRect.bottom - borderW - lastRowRect.bottom;
    expect(Math.abs(leftInset - rightInset)).toBeLessThanOrEqual(1);
    expect(Math.abs(leftInset - bottomInset)).toBeLessThanOrEqual(1);
    expect(leftInset).toBeCloseTo(6, 1);

    await userEvent.click(
      page.getByRole("option", { name: "Default model", exact: true })
    );
    await expect.element(listbox).not.toBeInTheDocument();

    const triggerMark = document.querySelector<HTMLElement>(
      '[data-slot="dropdown-trigger"] [data-model-vendor="comma"]'
    )!;
    expect(triggerMark).not.toBeNull();
    expect(getComputedStyle(triggerMark).color).toBe(primaryInk);
    expect(getComputedStyle(triggerMark).borderTopWidth).toBe("0px");
    expect(
      Math.abs(
        currentMark.getBoundingClientRect().left -
          triggerMark.getBoundingClientRect().left
      )
    ).toBeLessThanOrEqual(1);
  });
});
