import "@comma/ui/styles.css";
import { cleanup, fireEvent, render } from "@comma/test-utils/render";
import { useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { Toggle } from "../../index";

afterEach(cleanup);

function ControlledCommitExample() {
  const [selected, setSelected] = useState(true);
  const [pendingSelection, setPendingSelection] = useState<boolean | null>(null);

  return (
    <div className="flex flex-col gap-4">
      <Toggle
        aria-label="Delayed controlled toggle"
        checked={selected}
        onChange={(event) => setPendingSelection(event.target.checked)}
        size="md"
        slim
      />
      <button
        disabled={pendingSelection === null}
        onClick={() => {
          if (pendingSelection === null) return;
          setSelected(pendingSelection);
          setPendingSelection(null);
        }}
        type="button"
      >
        Apply pending change
      </button>
      <Toggle
        aria-label="Rejected controlled toggle"
        checked
        onChange={() => undefined}
        size="md"
        slim
      />
    </div>
  );
}

describe("Toggle controlled commit", () => {
  it("keeps knob parked until owner commits and ignores rejected changes", async () => {
    await page.viewport(640, 400);
    render(<ControlledCommitExample />);

    const delayed = page.getByRole("switch", { name: "Delayed controlled toggle" });
    const delayedRoot = delayed.element().closest("label")!;
    const delayedTrack = delayedRoot.querySelector('[data-slot="toggle-base"]')!;

    await userEvent.hover(delayedRoot);
    await userEvent.click(delayedRoot);

    // The click only reports intent. Until the owner commits it, the knob is
    // still parked on the selected edge.
    await expect.element(delayed).toBeChecked();
    expect(delayedTrack).toHaveAttribute("data-selected", "true");
    expect(delayedRoot).toHaveAttribute("data-hovered", "true");

    fireEvent.click(
      page.getByRole("button", { name: "Apply pending change" }).element()
    );

    // The commit is the only thing that moves it, hover or not.
    await expect.element(delayed).not.toBeChecked();
    expect(delayedTrack).toHaveAttribute("data-selected", "false");
    expect(delayedRoot).toHaveAttribute("data-hovered", "true");

    const rejected = page.getByRole("switch", { name: "Rejected controlled toggle" });
    const rejectedRoot = rejected.element().closest("label")!;
    const rejectedTrack = rejectedRoot.querySelector('[data-slot="toggle-base"]')!;

    await userEvent.hover(rejectedRoot);
    await userEvent.click(rejectedRoot);

    // A rejected commit never moves the knob.
    await expect.element(rejected).toBeChecked();
    expect(rejectedTrack).toHaveAttribute("data-selected", "true");
    expect(rejectedRoot).toHaveAttribute("data-hovered", "true");
  });
});
