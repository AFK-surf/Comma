import { type ElectronApplication, type Locator } from "@playwright/test";
import { expect, test } from "./electron-test";
import {
  clickElectronMenuItem,
  focusElectronWindow,
  hideElectronWindow,
} from "./electron-operations";
import { realpath } from "node:fs/promises";
import {
  chatSmokeWorkspace,
  chatSmokeWorkspaceChat,
  startChatSmokeStub,
} from "../../../e2e/p0/chat-stub";
import { waitForApplicationMenuItem } from "./e2e-wait-helpers";

const externalDocsUrl = "https://example.com/context-menu";
const assistantReplyMarkdown = [
  `[External docs](${externalDocsUrl})`,
  "",
  "Selectable assistant text",
  "",
  "```ts",
  "const copiedThroughMain = true",
  "```",
].join("\n");

test(
  "Electron text and link context menus use the Main-owned clipboard",
  { tag: "@shared-app" },
  async ({ sharedElectron }) => {
    const apiStub = await startChatSmokeStub({
      assistantReply: assistantReplyMarkdown,
      additionalInboxConversations: [chatSmokeWorkspaceChat],
    });
    const { app, mainWindow: appWindow } = sharedElectron;

    try {
      sharedElectron.useApi(apiStub.server);
      await sharedElectron.signIn({
        email: "context-menu@comma.local",
        userId: apiStub.userId,
      });
      // The Inbox page stays at its address; the rail's bell now opens a popover.
      await appWindow.evaluate(() => {
        window.location.hash = "#/inbox";
      });
      const content = appWindow.getByRole("region", { name: "Content" });
      // The host list supplies the notification used to open this Chat.
      const workspaceChatItem = content.getByTestId("inbox-item");
      await expect(workspaceChatItem).toHaveCount(1);
      await workspaceChatItem.click();
      await expect(appWindow).toHaveURL(
        new RegExp(
          `#/inbox/${chatSmokeWorkspace.id}/${chatSmokeWorkspace.group_id}/${chatSmokeWorkspaceChat.id}$`
        )
      );
      const conversation = content.getByRole("region", { name: "Conversation" });
      const editor = conversation.getByRole("textbox", { name: "AI prompt" });

      await editor.fill("Preserve this draft");
      await app.evaluate(async ({ clipboard, ClipboardItem, nativeImage }) => {
        const image = nativeImage.createFromBitmap(Buffer.from([0, 0, 255, 255]), {
          width: 1,
          height: 1,
        });
        const png = new Blob([new Uint8Array(image.toPNG())], { type: "image/png" });
        await clipboard.write([new ClipboardItem({ "image/png": png })]);
      });
      await editor.click({ button: "right" });
      await appWindow.getByRole("menuitem", { name: "Paste", exact: true }).click();
      await expect(
        conversation.getByRole("button", {
          name: "Remove clipboard-image.png",
          exact: true,
        })
      ).toBeVisible();
      await expect(editor).toHaveText("Preserve this draft");
      await conversation
        .getByRole("button", { name: "Remove clipboard-image.png", exact: true })
        .click();

      await installOsClipboardProbe(app);

      await editor.fill("Copy this");
      await writeOsClipboard(app, "before-copy");
      await openRichTextMenu(editor, 0, "Copy this".length);
      await conversation.getByRole("log").click({ position: { x: 32, y: 32 } });
      await expect(appWindow.getByRole("menu")).toHaveCount(0);
      await openRichTextMenuFromCurrentSelection(editor);
      await appWindow.getByRole("menuitem", { name: "Copy", exact: true }).click();
      expect(await waitForOsClipboard(app, "Copy this")).toBe("Copy this");

      await editor.fill("Cut this");
      await openRichTextMenu(editor, 0, "Cut this".length);
      await appWindow.getByRole("menuitem", { name: "Cut", exact: true }).click();
      expect(await waitForOsClipboard(app, "Cut this")).toBe("Cut this");
      await expect(editor).toHaveText("");

      await editor.fill("Paste ");
      await writeOsClipboard(app, "through Main");
      await openRichTextMenu(editor, "Paste ".length, "Paste ".length);
      await appWindow.getByRole("menuitem", { name: "Paste", exact: true }).click();
      await expect(editor).toHaveText("Paste through Main");

      await openRichTextMenu(editor, 0, "Paste".length);
      await appWindow.getByRole("menuitem", { name: "Select All" }).click();
      await appWindow.evaluate(
        () =>
          new Promise<void>((finish) => {
            requestAnimationFrame(() => requestAnimationFrame(() => finish()));
          })
      );
      await writeOsClipboard(app, "before-select-all-copy");
      await openRichTextMenuFromCurrentSelection(editor);
      await appWindow.getByRole("menuitem", { name: "Copy", exact: true }).click();
      expect(await waitForOsClipboard(app, "Paste through Main")).toBe(
        "Paste through Main"
      );

      await conversation
        .getByRole("button", { name: "Send message", exact: true })
        .click();
      const externalLink = conversation.getByRole("link", { name: "External docs" });
      await expect(externalLink).toBeVisible();
      await writeOsClipboard(app, "before-user-copy");
      await conversation
        .getByTestId("chat-user-bubble-content")
        .click({ button: "right" });
      await appWindow.getByRole("menuitem", { name: "Copy", exact: true }).click();
      expect(await waitForOsClipboard(app, "Paste through Main")).toBe(
        "Paste through Main"
      );
      expect(
        await appWindow.evaluate(() => {
          const initialBodyScrollLeft = document.body.scrollLeft;
          const initialRootScrollLeft = document.documentElement.scrollLeft;
          document.body.scrollLeft = 1;
          document.documentElement.scrollLeft = 1;
          return {
            initialBodyScrollLeft,
            initialRootScrollLeft,
            afterProbeBodyScrollLeft: document.body.scrollLeft,
            afterProbeRootScrollLeft: document.documentElement.scrollLeft,
          };
        })
      ).toEqual({
        initialBodyScrollLeft: 0,
        initialRootScrollLeft: 0,
        afterProbeBodyScrollLeft: 0,
        afterProbeRootScrollLeft: 0,
      });

      // The conversation can scroll its ancestors while the right button is
      // still down. The opening press must leave Copy usable.
      const bubble = conversation.getByTestId("chat-user-bubble-content");
      const copy = appWindow.getByRole("menuitem", { name: "Copy", exact: true });
      await writeOsClipboard(app, "before-scroll-copy");
      await bubble.hover();
      await appWindow.mouse.down({ button: "right" });
      try {
        await expect(copy).toBeVisible();
        await appWindow.evaluate(() =>
          document.body.dispatchEvent(new Event("scroll"))
        );
      } finally {
        await appWindow.mouse.up({ button: "right" });
      }
      await copy.click();
      expect(await waitForOsClipboard(app, "Paste through Main")).toBe(
        "Paste through Main"
      );

      await bubble.click({ button: "right" });
      await expect(copy).toBeVisible();
      await appWindow.keyboard.press("Escape");
      await expect(copy).toHaveCount(0);

      await bubble.click({ button: "right" });
      await expect(copy).toBeVisible();
      await appWindow.evaluate(() => window.dispatchEvent(new Event("blur")));
      await expect(copy).toHaveCount(0);

      // Make the document scrollable, then wheel outside the menu.
      const spacer = await appWindow.addStyleTag({
        content:
          "html { overflow: auto !important } body { min-height: 110vh !important }",
      });
      try {
        await bubble.click({ button: "right" });
        await expect(copy).toBeVisible();
        await appWindow.mouse.move(40, 40);
        await appWindow.mouse.wheel(0, 80);
        await expect(copy).toHaveCount(0);
        expect(await appWindow.evaluate(() => window.scrollY)).toBeGreaterThan(0);
      } finally {
        await spacer.evaluate((node) => {
          node.parentNode?.removeChild(node);
        });
      }

      await writeOsClipboard(app, "before-copy-link");
      await externalLink.click({ button: "right" });
      await appWindow.getByRole("menuitem", { name: "Copy Link" }).click();
      expect(await waitForOsClipboard(app, externalDocsUrl)).toBe(externalDocsUrl);

      await writeOsClipboard(app, "before-copy-message");
      await externalLink.click({ button: "right" });
      await appWindow.getByRole("menuitem", { name: "Copy message" }).click();
      expect(await waitForOsClipboard(app, assistantReplyMarkdown)).toBe(
        assistantReplyMarkdown
      );

      await writeOsClipboard(app, "before-assistant-copy");
      await conversation
        .getByText("const copiedThroughMain = true")
        .click({ button: "right" });
      await conversation.getByRole("log").click({ position: { x: 32, y: 32 } });
      await expect(appWindow.getByRole("menu")).toHaveCount(0);
      await conversation
        .getByText("const copiedThroughMain = true")
        .click({ button: "right" });
      await appWindow.getByRole("menuitem", { name: "Copy", exact: true }).click();
      expect(await waitForOsClipboard(app, assistantReplyMarkdown)).toBe(
        assistantReplyMarkdown
      );

      await writeOsClipboard(app, "before-assistant-selection-copy");
      await openTextSelectionMenu(
        conversation.getByText("Selectable assistant text"),
        0,
        "Selectable".length
      );
      await expect(
        appWindow.getByRole("menuitem", { name: "Copy", exact: true })
      ).toBeVisible();
      expect(
        await appWindow.evaluate(
          () =>
            CSS.highlights.has("comma-context-selection") ||
            new Promise<boolean>((done) => {
              const check = () => {
                if (!CSS.highlights.has("comma-context-selection")) return;
                observer.disconnect();
                done(true);
              };
              const observer = new MutationObserver(check);
              observer.observe(document.body, {
                attributes: true,
                attributeFilter: ["data-comma-context-selection"],
                subtree: true,
              });
              check();
            })
        )
      ).toBe(true);
      await appWindow.getByRole("menuitem", { name: "Copy", exact: true }).click();
      expect(await waitForOsClipboard(app, "Selectable")).toBe("Selectable");

      await writeOsClipboard(app, "before-code-copy");
      await conversation.getByRole("button", { name: "Copy code" }).click();
      expect(await waitForOsClipboard(app, "const copiedThroughMain = true")).toBe(
        "const copiedThroughMain = true"
      );
    } finally {
      await restoreOsClipboardProbe(app).catch(() => {});
      await apiStub.close();
    }
  }
);

