import { act, screen, waitFor, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import type { ProviderWarning } from "@comma/core/contract";
import { Toaster } from "@comma/ui/components/toast";
import userEvent from "@testing-library/user-event";
import type { ReactNode } from "react";
import { afterEach, expect, it } from "vitest";
import { renderWithLocale } from "../../../test/renderWithLocale";
import { ParticipantStatusSlot } from "../../chat/thread/activity/ActivityLine";
import { ProviderWarningToast } from "../ProviderWarningToast";
import {
  requestedProviderReconnect,
  takeProviderReconnect,
} from "../providerReconnect";

const claude: ProviderWarning = {
  profileId: "pf_claude",
  provider: "claude",
  accountLabel: "lin@example.com",
  epoch: "a".repeat(64),
  dismissed: false,
};

function renderToast(
  first: ProviderWarning | null,
  kind = "standard",
  beside: ReactNode = null
) {
  let warning = first;
  const watched: unknown[] = [];
  const core = createScriptedCore({
    values: ({ topic, workspace }) => {
      if (topic === "workspace")
        return { status: "ready", workspace: { id: "ws-1", name: "Mine", kind } };
      if (topic !== "providerWarning") return undefined;
      watched.push(workspace);
      return warning;
    },
    calls: (name) => {
      if (name !== "providerWarning.dismiss" || !warning) return null;
      warning = { ...warning, dismissed: true };
      core.changed("providerWarning");
      return null;
    },
  });
  const view = renderWithLocale(
    core.wrap(
      <>
        <ProviderWarningToast />
        <Toaster />
        {beside}
      </>
    )
  );
  return {
    ...view,
    core,
    watched,
    show: (next: ProviderWarning | null) =>
      act(() => {
        warning = next;
        core.emit("providerWarning", next);
      }),
  };
}

const closed = ({ profileId, epoch }: ProviderWarning) => ({
  workspace: "ws-1",
  profileId,
  epoch,
});
const notice = () => screen.queryByTestId("provider-sign-in");

afterEach(() => {
  takeProviderReconnect();
  window.location.hash = "";
});

it("names the plan and its account, in the reader's language", async () => {
  const { switchLocale } = renderToast(claude);
  const shown = await screen.findByTestId("provider-sign-in");
  expect(shown).toHaveTextContent("Claude sign-in expired");
  expect(shown).toHaveTextContent("lin@example.com");
  switchLocale("zh-CN");
  await waitFor(() => expect(shown).toHaveTextContent("Claude 登录已过期"));
});

it("opens the plan's sign-in, and the notice is answered", async () => {
  const { core } = renderToast(claude);
  const shown = await screen.findByTestId("provider-sign-in");
  await userEvent.click(within(shown).getByRole("button", { name: "Sign in again" }));
  expect(window.location.hash).toBe("#/settings?category=models");
  expect(requestedProviderReconnect()).toEqual({
    workspace: "ws-1",
    profile: "pf_claude",
    source: "claude",
  });
  expect(core.sentTo("providerWarning.dismiss")).toEqual([closed(claude)]);
  await waitFor(() => expect(notice()).toBeNull());
});

it("stays closed for this sign-out, and shows the next", async () => {
  const { core, show } = renderToast(claude);
  const shown = await screen.findByTestId("provider-sign-in");
  await userEvent.click(within(shown).getByRole("button", { name: /close|dismiss/i }));
  await waitFor(() => expect(notice()).toBeNull());
  expect(core.sentTo("providerWarning.dismiss")).toEqual([closed(claude)]);
  expect(requestedProviderReconnect()).toBeUndefined();

  const next = { ...claude, epoch: "b".repeat(64) };
  show(next);
  const again = await screen.findByTestId("provider-sign-in");
  await userEvent.click(within(again).getByRole("button", { name: /close|dismiss/i }));
  expect(core.sentTo("providerWarning.dismiss")).toEqual([
    closed(claude),
    closed(next),
  ]);
});

it("stays when a chat signs in another plan", async () => {
  const { core } = renderToast(
    claude,
    "standard",
    <ParticipantStatusSlot
      participantStatus={{
        conversationId: "cnv_1",
        issue: "subscription_authentication_required",
        issueDetail: { source: "codex", profileId: "pf_codex" },
        participantId: "ptp_1",
        state: "error",
        status: "",
        updatedAt: 1,
      }}
    />
  );
  await screen.findByTestId("provider-sign-in");
  const stop = within(screen.getByTestId("participant-status-slot"));
  expect(stop.getByRole("alert")).toHaveTextContent("ChatGPT sign-in expired");
  await userEvent.click(stop.getByRole("button", { name: "Sign in again" }));
  expect(requestedProviderReconnect()).toEqual({
    workspace: "ws-1",
    profile: "pf_codex",
    source: "codex",
  });
  expect(core.sentTo("providerWarning.dismiss")).toEqual([]);
  expect(notice()).toBeVisible();
});

it("goes by itself once the plan is signed in again, without counting as closed", async () => {
  const { core, show } = renderToast(claude);
  await screen.findByTestId("provider-sign-in");
  show(null);
  await waitFor(() => expect(notice()).toBeNull());
  expect(core.sentTo("providerWarning.dismiss")).toEqual([]);
});

it("does not show one already closed, and asks nothing for a Team Workspace or a guest", async () => {
  const before = renderToast({ ...claude, dismissed: true });
  await waitFor(() => expect(before.watched).toEqual(["ws-1"]));
  expect(notice()).toBeNull();
  before.unmount();

  for (const kind of ["team", "guest"]) {
    const other = renderToast(claude, kind);
    await act(async () => {});
    act(() => void window.dispatchEvent(new Event("focus")));
    expect(other.watched).toEqual([]);
    expect(other.core.sentTo("providerWarning.refresh")).toEqual([]);
    expect(notice()).toBeNull();
    other.unmount();
  }
});

it("reads again when the window is focused", async () => {
  const { core } = renderToast(claude);
  await screen.findByTestId("provider-sign-in");
  act(() => void window.dispatchEvent(new Event("focus")));
  expect(core.sentTo("providerWarning.refresh")).toEqual([
    { workspace: "ws-1", minIntervalMs: 30_000 },
  ]);
});
