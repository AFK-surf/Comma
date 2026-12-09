import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { CoreProvider } from "@comma/core-client";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render, screen } from "@comma/test-utils/render";
import { delegateScriptedCore } from "@comma/test-utils/scripted-core";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { CommaAuthContext } from "../../auth-context";
import { ChatProvider } from "../../chat/ChatProvider";
import { labelsCore } from "../../../test/labelsCore";
import {
  createProductInboxProjectionHarness,
  createTestCommaAuthValue,
} from "../../../test/productInboxProjectionHarness";
import { TasksRoute } from "../TasksRoute";
import { NewTaskDialogProvider } from "../station/NewTaskDialogContext";
import { validateTasksSearch } from "../tasksSearch";

afterEach(() => {
  cleanup();
  initializeCommaI18n(["en"]);
});

async function renderSplitTasksRoute(locale: "en" | "zh-CN" = "en") {
  const projection = createProductInboxProjectionHarness({
    initial: {
      activeWorkspaceId: "w1",
      items: [],
      source: "live-sync",
    },
  });
  delegateScriptedCore(projection.controller, labelsCore().client);
  const auth = createTestCommaAuthValue();
  const rootRoute = createRootRoute({
    component: () => (
      <CommaI18nProvider locale={locale}>
        <CommaAuthContext.Provider value={auth}>
          <CoreProvider client={projection.controller}>
            <ChatProvider productLease={auth.productLease}>
              <NewTaskDialogProvider>
                <div className="flex h-screen w-screen overflow-hidden">
                  <Outlet />
                </div>
              </NewTaskDialogProvider>
            </ChatProvider>
          </CoreProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    ),
  });
  const tasksRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks",
    component: TasksRoute,
    validateSearch: validateTasksSearch,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([tasksRoute]),
    history: createMemoryHistory({ initialEntries: ["/tasks?view=inbox"] }),
  });

  await router.load();
  return render(<RouterProvider router={router} />);
}

function finishTransitions(...elements: HTMLElement[]) {
  for (const element of elements) {
    for (const animation of element.getAnimations()) {
      if (animation instanceof CSSTransition) {
        animation.finish();
      }
    }
  }
}

describe("Tasks inbox empty detail layout", () => {
  it("vertically centers the inline New Task composer card in the detail pane", async () => {
    await page.viewport(1280, 800);
    await renderSplitTasksRoute("en");

    await expect
      .element(page.getByTestId("tasks-inbox-empty-new-task-composer"))
      .toBeVisible();
    const composer = screen.getByTestId("tasks-inbox-empty-new-task-composer");
    const pane = screen.getByTestId("tasks-inbox-empty-detail");
    const header = screen.getByTestId("tasks-inbox-empty-header");
    finishTransitions(header, composer);

    const paneRect = pane.getBoundingClientRect();
    const composerRect = composer.getBoundingClientRect();
    const headerRect = header.getBoundingClientRect();

    const spaceAboveComposer = composerRect.top - paneRect.top;
    const spaceBelowComposer = paneRect.bottom - composerRect.bottom;

    expect(Math.abs(spaceAboveComposer - spaceBelowComposer)).toBeLessThanOrEqual(1);
    expect(headerRect.bottom).toBeLessThan(composerRect.top);
    expect(headerRect.top).toBeGreaterThanOrEqual(paneRect.top);
  });

  it("keeps the header reachable without top clipping on short viewports", async () => {
    await page.viewport(1280, 320);
    await renderSplitTasksRoute("en");

    await expect
      .element(page.getByTestId("tasks-inbox-empty-new-task-composer"))
      .toBeVisible();
    const composer = screen.getByTestId("tasks-inbox-empty-new-task-composer");
    const pane = screen.getByTestId("tasks-inbox-empty-detail");
    const header = screen.getByTestId("tasks-inbox-empty-header");
    finishTransitions(header, composer);

    const paneRect = pane.getBoundingClientRect();
    const composerRect = composer.getBoundingClientRect();
    const headerRect = header.getBoundingClientRect();

    expect(headerRect.top).toBeGreaterThanOrEqual(paneRect.top);
    expect(headerRect.bottom).toBeLessThan(composerRect.top);
  });
});
