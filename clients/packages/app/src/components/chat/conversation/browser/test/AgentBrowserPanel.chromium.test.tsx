import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { act, cleanup, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { AgentBrowserPanel } from "../AgentBrowserPanel";

afterEach(cleanup);

const binding = {
  agent_id: "agent",
  session_id: "session",
  status: "ready",
  control: "agent" as const,
  busy: false,
  updated_at: "2026-09-28T00:00:00.000000Z",
};

const tabs = [
  {
    tab_id: "tab-1",
    title: "App Store Connect",
    url: "https://appstoreconnect.apple.com/login?targetUrl=%2Faccess%2Fintegrations%2Fapi&auth=1",
  },
  {
    tab_id: "tab-2",
    title: "Apple Developer",
    url: "https://developer.apple.com/account",
  },
];

const TINY_JPEG_B64 =
  "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCAAQABADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDi6KKK+ZP3E//Z";

function createBrowserCore(options: { controlling: boolean; status: string }) {
  return createScriptedCore({
    values: (topic) =>
      topic.topic === "browserView"
        ? {
            tabs,
            tab: "tab-1",
            status: options.status,
            controlling: options.controlling,
            error: null,
            pending: false,
            frame: { seq: 1, data: TINY_JPEG_B64, width: 1280, height: 720 },
          }
        : undefined,
    calls: () => null,
  });
}

describe("AgentBrowserPanel browser geometry", () => {
  it("aligns top toolbar controls at 28px/r6 across inline, docked, and floating places", async () => {
    await page.viewport(960, 640);

    for (const place of ["inline", "docked", "floating"] as const) {
      cleanup();
      const core = createBrowserCore({ controlling: false, status: "waiting" });
      render(
        core.wrap(
          <div className="w-[640px] p-4">
            <AgentBrowserPanel
              binding={binding}
              id={`browser-${place}`}
              onPlace={() => {}}
              onRefresh={() => {}}
              place={place}
              workspaceId="workspace"
            />
          </div>
        )
      );

      const addressInput = page.getByRole("textbox", { name: "Address" });
      await expect.element(addressInput).toBeVisible();
      const addressGroup = addressInput.element().parentElement!;
      const addressRect = addressGroup.getBoundingClientRect();
      const addressCenterY = addressRect.top + addressRect.height / 2;

      const tabPicker = page.getByRole("button", { name: /Browser tab/ }).element();
      const takeControl = page.getByRole("button", { name: "Take control" }).element();
      const refresh = page.getByRole("button", { name: "Refresh" }).element();
      const popOrDock = page
        .getByRole("button", {
          name: place === "floating" ? "Dock to sidebar" : "Pop out",
        })
        .element();
      const more = page.getByRole("button", { name: "More browser actions" }).element();

      const controls = [addressGroup, tabPicker, takeControl, refresh, popOrDock, more];
      if (place === "floating") {
        controls.push(page.getByRole("button", { name: "Hide browser" }).element());
      }

      for (const el of controls) {
        const rect = el.getBoundingClientRect();
        expect(rect.height).toBeCloseTo(28, 1);
        expect(Number.parseFloat(getComputedStyle(el).borderTopLeftRadius)).toBeCloseTo(
          6,
          1
        );
        const centerY = rect.top + rect.height / 2;
        expect(Math.abs(centerY - addressCenterY)).toBeLessThanOrEqual(1);
      }
    }
  });

  it("aligns bottom paste bar input and icon buttons at 28px/r6 while controlling", async () => {
    await page.viewport(960, 640);
    const core = createBrowserCore({ controlling: true, status: "human" });
    render(
      core.wrap(
        <div className="w-[640px] p-4">
          <AgentBrowserPanel
            binding={binding}
            id="browser-controlling"
            onPlace={() => {}}
            onRefresh={() => {}}
            place="docked"
            workspaceId="workspace"
          />
        </div>
      )
    );

    const pasteInput = page.getByRole("textbox", {
      name: "Text to type in the browser",
    });
    await expect.element(pasteInput).toBeVisible();
    const pasteGroup = pasteInput.element().parentElement!;
    const pasteRect = pasteGroup.getBoundingClientRect();
    const pasteCenterY = pasteRect.top + pasteRect.height / 2;

    const sendButton = page.getByRole("button", { name: "Send text" }).element();
    const infoButton = page.getByRole("button", { name: "About sign-ins" }).element();

    for (const el of [pasteGroup, sendButton, infoButton]) {
      const rect = el.getBoundingClientRect();
      expect(rect.height).toBeCloseTo(28, 1);
      expect(Number.parseFloat(getComputedStyle(el).borderTopLeftRadius)).toBeCloseTo(
        6,
        1
      );
      const centerY = rect.top + rect.height / 2;
      expect(Math.abs(centerY - pasteCenterY)).toBeLessThanOrEqual(1);
    }
  });

  it("resets address bar scrollLeft to 0 and clears draft when control returns", async () => {
    await page.viewport(960, 640);
    const longUrl =
      "https://appstoreconnect.apple.com/login?targetUrl=%2Faccess%2Fintegrations%2Fapi%2Fkeys%2Fvery-long-segment-to-overflow-address-bar&auth=1";

    for (const mode of ["button", "external"] as const) {
      cleanup();
      let view: Record<string, unknown> = {
        tabs: [{ tab_id: "tab-1", title: "App Store Connect", url: longUrl }],
        tab: "tab-1",
        status: "human",
        controlling: true,
        error: null,
        pending: false,
        frame: { seq: 1, data: "", width: 1280, height: 720 },
      };
      const core = createScriptedCore({
        values: (topic) => (topic.topic === "browserView" ? view : undefined),
        calls: (name) => (name === "browserView.command" ? { closed: false } : null),
      });

      render(
        core.wrap(
          <div className="w-[480px] p-4">
            <AgentBrowserPanel
              binding={binding}
              id={`browser-scroll-${mode}`}
              onPlace={() => {}}
              onRefresh={() => {}}
              place="inline"
              workspaceId="workspace"
            />
          </div>
        )
      );

      const addressLocator = page.getByRole("textbox", { name: "Address" });
      await expect.element(addressLocator).toBeVisible();
      const input = addressLocator.element() as HTMLInputElement;
      input.focus();
      await userEvent.type(addressLocator, "&draft=tail");
      input.setSelectionRange(input.value.length, input.value.length);
      input.scrollLeft = input.scrollWidth;
      expect(input.scrollLeft).toBeGreaterThan(0);

      if (mode === "button") {
        await userEvent.click(page.getByRole("button", { name: "Return to agent" }));
      }

      act(() => {
        view = { ...view, controlling: false, status: "agent" };
        core.changed("browserView");
      });

      await expect
        .element(addressLocator)
        .toHaveValue(longUrl.replace(/^https?:\/\//, ""));
      expect(input.scrollLeft).toBe(0);
    }
  });
});
