import { defaultCommaClientSettings } from "@comma/native-bridge";
import { expect, test, type Page } from "@playwright/test";
import { writeFile } from "node:fs/promises";
import {
  createE2eSessionProjection,
  startSessionProjectionStub,
} from "../../../e2e/helpers/session-fixture";
import { startE2eTestServer } from "./test-server";

const telegramSdk = "https://telegram.org/js/telegram-web-app.js?63";
const target = "group_id=grp_panel&conversation_id=cnv_panel";
const previewPath = "/v1/comma/groups/grp_panel/conversations/cnv_panel/preview";

test.beforeEach(async ({ page }) => {
  await page.route(telegramSdk, (route) =>
    route.fulfill({ status: 200, contentType: "application/javascript", body: "" })
  );
});

test("the chat-hosted Task panel reads and refreshes one Task without starting chat", async ({
  page,
}) => {
  const requests: string[] = [];
  let status = "active";
  let forbidden = false;
  const stub = await startSessionProjectionStub({
    email: "task-panel@comma.local",
    profile: { name: "Task panel reader" },
    handleRequest(request, response, path) {
      requests.push(`${request.method} ${request.url}`);
      const body =
        path === previewPath
          ? {
              id: "cnv_panel",
              group_id: "grp_panel",
              kind: "agent_task",
              title: "Prepare Friday's product launch",
              status,
              activity_status: "idle",
              freshness: { state: "fresh" },
              updated_at: 1790100000,
              origin: "telegram",
              labels: ["lbl_launch"],
              bound_worker: {
                participant_id: "ptp_worker",
                actor_id: "actor_worker",
                name: "Mira",
              },
              run: {
                place: { kind: "station", device_id: "dev_studio", name: "Mac Studio" },
                model: { kind: "catalog", name: "Claude Sonnet" },
              },
            }
          : path === "/v1/comma/groups/grp_panel/task-labels"
            ? {
                labels: [{ id: "lbl_launch", name: "Launch", color: "blue" }],
                colors: [],
                proposals: [],
              }
            : undefined;
      if (!body) return false;
      response.writeHead(forbidden ? 404 : 200, { "content-type": "application/json" });
      response.end(JSON.stringify(forbidden ? { error: "not_found" } : body));
      return true;
    },
  });

  try {
    await page.addInitScript((baseUrl) => {
      localStorage.setItem("comma.apiBaseUrl", baseUrl);
      // Embedded browsers need no SharedWorker to read this auxiliary page.
      Object.defineProperty(window, "SharedWorker", { value: undefined });
    }, stub.baseUrl);
    await page.setViewportSize({ width: 390, height: 740 });
    await page.goto(`/task-panel.html?${target}`);
    await expect(
      page.getByRole("heading", { name: "Prepare Friday's product launch" })
    ).toBeVisible();
    const details = page.getByRole("complementary", { name: "Task details" });
    // The panel names where the Task runs and its model, never its Agent.
    await expect(details.getByTestId("task-panel-run-place")).toHaveText("Mac Studio");
    await expect(details.getByTestId("task-panel-run-model")).toHaveText(
      "Claude Sonnet"
    );
    await expect(details.getByText("Mira", { exact: true })).toHaveCount(0);
    await expect(details.getByText("Launch", { exact: true })).toBeVisible();
    await expect(details.getByText("Telegram", { exact: true })).toBeVisible();
    await expect(page.getByRole("textbox")).toHaveCount(0);
    await expect(page.getByRole("button", { name: "Done", exact: true })).toHaveCount(
      0
    );
    await expect(page.getByRole("button", { name: "Add label" })).toHaveCount(0);
    await expect(page.getByRole("button", { name: "Back to Telegram" })).toHaveCount(0);
    expect(
      await page.evaluate(() => document.documentElement.scrollWidth)
    ).toBeLessThanOrEqual(390);
    await page.screenshot({
      path: test.info().outputPath("comma-task-panel-mobile.png"),
    });

    status = "ready_for_review";
    await page.getByRole("button", { name: "Refresh", exact: true }).click();
    await expect(details.getByTestId("task-conversation-status")).toContainText(
      "Needs Review"
    );
    await expect(page.getByRole("button", { name: "Done", exact: true })).toHaveCount(
      0
    );
    await page.setViewportSize({ width: 920, height: 740 });
    await page.screenshot({
      path: test.info().outputPath("comma-task-panel-wide.png"),
    });

    forbidden = true;
    await page.getByRole("button", { name: "Refresh", exact: true }).click();
    await expect(page.getByRole("alert")).toContainText("Task unavailable");
    await expect(details).toHaveCount(0);
    await expect(page.getByText("Mac Studio", { exact: true })).toHaveCount(0);
    // Opening and refreshing this page must not provision Home or touch a
    // transcript: it reads only the Task and its labels. The Telegram session
    // is refused anything else, and that refusal ends the session.
    expect(
      requests.filter(
        (request) =>
          request !== `GET ${previewPath}?include_worker=true` &&
          request !== "GET /v1/comma/groups/grp_panel/task-labels"
      )
    ).toEqual([]);
  } finally {
    await stub.close();
  }
});

