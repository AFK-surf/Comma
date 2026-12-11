import { commands } from "vitest/browser";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import type { WebAppStubOptions } from "../fixtures/web-app/stub";
import { useFixture, type Page } from "./page";
import { pageWindow, testPage } from "./virtual-time";
import { useNodeRealm } from "./world";

declare module "vitest/browser" {
  interface BrowserCommands {
    /** The module script, the stylesheets, the body and the root's attributes of the shipped web build's index.html (vitest.config.ts). */
    webAppDocument: () => Promise<{
      script: string;
      styles: string[];
      body: string;
      root: Record<string, string>;
    }>;
  }
}

const session = { email: "smoke@comma.local", token: "web-app-session" };

// The entries of `options` that have a value.
const defined = <T extends object>(options: T) =>
  Object.fromEntries(
    Object.entries(options).filter(([, value]) => value !== undefined)
  ) as { [K in keyof T]?: Exclude<T[K], undefined> };

type StubInfo = { origin: string; userId: string };

/**
 * The spec's pages run the web app itself, from its shipped build
 * (apps/web/dist, `pnpm build:web`): the app, its client core in a worker of
 * its own, and the chat stub server its Playwright specs use
 * (e2e/p0/chat-stub.ts), started with `stubOptions`, or with what it gives
 * for the test's name (data only: the stub runs in a process of its own).
 * `routes` names an API of the spec's own beside the stub's
 * (../fixtures/web-app/stub.ts).
 * The three are realms of one world
 * (`./world`): a test's steps and assertions move its time.
 */
export function useWebApp(
  stubOptions:
    | WebAppStubOptions["stub"]
    | ((test: string) => WebAppStubOptions["stub"]) = {},
  {
    routes,
    api,
    hold,
    responses,
    evaluationsStep = false,
  }: Pick<WebAppStubOptions, "routes"> & {
    /** The product API for the test's name, if not the stub's (`WebAppStubOptions.api`). */
    api?: (test: string) => WebAppStubOptions["api"];
    /** The requests the stub holds for the test's name (`WebAppStubOptions.hold`). */
    hold?: (test: string) => WebAppStubOptions["hold"];
    /** Fixed JSON answers for the test's name (`WebAppStubOptions.responses`). */
    responses?: (test: string) => WebAppStubOptions["responses"];
    /** Page time moves while an evaluation waits for frames (`useFixture`). */
    evaluationsStep?: boolean;
  } = {}
) {
  const stubFor = (name: string) => {
    const stub = typeof stubOptions === "function" ? stubOptions(name) : stubOptions;
    return stub ? { stub } : {};
  };
  const startStub = (name: string): WebAppStubOptions => {
    return {
      session,
      ...stubFor(name),
      ...(routes ? { routes } : {}),
      ...defined({
        api: api?.(name),
        hold: hold?.(name),
        responses: responses?.(name),
      }),
    };
  };
  const stubEntry = "e2e/app-shell/fixtures/web-app/stub.ts";
  const stub = useNodeRealm<StubInfo>("stub", stubEntry, startStub);
  // The app as it ships: the page loads apps/web/dist as its index.html does.
  useFixture(
    async (url) => {
      const app = await commands.webAppDocument();
      // The app's routes are in the URL's fragment.
      if (url.hash) pageWindow().location.hash = url.hash;
      // The document's root as the app's index.html has it.
      for (const [name, value] of Object.entries(app.root))
        pageWindow().document.documentElement.setAttribute(name, value);
      await testPage().mount(
        new URL(app.script, location.href).href,
        url.search,
        app.body,
        app.styles
      );
    },
    {
      world: { servers: () => [stub()] },
      ownsUrl: true,
      evaluationsStep,
    }
  );
  return {
    /** The running test's stub server. */
    stub,
    /** Opens the app at `path`, signed in, on a device that has seen the first-launch introduction. */
    async open(
      page: Page,
      path = "/",
      { onboardingCompleted = true }: { onboardingCompleted?: boolean } = {}
    ) {
      await startDevice(stub().origin);
      // Each page load, as Playwright's init script (e2e/helpers/browser-auth.ts):
      // the settings a page saved stay, with the introduction seen.
      await page.addInitScript(
        ({ origin, userId, defaults, seen }) => {
          localStorage.setItem("comma.apiBaseUrl", origin);
          if (!seen) return;
          const key = "comma.client-settings";
          const stored = localStorage.getItem(key);
          const settings = stored ? JSON.parse(stored) : defaults;
          const completed: string[] = settings.onboardingCompletedUserIds ?? [];
          if (completed.includes(userId)) return;
          localStorage.setItem(
            key,
            JSON.stringify({
              ...settings,
              onboardingCompletedUserIds: [...completed, userId],
            })
          );
        },
        {
          origin: stub().origin,
          userId: stub().info.userId,
          defaults: defaultCommaClientSettings,
          seen: onboardingCompleted,
        }
      );
      await page.goto(path);
    },
  };
}

async function startDevice(origin: string) {
  // The last page's worker has stopped once its locks are gone.
  for (;;) {
    const { held, pending } = await navigator.locks.query();
    if ((held?.length ?? 0) + (pending?.length ?? 0) === 0) break;
  }
  await commands.cdpSend("Storage.clearDataForOrigin", {
    origin: location.origin,
    storageTypes: "file_systems,indexeddb,local_storage",
  });
  // The app does not read its HttpOnly session cookie.
  await commands.cdpSend("Network.setCookie", {
    name: "comma_session",
    value: session.token,
    url: origin,
    httpOnly: true,
    sameSite: "Lax",
  });
}
