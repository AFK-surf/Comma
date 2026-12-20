import { CommaI18nProvider } from "@comma/i18n/react";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  HomeRouterThreadProvider,
  useRouterThreadHost,
} from "../../router-threads/routerThreadHost";
import { HomeFirstPrinciples } from "../HomeFirstPrinciples";
import { RouterThreadsOn } from "../../../test/routerThreadsOn";

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

const target = { conversationId: "cnv_router", groupId: "grp_1", workspaceId: "wsp_1" };

/** Where the open thread would mount on each render: Home's rail beside the chat, or its drawer over it. */
const slots: string[] = [];

function SlotProbe() {
  const host = useRouterThreadHost();
  if (host?.request && host.slot) slots.push(host.slot.dataset.testid ?? "?");
  return (
    <button onClick={() => host?.open("root_1", { intent: "browse" })} type="button">
      open
    </button>
  );
}

describe("Home's thread slot", () => {
  it("opens the thread in the rail where the rail fits, never passing through the drawer", async () => {
    installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
    // Wide enough for the chat and the 380px thread (821px+), too narrow for Greeting beside both (1137px).
    vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(1000);
    render(
      <CommaI18nProvider>
        <RouterThreadsOn>
          <HomeRouterThreadProvider target={target}>
            <HomeFirstPrinciples
              items={[]}
              onExecute={vi.fn()}
              renderRouterChat={() => <SlotProbe />}
              workspaceId="wsp_1"
            />
          </HomeRouterThreadProvider>
        </RouterThreadsOn>
      </CommaI18nProvider>
    );
    await act(async () => {
      screen.getByRole("button", { name: "open" }).click();
    });
    expect(slots.length).toBeGreaterThan(0);
    expect(new Set(slots)).toEqual(new Set(["home-thread-dock"]));
  });
});