test("unsigned Telegram launch data cannot skip Comma sign-in", async ({ page }) => {
  const stub = await startSessionProjectionStub({ email: "signed-out@comma.local" });
  const productReads: string[] = [];
  try {
    await page.addInitScript((baseUrl) => {
      localStorage.setItem("comma.apiBaseUrl", baseUrl);
      Object.defineProperty(window, "Telegram", {
        value: { WebApp: { initDataUnsafe: { user: { id: 42001 } } } },
      });
    }, stub.baseUrl);
    await page.route(`${stub.baseUrl}/v1/comma/auth/session`, (route) =>
      route.fulfill({
        status: 401,
        contentType: "application/json",
        body: '{"error":"unauthorized"}',
        headers: {
          "access-control-allow-origin": new URL(page.url()).origin,
          "access-control-allow-credentials": "true",
        },
      })
    );
    page.on("request", (request) => {
      if (request.url().includes("/v1/comma/groups/")) productReads.push(request.url());
    });
    await page.goto(`/task-panel.html?${target}&source=telegram`);
    await expect(page.getByRole("textbox", { name: /email/i })).toBeVisible();
    expect(productReads).toEqual([]);
  } finally {
    await stub.close();
  }
});

test("Telegram Mini App reopens after its short session expires", async ({ page }) => {
  const requests: string[] = [];
  let sessionId = "panel-first";
  const projection = () =>
    createE2eSessionProjection({ email: "telegram-panel@comma.local", sessionId });
  const stub = await startSessionProjectionStub({
    email: "telegram-panel@comma.local",
    handleRequest(request, response, path) {
      requests.push(`${request.method} ${path}`);
      if (request.method === "POST" && path === "/v1/comma/auth/telegram-miniapp") {
        response.writeHead(201, { "content-type": "application/json" });
        response.end(JSON.stringify(projection()));
        return true;
      }
      if (request.method === "GET" && path === previewPath) {
        response.writeHead(200, { "content-type": "application/json" });
        response.end(
          JSON.stringify({
            id: "cnv_panel",
            group_id: "grp_panel",
            kind: "agent_task",
            title: "Verified Telegram Task",
            status: "active",
            activity_status: "idle",
            freshness: { state: "fresh" },
            updated_at: 1790100000,
            origin: "telegram",
            labels: [],
          })
        );
        return true;
      }
      if (
        request.method === "GET" &&
        path === "/v1/comma/groups/grp_panel/task-labels"
      ) {
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify({ labels: [], colors: [], proposals: [] }));
        return true;
      }
      return false;
    },
  });

  const { promise: stylesHeld, resolve: releaseStyles } = Promise.withResolvers<void>();
  await page.route("**/*.css", async (route) => {
    await stylesHeld;
    await route.continue();
  });
  try {
    await page.addInitScript((baseUrl) => {
      localStorage.setItem("comma.apiBaseUrl", baseUrl);
      Object.defineProperty(window, "SharedWorker", { value: undefined });
      Object.defineProperty(window, "Telegram", {
        value: { WebApp: { initData: "signed-launch", ready: () => {} } },
      });
    }, stub.baseUrl);
    await page.route(stub.baseUrl + "/v1/comma/auth/session", (route) => {
      const expected = route.request().headers()["x-comma-expected-auth-session-id"];
      const matches = expected === "unknown" || expected === sessionId;
      return route.fulfill({
        status: matches ? 200 : 409,
        json: matches ? projection() : { error: "session_changed" },
      });
    });
    const telegramAuth = page.waitForResponse(
      (res) =>
        res.request().method() === "POST" &&
        new URL(res.url()).pathname === "/v1/comma/auth/telegram-miniapp"
    );
    await page.goto(`/task-panel.html?${target}&source=telegram`, {
      waitUntil: "commit",
    });
    await telegramAuth;
    expect(requests).toContain("POST /v1/comma/auth/telegram-miniapp");
    expect(requests).not.toContain(`GET ${previewPath}`);
    releaseStyles();
    await expect(
      page.getByRole("heading", { name: "Verified Telegram Task" })
    ).toBeVisible();
    sessionId = "panel-renewed";
    await page.reload();
    await expect(
      page.getByRole("heading", { name: "Verified Telegram Task" })
    ).toBeVisible();
    expect(requests[0]).toBe("POST /v1/comma/auth/telegram-miniapp");
    expect(requests).toContain(`GET ${previewPath}`);
  } finally {
    releaseStyles();
    await stub.close();
  }
});

