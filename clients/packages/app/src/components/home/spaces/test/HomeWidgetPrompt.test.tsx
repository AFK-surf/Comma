// @vitest-environment jsdom
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { CommaAuthContext } from "../../../auth-context";
import { HomeDeskReminders } from "../../HomeDeskReminders";
import { createMemoryHomeLayout, homeLayoutKey } from "../homeLayoutAdapter";
import {
  emptyHomeLayout,
  homeDefaultSpaceId,
  type HomeWidgetRecord,
} from "../homeLayoutModel";
import { HomeWidgetPanel } from "../HomeWidgetPanel";
import { readWidgetDraft, writeWidgetDraft } from "../widgetDraft";
import { useWidgetFocus, writeWidgetFocus, type WidgetFocus } from "../widgetFocus";

vi.mock("../../../../session/react", () => ({
  useSessionHostController: () => ({ apiBaseUrl: "https://comma.test", lifecycle: {} }),
  useSessionLifecycleSnapshot: () => ({ principal: { userId: "u-1" } }),
}));

const WS = "ws_prompt_r3";
const USER = "user_prompt_r3";
const KEY = homeLayoutKey(WS, USER);

const WIDGET_ID = "hwg_prompt_1";

function makePromptWidget(): HomeWidgetRecord {
  return {
    id: WIDGET_ID,
    kind: "custom_ui",
    spaceId: homeDefaultSpaceId,
    size: "large",
    title: "Daily Brief",
    ui: {
      groupId: "g_prompt_1",
      part: {
        kind: "dynamic-ui",
        uiRef: "ui_prompt_1",
        contentId: "c_prompt_1",
        title: "Daily Brief",
        summary: "Morning summary",
        version: 4,
        conversationId: "home",
        messageId: "m_prompt_1",
        attachmentIndex: 0,
      },
      payload: {
        version: 4,
        state: {},
        view: {
          type: "surface",
          title: "Daily Brief",
          children: [
            {
              type: "row",
              children: [
                {
                  type: "button",
                  label: "Update widget",
                  action: { request: "Update this widget" },
                },
                {
                  type: "button",
                  label: "Refresh brief",
                  action: { request: "Refresh now" },
                },
              ],
            },
          ],
        },
      },
    },
  };
}

let latestFocus: WidgetFocus | undefined;

function FocusProbe({ focusKey }: { focusKey: string }) {
  latestFocus = useWidgetFocus(focusKey);
  return null;
}

afterEach(() => {
  cleanup();
  writeWidgetFocus(KEY, undefined);
  writeWidgetDraft(KEY, { text: "", spaceId: undefined });
  writeWidgetDraft(`${KEY}:${WIDGET_ID}`, { text: "", spaceId: undefined });
  latestFocus = undefined;
});

describe("Home widget DeclarativeUiView onPrompt draft namespace (R3 P0-1)", () => {
  it("writes to ${key}:${widget.id} (not bare key) from grid card on first click and repeat click in reply mode", async () => {
    const user = userEvent.setup();
    const widget = makePromptWidget();
    const adapter = createMemoryHomeLayout({
      ...emptyHomeLayout,
      workspaceId: WS,
      widgets: [widget],
    });

    render(
      <CommaI18nProvider locale="en">
        <CommaAuthContext.Provider value={{ userId: USER } as never}>
          <FocusProbe focusKey={KEY} />
          <HomeDeskReminders
            currentUserId={USER}
            items={[]}
            layout={adapter}
            onAsk={vi.fn()}
            tasks={[]}
            workspaceId={WS}
          />
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const updateBtn = await screen.findByRole("button", { name: "Update widget" });
    await act(async () => {
      await user.click(updateBtn);
    });

    expect(readWidgetDraft(`${KEY}:${WIDGET_ID}`).text).toBe("Update this widget");
    expect(readWidgetDraft(KEY).text).toBe("");
    expect(latestFocus).toMatchObject({ kind: "reply", widget: { id: WIDGET_ID } });

    // Already in reply-widget mode on the same card: clicking another prompt action updates the namespaced draft
    const refreshBtn = screen.getByRole("button", { name: "Refresh brief" });
    await act(async () => {
      await user.click(refreshBtn);
    });

    expect(readWidgetDraft(`${KEY}:${WIDGET_ID}`).text).toBe("Refresh now");
    expect(readWidgetDraft(KEY).text).toBe("");
    expect(latestFocus).toMatchObject({ kind: "reply", widget: { id: WIDGET_ID } });
  });

  it("writes to ${key}:${current.id} (not bare key) from HomeWidgetPanel on first click and repeat click in reply mode", async () => {
    const user = userEvent.setup();
    const widget = makePromptWidget();

    render(
      <CommaI18nProvider locale="en">
        <CommaAuthContext.Provider value={{ userId: USER } as never}>
          <FocusProbe focusKey={KEY} />
          <HomeWidgetPanel
            onOpenLink={vi.fn()}
            page={{
              id: WIDGET_ID,
              widget,
              workspaceId: WS,
            }}
          />
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const updateBtn = await screen.findByRole("button", { name: "Update widget" });
    await act(async () => {
      await user.click(updateBtn);
    });

    expect(readWidgetDraft(`${KEY}:${WIDGET_ID}`).text).toBe("Update this widget");
    expect(readWidgetDraft(KEY).text).toBe("");
    expect(latestFocus).toMatchObject({ kind: "reply", widget: { id: WIDGET_ID } });

    // Repeat click while already in reply mode on the same card
    const refreshBtn = screen.getByRole("button", { name: "Refresh brief" });
    await act(async () => {
      await user.click(refreshBtn);
    });

    expect(readWidgetDraft(`${KEY}:${WIDGET_ID}`).text).toBe("Refresh now");
    expect(readWidgetDraft(KEY).text).toBe("");
    expect(latestFocus).toMatchObject({ kind: "reply", widget: { id: WIDGET_ID } });
  });
});
