import type { ElectronApplication, Locator } from "@playwright/test";
import { existsSync, watch, type FSWatcher } from "node:fs";
import { access } from "node:fs/promises";
import { dirname } from "node:path";

export type ApplicationMenuItemSnapshot = {
  accelerator: string | null;
  checked: boolean;
  enabled: boolean;
  icon: boolean;
  label: string;
};

/**
 * Waits for an Electron application menu item's observed property to reach the
 * expected value by listening to Main menu updates (`Menu.setApplicationMenu`,
 * `Menu.prototype.getMenuItemById`, and window focus/blur) without polling.
 */
export function waitForApplicationMenuItem(
  app: ElectronApplication,
  id: string,
  expected: Partial<
    Pick<ApplicationMenuItemSnapshot, "accelerator" | "checked" | "enabled">
  >
): Promise<ApplicationMenuItemSnapshot> {
  return app.evaluate(
    ({ app: electronApp, Menu }, target) =>
      new Promise<ApplicationMenuItemSnapshot>((resolve) => {
        const origSetApplicationMenu = Menu.setApplicationMenu;
        const origGetMenuItemById = Menu.prototype.getMenuItemById;
        const read = (): ApplicationMenuItemSnapshot | undefined => {
          const menu = Menu.getApplicationMenu();
          const item = menu ? origGetMenuItemById.call(menu, target.id) : null;
          if (!item) return undefined;
          return {
            accelerator: item.accelerator,
            checked: item.checked,
            enabled: item.enabled,
            icon: Boolean(item.icon),
            label: item.label,
          };
        };
        const matches = (snapshot: ApplicationMenuItemSnapshot | undefined) => {
          if (!snapshot) return false;
          if (
            target.expected.enabled !== undefined &&
            snapshot.enabled !== target.expected.enabled
          ) {
            return false;
          }
          if (
            target.expected.checked !== undefined &&
            snapshot.checked !== target.expected.checked
          ) {
            return false;
          }
          if (
            target.expected.accelerator !== undefined &&
            snapshot.accelerator !== target.expected.accelerator
          ) {
            return false;
          }
          return true;
        };

        const initial = read();
        if (matches(initial)) {
          resolve(initial!);
          return;
        }

        let settled = false;
        let scheduled = false;
        const cleanup = () => {
          Menu.setApplicationMenu = origSetApplicationMenu;
          Menu.prototype.getMenuItemById = origGetMenuItemById;
          electronApp.off("browser-window-focus", schedule);
          electronApp.off("browser-window-blur", schedule);
        };
        const check = () => {
          scheduled = false;
          if (settled) return;
          const snapshot = read();
          if (matches(snapshot)) {
            settled = true;
            cleanup();
            resolve(snapshot!);
          }
        };
        const schedule = () => {
          if (settled || scheduled) return;
          scheduled = true;
          queueMicrotask(check);
        };

        Menu.setApplicationMenu = function (menu) {
          const result = origSetApplicationMenu.call(this, menu);
          schedule();
          return result;
        };
        Menu.prototype.getMenuItemById = function (itemId) {
          const result = origGetMenuItemById.call(this, itemId);
          schedule();
          return result;
        };
        electronApp.on("browser-window-focus", schedule);
        electronApp.on("browser-window-blur", schedule);
        check();
      }),
    { expected, id }
  );
}

/**
 * Waits for `read()` on a file path to satisfy `predicate` using `fs.watch` on its
 * directory (or nearest existing ancestor until the directory appears). Re-checks
 * before and after attaching each watcher, and coalesces concurrent fs events so
 * writes between truncate and flush cannot lose a wakeup.
 */
export async function waitForFileCondition<T>(
  filePath: string,
  read: () => Promise<T>,
  predicate: (value: T) => boolean
): Promise<T> {
  const initial = await read();
  if (predicate(initial)) return initial;

  const targetDir = dirname(filePath);
  return new Promise<T>((done, fail) => {
    let settled = false;
    let checking = false;
    let recheck = false;
    let watcher: FSWatcher | undefined;
    let watchingDir: string | undefined;

    const closeWatcher = () => {
      watcher?.close();
      watcher = undefined;
      watchingDir = undefined;
    };

    const ensureWatcher = () => {
      if (settled) return;
      let nextDir = targetDir;
      while (!existsSync(nextDir)) {
        const parent = dirname(nextDir);
        if (parent === nextDir) break;
        nextDir = parent;
      }
      if (watchingDir === nextDir && watcher) return;
      closeWatcher();
      watchingDir = nextDir;
      watcher = watch(nextDir, () => {
        void check();
      });
      watcher.on("error", () => {
        if (settled) return;
        closeWatcher();
        ensureWatcher();
        void check();
      });
      watcher.unref();
    };

    const check = async () => {
      if (settled) return;
      if (checking) {
        recheck = true;
        return;
      }
      checking = true;
      try {
        do {
          recheck = false;
          ensureWatcher();
          const value = await read();
          if (settled) return;
          if (predicate(value)) {
            settled = true;
            closeWatcher();
            done(value);
            return;
          }
        } while (recheck && !settled);
      } catch (error) {
        if (!settled) {
          settled = true;
          closeWatcher();
          fail(error);
        }
      } finally {
        checking = false;
      }
    };

    ensureWatcher();
    void check();
  });
}

export async function waitForFile(filePath: string): Promise<void> {
  await waitForFileCondition(
    filePath,
    () =>
      access(filePath).then(
        () => true,
        () => false
      ),
    Boolean
  );
}

/**
 * Waits for an already-sourced `<img>` element to finish loading and returns its
 * decoded natural dimensions without polling.
 */
export function waitForImageDimensions(
  image: Locator
): Promise<{ height: number; width: number }> {
  return image.evaluate(async (element) => {
    const img = element as HTMLImageElement;
    if (img.complete && img.naturalWidth > 0) {
      return { height: img.naturalHeight, width: img.naturalWidth };
    }
    await new Promise<void>((done, fail) => {
      const cleanup = () => {
        img.removeEventListener("load", onLoad);
        img.removeEventListener("error", onError);
      };
      const onLoad = () => {
        cleanup();
        done();
      };
      const onError = () => {
        cleanup();
        fail(new Error(`Image failed to load: ${img.alt || img.src}`));
      };
      img.addEventListener("load", onLoad, { once: true });
      img.addEventListener("error", onError, { once: true });
      if (img.complete && img.naturalWidth > 0) {
        cleanup();
        done();
      }
    });
    return { height: img.naturalHeight, width: img.naturalWidth };
  });
}
