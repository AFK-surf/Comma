import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { fireEvent, render, screen, waitFor } from "@comma/test-utils/render";
import { getMenuPointerOffsets, MenuItem } from "../../menu";
import { TaskListItem } from "../TaskListItem";

const Icon = ({ name }: { name: string }) => <span data-testid={name} />;

describe("TaskListItem", () => {
  it("renders an actionable content row as a native button", async () => {
    const onClick = vi.fn();
    render(
      <TaskListItem
        as="button"
        icon={<Icon name="task-icon" />}
        onClick={onClick}
        title="Open task"
      />
    );

    const row = screen.getByRole("button", { name: "Open task" });
    expect(row.tagName).toBe("BUTTON");
    expect(row).toHaveClass("focus-visible:shadow-focus-gray");

    row.focus();
    await userEvent.keyboard("{Enter}");
    await userEvent.keyboard(" ");

    expect(onClick).toHaveBeenCalledTimes(2);
  });

  it("renders icon, dot, title, and tail slots", () => {
    const { container } = render(
      <TaskListItem
        dot
        icon={<Icon name="task-icon" />}
        layout="sidebar"
        title="Summarizing recent OpenAI's update"
        tail="Create May 9"
      />
    );

    expect(screen.getByText("Summarizing recent OpenAI's update")).toBeInTheDocument();
    expect(screen.getByText("Create May 9")).toBeInTheDocument();
    expect(container.querySelector('[data-slot="task-list-item-icon"]')).toBeTruthy();
    expect(container.querySelector('[data-slot="task-list-item-dot"]')).toHaveAttribute(
      "data-state",
      "visible"
    );
    expect(container.querySelector('[data-slot="task-list-item-tail"]')).toHaveClass(
      "font-medium",
      "text-quaternary"
    );
  });

  it("shows a sidebar row's subtitle as a second line under the title line, and none without one", () => {
    const { container, rerender } = render(
      <TaskListItem
        icon={<Icon name="task-icon" />}
        layout="sidebar"
        subtitle="Team is the cheapest."
        tail="6h"
        title="Compare the plans"
      />
    );

    const subtitle = container.querySelector('[data-slot="task-list-item-subtitle"]');
    const line = container.querySelector(
      '[data-slot="task-list-item-main"]'
    )?.parentElement;
    expect(subtitle).toHaveTextContent("Team is the cheapest.");
    // The tail stays on the title's line; the subtitle follows that line.
    expect(line).toContainElement(screen.getByText("6h"));
    expect(line?.nextElementSibling).toBe(subtitle);

    rerender(
      <TaskListItem
        icon={<Icon name="task-icon" />}
        layout="sidebar"
        tail="6h"
        title="Compare the plans"
      />
    );
    expect(container.querySelector('[data-slot="task-list-item-subtitle"]')).toBeNull();
  });

  it("opens its context menu at the pointer and closes after an action", async () => {
    const user = userEvent.setup();
    const onAction = vi.fn();
    const onContextMenu = vi.fn();
    const onContextMenuOpenChange = vi.fn();
    const { container } = render(
      <TaskListItem
        contextMenu={{
          "aria-label": "Task actions",
          onAction,
          children: <MenuItem id="rename">Rename</MenuItem>,
        }}
        icon={<Icon name="task-icon" />}
        onContextMenu={onContextMenu}
        onContextMenuOpenChange={onContextMenuOpenChange}
        title="Context menu task"
      />
    );

    const row = container.querySelector<HTMLElement>('[data-slot="task-list-item"]');
    if (!row) throw new Error("Expected task list item");

    vi.spyOn(row, "getBoundingClientRect").mockReturnValue({
      x: 100,
      y: 200,
      top: 200,
      right: 500,
      bottom: 244,
      left: 100,
      width: 400,
      height: 44,
      toJSON: () => ({}),
    });

    fireEvent.pointerDown(row, {
      button: 2,
      isPrimary: true,
      pointerId: 1,
      pointerType: "mouse",
    });
    const contextMenuEvent = new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      clientX: 220,
      clientY: 218,
    });
    fireEvent(row, contextMenuEvent);

    expect(contextMenuEvent.defaultPrevented).toBe(true);
    expect(onContextMenu).toHaveBeenCalledTimes(1);
    expect(onContextMenuOpenChange).toHaveBeenCalledWith(true);
    expect(row).toHaveAttribute("data-context-menu-open", "true");
    expect(row).toHaveClass("bg-sidebar-bg-item");
    expect(screen.getByRole("menuitem", { name: "Rename" })).toBeInTheDocument();
    expect(
      screen.getByRole("menu").closest('[data-slot="menu-popover"]')
    ).toHaveAttribute("data-placement", "right");
    expect(
      screen.getByRole("menu").closest('[data-slot="menu-popover"]')
    ).toHaveAttribute("data-animation", "anchor");
    expect(getMenuPointerOffsets(row, 220, 218)).toEqual({
      crossOffset: 18,
      offset: -276,
    });

    await user.click(screen.getByRole("menuitem", { name: "Rename" }));

    expect(onAction).toHaveBeenCalledWith("rename");
    expect(onContextMenuOpenChange).toHaveBeenLastCalledWith(false);
    expect(row).toHaveAttribute("data-context-menu-open", "false");
    expect(row).not.toHaveClass("bg-sidebar-bg-item");
  });

  it("opens its context menu from the keyboard and restores focus on Escape", async () => {
    const user = userEvent.setup();
    const onContextMenuOpenChange = vi.fn();
    const { container } = render(
      <TaskListItem
        contextMenu={{
          "aria-label": "Task actions",
          children: (
            <>
              <MenuItem id="rename">Rename</MenuItem>
              <MenuItem id="delete">Delete</MenuItem>
            </>
          ),
        }}
        icon={<Icon name="task-icon" />}
        onContextMenuOpenChange={onContextMenuOpenChange}
        title="Keyboard context menu task"
      />
    );

    const row = container.querySelector<HTMLElement>('[data-slot="task-list-item"]');
    if (!row) throw new Error("Expected task list item");

    await user.tab();
    expect(row).toHaveFocus();
    expect(row).toHaveAttribute("aria-haspopup", "menu");

    await user.keyboard("{Shift>}{F10}{/Shift}");

    expect(screen.getByRole("menuitem", { name: "Rename" })).toHaveFocus();
    expect(
      screen.getByRole("menu").closest('[data-slot="menu-popover"]')
    ).toHaveAttribute("data-animation", "anchor");
    expect(onContextMenuOpenChange).toHaveBeenCalledTimes(1);
    expect(onContextMenuOpenChange).toHaveBeenLastCalledWith(true);

    await user.keyboard("{Escape}");

    await waitFor(() => expect(screen.queryByRole("menu")).not.toBeInTheDocument());
    expect(row).toHaveFocus();
    expect(row).toHaveAttribute("data-context-menu-open", "false");
    expect(onContextMenuOpenChange).toHaveBeenCalledTimes(2);
    expect(onContextMenuOpenChange).toHaveBeenLastCalledWith(false);
  });

  it("closes an open context menu when the item becomes disabled", async () => {
    const contextMenu = {
      "aria-label": "Task actions",
      children: <MenuItem id="rename">Rename</MenuItem>,
    };
    const onContextMenuOpenChange = vi.fn();
    const { container, rerender } = render(
      <TaskListItem
        contextMenu={contextMenu}
        icon={<Icon name="task-icon" />}
        onContextMenuOpenChange={onContextMenuOpenChange}
        title="Task becoming disabled"
      />
    );

    const row = container.querySelector<HTMLElement>('[data-slot="task-list-item"]');
    if (!row) throw new Error("Expected task list item");

    fireEvent.contextMenu(row);
    expect(screen.getByRole("menu")).toBeInTheDocument();

    rerender(
      <TaskListItem
        contextMenu={contextMenu}
        disabled
        icon={<Icon name="task-icon" />}
        onContextMenuOpenChange={onContextMenuOpenChange}
        title="Task becoming disabled"
      />
    );

    await waitFor(() => expect(screen.queryByRole("menu")).not.toBeInTheDocument());
    expect(row).toHaveAttribute("data-context-menu-open", "false");
    expect(row).not.toHaveClass("bg-sidebar-bg-item");
    expect(onContextMenuOpenChange.mock.calls).toEqual([[true], [false]]);
  });

  it("clears open state and restores row focus when its context menu is removed", async () => {
    const onContextMenuOpenChange = vi.fn();
    const { container, rerender } = render(
      <TaskListItem
        contextMenu={{
          "aria-label": "Task actions",
          children: <MenuItem id="rename">Rename</MenuItem>,
        }}
        icon={<Icon name="task-icon" />}
        onContextMenuOpenChange={onContextMenuOpenChange}
        title="Task losing its menu"
      />
    );

    const row = container.querySelector<HTMLElement>('[data-slot="task-list-item"]');
    if (!row) throw new Error("Expected task list item");

    row.focus();
    fireEvent.contextMenu(row);
    expect(screen.getByRole("menuitem", { name: "Rename" })).toHaveFocus();

    rerender(
      <TaskListItem
        icon={<Icon name="task-icon" />}
        onContextMenuOpenChange={onContextMenuOpenChange}
        title="Task losing its menu"
      />
    );

    await waitFor(() => expect(screen.queryByRole("menu")).not.toBeInTheDocument());
    expect(row).toHaveFocus();
    expect(row).toHaveAttribute("data-context-menu-open", "false");
    expect(row).not.toHaveClass("bg-sidebar-bg-item");
    expect(onContextMenuOpenChange.mock.calls).toEqual([[true], [false]]);
  });

  it("does not override disabled or consumer-owned context menu behavior", () => {
    const contextMenu = {
      "aria-label": "Task actions",
      children: <MenuItem id="rename">Rename</MenuItem>,
    };
    const { container, rerender } = render(
      <TaskListItem
        contextMenu={contextMenu}
        disabled
        icon={<Icon name="task-icon" />}
        title="Disabled task"
      />
    );

    const disabledRow = container.querySelector<HTMLElement>(
      '[data-slot="task-list-item"]'
    );
    if (!disabledRow) throw new Error("Expected disabled task list item");

    const disabledContextMenuEvent = new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
    });
    fireEvent(disabledRow, disabledContextMenuEvent);

    expect(disabledContextMenuEvent.defaultPrevented).toBe(false);
    expect(screen.queryByRole("menu")).not.toBeInTheDocument();

    rerender(
      <TaskListItem
        contextMenu={contextMenu}
        icon={<Icon name="task-icon" />}
        onContextMenu={(event) => event.preventDefault()}
        title="Consumer-owned task"
      />
    );

    const consumerOwnedRow = container.querySelector<HTMLElement>(
      '[data-slot="task-list-item"]'
    );
    if (!consumerOwnedRow) throw new Error("Expected consumer-owned task list item");

    fireEvent.contextMenu(consumerOwnedRow);

    expect(screen.queryByRole("menu")).not.toBeInTheDocument();
    expect(consumerOwnedRow).toHaveAttribute("data-context-menu-open", "false");
  });
});
