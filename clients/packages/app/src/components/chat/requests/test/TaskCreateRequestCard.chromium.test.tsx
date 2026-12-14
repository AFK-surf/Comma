import "@comma/ui/styles.css";
import type { AgentTaskCreateRequest } from "@comma/core-client";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { cleanup, render } from "@comma/test-utils/render";
import {
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { installUiClock, realUiClock } from "@comma/ui/clock";
import { useState } from "react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { commands, page, userEvent } from "vitest/browser";
import {
  CommaWebClientSettingsProvider,
  commaClientSettingsStorageKey,
} from "../../../commaClientSettings";
import { AgentRequestCard } from "../AgentRequestCard";

const NOW = 1_700_000_000_000;

// The card counts down to its request's end: the time stands still at NOW.
let restoreClock: (() => void) | undefined;
beforeEach(() => {
  restoreClock = installUiClock({ ...realUiClock, now: () => NOW });
});

afterEach(() => {
  restoreClock?.();
  cleanup();
  localStorage.removeItem("comma.newTaskChoice");
  localStorage.removeItem(commaClientSettingsStorageKey);
  document.documentElement.classList.remove("dark");
  document.documentElement.removeAttribute("data-theme");
});

function makeCore(onCompleted: () => void) {
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "stations") {
        return {
          workspace: "w1",
          loading: false,
          stations: [
            {
              id: "st_mac",
              name: "lin.mac",
              version: "1",
              present: true,
              enrolledAt: null,
              enrolledBy: null,
              link: { state: "online" },
            },
            {
              id: "st_studio",
              name: "studio.mac",
              version: "1",
              present: false,
              enrolledAt: null,
              enrolledBy: null,
              link: { state: "offline" },
            },
          ],
          ownComputers: [],
        };
      }
      if (topic.topic === "taskRequests") {
        return {
          workspace: "w1",
          loading: false,
          targets: [
            {
              grant_id: "trg_alex",
              workspace: {
                id: "w_alex",
                name: "Alex",
                owner: { id: "u_alex", name: "Alex", email: "alex@example.com" },
              },
              remaining: 5,
            },
          ],
          people: [
            {
              id: "u_alex",
              name: "Alex",
              email: "alex@example.com",
              avatar: null,
            },
          ],
        };
      }
      return undefined;
    },
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "agentRequests.completeTaskCreate") onCompleted();
      if (name === "stations.profiles") {
        return [
          {
            id: "work",
            name: "Claude",
            runtimes: ["claude"],
            model: "claude-fable-5-2",
            models: ["claude-fable-5-2", "claude-opus-5-5"],
          },
        ];
      }
      if (name === "stations.newTask") {
        return {
          session: "s_claude_1",
          thread: 1,
          groupId: "g1",
          conversationId: "station:st_mac:1",
        };
      }
      return null;
    },
  });
  return { core, sent };
}

function renderCard(request: AgentTaskCreateRequest, dark = false) {
  if (dark) {
    document.documentElement.classList.add("dark");
    document.documentElement.setAttribute("data-theme", "Dark mode");
  }
  // The request settles as the server would once the card reports the Task made: the card closes into its receipt.
  let settle: (() => void) | undefined;
  const { core, sent } = makeCore(() => settle?.());
  function Card() {
    const [shown, setShown] = useState(request);
    settle = () =>
      setShown((r) => ({
        ...r,
        status: "completed",
        outcome: "created",
        taskCreate: { ...r.taskCreate, result: { kind: "task" } },
      }));
    return (
      <AgentRequestCard
        conversationId="cnv-1"
        groupId="grp-1"
        request={shown}
        workspaceId="w1"
      />
    );
  }
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(
        <div
          className="flex min-h-screen flex-col items-center justify-center p-3xl"
          style={{ background: "var(--color-bg-primary)" }}
        >
          <div className="flex w-full max-w-[600px] flex-col gap-lg">
            <div className="self-end rounded-2xl bg-secondary px-lg py-md text-sm text-primary">
              <span className="mr-sm inline-flex items-center gap-xs font-medium text-brand-secondary">
                New task
              </span>
              {request.taskCreate.prompt}
            </div>
            <div className="flex flex-col items-start">
              <CommaWebClientSettingsProvider>
                <Card />
              </CommaWebClientSettingsProvider>
            </div>
          </div>
        </div>
      ),
  });
  const taskRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks/$workspaceId/$groupId/$conversationId",
    component: () => null,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([taskRoute]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(<RouterProvider router={router} />);
  return { core, sent };
}

