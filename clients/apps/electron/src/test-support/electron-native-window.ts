import type { ElectronApplication, Page } from "@playwright/test";

interface WindowIdentity {
  role?: string | undefined;
  windowId?: string | undefined;
}

/**
 * Reads a window's renderer, giving up after a second (or at the search's
 * deadline). A window whose document has not finished loading does not answer
 * an evaluate, and an unbounded read there held the whole search, and the
 * test, open while the window being searched for was already there.
 */
async function readWindow(window: Page, deadline: number) {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const giveUp = new Promise<undefined>((resolve) => {
    timer = setTimeout(
      () => resolve(undefined),
      Math.max(0, Math.min(1_000, deadline - Date.now()))
    );
  });
  try {
    return await Promise.race([
      window
        .evaluate(() => {
          const renderer = globalThis as typeof globalThis & {
            commaNative?: { self?: WindowIdentity };
          };
          const self = renderer.commaNative?.self;
          return { role: self?.role, windowId: self?.windowId };
        })
        .catch(() => undefined),
      giveUp,
    ]);
  } finally {
    clearTimeout(timer);
  }
}

// A window can exist before its preload has published its identity. Watch
// for navigation before reading it, so a load during the read also wakes us.
async function findNativeWindow(
  app: ElectronApplication,
  matches: (identity: WindowIdentity) => boolean,
  description: string,
  timeoutMs: number
): Promise<Page> {
  const deadline = Date.now() + timeoutMs;
  await app.firstWindow({ timeout: timeoutMs });
  while (Date.now() < deadline) {
    const windows = app.windows();
    const { promise, resolve } = Promise.withResolvers<void>();
    const wake = () => resolve();
    app.on("window", wake);
    for (const window of windows) {
      window.on("domcontentloaded", wake);
      window.on("load", wake);
    }
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      for (const window of windows) {
        if (Date.now() >= deadline) break;
        const identity = await readWindow(window, deadline);
        if (identity && matches(identity)) return window;
      }
      const remaining = deadline - Date.now();
      if (remaining <= 0) break;
      timer = setTimeout(wake, Math.min(250, remaining));
      await promise;
    } finally {
      clearTimeout(timer);
      app.off("window", wake);
      for (const window of windows) {
        window.off("domcontentloaded", wake);
        window.off("load", wake);
      }
    }
  }
  throw new Error(`Timed out waiting for Electron native ${description}.`);
}

export function findElectronWindowByNativeRole(
  app: ElectronApplication,
  role: string,
  timeoutMs = 15_000
): Promise<Page> {
  return findNativeWindow(
    app,
    (identity) => identity.role === role,
    `role ${role}`,
    timeoutMs
  );
}

export function findElectronWindowByNativeId(
  app: ElectronApplication,
  windowId: string | RegExp,
  timeoutMs = 15_000
): Promise<Page> {
  return findNativeWindow(
    app,
    ({ windowId: id }) => {
      if (typeof windowId === "string") return id === windowId;
      windowId.lastIndex = 0;
      return id !== undefined && windowId.test(id);
    },
    `window id ${typeof windowId === "string" ? windowId : windowId.source}`,
    timeoutMs
  );
}