test("an ended Telegram panel session asks to reopen before offering Comma sign-in", async ({
  page,
}) => {
  let ended = false;
  const reads: string[] = [];
  const task = {
    id: "cnv_panel",
    group_id: "grp_panel",
    kind: "agent_task",
    title: "Long-open Telegram Task",
    status: "ready_for_review",
    activity_status: "idle",
    freshness: { state: "fresh" },
    updated_at: 1790100000,
    origin: "telegram",
    labels: [],
  };
  const stub = await startSessionProjectionStub({
    email: "telegram-ended@comma.local",
    handleRequest(request, response, path) {
      reads.push(`${request.method} ${path}`);
      if (request.method === "POST" && path === "/v1/comma/auth/telegram-miniapp") {
        response.writeHead(201, { "content-type": "application/json" });
        response.end(
          JSON.stringify(
            createE2eSessionProjection({ email: "telegram-ended@comma.local" })
          )
        );
        return true;
      }
      if (ended && path.startsWith("/v1/comma/")) {
        response.writeHead(401, { "content-type": "application/json" });
        response.end('{"error":"unauthorized"}');
        return true;
      }
      const body =
        path === previewPath
          ? task
          : path === "/v1/comma/groups/grp_panel/conversations/cnv_panel"
            ? { ...task, messages: [] }
            : path === "/v1/comma/groups/grp_panel/task-labels"
              ? { labels: [], colors: [], proposals: [] }
              : undefined;
      if (!body) return false;
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify(body));
      return true;
    },
  });
  try {
    await page.addInitScript((baseUrl) => {
      localStorage.setItem("comma.apiBaseUrl", baseUrl);
      Object.defineProperty(window, "SharedWorker", { value: undefined });
      const calls: string[] = [];
      Object.assign(window, { telegramCalls: calls });
      Object.defineProperty(window, "Telegram", {
        value: {
          WebApp: {
            initData: "signed-launch",
            ready: () => {},
            isVersionAtLeast: () => true,
            onEvent: () => {},
            close: () => calls.push("close"),
          },
        },
      });
    }, stub.baseUrl);
    const initialReads = Promise.all([
      page.waitForResponse(
        (res) =>
          res.request().method() === "GET" &&
          new URL(res.url()).pathname === previewPath
      ),
      page.waitForResponse(
        (res) =>
          res.request().method() === "GET" &&
          new URL(res.url()).pathname === "/v1/comma/groups/grp_panel/task-labels"
      ),
      page.waitForResponse(
        (res) =>
          res.request().method() === "GET" &&
          new URL(res.url()).pathname ===
            "/v1/comma/groups/grp_panel/conversations/cnv_panel"
      ),
    ]);
    await page.goto(
      `/task-panel.html?${target}&workspace_id=wsp_panel&source=telegram`
    );
    await expect(
      page.getByRole("heading", { name: "Long-open Telegram Task" })
    ).toBeVisible();
    // The opened panel finishes its own reads first: one meeting the ended
    // session would replace the panel before Refresh is pressed.
    await expect(page.getByText("No reply from the Worker yet.")).toBeVisible();
    await expect(
      page.getByRole("complementary", { name: "Task details" }).getByText("No label")
    ).toBeVisible();
    await initialReads;
    expect(reads).toEqual(
      expect.arrayContaining([
        `GET ${previewPath}`,
        "GET /v1/comma/groups/grp_panel/task-labels",
        "GET /v1/comma/groups/grp_panel/conversations/cnv_panel",
      ])
    );

    // The session ends while the panel stays open; the next read finds it gone.
    ended = true;
    await page.route(`${stub.baseUrl}/v1/comma/auth/session`, (route) =>
      route.fulfill({ status: 401, json: { error: "unauthorized" } })
    );
    await page.getByRole("button", { name: "Refresh", exact: true }).click();
    // Only a new launch carries fresh Telegram data, so the panel asks for one.
    await expect(
      page.getByRole("heading", { name: "Reopen the Task panel" })
    ).toBeVisible();
    await expect(page.getByRole("textbox", { name: /email/i })).toHaveCount(0);
    await page.setViewportSize({ width: 390, height: 740 });
    await page.screenshot({
      path: test.info().outputPath("comma-task-panel-reopen.png"),
    });
    await page.getByRole("button", { name: "Close panel" }).click();
    expect(
      await page.evaluate(
        () => (window as unknown as { telegramCalls: string[] }).telegramCalls
      )
    ).toContain("close");

    // A Comma account remains available for readers who prefer it.
    await page.getByRole("button", { name: "Sign in with Comma" }).click();
    await expect(page.getByRole("textbox", { name: /email/i })).toBeVisible();
  } finally {
    await stub.close();
  }
});

test("a focused tab keeps its Task while Telegram renews the session in another tab", async ({
  page,
  context,
}) => {
  let sessionId = "panel-original";
  let exchanges = 0;
  const projection = () =>
    createE2eSessionProjection({ email: "peer-panel@comma.local", sessionId });
  const { promise: exchangeHeld, resolve: releaseExchange } =
    Promise.withResolvers<void>();
  const { promise: exchangeStarted, resolve: markExchangeStarted } =
    Promise.withResolvers<void>();
  const stub = await startSessionProjectionStub({
    email: "peer-panel@comma.local",
    sessionId,
    handleRequest(request, response, path) {
      if (path === previewPath) {
        response.writeHead(200, { "content-type": "application/json" });
        response.end(
          JSON.stringify({
            id: "cnv_panel",
            group_id: "grp_panel",
            kind: "agent_task",
            title: "Shared Telegram Task",
            status: "active",
            activity_status: "idle",
            freshness: { state: "fresh" },
            updated_at: 1790100000,
            origin: "telegram",
            labels: [],
          })
        );
        return true;
      }
      if (path === "/v1/comma/groups/grp_panel/task-labels") {
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify({ labels: [], colors: [], proposals: [] }));
        return true;
      }
      return false;
    },
  });
  const heading = page.getByRole("heading", { name: "Shared Telegram Task" });
  try {
    await context.addInitScript((baseUrl) => {
      localStorage.setItem("comma.apiBaseUrl", baseUrl);
      Object.defineProperty(window, "Telegram", {
        value: { WebApp: { initData: "signed-launch", ready: () => {} } },
      });
    }, stub.baseUrl);
    await context.route(telegramSdk, (route) =>
      route.fulfill({ status: 200, contentType: "application/javascript", body: "" })
    );
    await context.route(
      `${stub.baseUrl}/v1/comma/auth/telegram-miniapp`,
      async (route) => {
        exchanges += 1;
        markExchangeStarted();
        await exchangeHeld;
        sessionId = "panel-renewed";
        await route.fulfill({ status: 201, json: projection() });
      }
    );
    await context.route(`${stub.baseUrl}/v1/comma/auth/session`, async (route) => {
      const expected = route.request().headers()["x-comma-expected-auth-session-id"];
      const matches = expected === "unknown" || expected === sessionId;
      await route.fulfill({
        status: matches ? 200 : 409,
        json: matches ? projection() : { error: "session_changed" },
      });
    });
    await page.goto(`/task-panel.html?${target}`);
    await expect(heading).toBeVisible();
    // Both tabs are UIs of one client core: the second tab's launch renews the session they share.
    const renewedPage = await context.newPage();
    await renewedPage.goto(`/task-panel.html?${target}&source=telegram`);
    await exchangeStarted;
    // The first tab comes back while the renewal is under way: the core checks the session after it.
    await page.bringToFront();
    await page.evaluate(() => window.dispatchEvent(new Event("focus")));
    releaseExchange();
    await expect(
      renewedPage.getByRole("heading", { name: "Shared Telegram Task" })
    ).toBeVisible();
    await expect(heading).toBeVisible();
    await expect(page.getByText("Checking your session…", { exact: true })).toHaveCount(
      0
    );
    expect(exchanges).toBe(1);
  } finally {
    releaseExchange();
    await stub.close();
  }
});

