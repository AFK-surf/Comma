import { describe, expect, it, vi } from "vitest";
import userEvent from "@testing-library/user-event";
import { fireEvent, render, screen } from "@comma/test-utils/render";
import { Button } from "../../Button";
import { Dialog } from "../Dialog";

describe("Dialog", () => {
  it("opens from a trigger and renders the panel in a modal overlay", async () => {
    const user = userEvent.setup();

    render(
      <Dialog
        trigger={<Button hierarchy="primary">Open dialog</Button>}
        title="Blog post published"
        description="Team members can edit this post."
        actions={[{ label: "Confirm", hierarchy: "primary" }]}
      />
    );

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Open dialog" }));

    expect(screen.getByRole("dialog")).toHaveAccessibleName("Blog post published");
    expect(screen.getByRole("dialog")).toHaveAccessibleDescription(
      "Team members can edit this post."
    );
    expect(screen.getByText("Blog post published")).toBeInTheDocument();
    expect(
      screen.queryByRole("button", { name: "Close dialog" })
    ).not.toBeInTheDocument();
    expect(document.querySelector(".comma-dialog-scrim")).toBeTruthy();
  });

  it("uses instance-safe title and description relationships", () => {
    render(
      <>
        <Dialog defaultOpen title="First dialog" description="First description." />
        <Dialog defaultOpen title="Second dialog" description="Second description." />
      </>
    );

    const dialogs = screen.getAllByRole("dialog", { hidden: true });
    const labelledBy = dialogs.map((dialog) => dialog.getAttribute("aria-labelledby"));
    const describedBy = dialogs.map((dialog) =>
      dialog.getAttribute("aria-describedby")
    );

    expect(new Set(labelledBy).size).toBe(2);
    expect(new Set(describedBy).size).toBe(2);
    expect(labelledBy.every(Boolean)).toBe(true);
    expect(describedBy.every(Boolean)).toBe(true);
  });

  it("closes from a trigger when the close button is pressed", async () => {
    const user = userEvent.setup();

    render(
      <Dialog
        trigger={<Button hierarchy="primary">Open dialog</Button>}
        showCloseButton
        title="Blog post published"
        description="Team members can edit this post."
        actions={[{ label: "Confirm", hierarchy: "primary" }]}
      />
    );

    await user.click(screen.getByRole("button", { name: "Open dialog" }));
    expect(screen.getByRole("dialog")).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Close dialog" }));

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  });

  it("closes from a trigger when a footer action has no onPress handler", async () => {
    const user = userEvent.setup();

    render(
      <Dialog
        trigger={<Button hierarchy="primary">Open dialog</Button>}
        title="Blog post published"
        description="Team members can edit this post."
        actions={[
          { label: "Cancel", hierarchy: "secondary-gray" },
          { label: "Confirm", hierarchy: "primary" },
        ]}
      />
    );

    await user.click(screen.getByRole("button", { name: "Open dialog" }));
    await user.click(screen.getByRole("button", { name: "Cancel" }));

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  });

  it("closes when the close button is pressed", async () => {
    const user = userEvent.setup();
    const onOpenChange = vi.fn();

    render(
      <Dialog
        defaultOpen
        onOpenChange={onOpenChange}
        showCloseButton
        title="Rename project"
        description="Enter a new name."
      />
    );

    await user.click(screen.getByRole("button", { name: "Close dialog" }));

    expect(onOpenChange).toHaveBeenCalledWith(false);
  });

  it("runs the primary action on Enter and leaves opted-out footers alone", async () => {
    const user = userEvent.setup();
    const onSave = vi.fn();

    const { rerender } = render(
      <Dialog
        defaultOpen
        title="Rename chat"
        actions={[
          { label: "Cancel", hierarchy: "secondary-gray" },
          { label: "Save", hierarchy: "primary", onPress: onSave },
        ]}
      />
    );

    screen.getByRole("dialog").focus();
    await user.keyboard("{Enter}");
    expect(onSave).toHaveBeenCalledTimes(1);

    rerender(
      <Dialog
        defaultOpen
        title="Rename chat"
        actions={[
          { label: "Cancel", hierarchy: "secondary-gray" },
          { label: "Save", hierarchy: "primary", onPress: onSave, shortcut: false },
        ]}
      />
    );

    expect(
      screen
        .getByRole("button", { name: "Save" })
        .querySelector('[data-slot="dialog-shortcut"]')
    ).toBeNull();

    screen.getByRole("dialog").focus();
    await user.keyboard("{Enter}");
    expect(onSave).toHaveBeenCalledTimes(1);
  });

  it("runs an ink primary action on Enter with no keycap shown when the footer asks for none", async () => {
    const user = userEvent.setup();
    const onSubmit = vi.fn();
    render(
      <Dialog
        defaultOpen
        title="Submit for review"
        actions={[
          { label: "Not now", hierarchy: "secondary-gray", keycap: false },
          {
            label: "Submit",
            hierarchy: "primary-gray",
            keycap: false,
            onPress: onSubmit,
          },
        ]}
      />
    );

    for (const name of ["Not now", "Submit"])
      expect(
        screen
          .getByRole("button", { name })
          .querySelector('[data-slot="dialog-shortcut"]')
      ).toBeNull();

    screen.getByRole("dialog").focus();
    await user.keyboard("{Enter}");
    expect(onSubmit).toHaveBeenCalledTimes(1);
  });

  it("turns an action on its way, and takes no press or Enter for it", async () => {
    const user = userEvent.setup();
    const onSave = vi.fn();
    render(
      <Dialog
        defaultOpen
        title="Rename chat"
        actions={[
          { label: "Cancel", hierarchy: "secondary-gray" },
          { label: "Save", hierarchy: "primary", onPress: onSave, pending: true },
        ]}
      />
    );

    const save = screen.getByRole("button", { name: "Save" });
    expect(save).toHaveAttribute("aria-disabled", "true");
    expect(save.querySelector(".motion-safe\\:animate-spin")).not.toBeNull();
    await user.click(save);
    screen.getByRole("dialog").focus();
    await user.keyboard("{Enter}");
    expect(onSave).not.toHaveBeenCalled();
  });

  it("leaves Enter to the control that already owns it", async () => {
    const user = userEvent.setup();
    const onSave = vi.fn();

    render(
      <Dialog
        defaultOpen
        title="Rename chat"
        actions={[
          { label: "Cancel", hierarchy: "secondary-gray" },
          { label: "Save", hierarchy: "primary", onPress: onSave },
        ]}
      />
    );

    screen.getByRole("button", { name: "Cancel" }).focus();
    await user.keyboard("{Enter}");

    expect(onSave).not.toHaveBeenCalled();
  });

  it("ignores composing Enter but retains ordinary Enter", () => {
    const onSave = vi.fn();

    render(
      <Dialog
        defaultOpen
        title="Rename chat"
        variant="input"
        input={{ "aria-label": "Chat name", autoFocus: true }}
        actions={[{ label: "Save", hierarchy: "primary", onPress: onSave }]}
      />
    );

    const input = screen.getByRole("textbox", { name: "Chat name" });
    fireEvent.keyDown(input, { key: "Enter", isComposing: true });
    fireEvent.keyDown(input, { key: "Enter", keyCode: 229 });

    expect(onSave).not.toHaveBeenCalled();

    fireEvent.keyDown(input, { key: "Enter" });

    expect(onSave).toHaveBeenCalledOnce();
  });

  it("honors a descendant React handler that prevents Enter", () => {
    const onSave = vi.fn();
    const onKeyDown = vi.fn((event: React.KeyboardEvent<HTMLInputElement>) => {
      event.preventDefault();
    });

    render(
      <Dialog
        defaultOpen
        title="Edit value"
        actions={[{ label: "Save", hierarchy: "primary", onPress: onSave }]}
      >
        <input aria-label="Owned input" onKeyDown={onKeyDown} />
      </Dialog>
    );

    fireEvent.keyDown(screen.getByRole("textbox", { name: "Owned input" }), {
      key: "Enter",
    });

    expect(onKeyDown).toHaveBeenCalledOnce();
    expect(onSave).not.toHaveBeenCalled();
  });

  it("leaves Enter inside content-editable controls", () => {
    const onSave = vi.fn();

    render(
      <Dialog
        defaultOpen
        title="Edit value"
        actions={[{ label: "Save", hierarchy: "primary", onPress: onSave }]}
      >
        <div aria-label="Rich editor" contentEditable suppressContentEditableWarning>
          Draft
        </div>
      </Dialog>
    );

    fireEvent.keyDown(screen.getByText("Draft"), { key: "Enter" });

    expect(onSave).not.toHaveBeenCalled();
  });

  it("supports controlled open state without a trigger", () => {
    const { rerender } = render(
      <Dialog
        isOpen={false}
        title="Hidden dialog"
        description="Should not render yet."
      />
    );

    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();

    rerender(
      <Dialog
        isOpen
        title="Hidden dialog"
        description="Now visible."
        actions={[{ label: "Done", hierarchy: "primary" }]}
      />
    );

    expect(screen.getByRole("dialog")).toBeInTheDocument();
    expect(screen.getByText("Now visible.")).toBeInTheDocument();
  });

  it("runs a mod+enter dialog action on Meta+Enter or Ctrl+Enter, not plain Enter", () => {
    const onCreate = vi.fn();

    render(
      <Dialog
        defaultOpen
        title="New task"
        actions={[
          { label: "Cancel", hierarchy: "secondary-gray" },
          {
            label: "Create",
            hierarchy: "primary",
            onPress: onCreate,
            shortcut: "mod+enter",
          },
        ]}
      />
    );

    const dialog = screen.getByRole("dialog");
    fireEvent.keyDown(dialog, { key: "Enter" });
    expect(onCreate).not.toHaveBeenCalled();

    fireEvent.keyDown(dialog, { key: "Enter", metaKey: true });
    expect(onCreate).toHaveBeenCalledTimes(1);

    fireEvent.keyDown(dialog, { key: "Enter", ctrlKey: true });
    expect(onCreate).toHaveBeenCalledTimes(2);
  });
});
