import "@comma/ui/styles.css";
import { cleanup, fireEvent, render } from "@comma/test-utils/render";
import { useEffect, useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import {
  AppKeybindingShortcut,
  type AppKeybindingShortcutProps,
} from "../AppKeybindingShortcut";
import {
  chordKeybinding,
  sequenceKeybinding,
  type AppKeybinding,
} from "../appKeybinding";

afterEach(cleanup);

function StatefulKeybinding({
  onChange,
  onClear,
  value: initialValue,
  ...props
}: AppKeybindingShortcutProps) {
  const [value, setValue] = useState<AppKeybinding | null>(initialValue);

  useEffect(() => setValue(initialValue), [initialValue]);

  return (
    <div className="flex justify-end">
      <AppKeybindingShortcut
        {...props}
        value={value}
        onChange={(binding) => {
          onChange?.(binding);
          setValue(binding);
        }}
        onClear={() => {
          onClear?.();
          setValue(null);
        }}
      />
    </div>
  );
}

const baseProps = {
  ariaLabel: "Go to Inbox",
  clearLabel: "Clear shortcut",
  emptyLabel: "Not set",
  platform: "macos" as const,
  recordingLabel: "Press shortcut",
  value: sequenceKeybinding("KeyG", "KeyI"),
};

describe("AppKeybindingShortcut", () => {
  it("renders default sequence keybinding in idle state", async () => {
    await page.viewport(640, 320);
    const onChange = vi.fn();
    render(<StatefulKeybinding {...baseProps} onChange={onChange} />);

    const shortcut = page.getByRole("button", { name: "Go to Inbox: G then I" });
    await expect.element(page.getByText("G")).toBeVisible();
    await expect.element(page.getByText("I")).toBeVisible();
    await expect.element(shortcut).toHaveAttribute("data-state", "idle");
    expect(onChange).not.toHaveBeenCalled();
  });

  it("renders chord keybinding symbols on macOS", async () => {
    await page.viewport(640, 320);
    render(
      <StatefulKeybinding
        {...baseProps}
        ariaLabel="Pin or unpin task"
        value={chordKeybinding("KeyP", { alt: true, meta: true })}
      />
    );

    await expect
      .element(
        page.getByRole("button", {
          name: "Pin or unpin task: Option + Command + P",
        })
      )
      .toBeVisible();
    await expect.element(page.getByText("⌥")).toBeVisible();
    await expect.element(page.getByText("⌘")).toBeVisible();
    await expect.element(page.getByText("P")).toBeVisible();
  });

  it("enters editing state on click and records sequences and chord candidates", async () => {
    await page.viewport(640, 320);
    render(<StatefulKeybinding {...baseProps} />);

    const shortcut = page.getByRole("button", { name: /^Go to Inbox:/ });
    await expect.element(shortcut).toHaveAccessibleName("Go to Inbox: G then I");
    await userEvent.click(shortcut);
    await expect.element(shortcut).toHaveAttribute("data-state", "editing");
    await expect.element(shortcut).toHaveAccessibleName("Go to Inbox: Press shortcut");

    fireEvent.keyDown(shortcut.element(), { code: "KeyG", key: "g" });
    fireEvent.keyDown(shortcut.element(), { code: "KeyC", key: "c" });
    await expect.element(page.getByText("G")).toBeVisible();
    await expect.element(page.getByText("C")).toBeVisible();

    cleanup();
    render(
      <StatefulKeybinding
        {...baseProps}
        ariaLabel="Toggle left sidebar"
        value={chordKeybinding("KeyB", { meta: true })}
      />
    );
    const chordButton = page.getByRole("button", {
      name: /^Toggle left sidebar:/,
    });
    await expect
      .element(chordButton)
      .toHaveAccessibleName("Toggle left sidebar: Command + B");
    await userEvent.click(chordButton);
    fireEvent.keyDown(chordButton.element(), {
      code: "MetaLeft",
      key: "Meta",
      metaKey: true,
    });
    fireEvent.keyDown(chordButton.element(), {
      code: "Comma",
      key: ",",
      metaKey: true,
    });

    await expect.element(chordButton).toHaveAttribute("data-state", "recording");
    await expect.element(page.getByText("⌘")).toBeVisible();
    await expect.element(page.getByText(",")).toBeVisible();
  });

  it("renders general reference rows with accessible names", async () => {
    await page.viewport(640, 480);
    render(
      <div className="flex flex-col gap-7xl">
        <StatefulKeybinding
          ariaLabel="Go to Comma assistant"
          clearLabel="Clear shortcut"
          emptyLabel="Not set"
          platform="macos"
          value={sequenceKeybinding("KeyG", "KeyC")}
        />
        <StatefulKeybinding
          ariaLabel="Go to Settings"
          clearLabel="Clear shortcut"
          emptyLabel="Not set"
          platform="macos"
          value={chordKeybinding("Comma", { meta: true })}
        />
        <StatefulKeybinding
          ariaLabel="Toggle right sidebar"
          clearLabel="Clear shortcut"
          emptyLabel="Not set"
          platform="macos"
          value={chordKeybinding("KeyB", { alt: true, meta: true })}
        />
      </div>
    );

    await expect
      .element(page.getByRole("button", { name: "Go to Comma assistant: G then C" }))
      .toBeVisible();
    await expect
      .element(page.getByRole("button", { name: "Go to Settings: Command + ," }))
      .toBeVisible();
    await expect
      .element(
        page.getByRole("button", {
          name: "Toggle right sidebar: Option + Command + B",
        })
      )
      .toBeVisible();
  });
});
