import type { TaskConversationValue } from "@comma/core-client";
import { normalizeServerMessages } from "@comma/core/chat";
import type { SalixMessage } from "@comma/core/api-schemas";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, fireEvent, render, screen, within } from "@comma/test-utils/render";
import { controlIntersections } from "@comma/test-utils/intersection";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import userEvent from "@testing-library/user-event";
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from "vitest";
import type { TaskViewModel } from "../../tasks/useWorkspaceTasks";
import { HomeDesk } from "../HomeDesk";
import type { HomeReviewItem } from "../homeReviewModels";
import { HomeTaskReviewPreview } from "../HomeTaskReviewPreview";

let restoreClock: (() => void) | undefined;

beforeEach(() => {
  restoreClock = installUiClock(
    createVirtualUiClock({ start: Date.UTC(2026, 11, 2, 9, 0, 0) })
  );
  localStorage.clear();
  initializeCommaI18n(["en"]);
});

afterEach(() => {
  localStorage.clear();
  restoreClock?.();
  restoreClock = undefined;
});

function reviewTask(id: string, title: string): TaskViewModel {
  return {
    activityStatus: "ready_for_review",
    conversationId: `cnv_${id}`,
    groupId: "grp_1",
    id,
    messages: [],
    origin: undefined,
    statusBucket: "needs_review",
    title,
    updatedAt: 1_796_000_000_000,
    workspaceId: "ws-1",
  };
}

function reviewItem(task: TaskViewModel, summary?: string): HomeReviewItem {
  return {
    id: `task:${task.id}`,
    kind: "task",
    snoozeKey: task.id,
    title: task.title,
    reason: "Worker finished and is waiting for your review",
    sourceLabel: "Task",
    task,
    body: { kind: "task_action", summary },
    primaryAction: { kind: "approve_task", label: "Mark as done" },
    discussPrompt: task.title,
  };
}

function wire(id: string, role: "agent" | "user", text: string): SalixMessage {
  return {
    actor_type: role,
    content: [{ text, type: "text" }],
    kind: "message",
    message_id: id,
    ...(role === "agent" ? { agent_id: "agent-worker" } : { user_id: "user-1" }),
  };
}

/** The core's `taskConversation` as these tests answer it, by conversation. */
function previewCore() {
  const answers = new Map<string, TaskConversationValue>();
  const asked: Record<string, unknown>[] = [];
  const core = createScriptedCore({
    owns: (name) => name === "taskConversation",
    values: (topic) =>
      topic.topic === "taskConversation"
        ? (answers.get(String(topic.conversation)) ?? { status: "loading" })
        : undefined,
    onSubscribe: (topic) => {
      if (topic.topic === "taskConversation") asked.push(topic);
    },
  });
  return {
    ...core,
    asked,
    async answer(conversation: string, value: TaskConversationValue) {
      answers.set(conversation, value);
      await act(async () => {
        core.changed("taskConversation");
        await Promise.resolve();
      });
    },
    ready(conversation: string, messages: SalixMessage[]) {
      return this.answer(conversation, {
        status: "ready",
        messages: normalizeServerMessages(messages, [], "agent_task"),
      });
    },
  };
}

function renderDeck(
  core: ReturnType<typeof previewCore>,
  items: HomeReviewItem[],
  opts: {
    onOpenSource?: (item: HomeReviewItem) => void;
    open?: boolean;
    surfaceActive?: boolean;
  } = {}
) {
  const view = render(
    core.wrap(
      <CommaI18nProvider>
        <HomeDesk
          items={items}
          onExecute={() => {}}
          onOpenSource={opts.onOpenSource}
          renderRouterChat={() => <div />}
          renderTaskPreview={({ active, eager, openDetail, task }) => (
            <HomeTaskReviewPreview
              eager={eager}
              enabled={(opts.surfaceActive ?? true) && active}
              onOpenDetail={openDetail}
              task={task}
            />
          )}
          workspaceId="ws-1"
        />
      </CommaI18nProvider>
    )
  );
  if (opts.open ?? true) {
    fireEvent.click(screen.getByTestId("fp-greeting-subtitle"));
  }
  return view;
}

