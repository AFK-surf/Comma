import { useRef, useState } from "react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { act, fireEvent, render, screen } from "@comma/test-utils/render";
import { motionDuration } from "@comma/ui/tokens";
import { Button } from "../../Button";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  SubmenuTrigger,
} from "../Menu";

const TestIcon = ({ name }: { name: string }) => <span data-testid={name} />;

const TaskActionsMenu = ({
  onAction = vi.fn(),
}: {
  onAction?: (id: string) => void;
}) => (
  <Menu aria-label="Task actions" onAction={(id) => onAction(String(id))}>
    <MenuItem icon={<TestIcon name="unpin-icon" />} id="unpin" shortcut="⌥⌘P">
      Unpin
    </MenuItem>
    <MenuItem id="rename" shortcut="⌥⌘R">
      Rename task
    </MenuItem>
    <MenuSeparator />
    <MenuItem id="delete" tone="destructive">
      Delete
    </MenuItem>
  </Menu>
);

describe("Menu", () => {
  it("keeps a submenu trigger active through its connected panel and clears it on exit", async () => {
    const user = userEvent.setup();
    render(
      <MenuTrigger>
        <Button hierarchy="secondary-gray">Open filters</Button>
        <MenuPopover closeSubmenusOnPointerLeave>
          <Menu aria-label="Filters">
            <SubmenuTrigger delay={0}>
              <MenuItem
                appearance="sidebar"
                icon={<TestIcon name="filter-icon" />}
                id="status"
              >
                Status
              </MenuItem>
              <MenuPopover offset={0} placement="left top">
                <Menu aria-label="Status filters">
                  <MenuItem id="backlog">Backlog</MenuItem>
                </Menu>
              </MenuPopover>
            </SubmenuTrigger>
          </Menu>
        </MenuPopover>
      </MenuTrigger>
    );

    await user.click(screen.getByRole("button", { name: "Open filters" }));

    const statusEntry = screen.getByRole("menuitem", { name: "Status" });
    const statusContent = statusEntry.firstElementChild;
    const statusIcon = statusEntry.querySelector('[data-slot="menu-item-icon"]');

    expect(statusEntry).toHaveAttribute("data-appearance", "sidebar");
    expect(statusContent).toHaveClass("text-sidebar-text-secondary");
    expect(statusIcon).toHaveClass("text-sidebar-icon-primary");

    await user.click(statusEntry);
    const backlogEntry = await screen.findByRole("menuitem", { name: "Backlog" });

    await user.hover(backlogEntry);

    expect(statusEntry).toHaveAttribute("aria-expanded", "true");
    expect(statusEntry).toHaveAttribute("aria-haspopup", "menu");
    expect(statusEntry).not.toHaveAttribute("data-hovered");
    expect(statusContent).toHaveClass("bg-quaternary", "text-sidebar-text-highlight");
    expect(statusIcon).toHaveClass("text-sidebar-icon-primary");
    await user.hover(
      screen.getByRole("button", { name: "Open filters", hidden: true })
    );

    await act(() => vi.advanceTimersByTimeAsync(motionDuration.submenuCloseDelay));
    expect(statusEntry).toHaveAttribute("aria-expanded", "false");
    expect(statusContent).not.toHaveClass(
      "bg-quaternary",
      "text-sidebar-text-highlight"
    );
    expect(screen.getByRole("menu", { name: "Open filters" })).toBeVisible();
  });

  it("keeps keyboard navigation active while the pointer remains over the previous item", async () => {
    const user = userEvent.setup();
    render(
      <MenuTrigger>
        <Button hierarchy="secondary-gray">Open task actions</Button>
        <MenuPopover>
          <TaskActionsMenu />
        </MenuPopover>
      </MenuTrigger>
    );

    await user.click(screen.getByRole("button", { name: "Open task actions" }));

    const renameItem = screen.getByRole("menuitem", { name: "Rename task" });
    const deleteItem = screen.getByRole("menuitem", { name: "Delete" });
    const renameContent = renameItem.firstElementChild;
    const deleteContent = deleteItem.firstElementChild;

    await user.hover(renameItem);
    fireEvent.pointerMove(renameItem, { clientX: 32, clientY: 48 });
    expect(renameItem).toHaveFocus();
    expect(renameContent).toHaveClass("bg-quaternary");

    await user.keyboard("{ArrowDown}");
    fireEvent.pointerMove(renameItem, { clientX: 33, clientY: 49 });

    expect(deleteItem).toHaveFocus();
    expect(renameItem).toHaveAttribute("data-hovered", "true");
    expect(deleteContent).toHaveClass("bg-menu-hover-error", "shadow-focus-gray");
    expect(renameContent).not.toHaveClass("bg-quaternary");

    await user.unhover(renameItem);
    await user.hover(renameItem);

    expect(renameContent).toHaveClass("bg-quaternary");
    expect(deleteContent).not.toHaveClass("bg-menu-hover-error", "shadow-focus-gray");
  });

  it.each([
    ["{ArrowDown}", "Rename task"],
    ["{ArrowUp}", "Delete"],
  ])(
    "keeps %s keyboard navigation authoritative over incidental pointer hover",
    async (key, expectedItemName) => {
      const user = userEvent.setup();
      render(
        <MenuTrigger>
          <Button hierarchy="secondary-gray">Open task actions</Button>
          <MenuPopover>
            <TaskActionsMenu />
          </MenuPopover>
        </MenuTrigger>
      );

      const trigger = screen.getByRole("button", { name: "Open task actions" });
      await user.tab();
      expect(trigger).toHaveFocus();
      await user.keyboard("{Enter}");

      const renameItem = screen.getByRole("menuitem", { name: "Rename task" });
      fireEvent.pointerEnter(renameItem, { pointerType: "mouse" });

      expect(screen.getByRole("menuitem", { name: "Unpin" })).toHaveFocus();

      await user.keyboard(key);

      expect(screen.getByRole("menuitem", { name: expectedItemName })).toHaveFocus();
    }
  );

  it("opens from a trigger, invokes the selected action, and closes the menu", async () => {
    const user = userEvent.setup();
    const onAction = vi.fn();

    render(
      <MenuTrigger>
        <Button hierarchy="secondary-gray">Open task actions</Button>
        <MenuPopover>
          <TaskActionsMenu onAction={onAction} />
        </MenuPopover>
      </MenuTrigger>
    );

    expect(screen.queryByRole("menu")).not.toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Open task actions" }));
    expect(
      screen.getByRole("menu").closest('[data-slot="menu-popover"]')
    ).toHaveAttribute("data-animation", "anchor");
    await user.click(screen.getByRole("menuitem", { name: "Rename task" }));

    expect(onAction).toHaveBeenCalledWith("rename");
    expect(screen.queryByRole("menu")).not.toBeInTheDocument();
  });

  it("does not invoke a disabled item", async () => {
    const user = userEvent.setup();
    const onAction = vi.fn();

    render(
      <Menu aria-label="Task actions" onAction={(id) => onAction(String(id))}>
        <MenuItem id="rename" isDisabled>
          Rename task
        </MenuItem>
      </Menu>
    );

    await user.click(screen.getByRole("menuitem", { name: "Rename task" }));

    expect(onAction).not.toHaveBeenCalled();
  });

  it("anchors a selection-aligned popover on the checked row and offers reveal", async () => {
    const user = userEvent.setup();
    const options = [
      { id: "always", label: "Always show" },
      { id: "badged", label: "Show when badged" },
      { id: "never", label: "Don't show" },
    ];

    const SelectionMenu = () => {
      const triggerRef = useRef<HTMLDivElement>(null);
      const [value, setValue] = useState("badged");

      return (
        <div ref={triggerRef}>
          <MenuTrigger>
            <Button hierarchy="secondary-gray">Show</Button>
            <MenuPopover
              selectionAlign={{
                items: options.map(() => ({})),
                selectedIndex: options.findIndex((option) => option.id === value),
                triggerRef,
              }}
            >
              <Menu
                aria-label="Visibility"
                onAction={(key) => setValue(String(key))}
                selectedKeys={[value]}
                selectionMode="single"
                variant="embedded"
              >
                {options.map((option) => (
                  <MenuItem id={option.id} key={option.id}>
                    {option.label}
                  </MenuItem>
                ))}
              </Menu>
            </MenuPopover>
          </MenuTrigger>
        </div>
      );
    };

    render(<SelectionMenu />);
    await user.click(screen.getByRole("button", { name: "Show" }));

    const popover = screen.getByRole("menu").closest('[data-slot="menu-popover"]');
    expect(popover).toHaveAttribute("data-positioning", "selection-aligned");
    expect(popover).toHaveAttribute("data-anchor-index", "1");
    // Selection alignment retains the shared menu animation.
    expect(popover).toHaveAttribute("data-animation", "anchor");
    // The bottom chevron that reveals viewport-clipped rows on hover.
    expect(
      popover?.querySelector('[data-slot="dropdown-scroll-down-hit"]')
    ).not.toBeNull();

    // Keyboard focus lands on the checked row that sits over the trigger.
    await act(() => vi.advanceTimersToNextFrame());
    expect(
      screen.getByRole("menuitemradio", { name: "Show when badged" })
    ).toHaveFocus();

    // Re-opening after a new selection re-anchors on the new checked row.
    await user.click(screen.getByRole("menuitemradio", { name: "Don't show" }));
    expect(screen.queryByRole("menu")).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "Show" }));
    expect(
      screen.getByRole("menu").closest('[data-slot="menu-popover"]')
    ).toHaveAttribute("data-anchor-index", "2");
  });
});

it("names a row by its label and describes it by its note", () => {
  render(
    <Menu aria-label="Machine">
      <MenuItem id="studio" note="Offline">
        Mac Studio
      </MenuItem>
    </Menu>
  );

  expect(
    screen.getByRole("menuitem", { name: "Mac Studio", description: "Offline" })
  ).toBeInTheDocument();
});