test("Telegram Web iframe keeps its restricted Task session across requests", async ({
  page,
  baseURL,
}) => {
  const panelCookie = "comma_panel_session=iframe-panel-session";
  const readCookies: string[] = [];
  const api = await startE2eTestServer((request, response) => {
    const origin = request.headers.origin ?? "*";
    response.setHeader("access-control-allow-origin", origin);
    response.setHeader("access-control-allow-credentials", "true");
    response.setHeader(
      "access-control-allow-headers",
      request.headers["access-control-request-headers"] ?? "content-type"
    );
    response.setHeader("access-control-allow-methods", "GET,POST,OPTIONS");
    if (request.method === "OPTIONS") {
      response.writeHead(204).end();
      return;
    }

    const path = new URL(request.url ?? "/", "http://127.0.0.1").pathname;
    if (path === "/v1/comma/auth/telegram-miniapp" && request.method === "POST") {
      response.setHeader(
        "set-cookie",
        `${panelCookie}; HttpOnly; Secure; SameSite=None; Partitioned; Path=/`
      );
      response.writeHead(201, { "content-type": "application/json" });
      response.end(
        JSON.stringify(
          createE2eSessionProjection({
            email: "panel@comma.local",
            userId: "telegram-user",
            sessionId: "iframe-panel-session",
          })
        )
      );
      return;
    }

    const hasPanelCookie = request.headers.cookie?.includes(panelCookie) ?? false;
    if (path === "/v1/comma/auth/session" || path.startsWith("/v1/comma/groups/")) {
      readCookies.push(request.headers.cookie ?? "");
      const status = hasPanelCookie ? 200 : 401;
      const body =
        path === "/v1/comma/auth/session"
          ? {
              session_id: "iframe-panel-session",
              expires_at: 4_102_444_800,
              user: {
                id: "telegram-user",
                email: "panel@comma.local",
                status: "active",
              },
            }
          : path === previewPath
            ? {
                id: "cnv_panel",
                group_id: "grp_panel",
                kind: "agent_task",
                title: "Iframe Telegram Task",
                status: "active",
                activity_status: "idle",
                freshness: { state: "fresh" },
                updated_at: 1790100000,
                origin: "telegram",
                labels: [],
              }
            : { labels: [], colors: [], proposals: [] };
      response.writeHead(status, { "content-type": "application/json" });
      response.end(JSON.stringify(hasPanelCookie ? body : { error: "unauthorized" }));
      return;
    }

    response.writeHead(404).end();
  });
  // The Task panel's own site differs from the page that frames it.
  const host = await startE2eTestServer((_request, response) => {
    response.writeHead(200, { "content-type": "text/html" });
    response.end(
      `<iframe src="${baseURL}/task-panel.html?${target}&source=telegram"></iframe>`
    );
  }, "localhost");

  try {
    await page.addInitScript((apiBaseUrl) => {
      localStorage.setItem("comma.apiBaseUrl", apiBaseUrl);
      Object.defineProperty(window, "SharedWorker", { value: undefined });
      Object.defineProperty(window, "Telegram", {
        value: { WebApp: { initData: "signed-launch", ready: () => {} } },
      });
    }, api.origin);
    await page.goto(`${host.origin}/`);
    await expect(
      page.frameLocator("iframe").getByRole("heading", { name: "Iframe Telegram Task" })
    ).toBeVisible();
    expect(readCookies.some((cookie) => cookie.includes(panelCookie))).toBe(true);
  } finally {
    await Promise.all([api.close(), host.close()]);
  }
});

for (const failure of [
  {
    status: 401,
    heading: "Telegram sign-in could not be verified",
    action: "Sign in with Comma",
  },
  {
    status: 409,
    heading: "A different Comma account is signed in",
    action: "Open Comma",
  },
] as const) {
  test(`${failure.status} Telegram Mini App launch does not read Task data`, async ({
    page,
  }) => {
    const requests: string[] = [];
    const stub = await startSessionProjectionStub({
      email: "telegram-panel@comma.local",
      handleRequest(request, response, path) {
        requests.push(`${request.method} ${path}`);
        if (request.method === "POST" && path === "/v1/comma/auth/telegram-miniapp") {
          response.writeHead(failure.status, { "content-type": "application/json" });
          response.end('{"error":"invalid_telegram_miniapp_login"}');
          return true;
        }
        return false;
      },
    });

    try {
      await page.addInitScript((baseUrl) => {
        localStorage.setItem("comma.apiBaseUrl", baseUrl);
        Object.defineProperty(window, "SharedWorker", { value: undefined });
        Object.defineProperty(window, "Telegram", {
          value: { WebApp: { initData: "launch-data", ready: () => {} } },
        });
      }, stub.baseUrl);
      await page.goto(`/task-panel.html?${target}&source=telegram`);
      await expect(page.getByRole("heading", { name: failure.heading })).toBeVisible();
      await expect(page.getByText(failure.action, { exact: true })).toBeVisible();
      expect(requests).toEqual(["POST /v1/comma/auth/telegram-miniapp"]);
    } finally {
      await stub.close();
    }
  });
}