const pendingRequest: AgentTaskCreateRequest = {
  id: "cap-task-1",
  type: "task_create",
  status: "pending",
  outcome: null,
  expiresAt: NOW + 600_000,
  createdAt: NOW - 1_000,
  sourceMessageId: "msg-1",
  taskCreate: {
    prompt: "Fix the OAuth redirect loop on mobile Safari and add a regression test.",
    title: null,
    result: null,
  },
};

async function capture(name: string) {
  if (import.meta.env.VITE_CAPTURE_SHOTS !== "1") return;
  const shot = await page.screenshot({ base64: true });
  await commands.writeFile(`test-results/${name}.png`, shot.base64, "base64");
}

function cardElement() {
  return document.querySelector<HTMLElement>('[data-testid="agent-request-card"]')!;
}

describe("TaskCreateRequestCard (browser)", () => {
  it("titles the card with what it makes and lists where it runs and its model, then creates the Task", async () => {
    await page.viewport(760, 480);
    const { sent } = renderCard(pendingRequest, false);

    const card = page.getByRole("region", { name: pendingRequest.taskCreate.prompt! });
    await expect.element(card).toBeVisible();
    await expect
      .element(page.getByRole("button", { name: "What to make" }))
      .toHaveTextContent("New task");
    await expect
      .element(page.getByRole("button", { name: "Machine" }))
      .toHaveTextContent("lin.mac");
    await expect
      .element(page.getByRole("button", { name: "Model" }))
      .toHaveTextContent("claude-fable-5-2");
    await expect.element(page.getByRole("button", { name: "Cancel" })).toBeVisible();
    // A card the person asked for has no countdown, unlike a permission's.
    await expect.element(page.getByRole("timer")).not.toBeInTheDocument();

    // A compact card: narrower than a question's, its values starting on one line beside their labels.
    expect(cardElement().getBoundingClientRect().width).toBe(384);
    const kind = page
      .getByRole("button", { name: "What to make" })
      .element()
      .getBoundingClientRect();
    const machine = page
      .getByRole("button", { name: "Machine" })
      .element()
      .getBoundingClientRect();
    const model = page
      .getByRole("button", { name: "Model" })
      .element()
      .getBoundingClientRect();
    const machineLabel = page
      .getByText("Machine", { exact: true })
      .element()
      .getBoundingClientRect();
    expect(machine.top).toBeGreaterThan(kind.bottom);
    expect(model.top).toBeGreaterThan(machine.bottom);
    expect(model.left).toBe(machine.left);
    expect(machine.left).toBeGreaterThan(machineLabel.right);
    expect(
      Math.abs(
        machineLabel.top + machineLabel.height / 2 - (machine.top + machine.height / 2)
      )
    ).toBeLessThan(1);
    expect(cardElement().scrollWidth).toBeLessThanOrEqual(cardElement().clientWidth);

    await capture("task-create-light");

    await userEvent.click(page.getByRole("button", { name: "Create task" }));
    expect(sent.some(([name]) => name === "stations.newTask")).toBe(true);
    expect(sent.some(([name]) => name === "agentRequests.completeTaskCreate")).toBe(
      true
    );
  });

  it("switches to a request from its title, which goes to a recipient and has no model", async () => {
    await page.viewport(760, 480);
    renderCard(pendingRequest, false);

    await userEvent.click(page.getByRole("button", { name: "What to make" }));
    await userEvent.click(page.getByRole("menuitemradio", { name: "New request" }));

    await expect
      .element(page.getByRole("button", { name: "What to make" }))
      .toHaveTextContent("New request");
    await expect
      .element(page.getByRole("button", { name: "Send to" }))
      .toHaveTextContent("Alex");
    await expect
      .element(page.getByRole("button", { name: "Model" }))
      .not.toBeInTheDocument();
    await expect
      .element(page.getByRole("button", { name: "Send request" }))
      .toBeVisible();
  });

  it("cancels the request", async () => {
    await page.viewport(760, 480);
    const { sent } = renderCard(pendingRequest, false);

    await userEvent.click(page.getByRole("button", { name: "Cancel" }));
    expect(sent).toContainEqual([
      "agentRequests.decline",
      { group: "grp-1", conversation: "cnv-1", request: "cap-task-1" },
    ]);
  });

  it("remembers its choices when its box is ticked as the Task is made", async () => {
    await page.viewport(760, 480);
    const { sent } = renderCard({ ...pendingRequest, id: "cap-task-remember" });

    await expect
      .element(page.getByRole("button", { name: "Model" }))
      .toHaveTextContent("claude-fable-5-2");
    const remember = page.getByRole("checkbox", { name: "Remember choice" });
    await expect.element(remember).not.toBeChecked();
    await userEvent.click(page.getByText("Remember choice"));
    await expect.element(remember).toBeChecked();
    await userEvent.click(page.getByRole("button", { name: "Create task" }));

    await expect.element(page.getByText("Task created")).toBeVisible();
    expect(sent.some(([name]) => name === "stations.newTask")).toBe(true);
    expect(JSON.parse(localStorage.getItem("comma.newTaskChoice")!)).toMatchObject({
      w1: {
        slashKind: "task",
        machine: "st_mac",
        stationRuns: { st_mac: "work\tclaude-fable-5-2" },
      },
    });
    expect(
      JSON.parse(localStorage.getItem(commaClientSettingsStorageKey)!)
    ).toMatchObject({ slashNewTaskRemember: true });
  });

  it("makes the Task by itself, once, with choices remembered", async () => {
    localStorage.setItem(
      commaClientSettingsStorageKey,
      JSON.stringify({ ...defaultCommaClientSettings, slashNewTaskRemember: true })
    );
    localStorage.setItem(
      "comma.newTaskChoice",
      JSON.stringify({
        w1: {
          slashKind: "task",
          machine: "st_mac",
          stationRuns: { st_mac: "work\tclaude-fable-5-2" },
        },
      })
    );
    await page.viewport(760, 480);
    const { sent } = renderCard({ ...pendingRequest, id: "cap-task-auto" });

    await expect.element(page.getByText("Task created")).toBeVisible();
    expect(sent.filter(([name]) => name === "stations.newTask")).toHaveLength(1);
    expect(sent).toContainEqual([
      "stations.newTask",
      expect.objectContaining({ station: "st_mac", profile: "work" }),
    ]);
  });

  it("asks on its card when the remembered machine is offline", async () => {
    localStorage.setItem(
      commaClientSettingsStorageKey,
      JSON.stringify({ ...defaultCommaClientSettings, slashNewTaskRemember: true })
    );
    localStorage.setItem(
      "comma.newTaskChoice",
      JSON.stringify({ w1: { slashKind: "task", machine: "st_studio" } })
    );
    await page.viewport(760, 480);
    const { sent } = renderCard({ ...pendingRequest, id: "cap-task-offline" });

    // Another machine stands in, and the card waits for the person.
    await expect
      .element(page.getByRole("button", { name: "Machine" }))
      .toHaveTextContent("lin.mac");
    await expect
      .element(page.getByRole("button", { name: "Model" }))
      .toHaveTextContent("claude-fable-5-2");
    await expect
      .element(page.getByRole("checkbox", { name: "Remember choice" }))
      .toBeChecked();
    expect(sent.some(([name]) => name === "stations.newTask")).toBe(false);

    await userEvent.click(page.getByRole("button", { name: "Create task" }));
    await expect.element(page.getByText("Task created")).toBeVisible();
  });

  it("renders in dark mode", async () => {
    await page.viewport(760, 480);
    renderCard(pendingRequest, true);

    await expect
      .element(page.getByRole("button", { name: "Model" }))
      .toHaveTextContent("claude-fable-5-2");
    await capture("task-create-dark");
  });
});