describe("Home decision cards for Tasks waiting for review", () => {
  it("reads the Worker's latest written reply into the card as Markdown", async () => {
    const core = previewCore();
    const task = reviewTask("pricing", "Update the yearly plan on the pricing page");
    renderDeck(core, [reviewItem(task)]);
    const card = screen.getByTestId("fp-card-task:pricing");

    // Until the core answers, two quiet skeleton lines hold the card's place.
    expect(within(card).getByRole("status")).toHaveAccessibleName(
      "Loading the task's result"
    );
    expect(core.asked).toMatchObject([
      { conversation: "cnv_pricing", group: "grp_1", limit: "20" },
    ]);

    await core.ready("cnv_pricing", [
      wire("m1", "user", "Update the yearly plan"),
      wire(
        "m2",
        "agent",
        "**Yearly plan updated.**\n\n- Pro yearly now shows a 20% saving\n- Added `annual` toggle copy"
      ),
      wire("m3", "agent", "   "),
    ]);
    const result = within(card).getByTestId("fp-task-result-pricing");
    expect(
      within(result).getByText("Yearly plan updated.").closest("strong")
    ).not.toBeNull();
    expect(within(result).getAllByRole("listitem")).toHaveLength(2);
    expect(result).not.toHaveTextContent("**");
    // The card body is the result: no empty "Open task detail" row.
    expect(card).not.toHaveTextContent("Open task detail");
  });

  it("shows proposed field changes from the reply as the struck-through diff table", async () => {
    const core = previewCore();
    const task = reviewTask("plans", "Rename the pricing plans");
    renderDeck(core, [reviewItem(task)]);
    await core.ready("cnv_plans", [
      wire(
        "m1",
        "agent",
        "Ready to apply:\n- Plan name: Pro -> Business\n- Yearly price: $96 → $86"
      ),
    ]);
    const result = screen.getByTestId("fp-task-result-plans");
    expect(within(result).getByText("Plan name")).toBeVisible();
    expect(within(result).getByText("Pro")).toBeVisible();
    expect(within(result).getByText("Business")).toBeVisible();
    expect(within(result).getByText("$86")).toBeVisible();
    expect(within(result).getByText("Ready to apply:")).toBeVisible();
  });

  it("offers a retry and the full conversation when the read fails, then shows the result", async () => {
    const user = userEvent.setup();
    const core = previewCore();
    const task = reviewTask("ci", "Fix the flaky CI job");
    renderDeck(core, [reviewItem(task)]);
    await core.answer("cnv_ci", { status: "failed" });
    const failed = screen.getByTestId("fp-task-result-failed-ci");
    expect(failed).toHaveTextContent("Couldn't load the task's result.");

    await user.click(within(failed).getByRole("button", { name: "Retry" }));
    expect(core.asked.at(-1)).toMatchObject({ conversation: "cnv_ci", read: "1" });
    await core.ready("cnv_ci", [wire("m1", "agent", "Pinned the runner image.")]);
    expect(screen.getByTestId("fp-task-result-ci")).toHaveTextContent(
      "Pinned the runner image."
    );
  });

  it("says so when the Task wrote nothing yet and opens it in place from there", async () => {
    const user = userEvent.setup();
    const core = previewCore();
    const task = reviewTask("empty", "Collect the launch notes");
    const onOpenSource = vi.fn();
    renderDeck(core, [reviewItem(task)], { onOpenSource });
    // The person's own request is no result.
    await core.ready("cnv_empty", [wire("m1", "user", "Collect the launch notes")]);
    const empty = screen.getByTestId("fp-task-result-empty-empty");
    expect(empty).toHaveTextContent("The task has no written result yet.");
    await user.click(
      within(empty).getByRole("button", { name: "View full conversation" })
    );
    expect(onOpenSource).toHaveBeenCalledWith(expect.objectContaining({ task }));
  });

  it("skips the Router's hand-off and a child Task's report for the Worker's own reply", async () => {
    const core = previewCore();
    const task = reviewTask("poster", "Refine the launch poster");
    renderDeck(core, [reviewItem(task)]);
    await core.ready("cnv_poster", [
      wire("m1", "user", "Make the poster's colours calmer"),
      wire(
        "m2",
        "agent",
        "v2 is ready: calmer palette, the title set in the brand font."
      ),
      // The Router hands the person's follow-up to the Worker.
      {
        ...wire(
          "m3",
          "agent",
          "@worker Please pick up the follow-up in my previous message and report back."
        ),
        agent_id: "agent-router",
        role_label: "delegator",
      },
      // The platform reports a child Task to this Task's Worker.
      {
        actor_type: "system",
        content: [
          {
            text: 'The child Task you created ("Render the stills", conversation_id cnv_child_1) is now ready_for_review.\n\nIts Worker\'s last result:\nStills rendered.',
            type: "text",
          },
        ],
        kind: "message",
        message_id: "m4",
        metadata: { message_type: "child_task_report" },
      } as SalixMessage,
    ]);
    const result = screen.getByTestId("fp-task-result-poster");
    expect(result).toHaveTextContent(
      "v2 is ready: calmer palette, the title set in the brand font."
    );
    expect(result).not.toHaveTextContent("@worker");
    expect(result).not.toHaveTextContent("cnv_child_1");
  });

  it("says the Task wrote nothing yet when only the agents' hand-offs are there", async () => {
    const core = previewCore();
    const task = reviewTask("handoff", "Refine the launch poster");
    renderDeck(core, [reviewItem(task)]);
    await core.ready("cnv_handoff", [
      wire("m1", "user", "Make the poster's colours calmer"),
      {
        ...wire("m2", "agent", "@worker Please pick up the request above."),
        agent_id: "agent-router",
        role_label: "delegator",
      },
    ]);
    const empty = screen.getByTestId("fp-task-result-empty-handoff");
    expect(empty).toHaveTextContent("The task has no written result yet.");
    expect(screen.getByTestId("fp-card-task:handoff")).not.toHaveTextContent("@worker");
  });

  it("folds a long result with Show more / Show less", async () => {
    const user = userEvent.setup();
    const core = previewCore();
    const task = reviewTask("long", "Draft the launch FAQ");
    renderDeck(core, [reviewItem(task)]);
    await core.ready("cnv_long", [
      wire(
        "m1",
        "agent",
        Array.from({ length: 10 }, (_, i) => `- Answer ${i + 1} is written`).join("\n")
      ),
    ]);
    const result = screen.getByTestId("fp-task-result-long");
    const more = within(result).getByRole("button", { name: "Show more" });
    expect(more).toHaveAttribute("aria-expanded", "false");
    expect(result.querySelector("[data-clamped]")).not.toBeNull();
    await user.click(more);
    expect(within(result).getByRole("button", { name: "Show less" })).toHaveAttribute(
      "aria-expanded",
      "true"
    );
    expect(result.querySelector("[data-clamped]")).toBeNull();
  });

  it("renders a summary the item already carries without reading the Task", () => {
    const core = previewCore();
    const task = reviewTask("given", "Summarise the board meeting");
    renderDeck(core, [reviewItem(task, "**Three decisions** were recorded.")]);
    expect(
      within(screen.getByTestId("fp-task-result-given"))
        .getByText("Three decisions")
        .closest("strong")
    ).not.toBeNull();
    expect(core.asked).toEqual([]);
  });

  it("opens a Task beside Home from a card's Details, and the decisions stay", async () => {
    const user = userEvent.setup();
    const core = previewCore();
    const task = reviewTask("pricing", "Update the yearly plan on the pricing page");
    const onOpenSource = vi.fn();
    renderDeck(core, [reviewItem(task)], { onOpenSource });
    const card = screen.getByTestId("fp-card-task:pricing");
    await user.click(within(card).getByRole("button", { name: "View task" }));
    expect(onOpenSource).toHaveBeenCalledWith(expect.objectContaining({ task }));
    expect(screen.getByTestId("fp-deck-sheet")).toBeVisible();
  });

  it("reads nothing while the decisions are closed or Home is not shown, then only the cards near", async () => {
    const user = userEvent.setup();
    const scroll = controlIntersections();
    onTestFinished(scroll.restore);
    const core = previewCore();
    const tasks = Array.from({ length: 9 }, (_, i) =>
      reviewTask(`t${i + 1}`, `Review task ${i + 1}`)
    );
    const view = renderDeck(
      core,
      tasks.map((task) => reviewItem(task)),
      { open: false }
    );
    expect(core.asked).toEqual([]);

    await user.click(screen.getByTestId("fp-greeting-subtitle"));
    // The first few read at once, the rest as the reader comes near them.
    const asked = () => core.asked.map((topic) => topic.conversation);
    await act(async () => {});
    expect(asked()).toEqual(["cnv_t1", "cnv_t2", "cnv_t3", "cnv_t4"]);
    const end = screen.getByTestId("fp-deck-end");
    await act(async () => {
      scroll.reveal(end);
      // The cards that come in push the end away again.
      scroll.hide(end);
    });
    expect(asked()).toHaveLength(8);
    view.unmount();

    const hidden = previewCore();
    renderDeck(hidden, [reviewItem(tasks[0]!)], { surfaceActive: false });
    expect(hidden.asked).toEqual([]);
  });
});
