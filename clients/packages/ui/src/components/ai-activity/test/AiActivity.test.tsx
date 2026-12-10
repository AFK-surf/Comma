import { fireEvent, render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { act } from "react";
import { describe, expect, it } from "vitest";
import { AiActivity, AiWorkerActivity, type AiActivityEvent } from "../AiActivity";

const events = [
  {
    id: "reasoning",
    phase: "thinking",
    status: "complete",
    summary: "Weighed the implementation path",
  },
  {
    id: "tool",
    phase: "execution",
    status: "complete",
    summary: "Read the workspace",
    toolName: "fs.read_file",
  },
] satisfies AiActivityEvent[];

const longEvents = Array.from({ length: 9 }, (_, index) => ({
  id: `history-${index}`,
  phase: "thinking" as const,
  status: "complete" as const,
  summary: `Activity event ${index + 1}`,
})) satisfies AiActivityEvent[];

describe("AiActivity", () => {
  it("keeps an active headline separate from public history", () => {
    const { container } = render(
      <AiActivity
        activityKey="thinking"
        phase="thinking"
        shimmer
        status="running"
        summary="Thinking…"
      />
    );

    const root = container.querySelector('[data-slot="ai-activity"]');
    expect(root).toHaveAttribute("aria-busy", "true");
    expect(root).toHaveAttribute("data-phase", "thinking");
    expect(screen.getByRole("status")).toHaveTextContent("Thinking…");
    expect(screen.getByRole("status")).not.toHaveTextContent("Router");
    expect(screen.queryByRole("button")).not.toBeInTheDocument();
    expect(
      container.querySelector(".comma-ai-activity-chevron")
    ).not.toBeInTheDocument();
    expect(container.querySelector('[data-shimmer="true"]')).toBeInTheDocument();
  });

  it("reveals public events through an accessible downward disclosure", async () => {
    const user = userEvent.setup();
    const { container } = render(
      <AiActivity
        activityKey="complete"
        events={events}
        phase="messaging"
        result={<p>Implementation complete.</p>}
        status="complete"
        summary="Worked for 8 seconds"
      />
    );

    const disclosure = screen.getByRole("button", { name: "Worked for 8 seconds" });
    const panel = container.querySelector(".comma-ai-activity-panel");
    const panelShell = container.querySelector(".comma-ai-activity-panel-shell");
    const chevron = container.querySelector(".comma-ai-activity-chevron");
    expect(disclosure).toHaveAttribute("aria-expanded", "false");
    expect(disclosure).toHaveAttribute("data-no-press-feedback");
    expect(disclosure.parentElement?.nextElementSibling).toBe(panelShell);
    expect(panelShell?.firstElementChild).toBe(panel);
    expect(panelShell).toHaveAttribute("data-expanded", "false");
    expect(panelShell).toHaveAttribute("inert");
    expect(panel).toHaveAttribute("data-state", "closed");
    expect(panel).toHaveAttribute("aria-hidden", "true");
    expect(screen.getByText("Implementation complete.")).toBeInTheDocument();

    await user.tab();
    expect(disclosure).toHaveFocus();
    expect(disclosure).toHaveAttribute("data-focus-visible", "true");

    await user.click(disclosure);

    expect(disclosure).toHaveAttribute("aria-expanded", "true");
    expect(panelShell).toHaveAttribute("data-expanded", "true");
    expect(panelShell).not.toHaveAttribute("inert");
    expect(panel).toHaveAttribute("data-state", "open");
    expect(panel).toHaveAttribute("aria-hidden", "false");
    expect(container.querySelector(".comma-ai-activity-chevron")).toBe(chevron);
    expect(screen.getByText("Weighed the implementation path")).toBeInTheDocument();
    expect(screen.queryByText("Router")).not.toBeInTheDocument();
    expect(screen.queryByText("Worker")).not.toBeInTheDocument();
    expect(screen.getByText("fs.read_file")).toBeInTheDocument();
  });

  it("keeps Worker chat out of the timeline until hover", async () => {
    const user = userEvent.setup();
    render(
      <AiWorkerActivity
        messages={[
          {
            content: "Compress 1.mp4 and report back.",
            id: "assignment",
            sender: "Router",
          },
          {
            content: "Compression is running.",
            id: "progress",
            sender: "Worker",
          },
        ]}
        status="running"
      />
    );

    const worker = screen.getByRole("button", {
      name: "Worker, working",
    });
    expect(worker).toHaveTextContent("Worker");
    expect(worker).toHaveTextContent("working");
    expect(
      screen.queryByText("Compress 1.mp4 and report back.")
    ).not.toBeInTheDocument();

    await user.hover(worker);

    const tooltip = await screen.findByRole("tooltip");
    expect(tooltip).toHaveTextContent("Worker chat");
    expect(tooltip).toHaveTextContent("Router");
    expect(tooltip).toHaveTextContent("Compress 1.mp4 and report back.");
    expect(tooltip).toHaveTextContent("Compression is running.");
    expect(tooltip).not.toHaveTextContent("env.exec");
  });

  it("reveals Worker chat on keyboard focus", async () => {
    const user = userEvent.setup();
    render(
      <AiWorkerActivity
        messages={[
          {
            content: "Compress 1.mp4 and report back.",
            id: "assignment",
            sender: "Router",
          },
        ]}
        status="running"
      />
    );

    const worker = screen.getByRole("button", {
      name: "Worker, working",
    });
    expect(screen.queryByRole("tooltip")).not.toBeInTheDocument();

    await user.tab();

    expect(worker).toHaveFocus();
    expect(await screen.findByRole("tooltip")).toHaveTextContent(
      "Compress 1.mp4 and report back."
    );
  });

  it("uses a non-interactive lowercase Worker completion label without chat", () => {
    const { container } = render(<AiWorkerActivity status="complete" />);

    const worker = screen.getByRole("status", { name: "Worker, done" });
    expect(container.querySelector('[data-slot="ai-worker-activity"]')).toHaveAttribute(
      "data-status",
      "complete"
    );
    expect(worker.querySelector(".comma-ai-worker-activity-state")).toHaveTextContent(
      "done"
    );
    expect(screen.queryByRole("button")).not.toBeInTheDocument();
    expect(screen.queryByRole("tooltip")).not.toBeInTheDocument();
  });

  it("caps sections after eight events with a blurred internal ScrollArea", () => {
    const { container } = render(
      <AiActivity
        activityKey="long-history"
        defaultExpanded
        events={longEvents}
        phase="messaging"
        status="complete"
        summary="Worked for 17 seconds"
      />
    );

    const scrollArea = container.querySelector('[data-slot="scroll-area"]');
    expect(scrollArea).toHaveAttribute("data-edge-effect", "blur");
    expect(scrollArea).toHaveAttribute("data-capped", "true");
    expect(scrollArea).toHaveAttribute("data-orientation", "vertical");
    expect(
      container.querySelector('[data-slot="scroll-area-scrollbar"]')
    ).not.toBeInTheDocument();
    expect(
      container.querySelectorAll('[data-slot^="scroll-area-edge-blur-"]')
    ).toHaveLength(2);
    expect(
      container.querySelector('[data-slot="scroll-area-viewport"]')
    ).toHaveAttribute("aria-label", "Activity history");
    expect(container.querySelectorAll(".comma-ai-activity-event")).toHaveLength(9);
  });

  it("returns nested focus to a completed section before collapse", () => {
    const { rerender } = render(
      <AiActivity
        activityKey="delegating"
        collapseOnComplete
        defaultExpanded
        details={
          <AiWorkerActivity
            messages={[
              {
                content: "Compress 1.mp4 and report back.",
                id: "assignment",
                sender: "Router",
              },
            ]}
            status="running"
          />
        }
        phase="messaging"
        status="running"
        summary="Handing the task to the Worker"
      />
    );

    expect(
      screen.getByRole("button", { name: "Handing the task to the Worker" })
    ).toHaveAttribute("aria-expanded", "true");
    act(() => screen.getByRole("button", { name: "Worker, working" }).focus());

    rerender(
      <AiActivity
        activityKey="delegated"
        collapseOnComplete
        defaultExpanded
        details={
          <AiWorkerActivity
            messages={[
              {
                content: "Compress 1.mp4 and report back.",
                id: "assignment",
                sender: "Router",
              },
            ]}
            status="complete"
          />
        }
        phase="messaging"
        status="complete"
        summary="Delegated in 1 second"
      />
    );

    const completedSection = screen.getByRole("button", {
      name: "Delegated in 1 second",
    });
    expect(completedSection).toHaveAttribute("aria-expanded", "false");
    expect(completedSection).toHaveFocus();

    fireEvent.click(completedSection);
    expect(completedSection).toHaveAttribute("aria-expanded", "true");
  });

  it("announces safe errors and hides uncommitted results", () => {
    render(
      <AiActivity
        activityKey="error"
        phase="execution"
        result={<p>Private diagnostic</p>}
        status="failed"
        summary="The tool could not complete"
      />
    );

    expect(screen.getByRole("alert")).toHaveTextContent("The tool could not complete");
    expect(screen.queryByText("Private diagnostic")).not.toBeInTheDocument();
  });
});