test("the Telegram Task list opens a bounded, read-only report of the same Task", async ({
  page,
}) => {
  const requests: string[] = [];
  const stub = await startSessionProjectionStub({
    email: "task-list@comma.local",
    handleRequest(request, response, path) {
      requests.push(`${request.method} ${request.url}`);
      const url = new URL(request.url ?? "/", "http://127.0.0.1");
      let body: unknown;
      if (path === "/v1/comma/groups/grp_panel/conversations") {
        body = url.searchParams.get("cursor")
          ? {
              data: [
                {
                  id: "cnv_comma",
                  group_id: "grp_panel",
                  kind: "agent_task",
                  title: "Comma follow-up",
                  status: "completed",
                  updated_at: 1790100002,
                  origin: "comma",
                },
              ],
              has_more: false,
            }
          : {
              data: [
                {
                  id: "cnv_router",
                  group_id: "grp_panel",
                  kind: "user_chat",
                  title: "Private router chat",
                  status: "active",
                  updated_at: 1790100000,
                },
                {
                  id: "cnv_tg",
                  group_id: "grp_panel",
                  kind: "agent_task",
                  title: "Telegram launch",
                  status: "ready_for_review",
                  updated_at: 1790100000,
                  origin: "telegram",
                },
                {
                  id: "cnv_slack",
                  group_id: "grp_panel",
                  kind: "agent_task",
                  title: "Slack report",
                  status: "active",
                  updated_at: 1790100001,
                  freshness: { state: "fresh" },
                  origin: "slack",
                },
              ],
              has_more: true,
              next_cursor: "next-page",
            };
      } else if (
        path === "/v1/comma/groups/grp_panel/conversations/cnv_slack/preview"
      ) {
        body = {
          id: "cnv_slack",
          group_id: "grp_panel",
          kind: "agent_task",
          title: "Slack report",
          status: "active",
          activity_status: "idle",
          freshness: { state: "fresh" },
          updated_at: 1790100001,
          origin: "slack",
          labels: [],
          bound_worker: {
            participant_id: "worker_slack",
            actor_id: "actor_slack",
            name: "Mira",
          },
        };
      } else if (path === "/v1/comma/groups/grp_panel/conversations/cnv_slack") {
        body = {
          id: "cnv_slack",
          group_id: "grp_panel",
          kind: "agent_task",
          title: "Slack report",
          status: "active",
          updated_at: 1790100001,
          messages: [
            {
              actor_type: "user",
              content: [{ type: "text", text: "Please check the report from Slack" }],
              created_at: 1790100000,
              kind: "message",
              message_id: "slack-user",
              user_id: "user-1",
            },
            {
              actor_type: "agent",
              content: [{ type: "text", text: "Comma follow-up on the same Task" }],
              created_at: 1790100001,
              kind: "message",
              message_id: "comma-agent",
              agent_id: "worker-1",
            },
          ],
        };
      } else if (path === "/v1/comma/groups/grp_panel/task-labels") {
        body = { labels: [], colors: [], proposals: [] };
      }
      if (!body) return false;
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify(body));
      return true;
    },
  });

  try {
    await page.addInitScript((baseUrl) => {
      localStorage.setItem("comma.apiBaseUrl", baseUrl);
      Object.defineProperty(window, "SharedWorker", { value: undefined });
    }, stub.baseUrl);
    await page.setViewportSize({ width: 390, height: 740 });
    await page.goto("/task-panel.html?group_id=grp_panel&workspace_id=ws_panel");
    await expect(page.getByRole("button", { name: "Telegram launch" })).toBeVisible();
    await expect(page.getByRole("button", { name: "Slack report" })).toBeVisible();
    await expect(page.getByRole("button", { name: "Private router chat" })).toHaveCount(
      0
    );
    await page.screenshot({
      path: test.info().outputPath("comma-task-panel-list-mobile.png"),
    });
    await page.getByRole("button", { name: "Needs Review" }).click();
    await expect(page.getByRole("button", { name: "Telegram launch" })).toBeVisible();
    await expect(page.getByRole("button", { name: "Slack report" })).toHaveCount(0);
    await page.getByRole("button", { name: "All tasks" }).click();
    await page.getByRole("button", { name: "Load more" }).click();
    await expect(page.getByRole("button", { name: "Comma follow-up" })).toBeVisible();
    await page.getByRole("button", { name: "Slack report" }).click();
    await expect(
      page.getByRole("complementary", { name: "Task details" })
    ).toContainText("Slack");
    // The Worker's reply leads; the reader's own message is a line of progress.
    await expect(
      page
        .getByRole("region", { name: "Latest reply from Mira" })
        .getByText("Comma follow-up on the same Task")
    ).toBeVisible();
    await expect(
      page.getByRole("region", { name: "Progress" }).getByRole("button", {
        name: /You · .*Please check the report from Slack/,
      })
    ).toBeVisible();
    await expect(page.getByRole("textbox")).toHaveCount(0);
    expect(
      await page.evaluate(() => document.documentElement.scrollWidth)
    ).toBeLessThanOrEqual(390);
    expect(requests).toContain(
      "GET /v1/comma/groups/grp_panel/conversations/cnv_slack?message_limit=20"
    );
    expect(requests.every((request) => request.startsWith("GET "))).toBe(true);

    // A report bundle failure must leave the Task's properties readable.
    await page.reload();
    await expect(page.getByRole("button", { name: "Slack report" })).toBeVisible();
    await page.route("**/assets/*.js", (route) => route.abort());
    await page.getByRole("button", { name: "Slack report" }).click();
    await expect(page.getByRole("alert")).toContainText(
      "Couldn’t load messages. Try again."
    );
    await expect(
      page.getByRole("complementary", { name: "Task details" })
    ).toBeVisible();
  } finally {
    await stub.close();
  }
});

