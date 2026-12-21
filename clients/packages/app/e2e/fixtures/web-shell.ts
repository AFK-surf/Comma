import { expect, test, type Download, type Page } from "@playwright/test";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import type { CoreClient } from "@comma/core-client";
import { bindBrowserAccount } from "../../../../e2e/helpers/browser-auth";
import { startChatSmokeStub } from "../../../../e2e/p0/chat-stub";
import { startE2eTestServer } from "../test-server";

type Stub = Awaited<ReturnType<typeof startChatSmokeStub>>;

async function reconcile(page: Page) {
  const result = await page.evaluate(() =>
    (window as typeof window & { commaCore: CoreClient }).commaCore.call(
      "session.reconcile",
      {
        reason: "peer_mutation",
      }
    )
  );
  expect(result).toMatchObject({ ok: true });
}

// Share the loaded web app, never the account or its server data. A failed
// test gets a new worker and a new page, just like a single test run by title.
export function useWebShell() {
  test.describe.configure({ mode: "default" });
  let page: Page;
  let server: Awaited<ReturnType<typeof startE2eTestServer>>;
  let stub: Stub | undefined;
  let viewport: ReturnType<Page["viewportSize"]>;
  const downloads: Download[] = [];
  test.beforeAll(async ({ browser }) => {
    page = await browser.newPage();
    viewport = page.viewportSize();
    page.on("download", (download) => downloads.push(download));
    server = await startE2eTestServer((req, res) => {
      if (stub) stub.server.emit("request", req, res);
      else res.writeHead(503).end();
    });
  });
  test.use({ page: async ({ browser: _browser }, use) => use(page) });
  test.afterEach(async ({ browser: _browser }, info) => {
    try {
      if (info.status !== "passed") return;
      await page.context().clearCookies();
      await reconcile(page);
      await expect(page.getByRole("textbox", { name: "Email" })).toBeVisible();
      // The sign-in form starts a Google attempt. The stub has no Google
      // provider. Only after the refusal does the core return to signed_out.
      await expect(
        page.getByRole("button", { name: "Retry Google sign-in" })
      ).toBeVisible();
      await page
        .getByRole("button", { name: "Dismiss notification" })
        .evaluateAll((buttons) =>
          buttons.forEach((button) => (button as HTMLElement).click())
        );
      await expect(page.locator("[data-sonner-toast]")).toHaveCount(0);
      await page.unrouteAll({ behavior: "wait" });
      await Promise.all(downloads.splice(0).map((download) => download.delete()));
      await page.mouse.move(0, 0);
      if (viewport) await page.setViewportSize(viewport);
    } finally {
      await stub?.close();
      stub = undefined;
      server.server.closeAllConnections();
    }
  });
  test.afterAll(async () => {
    await page?.close();
    await server?.close();
  });
  return {
    async start(options: Parameters<typeof startChatSmokeStub>[0]) {
      stub = await startChatSmokeStub({
        ...options,
        origin: server.origin,
        extraRoutes(req, url, res) {
          // A new account has signed in on another tab while this tab was signed out.
          if (
            url.pathname === "/v1/comma/auth/session" &&
            req.method === "GET" &&
            req.headers["x-comma-expected-auth-session-id"] === "none" &&
            req.headers.cookie
          ) {
            res
              .writeHead(409, { "content-type": "application/json" })
              .end(JSON.stringify({ error: "session_changed" }));
            return true;
          }
          return options?.extraRoutes?.(req, url, res) ?? false;
        },
      });
      return stub;
    },
    async open(routePath: string) {
      const id = test.info().testId;
      await bindBrowserAccount(page, {
        apiBaseUrl: server.origin,
        email: id + "@example.com",
        token: "comma_sess_" + id,
        userId: id,
      });
      const clientSettings = {
        ...defaultCommaClientSettings,
        onboardingCompletedUserIds: [id],
      };
      if (page.url() === "about:blank") {
        await page.addInitScript(
          ({ origin, settings }) => {
            localStorage.setItem("comma.apiBaseUrl", origin);
            localStorage.setItem("comma.client-settings", JSON.stringify(settings));
          },
          { origin: server.origin, settings: clientSettings }
        );
        await page.goto(routePath);
      } else {
        await page.evaluate(
          ({ settings, path, origin }) => {
            sessionStorage.clear();
            localStorage.clear();
            localStorage.setItem("comma.apiBaseUrl", origin);
            localStorage.setItem("comma.client-settings", JSON.stringify(settings));
            window.dispatchEvent(
              new StorageEvent("storage", { key: "comma.client-settings" })
            );
            location.hash = new URL(path, location.href).hash;
          },
          { settings: clientSettings, path: routePath, origin: server.origin }
        );
        await reconcile(page);
      }
    },
  };
}
