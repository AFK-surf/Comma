import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  BftApiError,
  createBftApi,
  swarmStillfailSchema,
  type BftSwarmStillfail,
} from "../src/api";
import { ApiContext, useApi } from "../src/resource";
import {
  DEFAULT_MONOID_ORIGIN,
  MONOID_CONNECT_CHANNEL,
  useMonoidConnect,
} from "../src/useMonoidConnect";

const emptyStillfailData: BftSwarmStillfail = swarmStillfailSchema.parse({
  project: { id: "prj_1", name: "Support Desk", role: "admin" },
  days: 30,
  stations: [],
  tasks: [],
  usage: [],
  takeover: {
    enabled: false,
    device_id: null,
    ready: false,
    station_ready: true,
  },
});

function createFakePopup() {
  return {
    closed: false,
    focus: vi.fn(),
    close: vi.fn(),
    postMessage: vi.fn(),
  };
}

function MonoidConnectHarness({
  org,
  project,
  first,
  onRetry,
}: {
  org: string;
  project: string;
  first: { state: "ready"; data: BftSwarmStillfail };
  onRetry: () => void;
}) {
  const api = useApi();
  const [line, setLine] = useState<string | null>(null);
  const mc = useMonoidConnect({
    org,
    projectId: project,
    teamName: first.data.project.name,
    stillfailData: first.data,
    canAct: first.data.project.role === "admin",
    onRefresh: onRetry,
  });

  if (mc.phase === "awaiting" || mc.phase === "linking") {
    const label =
      mc.phase === "linking"
        ? `Connecting to ${mc.offerTarget?.workspaceName ?? "Monoid"} on ${mc.offerTarget?.stationName ?? "Monoid"}`
        : "Finish in the Monoid window";
    return (
      <div>
        <span>{label}</span>
        {mc.phase === "awaiting" ? (
          <button onClick={() => mc.focusPopup()} type="button">
            Show window
          </button>
        ) : null}
        <button onClick={() => mc.cancelFlow()} type="button">
          Cancel
        </button>
      </div>
    );
  }

  if (line !== null) {
    return <div>{line}</div>;
  }

  return (
    <div>
      <button onClick={() => mc.startPopupConnect()} type="button">
        {mc.phase === "unavailable" ? "Try again" : "Connect Monoid"}
      </button>
      <button
        onClick={() => {
          mc.clearBlocked();
          void api.stillfailLine(org, project).then((made) => {
            setLine(made.line);
            if (made.device_id) mc.markCommandFlowStarted(made.device_id);
          });
        }}
        type="button"
      >
        Use a command instead
      </button>
      {mc.phase === "unavailable" ? (
        <p>
          Monoid's connect page didn't respond. Try again, or use a command instead.
        </p>
      ) : null}
    </div>
  );
}

function renderCard(api = createBftApi(), opts?: { org?: string; project?: string }) {
  const onRetry = vi.fn();
  const org = opts?.org ?? "acme";
  const project = opts?.project ?? "prj_1";
  const view = render(
    <ApiContext value={api}>
      <MonoidConnectHarness
        first={{ state: "ready", data: emptyStillfailData }}
        onRetry={onRetry}
        org={org}
        project={project}
      />
    </ApiContext>
  );
  return { api, onRetry, view };
}

