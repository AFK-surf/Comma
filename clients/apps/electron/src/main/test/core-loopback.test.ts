import { expect, it, vi } from "vitest";
import { CoreHostService, type CoreDesktopHost } from "../modules/core";
import type { MainSessionHost } from "../modules/session/session-host";
import { loopbackAuthorizationPages } from "../subscription-authorization-page";

const post = vi.hoisted(() => vi.fn());
vi.mock("electron", () => ({
  utilityProcess: { fork: () => ({ on: vi.fn(), postMessage: post, kill: vi.fn() }) },
}));

it("updates the running core and the next launch when the authorization language changes", () => {
  const desktop = { start: { pages: loopbackAuthorizationPages() } } as CoreDesktopHost;
  const service = new CoreHostService({
    dataDir: ".",
    session: { onRejected: vi.fn(), resume: vi.fn() } as unknown as MainSessionHost,
    desktop,
  });
  service.start();
  expect(post.mock.calls[0]?.[0].desktop.pages.subscription.received).toContain(
    'lang="en"'
  );
  const pages = loopbackAuthorizationPages(undefined, "zh-CN");
  service.setLoopbackPages(pages);
  expect(post).toHaveBeenLastCalledWith({ type: "loopback-pages", pages });
  expect(desktop.start.pages.byok.received).toContain('lang="zh-CN"');
  service.close();
});