async function withPendingRequest(
  page: Page,
  pattern: string,
  check: () => Promise<void>
) {
  const release = Promise.withResolvers<void>();
  await page.route(pattern, async (route) => {
    await release.promise;
    await route.abort();
  });
  try {
    await check();
  } finally {
    release.resolve();
    await page.unrouteAll({ behavior: "wait" });
  }
}

test("Task panel shows progress while the Telegram SDK is loading", async ({
  page,
}, testInfo) => {
  await withPendingRequest(page, telegramSdk, async () => {
    await page.goto("/task-panel.html?" + target + "&source=telegram", {
      waitUntil: "domcontentloaded",
    });
    await expect(page.getByRole("status")).toContainText("Opening Task panel");
    // Playwright waits for document.fonts.ready until the SDK times out.
    // Capture the loading state while the request is still pending.
    const session = await page.context().newCDPSession(page);
    try {
      const { data } = await session.send("Page.captureScreenshot");
      await writeFile(
        testInfo.outputPath("comma-task-panel-startup.png"),
        data,
        "base64"
      );
    } finally {
      await session.detach();
    }
  });
});

test("Task panel shows progress before its JavaScript downloads", async ({ page }) => {
  await withPendingRequest(page, "**/assets/*.js", async () => {
    const sdkRequest = page.waitForRequest(telegramSdk);
    await page.goto(`/task-panel.html?${target}&source=telegram`, {
      waitUntil: "commit",
    });
    await expect(page.getByRole("status")).toContainText("Opening Task panel");
    await sdkRequest;
  });
});

test("Task startup paints before the full stylesheet arrives", async ({ page }) => {
  await withPendingRequest(page, "**/*.css", async () => {
    await page.goto(`/task-panel.html?${target}&source=telegram`, {
      waitUntil: "commit",
    });
    const fcpCount = await page.evaluate(
      () =>
        new Promise<number>((resolve) => {
          const existing = performance.getEntriesByName("first-contentful-paint");
          if (existing.length > 0) {
            resolve(existing.length);
            return;
          }
          const observer = new PerformanceObserver((list) => {
            const entries = list.getEntriesByName("first-contentful-paint");
            if (entries.length > 0) {
              observer.disconnect();
              resolve(entries.length);
            }
          });
          observer.observe({ type: "paint", buffered: true });
        })
    );
    expect(fcpCount).toBeGreaterThan(0);
    await expect(page.getByRole("status")).toContainText("Opening Task panel");
  });
});

test("Task panel offers reload when its view cannot download", async ({ page }) => {
  await page.route("**/assets/task-panel-view-*.js", (route) => route.abort());
  await page.goto(`/task-panel.html?${target}`);
  await expect(page.getByRole("status")).toContainText("Task panel could not load");
  await expect(page.getByRole("button", { name: "Reload", exact: true })).toBeVisible();
});

/** A delegated Task message as Salix stores it. */
function agentMessage(
  id: string,
  role: "delegator" | "worker",
  at: number,
  text: string
) {
  return {
    actor_type: "agent",
    agent_id: role === "delegator" ? "agt_router" : "agt_worker",
    role_label: role,
    content: [{ type: "text", text }],
    created_at: at,
    kind: "message",
    message_id: id,
  };
}

