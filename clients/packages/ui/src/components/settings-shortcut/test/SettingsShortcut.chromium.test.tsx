import "@comma/ui/styles.css";
import { cleanup, fireEvent, render } from "@comma/test-utils/render";
import { useEffect, useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { SettingsShortcut, type SettingsShortcutProps } from "../SettingsShortcut";
import { appKeyModifierKeycaps } from "../appKeybinding";

afterEach(cleanup);

const controlKeycap = appKeyModifierKeycaps({
  alt: false,
  control: true,
  meta: false,
  shift: false,
})[0]!;

function StatefulShortcut({
  onChange,
  onClear,
  value: initialValue,
  ...props
}: SettingsShortcutProps) {
  const [value, setValue] = useState(initialValue);

  useEffect(() => setValue(initialValue), [initialValue]);

  return (
    <div className="flex justify-end">
      <SettingsShortcut
        {...props}
        value={value}
        onChange={(shortcut) => {
          const result = onChange?.(shortcut);
          setValue(shortcut);
          return result;
        }}
        onClear={() => {
          const result = onClear?.();
          setValue(null);
          return result;
        }}
      />
    </div>
  );
}

const baseProps: SettingsShortcutProps = {
  ariaLabel: "Open Side Chat",
  clearLabel: "Clear shortcut",
  emptyLabel: "Not set",
  recordingLabel: "Press shortcut",
  value: {
    key: "z",
    modifiers: {
      alt: false,
      control: true,
      meta: false,
      shift: false,
    },
  },
};

describe("SettingsShortcut", () => {
  it("renders default idle shortcut and transitions through editing and recording", async () => {
    await page.viewport(640, 320);
    const onChange = vi.fn();
    render(<StatefulShortcut {...baseProps} onChange={onChange} />);

    const shortcut = page.getByRole("button", { name: /^Open Side Chat:/ });
    await expect.element(shortcut).toHaveAccessibleName("Open Side Chat: Ctrl + Z");
    await expect.element(page.getByText(controlKeycap)).toBeVisible();
    await expect.element(page.getByText("Z")).toBeVisible();
    await expect.element(shortcut).toHaveAttribute("data-state", "idle");
    expect(onChange).not.toHaveBeenCalled();

    await userEvent.click(shortcut);
    await expect.element(shortcut).toHaveAttribute("data-state", "editing");
    await expect
      .element(shortcut)
      .toHaveAccessibleName("Open Side Chat: Press shortcut");

    fireEvent.keyDown(shortcut.element(), {
      code: "ControlLeft",
      ctrlKey: true,
      key: "Control",
    });
    fireEvent.keyDown(shortcut.element(), {
      code: "KeyK",
      ctrlKey: true,
      key: "k",
    });
    await expect.element(shortcut).toHaveAttribute("data-state", "recording");
    await expect.element(page.getByText(controlKeycap)).toBeVisible();
    await expect.element(page.getByText("K")).toBeVisible();
  });

  it("enters editing state with expected accessible name under dark theme", async () => {
    await page.viewport(640, 320);
    const root = document.documentElement;
    root.classList.add("dark");
    root.setAttribute("data-theme", "Dark mode");

    try {
      render(
        <div className="dark" data-theme="Dark mode">
          <StatefulShortcut {...baseProps} />
        </div>
      );
      const shortcut = page.getByRole("button", { name: /^Open Side Chat:/ });
      await expect.element(shortcut).toHaveAccessibleName("Open Side Chat: Ctrl + Z");

      await userEvent.click(shortcut);
      await expect.element(shortcut).toHaveAttribute("data-state", "editing");
      await expect
        .element(shortcut)
        .toHaveAccessibleName("Open Side Chat: Press shortcut");
    } finally {
      root.classList.remove("dark");
      root.setAttribute("data-theme", "Light mode");
    }
  });

  it("shows busy and disabled attributes while registration is pending", async () => {
    await page.viewport(640, 320);
    render(
      <StatefulShortcut
        {...baseProps}
        onChange={() => new Promise<void>(() => undefined)}
      />
    );

    const shortcut = page.getByRole("button", { name: /^Open Side Chat:/ });
    await expect.element(shortcut).toHaveAccessibleName("Open Side Chat: Ctrl + Z");
    await userEvent.click(shortcut);
    fireEvent.keyDown(shortcut.element(), {
      code: "KeyK",
      ctrlKey: true,
      key: "k",
    });
    fireEvent.keyUp(shortcut.element(), {
      code: "KeyK",
      ctrlKey: true,
      key: "k",
    });

    await expect.element(shortcut).toHaveAccessibleName("Open Side Chat: Ctrl + K");
    await expect.element(shortcut).toHaveAttribute("aria-busy", "true");
    await expect.element(shortcut).toHaveAttribute("aria-disabled", "true");
    await expect.element(shortcut).toHaveFocus();
  });

  it("shows registration error alert and reference shortcuts", async () => {
    await page.viewport(640, 320);
    render(
      <StatefulShortcut
        {...baseProps}
        errorMessage="Couldn’t register this shortcut. The previous shortcut is active."
      />
    );

    await expect.element(page.getByRole("alert")).toBeVisible();
    await expect
      .element(page.getByRole("button", { name: "Open Side Chat: Ctrl + Z" }))
      .toHaveAttribute("data-state", "error");

    cleanup();
    render(
      <div className="flex flex-col gap-7xl">
        <StatefulShortcut
          ariaLabel="Reference shortcut"
          clearLabel="Clear shortcut"
          emptyLabel="Not set"
          onClear={() => undefined}
          value={{
            key: "e",
            modifiers: { alt: true, control: false, meta: false, shift: false },
          }}
        />
        <StatefulShortcut
          ariaLabel="Voice input"
          clearLabel="Clear shortcut"
          emptyLabel="Not set"
          onClear={() => undefined}
          value={{
            key: "m",
            modifiers: { alt: false, control: true, meta: false, shift: false },
          }}
        />
      </div>
    );

    await expect
      .element(page.getByRole("button", { name: "Reference shortcut: Alt + E" }))
      .toBeVisible();
    await expect
      .element(page.getByRole("button", { name: "Voice input: Ctrl + M" }))
      .toBeVisible();
  });
});
