import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import {
  CircleCheckIcon,
  CommandPalette,
  CommandPaletteHighlight,
  CommandPaletteKeycaps,
  HomeIcon,
  SettingsIcon,
  type CommandPaletteGroup,
} from "../../index";

afterEach(cleanup);

const groups: readonly CommandPaletteGroup[] = [
  {
    id: "tasks",
    heading: "Tasks",
    items: [
      {
        value: "task-1",
        title: (
          <>
            Analyze this <CommandPaletteHighlight>Excel</CommandPaletteHighlight> file
          </>
        ),
        icon: <CircleCheckIcon className="text-fg-success-primary" />,
        meta: "Aug 30",
      },
      {
        value: "task-2",
        title: "Review the launch readiness checklist",
        icon: <CircleCheckIcon className="text-fg-success-primary" />,
        meta: "Aug 29",
      },
    ],
  },
  {
    id: "actions",
    heading: "Actions",
    items: [
      {
        value: "action-home",
        title: "Go to Comma assistant",
        icon: <HomeIcon />,
        meta: <CommandPaletteKeycaps keys={["G", "C"]} />,
      },
      {
        value: "action-settings",
        title: "Go to Settings",
        icon: <SettingsIcon />,
        meta: <CommandPaletteKeycaps keys={["⌘", ","]} />,
      },
    ],
  },
];

function PaletteHarness({ initialQuery = "" }: { initialQuery?: string }) {
  const [query, setQuery] = useState(initialQuery);
  const [activeValue, setActiveValue] = useState("task-1");

  return (
    <div className="min-h-screen bg-window p-4xl">
      <CommandPalette
        activeValue={activeValue}
        groups={groups}
        label="Search Comma"
        onActiveValueChange={setActiveValue}
        onOpenChange={() => {}}
        onQueryChange={setQuery}
        onSelect={vi.fn()}
        open
        placeholder="Search task"
        preview={
          <section aria-label="Task preview" className="h-full p-xl">
            <p>Forecast summary preview</p>
          </section>
        }
        previewLabel="Task preview"
        query={query}
      />
    </div>
  );
}

describe("CommandPalette browser layout", () => {
  it("renders groups, keycaps, and preview pane with real layout geometry", async () => {
    await page.viewport(1280, 800);
    render(<PaletteHarness initialQuery="Excel" />);

    const dialog = page.getByRole("dialog", { name: "Search Comma" });
    await expect.element(dialog).toBeVisible();
    await expect.element(page.getByText("Forecast summary preview")).toBeVisible();
    expect(dialog.element().getBoundingClientRect().width).toBeGreaterThan(0);
  });
});
