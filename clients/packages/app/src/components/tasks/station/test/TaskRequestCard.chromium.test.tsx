import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { CoreError } from "@comma/core-client";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { cleanup, render } from "@comma/test-utils/render";
import { Toaster } from "@comma/ui/components/toast";
import {
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { afterEach, describe, expect, it } from "vitest";
import { commands, page, userEvent } from "vitest/browser";
import { NewStationTaskDialog } from "../NewStationTaskDialog";

afterEach(() => {
  cleanup();
  localStorage.removeItem("comma.newTaskChoice");
  document.documentElement.classList.remove("dark");
  document.documentElement.removeAttribute("data-theme");
});

const REQUEST_TEXT = "Package ~/Desktop/Lite into a zip archive and share the path.";

function renderRequestCard({
  dark = false,
  acceptError,
}: {
  dark?: boolean;
  acceptError?: Error;
} = {}) {
  if (dark) {
    document.documentElement.classList.add("dark");
    document.documentElement.setAttribute("data-theme", "dark");
  }
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "stations") {
        return {
          workspace: "w1",
          loading: false,
          stations: [
            {
              id: "st_sam",
              name: "sam.mac",
              version: "1",
              present: true,
              enrolledAt: null,
              enrolledBy: null,
              link: { state: "online" },
            },
          ],
          ownComputers: [{ id: "st_sam", deviceId: "dev_sam", name: "sam.mac" }],
        };
      }
      if (topic.topic === "devices") {
        return {
          workspace: "w1",
          loading: false,
          devices: [
            {
              device_id: "dev_sam",
              station_id: "st_sam",
              name: "sam.mac",
              status: "connected",
              isStillfailStation: false,
              tasks_readiness: "ready",
            },
          ],
        };
      }
      if (topic.topic === "models") {
        return {
          workspace: "w1",
          loading: false,
          profiles: [],
          moreProfiles: false,
          models: [],
          cloudTaskModels: [{ id: null }],
          agents: {
            workspace_id: "w1",
            agents: { router: {} },
            task_model: { selection: { kind: "builtin" } },
            task_place: { place: { kind: "salix" } },
          },
        };
      }
      return undefined;
    },
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "stations.profiles") {
        return [
          {
            id: "work",
            name: "Claude",
            runtimes: ["claude"],
            model: "claude-fable-5-2",
            models: ["claude-fable-5-2"],
          },
        ];
      }
      if (name === "taskRequests.accept") {
        if (acceptError) throw acceptError;
        return { task: { group_id: "g1", id: "c9" } };
      }
      return null;
    },
  });

  const request = {
    id: "trq_1",
    title: REQUEST_TEXT,
    content: REQUEST_TEXT,
    sender: (
      <div className="inline-flex items-center gap-xs rounded-full bg-tertiary py-0.5 px-sm text-xs text-secondary">
        <span>From</span>
        <span className="font-medium text-primary">Lin</span>
      </div>
    ),
  };

  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(
        <div
          className="flex min-h-screen flex-col items-center justify-center p-3xl"
          style={{
            background: "var(--color-bg-main-panel-bg, var(--color-bg-primary))",
          }}
        >
          <div className="flex w-full max-w-[660px] flex-col gap-xl">
            <h1 className="m-0 truncate text-sm font-semibold text-primary">
              {request.title}
            </h1>
            <NewStationTaskDialog onClose={() => {}} request={request} workspace="w1" />
          </div>
          <Toaster />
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

async function capture(name: string) {
  const prefix = import.meta.env.VITE_CAPTURE_PREFIX;
  if (!prefix) return;
  const shot = await page.screenshot({ base64: true });
  await commands.writeFile(`test-results/${prefix}-${name}.png`, shot.base64, "base64");
}

function centerY(el: HTMLElement) {
  const r = el.getBoundingClientRect();
  return r.top + r.height / 2;
}

function assertErrorAlertAligned() {
  const alert = document.querySelector<HTMLElement>('[role="alert"]');
  expect(alert).not.toBeNull();
  const children = Array.from(alert!.children) as HTMLElement[];
  expect(children.length).toBe(3);
  const [iconWrap, textWrap, closeBtn] = children;
  expect(Math.abs(centerY(iconWrap!) - centerY(textWrap!))).toBeLessThanOrEqual(1.5);
  expect(Math.abs(centerY(iconWrap!) - centerY(closeBtn!))).toBeLessThanOrEqual(1.5);
}

describe("TaskRequestCard (browser)", () => {
  it("renders immutable read-only text without duplicate header title, maps station_id to device_id, and aligns the localized refusal alert in light mode", async () => {
    await page.viewport(760, 480);
    const refusal = new CoreError({
      code: "task_run_refused",
      message: "task_run_refused",
      status: 422,
      detail: {
        error: "task_run_refused",
        code: "task_run_refused",
        reason: "device_offline",
        message: "that station is not connected now; the Task was not made",
      },
    });
    const { sent } = renderRequestCard({ dark: false, acceptError: refusal });

    const card = page.getByTestId("task-request-card");
    await expect.element(card).toBeVisible();

    const textbox = page.getByRole("textbox", { name: "What should it do?" });
    await expect.element(textbox).toHaveAttribute("readonly");
    await expect.element(textbox).toHaveAttribute("aria-readonly", "true");
    await expect.element(textbox).toHaveValue(REQUEST_TEXT);

    expect(document.querySelector('[data-testid="task-request-card"] h2')).toBeNull();
    await expect.element(card).toHaveTextContent("sam.mac");

    await expect
      .element(page.getByRole("button", { name: "Create task" }))
      .toBeEnabled();
    await capture("light-normal");

    await userEvent.click(page.getByRole("button", { name: "Create task" }));
    const alert = page.getByRole("alert");
    await expect.element(alert).toBeVisible();
    await expect.element(alert).toHaveTextContent("That computer isn't connected now.");
    await expect
      .element(page.getByRole("button", { name: "Create task" }))
      .toBeEnabled();
    assertErrorAlertAligned();
    await capture("light-error");

    expect(sent.find(([name]) => name === "taskRequests.accept")?.[1]).toEqual({
      workspace: "w1",
      request: "trq_1",
      run: {
        kind: "station",
        station: "dev_sam",
        provider: "claude",
        model: "claude-fable-5-2",
      },
    });
  });

  it("renders immutable read-only text and aligned refusal alert in dark mode", async () => {
    await page.viewport(760, 480);
    const refusal = new CoreError({
      code: "task_run_refused",
      message: "task_run_refused",
      status: 422,
      detail: {
        error: "task_run_refused",
        code: "task_run_refused",
        reason: "device_offline",
        message: "that station is not connected now; the Task was not made",
      },
    });
    renderRequestCard({ dark: true, acceptError: refusal });

    await expect.element(page.getByTestId("task-request-card")).toBeVisible();
    await expect
      .element(page.getByRole("button", { name: "Create task" }))
      .toBeEnabled();
    await capture("dark-normal");

    await userEvent.click(page.getByRole("button", { name: "Create task" }));
    const alert = page.getByRole("alert");
    await expect.element(alert).toBeVisible();
    await expect.element(alert).toHaveTextContent("That computer isn't connected now.");
    await expect
      .element(page.getByRole("button", { name: "Create task" }))
      .toBeEnabled();
    assertErrorAlertAligned();
    await capture("dark-error");
  });
});