async function openRichTextMenu(editor: Locator, start: number, end: number) {
  await editor.evaluate(
    (element, selection) => {
      const textNode = Array.from(element.childNodes).find(
        (node) => node.nodeType === Node.TEXT_NODE
      );
      if (!textNode) throw new Error("The rich editor has no text node.");
      const range = document.createRange();
      range.setStart(textNode, selection.start);
      range.setEnd(textNode, selection.end);
      const windowSelection = window.getSelection();
      windowSelection?.removeAllRanges();
      windowSelection?.addRange(range);
      element.dispatchEvent(
        new MouseEvent("contextmenu", {
          bubbles: true,
          cancelable: true,
          clientX: element.getBoundingClientRect().left + 12,
          clientY: element.getBoundingClientRect().top + 12,
        })
      );
    },
    { end, start }
  );
}

async function openRichTextMenuFromCurrentSelection(editor: Locator) {
  await editor.evaluate((element) => {
    element.dispatchEvent(
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: element.getBoundingClientRect().left + 12,
        clientY: element.getBoundingClientRect().top + 12,
      })
    );
  });
}

async function openTextSelectionMenu(target: Locator, start: number, end: number) {
  await target.evaluate(
    (element, selection) => {
      const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
      const textNodes: Text[] = [];
      let textNode = walker.nextNode();
      while (textNode) {
        textNodes.push(textNode as Text);
        textNode = walker.nextNode();
      }

      const pointAt = (offset: number) => {
        let remaining = offset;
        for (const node of textNodes) {
          if (remaining <= node.length) return { node, offset: remaining };
          remaining -= node.length;
        }
        throw new Error(`Selection offset ${offset} exceeds the target text.`);
      };
      const startPoint = pointAt(selection.start);
      const endPoint = pointAt(selection.end);
      const range = document.createRange();
      range.setStart(startPoint.node, startPoint.offset);
      range.setEnd(endPoint.node, endPoint.offset);
      const windowSelection = window.getSelection();
      windowSelection?.removeAllRanges();
      windowSelection?.addRange(range);
      element.dispatchEvent(
        new MouseEvent("contextmenu", {
          bubbles: true,
          cancelable: true,
          clientX: element.getBoundingClientRect().left + 12,
          clientY: element.getBoundingClientRect().top + 12,
        })
      );
    },
    { end, start }
  );
}

