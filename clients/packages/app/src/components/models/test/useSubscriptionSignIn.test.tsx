import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { act, renderHook, waitFor } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import type { ReactNode } from "react";
import { useSubscriptionSignIn } from "../useSubscriptionSignIn";
import { useTokenDanceConnect } from "../useTokenDanceConnect";

beforeEach(() => {
  installNativeBridgeMock({ platform: "electron" });
});

describe("useSubscriptionSignIn on desktop", () => {
  it("waits on the core's loopback sign-in, naming the profile a re-authorization renews", async () => {
    const calls: [string, unknown][] = [];
    const profile = { id: "profile-codex", source: "codex" };
    const core = createScriptedCore({
      calls: (name, params) => {
        calls.push([name, params]);
        return profile;
      },
    });
    const completed = vi.fn();
    const { result } = renderHook(() => useSubscriptionSignIn("workspace", completed), {
      wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
    });
    await act(async () =>
      result.current.begin("codex", {
        device: true,
        reconnect: { account_id: "profile-codex", version: "v2" },
      })
    );
    await waitFor(() => expect(completed).toHaveBeenCalledWith(profile));
    expect(calls).toEqual([
      [
        "models.signIn.loopback",
        {
          workspace: "workspace",
          provider: "codex",
          account: "profile-codex",
          version: "v2",
        },
      ],
    ]);
  });

  it("uses the desktop loopback sign-in for Gemini subscriptions", async () => {
    const calls: [string, unknown][] = [];
    const profile = { id: "profile-gemini", source: "gemini" };
    const core = createScriptedCore({
      calls: (name, params) => {
        calls.push([name, params]);
        return profile;
      },
    });
    const completed = vi.fn();
    const { result } = renderHook(() => useSubscriptionSignIn("workspace", completed), {
      wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
    });
    await act(async () => result.current.begin("gemini", { device: false }));
    await waitFor(() => expect(completed).toHaveBeenCalledWith(profile));
    expect(calls).toEqual([
      [
        "models.signIn.loopback",
        {
          workspace: "workspace",
          provider: "gemini",
        },
      ],
    ]);
  });

  it("keeps the loopback sign-in alive across unmount and workspace clearing, and cancels on reset", async () => {
    const core = createScriptedCore({
      calls: () => new Promise(() => {}),
    });
    const completed = vi.fn();
    const { result, rerender, unmount } = renderHook(
      ({ ws }: { ws: string | undefined }) => useSubscriptionSignIn(ws, completed),
      {
        initialProps: { ws: "workspace" as string | undefined },
        wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
      }
    );
    await act(async () => result.current.begin("claude", { device: false }));
    expect(core.sentTo("models.signIn.loopback")).toHaveLength(1);

    // Switching Settings categories clears workspace without cancelling the listener.
    rerender({ ws: undefined });
    expect(core.cancelledTo("models.signIn.loopback")).toEqual([]);

    // Re-entering and unmounting (closing Settings) also leaves the listener open.
    rerender({ ws: "workspace" });
    await act(async () => result.current.begin("claude", { device: false }));
    unmount();
    expect(core.cancelledTo("models.signIn.loopback")).toEqual([]);

    // Explicit reset (backing out of the connect screen) cancels the listener.
    const second = renderHook(() => useSubscriptionSignIn("workspace", completed), {
      wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
    });
    await act(async () => second.result.current.begin("claude", { device: false }));
    act(() => second.result.current.reset());
    await waitFor(() =>
      expect(core.cancelledTo("models.signIn.loopback")).toHaveLength(1)
    );
  });
});

describe("useTokenDanceConnect on desktop", () => {
  it("keeps TokenDance loopback alive across unmount and cancels on reset", async () => {
    const core = createScriptedCore({
      calls: () => new Promise(() => {}),
    });
    const saved = vi.fn();
    const { result, rerender, unmount } = renderHook(
      ({ ws }: { ws: string | undefined }) =>
        useTokenDanceConnect(ws, "TokenDance", saved),
      {
        initialProps: { ws: "workspace" as string | undefined },
        wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
      }
    );
    act(() => result.current.start());
    expect(core.sentTo("models.tokenDance.connect")).toHaveLength(1);
    rerender({ ws: undefined });
    expect(core.cancelledTo("models.tokenDance.connect")).toEqual([]);
    unmount();
    expect(core.cancelledTo("models.tokenDance.connect")).toEqual([]);

    const second = renderHook(
      () => useTokenDanceConnect("workspace", "TokenDance", saved),
      {
        wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
      }
    );
    act(() => second.result.current.start());
    act(() => second.result.current.reset());
    await waitFor(() =>
      expect(core.cancelledTo("models.tokenDance.connect")).toHaveLength(1)
    );
  });
});