test("Telegram's dark scheme and back button drive the Task panel chrome", async ({
  page,
}) => {
  const task = {
    id: "cnv_panel",
    group_id: "grp_panel",
    kind: "agent_task",
    title: "Night shift Task",
    status: "ready_for_review",
    activity_status: "idle",
    freshness: { state: "fresh" },
    updated_at: 1790100040,
    origin: "telegram",
    labels: [],
  };
  // Router instructions and a superseded reply precede the Worker's conclusion.
  const transcript = {
    ...task,
    messages: [
      agentMessage(
        "m1",
        "delegator",
        1790100000,
        "Check why the night shift report is late. Read only."
      ),
      {
        actor_type: "system",
        content: [{ type: "text", text: "active" }],
        created_at: 1790100001,
        kind: "app_event",
        message_id: "m2",
        metadata: { event_type: "provider.status" },
      },
      agentMessage(
        "m3",
        "worker",
        1790100010,
        "**I cannot read the schedule yet.** The Router must read it."
      ),
      agentMessage(
        "m4",
        "delegator",
        1790100020,
        "Router read the schedule: enabled at 08:00."
      ),
      agentMessage(
        "m5",
        "worker",
        1790100030,
        "Revised: **The report was generated but never delivered.** The schedule ran at 08:00."
      ),
    ],
  };
  let listReads = 0;
  const stub = await startSessionProjectionStub({
    email: "telegram-dark@comma.local",
    handleRequest(request, response, path) {
      if (path === "/v1/comma/groups/grp_panel/conversations") listReads += 1;
      const body =
        request.method === "POST" && path === "/v1/comma/auth/telegram-miniapp"
          ? createE2eSessionProjection({ email: "telegram-dark@comma.local" })
          : path === "/v1/comma/groups/grp_panel/conversations"
            ? { data: [task], has_more: false }
            : path === previewPath
              ? task
              : path === "/v1/comma/groups/grp_panel/conversations/cnv_panel"
                ? transcript
                : path === "/v1/comma/groups/grp_panel/task-labels"
                  ? { labels: [], colors: [], proposals: [] }
                  : undefined;
      if (!body) return false;
      response.writeHead(request.method === "POST" ? 201 : 200, {
        "content-type": "application/json",
      });
      response.end(JSON.stringify(body));
      return true;
    },
  });
  try {
    await page.addInitScript((baseUrl) => {
      localStorage.setItem("comma.apiBaseUrl", baseUrl);
      Object.defineProperty(window, "SharedWorker", { value: undefined });
      const calls: string[] = [];
      let backHandler: (() => void) | undefined;
      Object.assign(window, {
        telegramCalls: calls,
        pressTelegramBack: () => backHandler?.(),
      });
      Object.defineProperty(window, "Telegram", {
        value: {
          WebApp: {
            initData: "signed-launch",
            colorScheme: "dark",
            ready: () => {},
            isVersionAtLeast: () => true,
            onEvent: () => {},
            setBackgroundColor: (color: string) => calls.push(`background ${color}`),
            setHeaderColor: (color: string) => {
              calls.push(`header ${color}`);
              if (color.startsWith("#") && color.length >= 7) {
                const maxChannel = Math.max(
                  ...[1, 3, 5].map((at) => parseInt(color.slice(at, at + 2), 16))
                );
                document.documentElement.dataset.telegramHeaderDark = String(
                  maxChannel < 64
                );
              }
            },
            HapticFeedback: { selectionChanged: () => calls.push("haptic selection") },
            close: () => calls.push("close"),
            BackButton: {
              show: () => calls.push("back show"),
              hide: () => calls.push("back hide"),
              onClick: (callback: () => void) => {
                backHandler = callback;
              },
              offClick: () => {
                backHandler = undefined;
              },
            },
          },
        },
      });
    }, stub.baseUrl);
    const calls = () =>
      page.evaluate(
        () => (window as unknown as { telegramCalls: string[] }).telegramCalls
      );
    await page.goto(
      "/task-panel.html?group_id=grp_panel&workspace_id=wsp_panel&source=telegram"
    );
    await expect(page.locator("html")).toHaveAttribute("data-theme", "Dark mode");
    // Telegram's header takes the panel's dark background, not a light default.
    await expect(page.locator("html")).toHaveAttribute(
      "data-telegram-header-dark",
      "true"
    );
    const header = (await calls()).findLast((call) => call.startsWith("header "));
    expect(header).toBeDefined();
    const hex = header!.slice("header #".length);
    expect(
      Math.max(...[0, 2, 4].map((at) => parseInt(hex.slice(at, at + 2), 16)))
    ).toBeLessThan(64);

    // Changing the status filter gives the device's selection tick.
    await page.getByRole("button", { name: "Needs Review" }).click();
    expect(await calls()).toContain("haptic selection");
    await page.getByRole("button", { name: "All tasks" }).click();

    await page.getByRole("button", { name: "Night shift Task" }).click();
    await expect(page.getByRole("heading", { name: "Night shift Task" })).toBeVisible();
    expect(await calls()).toContain("back show");
    // Telegram's own back control replaces the in-page one.
    await expect(page.getByRole("button", { name: "All tasks" })).toHaveCount(0);
    // The Worker's conclusion leads, without its label or the evidence repeated as the lead.
    const reply = page.getByRole("region", { name: /^Latest reply from / });
    await expect(
      reply.getByText("The report was generated but never delivered.", { exact: true })
    ).toBeVisible();
    await expect(reply).toContainText("The schedule ran at 08:00.");
    const progress = page.getByRole("region", { name: "Progress" });
    await expect(progress).toContainText("I cannot read the schedule yet.");
    await expect(progress).toContainText("Needs Review");
    // Status events are not messages.
    await expect(progress.getByText("active", { exact: true })).toHaveCount(0);
    // Router instructions stay one tap away.
    const instruction = progress.getByRole("button", { name: /Router · .*Check why/ });
    await expect(instruction).toHaveAttribute("aria-expanded", "false");
    await instruction.click();
    await expect(instruction).toHaveAttribute("aria-expanded", "true");
    // Review actions live on the Telegram card, so the panel hands back to the chat.
    await page.getByRole("button", { name: "Back to Telegram" }).click();
    expect(await calls()).toContain("close");
    // Deeper work continues in Comma Web on the same Task.
    const openInComma = page.getByRole("link", { name: "Open in Comma Web" });
    await expect(openInComma).toHaveAttribute(
      "href",
      new URL("/#/tasks/wsp_panel/grp_panel/cnv_panel", page.url()).href
    );

    await page.evaluate(() =>
      (window as unknown as { pressTelegramBack: () => void }).pressTelegramBack()
    );
    await expect(page.getByRole("button", { name: "Night shift Task" })).toBeVisible();
    expect((await calls()).at(-1)).toBe("back hide");
    // Returning shows the list already loaded instead of fetching it again.
    expect(listReads).toBe(1);
    // The host scheme is shown without replacing the reader's stored Comma theme.
    expect(
      await page.evaluate(() => JSON.stringify({ ...localStorage }))
    ).not.toContain('\\"theme\\":\\"dark\\"');
  } finally {
    await stub.close();
  }
});