function installOsClipboardProbe(app: ElectronApplication) {
  return app.evaluate(({ clipboard }) => {
    const scope = globalThis as typeof globalThis & {
      contextMenuClipboardProbe?: {
        waitForText(expected: string): Promise<string>;
        restore(): void;
      };
    };
    const { write, writeText } = clipboard;
    const observers = new Set<() => void>();
    const notify = () => {
      for (const observe of observers) observe();
    };
    const probe = {
      async waitForText(expected: string) {
        const current = await clipboard.readText();
        if (current === expected) return current;
        return new Promise<string>((done) => {
          let settled = false;
          const observe = () => {
            void clipboard.readText().then((value) => {
              if (settled || value !== expected) return;
              settled = true;
              observers.delete(observe);
              done(value);
            });
          };
          observers.add(observe);
          observe();
        });
      },
      restore() {
        observers.clear();
        Reflect.deleteProperty(clipboard, "writeText");
        if (clipboard.writeText !== writeText) clipboard.writeText = writeText;
        Reflect.deleteProperty(clipboard, "write");
        if (clipboard.write !== write) clipboard.write = write;
        delete scope.contextMenuClipboardProbe;
      },
    };
    scope.contextMenuClipboardProbe = probe;
    clipboard.writeText = (async (...args: Parameters<typeof clipboard.writeText>) => {
      const result = await writeText.apply(clipboard, args);
      notify();
      return result;
    }) as typeof clipboard.writeText;
    clipboard.write = (async (...args: Parameters<typeof clipboard.write>) => {
      const result = await write.apply(clipboard, args);
      notify();
      return result;
    }) as typeof clipboard.write;
  });
}

