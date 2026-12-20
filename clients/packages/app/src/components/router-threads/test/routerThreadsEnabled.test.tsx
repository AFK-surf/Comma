import { defaultCommaClientSettings } from "@comma/native-bridge";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { createTestCommaAuthValue } from "../../../test/productInboxProjectionHarness";
import { CommaAuthContext } from "../../auth-context";
import {
  CommaWebClientSettingsProvider,
  useCommaClientSettings,
} from "../../commaClientSettings";
import {
  FloatingRouterThreadProvider,
  HomeRouterThreadProvider,
  useRouterThreadHost,
  useRouterThreadScope,
  useRouterThreadsEnabled,
  useRouterThreadsFolded,
} from "../routerThreadHost";

afterEach(() => {
  cleanup();
  localStorage.clear();
});

const target = { conversationId: "cnv_router", groupId: "grp_1", workspaceId: "wsp_1" };

type Seen = {
  enabled: boolean;
  folded: boolean;
  host: ReturnType<typeof useRouterThreadHost>;
  scope: ReturnType<typeof useRouterThreadScope>;
};

/** What a Router chat surface reads of its threads, and the settings' `update`. */
function renderSurface({
  enabled,
  guest = false,
  kind = "home",
}: {
  enabled?: boolean;
  guest?: boolean;
  kind?: "home" | "floating";
}) {
  const seen: {
    current?: Seen;
    update?: ReturnType<typeof useCommaClientSettings>["update"];
  } = {};
  function Probe() {
    const host = useRouterThreadHost();
    seen.current = {
      enabled: useRouterThreadsEnabled(),
      folded: useRouterThreadsFolded(),
      host,
      scope: useRouterThreadScope(),
    };
    seen.update = useCommaClientSettings().update;
    return (
      <>
        <output data-testid="open-thread">{host?.request?.rootMessageId ?? ""}</output>
        <button onClick={() => host?.open("msg_root")} type="button">
          open
        </button>
      </>
    );
  }
  const settings =
    enabled === undefined
      ? defaultCommaClientSettings
      : { ...defaultCommaClientSettings, routerThreadsEnabled: enabled };
  render(
    <CommaWebClientSettingsProvider initialSettings={settings}>
      <CommaAuthContext.Provider
        value={{ ...createTestCommaAuthValue(), isGuest: guest }}
      >
        {kind === "home" ? (
          <HomeRouterThreadProvider target={target}>
            <Probe />
          </HomeRouterThreadProvider>
        ) : (
          <FloatingRouterThreadProvider onOpen={() => undefined} target={target}>
            <Probe />
          </FloatingRouterThreadProvider>
        )}
      </CommaAuthContext.Provider>
    </CommaWebClientSettingsProvider>
  );
  return seen;
}

describe("Router threads, a Debug setting", () => {
  it("are off by default: the Router chat shows every reply, and nothing hosts a thread", () => {
    expect(defaultCommaClientSettings.routerThreadsEnabled).toBe(false);
    for (const kind of ["home", "floating"] as const) {
      const seen = renderSurface({ kind });
      expect(seen.current).toEqual({
        enabled: false,
        folded: false,
        host: undefined,
        scope: "all",
      });
      cleanup();
    }
  });

  it("fold the Router chat's replies once turned on, never for a guest", () => {
    const seen = renderSurface({ enabled: true });
    expect(seen.current).toMatchObject({ enabled: true, folded: true, scope: "main" });
    expect(seen.current?.host?.kind).toBe("home");
    cleanup();

    const guest = renderSurface({ enabled: true, guest: true });
    expect(guest.current).toEqual({
      enabled: false,
      folded: false,
      host: undefined,
      scope: "all",
    });
  });

  it("close the open thread at once when turned off, and none is open when turned on again", async () => {
    const seen = renderSurface({ enabled: true });
    act(() => screen.getByRole("button", { name: "open" }).click());
    expect(screen.getByTestId("open-thread")).toHaveTextContent("msg_root");

    await act(() => seen.update!({ routerThreadsEnabled: false }));
    expect(seen.current).toEqual({
      enabled: false,
      folded: false,
      host: undefined,
      scope: "all",
    });
    expect(screen.getByTestId("open-thread")).toHaveTextContent("");

    await act(() => seen.update!({ routerThreadsEnabled: true }));
    expect(seen.current?.host?.kind).toBe("home");
    expect(seen.current?.host?.request).toBeUndefined();
    expect(seen.current?.host?.shown).toBeUndefined();
  });
});