test("Task reports preserve structured replies and earlier attachments without writes", async ({
  page,
}, testInfo) => {
  const requests: string[] = [];
  const task = {
    id: "cnv_panel",
    group_id: "grp_panel",
    kind: "agent_task",
    title: "Delivery investigation",
    status: "ready_for_review",
    activity_status: "idle",
    freshness: { state: "fresh" },
    updated_at: 1790100040,
    origin: "telegram",
    labels: [],
  };
  const blob = { kind: "blob", uuid: "a".repeat(32), hash: "b".repeat(64), size: 68 };
  const report = (id: string, summary: string, at: number) => ({
    ...agentMessage(id, "worker", at, ""),
    content: [
      { type: "dynamic_ui", blob_ref: blob, version: 1, ui_ref: "delivery", summary },
      {
        type: "file",
        file_name: `${id}.pdf`,
        mime_type: "application/pdf",
        blob_ref: blob,
      },
      { type: "image", file_name: `${id}.png`, mime_type: "image/png", blob_ref: blob },
      {
        type: "conversation_ref",
        kind: "agent_task",
        conversation_id: "cnv_evidence",
        title: "Delivery evidence",
      },
      {
        type: "conversation_ref",
        presentation: "inline",
        kind: "agent_task",
        conversation_id: "cnv_followup",
        title: "Delivery follow-up",
        status: "active",
      },
    ],
  });
  const stub = await startSessionProjectionStub({
    email: "task-report-content@comma.local",
    handleRequest(request, response, path) {
      requests.push(`${request.method} ${request.url}`);
      if (/\/messages\/(latest|earlier)\/attachments\/2$/.test(path)) {
        response.writeHead(200, { "content-type": "image/png" });
        response.end(
          Buffer.from(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1sAAAAASUVORK5CYII=",
            "base64"
          )
        );
        return true;
      }
      const body =
        path === previewPath
          ? task
          : path === "/v1/comma/groups/grp_panel/conversations/cnv_panel"
            ? {
                ...task,
                messages: [
                  report(
                    "earlier",
                    "Initial evidence: delivery was delayed.",
                    1790100000
                  ),
                  report(
                    "latest",
                    "Final evidence: the report was delivered.",
                    1790100030
                  ),
                ],
              }
            : path === "/v1/comma/groups/grp_panel/task-labels"
              ? { labels: [], colors: [], proposals: [] }
              : undefined;
      if (!body) return false;
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify(body));
      return true;
    },
  });
  try {
    await page.addInitScript(
      ({ baseUrl, settings }) => {
        localStorage.setItem("comma.apiBaseUrl", baseUrl);
        localStorage.setItem("comma.client-settings", JSON.stringify(settings));
        Object.defineProperty(window, "SharedWorker", { value: undefined });
      },
      {
        baseUrl: stub.baseUrl,
        settings: {
          ...defaultCommaClientSettings,
          appearance: { ...defaultCommaClientSettings.appearance, theme: "light" },
        },
      }
    );
    await page.setViewportSize({ width: 390, height: 844 });
    await page.goto(`/task-panel.html?${target}&workspace_id=ws_panel`);
    const latest = page.getByRole("region", { name: /^Latest reply from / });
    await expect(latest).toContainText("Final evidence: the report was delivered.");
    await expect(latest).toContainText("latest.pdf");
    await expect(latest).toContainText("Delivery evidence");
    await expect(latest).toContainText("Delivery follow-up");
    await expect(
      latest.getByRole("img", { name: "latest.png", exact: true })
    ).toBeVisible();
    const progress = page.getByRole("region", { name: "Progress" });
    const earlier = progress.getByRole("button", {
      name: /Initial evidence: delivery was delayed/,
    });
    await earlier.click();
    await expect(earlier).toHaveAttribute("aria-expanded", "true");
    await expect(progress).toContainText("earlier.pdf");
    await expect(progress).toContainText("Delivery evidence");
    await expect(
      progress.getByRole("img", { name: "earlier.png", exact: true })
    ).toBeVisible();
    expect(requests.every((request) => request.startsWith("GET "))).toBe(true);
    expect(
      requests.some((request) => request.includes("/messages/latest/attachments/2"))
    ).toBe(true);
    expect(
      requests.some((request) => request.includes("/messages/earlier/attachments/2"))
    ).toBe(true);
    expect(
      await page.evaluate(() => document.documentElement.scrollWidth)
    ).toBeLessThanOrEqual(390);
    await earlier.click();
    await latest.scrollIntoViewIfNeeded();
    await page.screenshot({
      path: testInfo.outputPath("task-report-content-light.png"),
      animations: "disabled",
    });
    await page.evaluate(() => {
      const key = "comma.client-settings";
      const current = JSON.parse(localStorage.getItem(key)!);
      const newValue = JSON.stringify({
        ...current,
        appearance: { ...current.appearance, theme: "dark" },
      });
      localStorage.setItem(key, newValue);
      window.dispatchEvent(new StorageEvent("storage", { key, newValue }));
    });
    await expect(page.locator("html")).toHaveAttribute("data-theme", "Dark mode");
    await page.screenshot({
      path: testInfo.outputPath("task-report-content-dark.png"),
      animations: "disabled",
    });
  } finally {
    await stub.close();
  }
});