function restoreOsClipboardProbe(app: ElectronApplication) {
  return app.evaluate(() =>
    (
      globalThis as typeof globalThis & {
        contextMenuClipboardProbe?: { restore(): void };
      }
    ).contextMenuClipboardProbe?.restore()
  );
}

function writeOsClipboard(app: ElectronApplication, text: string) {
  return app.evaluate(({ clipboard }, value) => clipboard.writeText(value), text);
}

function waitForOsClipboard(app: ElectronApplication, expected: string) {
  return app.evaluate(
    (_, target) =>
      (
        globalThis as typeof globalThis & {
          contextMenuClipboardProbe: {
            waitForText(expectedText: string): Promise<string>;
          };
        }
      ).contextMenuClipboardProbe.waitForText(target),
    expected
  );
}

test(
  "application menu navigates Comma and reflects shortcut and sidebar state",
  { tag: ["@mac", "@shared-app"] },
  async ({ sharedElectron }) => {
    const apiStub = await startChatSmokeStub();
    const { app, mainWindow: page, userDataDir } = sharedElectron;
    try {
      sharedElectron.useApi(apiStub.server);
      await sharedElectron.signIn({
        email: "context-menu@comma.local",
        userId: apiStub.userId,
      });
      await page.bringToFront();
      const nativeWindow = await app.browserWindow(page);
      // A desktop that keeps another app in front never gives the focus: the failed test's report names that app.
      await focusElectronWindow(app, nativeWindow);
      const item = (id: string) =>
        app.evaluate(({ Menu }, commandId) => {
          const entry = Menu.getApplicationMenu()?.getMenuItemById(commandId);
          return entry
            ? {
                enabled: entry.enabled,
                checked: entry.checked,
                accelerator: entry.accelerator,
                label: entry.label,
                icon: Boolean(entry.icon),
              }
            : null;
        }, id);
      const click = (id: string) => clickElectronMenuItem(app, { id });
      const applicationIdentity = await app.evaluate(({ app: electronApp, Menu }) => ({
        name: electronApp.getName(),
        labels: Menu.getApplicationMenu()!
          .items[0]!.submenu!.items.filter((entry) =>
            ["about", "hide", "quit"].includes(entry.role ?? "")
          )
          .map((entry) => entry.label),
        userData: electronApp.getPath("userData"),
      }));
      expect(applicationIdentity.name).toMatch(/^Comma(?: Staging| Dev)?$/);
      expect(await realpath(applicationIdentity.userData)).toBe(
        await realpath(userDataDir)
      );
      expect(applicationIdentity.labels).toHaveLength(3);
      for (const label of applicationIdentity.labels) {
        expect(label).toContain(applicationIdentity.name);
      }
      const devToolsOpen = () =>
        nativeWindow.evaluate((window) => window.webContents.isDevToolsOpened());
      const waitForDevToolsOpen = (expected: boolean) =>
        nativeWindow.evaluate((window, wantOpen) => {
          if (window.webContents.isDevToolsOpened() === wantOpen) {
            return window.webContents.isDevToolsOpened();
          }
          return new Promise<boolean>((done) => {
            const onChange = () => {
              if (window.webContents.isDevToolsOpened() !== wantOpen) return;
              cleanup();
              done(window.webContents.isDevToolsOpened());
            };
            const cleanup = () => {
              if (wantOpen) window.webContents.off("devtools-opened", onChange);
              else window.webContents.off("devtools-closed", onChange);
            };
            if (wantOpen) window.webContents.on("devtools-opened", onChange);
            else window.webContents.on("devtools-closed", onChange);
            if (window.webContents.isDevToolsOpened() === wantOpen) onChange();
          });
        }, expected);
      expect(await devToolsOpen()).toBe(false);
      await click("toggle-devtools");
      expect(await waitForDevToolsOpen(true)).toBe(true);
      await focusElectronWindow(app, nativeWindow);
      await click("toggle-devtools");
      expect(await waitForDevToolsOpen(false)).toBe(false);
      expect(
        (await waitForApplicationMenuItem(app, "go-inbox", { enabled: true })).enabled
      ).toBe(true);
      expect((await item("go-inbox"))?.icon).toBe(true);
      expect((await item("go-inbox"))?.label).toContain("G → I");
      const defaultGoSearchAccelerator = (await item("go-search"))?.accelerator ?? "";
      expect(defaultGoSearchAccelerator).toMatch(/(Super|Command|Meta)\+K/i);
      expect((await item("drive-upload"))?.enabled).toBe(false);
      const installedMenu = await app.evaluateHandle(({ Menu }) =>
        Menu.getApplicationMenu()
      );
      await click("go-inbox");
      await expect(page).toHaveURL(/#\/inbox/);
      await click("go-tasks");
      await expect(page).toHaveURL(/#\/tasks/);
      await click("go-comma-assistant");
      await expect(page).toHaveURL(/#\/$/);
      expect(
        await app.evaluate(
          ({ Menu }, installed) => Menu.getApplicationMenu() === installed,
          installedMenu
        )
      ).toBe(true);
      await installedMenu.dispose();
      await click("go-tasks");
      await expect(page).toHaveURL(/#\/tasks/);
      const before = Boolean((await item("toggle-right-sidebar"))?.checked);
      await click("toggle-right-sidebar");
      expect(
        (
          await waitForApplicationMenuItem(app, "toggle-right-sidebar", {
            checked: !before,
          })
        ).checked
      ).toBe(!before);
      await page.keyboard.press(
        process.platform === "darwin" ? "Meta+Alt+b" : "Control+Alt+b"
      );
      expect(
        (
          await waitForApplicationMenuItem(app, "toggle-right-sidebar", {
            checked: before,
          })
        ).checked
      ).toBe(before);
      await page.evaluate(() =>
        window.commaNative!.appPreferences.update({
          clientSettings: {
            appShortcutOverrides: {
              "go-search": {
                kind: "chord",
                stroke: {
                  code: "KeyJ",
                  modifiers: { meta: true, control: false, alt: false, shift: true },
                },
              },
            },
          },
        })
      );
      expect(
        (
          await waitForApplicationMenuItem(app, "go-search", {
            accelerator: "Super+Shift+J",
          })
        ).accelerator
      ).toBe("Super+Shift+J");
      await click("browser-new-tab");
      expect(
        (await waitForApplicationMenuItem(app, "browser-close-tab", { enabled: true }))
          .enabled
      ).toBe(true);
      await click("browser-close-tab");
      await click("go-shortcuts");
      await expect(page).toHaveURL(/category=keyboard-shortcuts/);
      // The shared app's application menu outlives the test: its accelerator is back at the default before it ends.
      await page.evaluate(() =>
        window.commaNative!.appPreferences.update({
          clientSettings: { appShortcutOverrides: {} },
        })
      );
      expect(
        (
          await waitForApplicationMenuItem(app, "go-search", {
            accelerator: defaultGoSearchAccelerator,
          })
        ).accelerator
      ).toBe(defaultGoSearchAccelerator);
      await hideElectronWindow(
        app,
        await app.evaluateHandle(
          ({ BrowserWindow }) => BrowserWindow.getFocusedWindow()!
        )
      );
      expect(
        (await waitForApplicationMenuItem(app, "record-start", { enabled: false }))
          .enabled
      ).toBe(false);
    } finally {
      await apiStub.close();
    }
  }
);