describe("useMonoidConnect hello handshake timeout", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    cleanup();
  });

  it("falls back to unavailable after 12s without valid hello, ignores wrong origin/source/channel, keeps popup open, ignores late messages, and switches to command", async () => {
    const api = createBftApi();
    const attachSpy = vi.spyOn(api, "stillfailAttach");
    const lineSpy = vi.spyOn(api, "stillfailLine").mockResolvedValue({
      line: "comma wss://salix.example.test salix_conn_fallback_1",
      device_id: "dev_fallback_1",
    });
    const popup = createFakePopup();
    vi.spyOn(window, "open").mockReturnValue(popup as unknown as Window);

    renderCard(api);
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    // Wrong origin, wrong source, and wrong channel hello must not satisfy the handshake.
    act(() => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: "https://evil.example",
          source: popup as unknown as MessageEventSource,
          data: { channel: MONOID_CONNECT_CHANNEL, type: "hello" },
        })
      );
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: window,
          data: { channel: MONOID_CONNECT_CHANNEL, type: "hello" },
        })
      );
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup as unknown as MessageEventSource,
          data: { channel: "monoid.wrongChannel.v1", type: "hello" },
        })
      );
    });
    expect(popup.postMessage).not.toHaveBeenCalled();

    // Still awaiting 1ms before the 12s bound.
    act(() => {
      vi.advanceTimersByTime(11_999);
    });
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    // Reaching 12,000ms enters unavailable without closing the popup.
    act(() => {
      vi.advanceTimersByTime(1);
    });
    expect(
      screen.getByText(
        "Monoid's connect page didn't respond. Try again, or use a command instead."
      )
    ).toBeVisible();
    expect(screen.getByRole("button", { name: "Try again" })).toBeVisible();
    expect(screen.getByRole("button", { name: "Use a command instead" })).toBeVisible();
    expect(popup.close).not.toHaveBeenCalled();

    // Late hello and offer after timeout are strictly ignored.
    act(() => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup as unknown as MessageEventSource,
          data: { channel: MONOID_CONNECT_CHANNEL, type: "hello" },
        })
      );
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "offer",
            request_id: "req_late_1",
            token_hash: "e".repeat(64),
            workspace: { id: "ws_1", name: "Acme" },
            station: { id: "st_1", name: "studio-1" },
          },
        })
      );
    });
    expect(popup.postMessage).not.toHaveBeenCalled();
    expect(attachSpy).not.toHaveBeenCalled();

    // One-click fallback to manual command works cleanly.
    await act(async () => {
      fireEvent.click(screen.getByRole("button", { name: "Use a command instead" }));
      await Promise.resolve();
    });
    expect(lineSpy).toHaveBeenCalledWith("acme", "prj_1");
    expect(
      screen.getByText("comma wss://salix.example.test salix_conn_fallback_1")
    ).toBeVisible();
  });

  it("does not let invalid first offer or unsolicited connected/failed bypass the 12s timeout, and restarts timeout if direct offer attach fails without prior hello", async () => {
    const api = createBftApi();
    const attachSpy = vi
      .spyOn(api, "stillfailAttach")
      .mockRejectedValueOnce(new BftApiError(422, "invalid_token_hash", "Invalid"));
    const removeSpy = vi.spyOn(api, "removeStillfailStation");
    const popup1 = createFakePopup();
    const popup2 = createFakePopup();
    vi.spyOn(window, "open")
      .mockReturnValueOnce(popup1 as unknown as Window)
      .mockReturnValueOnce(popup2 as unknown as Window);

    renderCard(api);
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    // 1. Invalid offer (empty token_hash) replies refused but does NOT clear the 12s timeout.
    // Unsolicited connected/failed with no active request are ignored.
    act(() => {
      vi.advanceTimersByTime(3_000);
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup1 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "offer",
            request_id: "req_bad_first",
            token_hash: "",
          },
        })
      );
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup1 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "connected",
            device_id: "dev_unsolicited_1",
          },
        })
      );
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup1 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "failed",
            device_id: "dev_unsolicited_1",
          },
        })
      );
    });
    expect(popup1.postMessage).toHaveBeenCalledWith(
      {
        channel: MONOID_CONNECT_CHANNEL,
        type: "refused",
        code: "invalid_token_hash",
        request_id: "req_bad_first",
      },
      DEFAULT_MONOID_ORIGIN
    );
    expect(removeSpy).not.toHaveBeenCalled();
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    // Remaining 9s elapses -> still transitions to unavailable.
    act(() => {
      vi.advanceTimersByTime(9_000);
    });
    expect(
      screen.getByText(
        "Monoid's connect page didn't respond. Try again, or use a command instead."
      )
    ).toBeVisible();

    // 2. Direct valid offer without prior hello whose attach rejects restarts the 12s timeout.
    fireEvent.click(screen.getByRole("button", { name: "Try again" }));
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();
    await act(async () => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup2 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "offer",
            request_id: "req_direct_fail",
            token_hash: "a".repeat(64),
          },
        })
      );
      await Promise.resolve();
    });
    expect(attachSpy).toHaveBeenCalledTimes(1);
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    act(() => {
      vi.advanceTimersByTime(12_000);
    });
    expect(
      screen.getByText(
        "Monoid's connect page didn't respond. Try again, or use a command instead."
      )
    ).toBeVisible();
  });

  it("opens retries with distinct popup names so late messages from a timed-out window cannot hijack the new attempt", () => {
    const api = createBftApi();
    const attachSpy = vi.spyOn(api, "stillfailAttach");
    const popup1 = createFakePopup();
    const popup2 = createFakePopup();
    const openSpy = vi
      .spyOn(window, "open")
      .mockReturnValueOnce(popup1 as unknown as Window)
      .mockReturnValueOnce(popup2 as unknown as Window);

    renderCard(api);
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    act(() => {
      vi.advanceTimersByTime(12_000);
    });
    expect(screen.getByRole("button", { name: "Try again" })).toBeVisible();

    fireEvent.click(screen.getByRole("button", { name: "Try again" }));
    expect(openSpy).toHaveBeenCalledTimes(2);
    const firstName = openSpy.mock.calls[0]?.[1];
    const secondName = openSpy.mock.calls[1]?.[1];
    expect(typeof firstName).toBe("string");
    expect(typeof secondName).toBe("string");
    expect(firstName).not.toBe(secondName);

    // Late hello/offer from popup1 must not affect popup2's attempt.
    act(() => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup1 as unknown as MessageEventSource,
          data: { channel: MONOID_CONNECT_CHANNEL, type: "hello" },
        })
      );
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup1 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "offer",
            request_id: "req_old_popup",
            token_hash: "d".repeat(64),
          },
        })
      );
    });
    expect(popup1.postMessage).not.toHaveBeenCalled();
    expect(popup2.postMessage).not.toHaveBeenCalled();
    expect(attachSpy).not.toHaveBeenCalled();

    // Valid hello from popup2 succeeds normally.
    act(() => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup2 as unknown as MessageEventSource,
          data: { channel: MONOID_CONNECT_CHANNEL, type: "hello" },
        })
      );
    });
    expect(popup2.postMessage).toHaveBeenCalledWith(
      {
        channel: MONOID_CONNECT_CHANNEL,
        type: "ready",
        team: "Support Desk",
      },
      DEFAULT_MONOID_ORIGIN
    );
  });

  it("clears the handshake timeout once valid hello arrives so long human login stays awaiting and completes offer", async () => {
    const api = createBftApi();
    const attachSpy = vi.spyOn(api, "stillfailAttach").mockResolvedValue({
      server: "wss://salix.example.test",
      device_id: "dev_hello_ok_1",
    });
    const popup = createFakePopup();
    vi.spyOn(window, "open").mockReturnValue(popup as unknown as Window);

    renderCard(api);
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    // Valid hello arrives within 12s.
    act(() => {
      vi.advanceTimersByTime(3_000);
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup as unknown as MessageEventSource,
          data: { channel: MONOID_CONNECT_CHANNEL, type: "hello" },
        })
      );
    });
    expect(popup.postMessage).toHaveBeenCalledWith(
      {
        channel: MONOID_CONNECT_CHANNEL,
        type: "ready",
        team: "Support Desk",
      },
      DEFAULT_MONOID_ORIGIN
    );

    // 60s of human login/selection passes without truncating awaiting.
    act(() => {
      vi.advanceTimersByTime(60_000);
    });
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    // Offer arrives after 60s and completes registration normally.
    await act(async () => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "offer",
            request_id: "req_after_login",
            token_hash: "f".repeat(64),
            workspace: { id: "ws_1", name: "Acme" },
            station: { id: "st_1", name: "studio-1" },
          },
        })
      );
      await Promise.resolve();
    });

    expect(screen.getByText("Connecting to Acme on studio-1")).toBeVisible();
    expect(attachSpy).toHaveBeenCalledWith("acme", "prj_1", "f".repeat(64), null);
    expect(popup.postMessage).toHaveBeenCalledWith(
      {
        channel: MONOID_CONNECT_CHANNEL,
        type: "registered",
        server: "wss://salix.example.test",
        device_id: "dev_hello_ok_1",
        request_id: "req_after_login",
      },
      DEFAULT_MONOID_ORIGIN
    );
  });

  it("clears timeout on cancel/focus-close, returns to idle on silent popup close at 12s, and clears timer on org/project switch and unmount", () => {
    const api = createBftApi();
    const attachSpy = vi.spyOn(api, "stillfailAttach");
    const popup1 = createFakePopup();
    const popup2 = createFakePopup();
    const popup3 = createFakePopup();
    const popup4 = createFakePopup();
    const popup5 = createFakePopup();
    vi.spyOn(window, "open")
      .mockReturnValueOnce(popup1 as unknown as Window)
      .mockReturnValueOnce(popup2 as unknown as Window)
      .mockReturnValueOnce(popup3 as unknown as Window)
      .mockReturnValueOnce(popup4 as unknown as Window)
      .mockReturnValueOnce(popup5 as unknown as Window);

    const { onRetry, view } = renderCard(api);

    // 1. Cancel within 12s -> clears timer, stays idle past 12s, ignores late hello/offer.
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    act(() => {
      vi.advanceTimersByTime(4_000);
    });
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
    expect(popup1.close).toHaveBeenCalledTimes(1);
    expect(screen.getByRole("button", { name: "Connect Monoid" })).toBeVisible();

    act(() => {
      vi.advanceTimersByTime(15_000);
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup1 as unknown as MessageEventSource,
          data: { channel: MONOID_CONNECT_CHANNEL, type: "hello" },
        })
      );
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup1 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "offer",
            request_id: "req_after_cancel",
            token_hash: "c".repeat(64),
          },
        })
      );
    });
    expect(screen.getByRole("button", { name: "Connect Monoid" })).toBeVisible();
    expect(
      screen.queryByText(
        "Monoid's connect page didn't respond. Try again, or use a command instead."
      )
    ).toBeNull();
    expect(popup1.postMessage).not.toHaveBeenCalled();
    expect(attachSpy).not.toHaveBeenCalled();

    // 2. Popup closed + focus within 12s -> clears timer, stays idle, ignores late messages.
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    act(() => {
      vi.advanceTimersByTime(4_000);
      popup2.closed = true;
      window.dispatchEvent(new Event("focus"));
    });
    expect(screen.getByRole("button", { name: "Connect Monoid" })).toBeVisible();

    act(() => {
      vi.advanceTimersByTime(15_000);
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup2 as unknown as MessageEventSource,
          data: { channel: MONOID_CONNECT_CHANNEL, type: "hello" },
        })
      );
    });
    expect(screen.getByRole("button", { name: "Connect Monoid" })).toBeVisible();
    expect(
      screen.queryByText(
        "Monoid's connect page didn't respond. Try again, or use a command instead."
      )
    ).toBeNull();
    expect(popup2.postMessage).not.toHaveBeenCalled();

    // 3. Silent popup close without focus event -> at 12s returns to idle, NOT unavailable.
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    act(() => {
      vi.advanceTimersByTime(4_000);
      popup3.closed = true;
      vi.advanceTimersByTime(8_000);
    });
    expect(screen.getByRole("button", { name: "Connect Monoid" })).toBeVisible();
    expect(
      screen.queryByText(
        "Monoid's connect page didn't respond. Try again, or use a command instead."
      )
    ).toBeNull();

    // 4. Switching org/project clears timer and rejects messages from prior scope.
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    view.rerender(
      <ApiContext value={api}>
        <MonoidConnectHarness
          first={{ state: "ready", data: emptyStillfailData }}
          onRetry={onRetry}
          org="acme"
          project="prj_2"
        />
      </ApiContext>
    );
    act(() => {
      vi.advanceTimersByTime(15_000);
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup4 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "offer",
            request_id: "req_other_project",
            token_hash: "b".repeat(64),
          },
        })
      );
    });
    expect(screen.getByRole("button", { name: "Connect Monoid" })).toBeVisible();
    expect(
      screen.queryByText(
        "Monoid's connect page didn't respond. Try again, or use a command instead."
      )
    ).toBeNull();
    expect(attachSpy).not.toHaveBeenCalled();

    // 5. Unmount clears pending timeout cleanly.
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    view.unmount();
    act(() => {
      vi.advanceTimersByTime(15_000);
    });
    expect(popup5.close).not.toHaveBeenCalled();
    expect(attachSpy).not.toHaveBeenCalled();
  });

  it("restarts 12s timeout after current-device failed on direct offer without hello, but keeps awaiting without timeout when hello was received", async () => {
    const api = createBftApi();
    const attachSpy = vi
      .spyOn(api, "stillfailAttach")
      .mockResolvedValueOnce({
        server: "wss://salix.example.test",
        device_id: "dev_direct_registered_1",
      })
      .mockResolvedValueOnce({
        server: "wss://salix.example.test",
        device_id: "dev_hello_registered_2",
      });
    const removeSpy = vi
      .spyOn(api, "removeStillfailStation")
      .mockResolvedValue({ notice: "Removed." });
    const popup1 = createFakePopup();
    const popup2 = createFakePopup();
    vi.spyOn(window, "open")
      .mockReturnValueOnce(popup1 as unknown as Window)
      .mockReturnValueOnce(popup2 as unknown as Window);

    renderCard(api);

    // 1. Direct offer without hello -> attach resolves (registered) -> current-device failed
    //    restarts bounded 12s timeout and transitions to unavailable at 11_999 + 1 ms.
    fireEvent.click(screen.getByRole("button", { name: "Connect Monoid" }));
    await act(async () => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup1 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "offer",
            request_id: "req_direct_reg_1",
            token_hash: "a".repeat(64),
            workspace: { id: "ws_1", name: "Acme" },
            station: { id: "st_1", name: "studio-1" },
          },
        })
      );
      await Promise.resolve();
    });
    expect(attachSpy).toHaveBeenCalledTimes(1);
    expect(screen.getByText("Connecting to Acme on studio-1")).toBeVisible();

    await act(async () => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup1 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "failed",
            device_id: "dev_direct_registered_1",
          },
        })
      );
      await Promise.resolve();
    });
    expect(removeSpy).toHaveBeenCalledWith("acme", "prj_1", "dev_direct_registered_1", {
      pendingOnly: true,
    });
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    act(() => {
      vi.advanceTimersByTime(11_999);
    });
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    act(() => {
      vi.advanceTimersByTime(1);
    });
    expect(
      screen.getByText(
        "Monoid's connect page didn't respond. Try again, or use a command instead."
      )
    ).toBeVisible();

    // 2. Valid hello -> offer -> registered -> current-device failed
    //    must NOT re-arm the timeout: 60s later still stays awaiting.
    fireEvent.click(screen.getByRole("button", { name: "Try again" }));
    act(() => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup2 as unknown as MessageEventSource,
          data: { channel: MONOID_CONNECT_CHANNEL, type: "hello" },
        })
      );
    });
    await act(async () => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup2 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "offer",
            request_id: "req_hello_reg_2",
            token_hash: "b".repeat(64),
            workspace: { id: "ws_2", name: "Beta" },
            station: { id: "st_2", name: "studio-2" },
          },
        })
      );
      await Promise.resolve();
    });
    expect(attachSpy).toHaveBeenCalledTimes(2);
    expect(screen.getByText("Connecting to Beta on studio-2")).toBeVisible();

    await act(async () => {
      window.dispatchEvent(
        new MessageEvent("message", {
          origin: DEFAULT_MONOID_ORIGIN,
          source: popup2 as unknown as MessageEventSource,
          data: {
            channel: MONOID_CONNECT_CHANNEL,
            type: "failed",
            device_id: "dev_hello_registered_2",
          },
        })
      );
      await Promise.resolve();
    });
    expect(removeSpy).toHaveBeenCalledWith("acme", "prj_1", "dev_hello_registered_2", {
      pendingOnly: true,
    });
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();

    act(() => {
      vi.advanceTimersByTime(60_000);
    });
    expect(screen.getByText("Finish in the Monoid window")).toBeVisible();
  });
});
