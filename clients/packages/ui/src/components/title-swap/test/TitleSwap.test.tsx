import { act } from "react";
import { describe, expect, it, vi } from "vitest";
import { render } from "@comma/test-utils/render";
import { InlineTask } from "../../inline-task";
import { TitleSwap } from "../TitleSwap";

const layers = (container: HTMLElement) =>
  Array.from(container.querySelectorAll(".comma-title-swap-text")).map((layer) => [
    layer.getAttribute("data-motion"),
    layer.textContent,
  ]);

describe("TitleSwap", () => {
  it("shows the first title at rest", () => {
    const { container } = render(<TitleSwap identity="t1" text="Draft" />);

    expect(layers(container)).toEqual([[null, "Draft"]]);
  });

  it("fades a renamed title across, then settles on the new one", () => {
    const { container, rerender } = render(<TitleSwap identity="t1" text="Draft" />);

    rerender(<TitleSwap identity="t1" text="🚀 Launch checklist" />);

    expect(layers(container)).toEqual([
      ["exit", "Draft"],
      ["enter", "🚀 Launch checklist"],
    ]);
    expect(container.querySelector('[data-motion="exit"]')).toHaveAttribute(
      "aria-hidden",
      "true"
    );

    act(() => {
      vi.advanceTimersByTime(200);
    });

    expect(layers(container)).toEqual([[null, "🚀 Launch checklist"]]);
  });

  it("sends an arriving title away from where it stands when renamed again", () => {
    const { container, rerender } = render(<TitleSwap identity="t1" text="One" />);

    rerender(<TitleSwap identity="t1" text="Two" />);
    const arriving = container.querySelector('[data-motion="enter"]');
    act(() => {
      vi.advanceTimersByTime(100);
    });
    rerender(<TitleSwap identity="t1" text="Three" />);

    // "One" keeps fading out and "Two" turns around on its own element, so a
    // CSS transition retargets it from its current ink instead of restarting.
    expect(layers(container)).toEqual([
      ["exit", "One"],
      ["exit", "Two"],
      ["enter", "Three"],
    ]);
    expect(container.querySelectorAll('[data-motion="exit"]')[1]).toBe(arriving);

    // The first swap's timer must not end the second one early.
    act(() => {
      vi.advanceTimersByTime(100);
    });
    expect(layers(container)).toHaveLength(3);

    // A run of renames keeps at most two titles leaving.
    rerender(<TitleSwap identity="t1" text="Four" />);
    expect(layers(container)).toEqual([
      ["exit", "Two"],
      ["exit", "Three"],
      ["enter", "Four"],
    ]);

    act(() => {
      vi.advanceTimersByTime(200);
    });
    expect(layers(container)).toEqual([[null, "Four"]]);
  });

  it("shows another thing's title at once", () => {
    const { container, rerender } = render(<TitleSwap identity="t1" text="Draft" />);

    rerender(<TitleSwap identity="t2" text="Other task" />);

    expect(layers(container)).toEqual([[null, "Other task"]]);
  });

  it("animates InlineTask title refinements for the same task id", () => {
    const baseTask = {
      activityStatus: "working" as const,
      id: "task-1",
      statusBucket: "in_progress" as const,
      title: "Initial check",
      updatedAt: Date.UTC(2026, 7, 13),
    };

    const { container, rerender } = render(
      <InlineTask
        link={<a aria-label="Open Initial check" href="#task-1" />}
        showHoverPreview={false}
        task={baseTask}
      />
    );

    expect(layers(container)).toEqual([[null, "Initial check"]]);

    rerender(
      <InlineTask
        link={<a aria-label="Open Fix login timeout & dark mode" href="#task-1" />}
        showHoverPreview={false}
        task={{ ...baseTask, title: "Fix login timeout & dark mode" }}
      />
    );

    expect(layers(container)).toEqual([
      ["exit", "Initial check"],
      ["enter", "Fix login timeout & dark mode"],
    ]);

    act(() => {
      vi.advanceTimersByTime(200);
    });

    expect(layers(container)).toEqual([[null, "Fix login timeout & dark mode"]]);
  });

  it("skips swapping when InlineTask hydrates from a placeholder titleIdentity", () => {
    const task = {
      activityStatus: "working" as const,
      id: "task-2",
      statusBucket: "in_progress" as const,
      title: "Task",
      updatedAt: Date.UTC(2026, 7, 13),
    };
    const { container, rerender } = render(
      <InlineTask
        link={<a aria-label="Open task" href="#task-2" />}
        showHoverPreview={false}
        task={task}
        titleIdentity={undefined}
      />
    );

    rerender(
      <InlineTask
        link={<a aria-label="Open task" href="#task-2" />}
        showHoverPreview={false}
        task={{ ...task, title: "Book a table" }}
        titleIdentity="task-2"
      />
    );

    const swap = container.querySelector(".comma-title-swap");
    expect(swap).not.toBeNull();
    expect(swap).not.toHaveAttribute("data-swapping");
    expect(swap).toHaveTextContent("Book a table");

    rerender(
      <InlineTask
        link={<a aria-label="Open task" href="#task-2" />}
        showHoverPreview={false}
        task={{ ...task, title: "Book a table for 4 at 7pm" }}
        titleIdentity="task-2"
      />
    );

    expect(swap).toHaveAttribute("data-swapping", "true");
    expect(swap?.querySelector('[data-motion="exit"]')).toHaveTextContent(
      "Book a table"
    );
    expect(swap?.querySelector('[data-motion="enter"]')).toHaveTextContent(
      "Book a table for 4 at 7pm"
    );
  });
});
