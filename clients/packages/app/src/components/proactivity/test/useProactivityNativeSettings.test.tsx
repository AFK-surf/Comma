import { flush } from "@comma/test-utils/fake-clock";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, render, screen, within } from "@comma/test-utils/render";
import type { ProactiveLocalRunState } from "@comma/native-bridge";
import userEvent from "@testing-library/user-event";
import { expect, it, vi } from "vitest";
import { createSettingsRegistry, SettingsDialog } from "@comma/ui/components/settings";
import { DeviceLocalCliSection } from "../../devices/useDeviceSettingsCategory";
import { defaultProactivitySettings } from "../proactivitySettingsTypes";
import { useProactivityNativeSettings } from "../useProactivityNativeSettings";
import { useProactivitySettingsCategory } from "../useProactivitySettingsCategory";
import type { LocalRunBridge } from "../useLocalRun";
import {
  allTools,
  fakeLocalRun,
  ready,
  scopeD1,
  scopeD2,
} from "../../../test/localRunFake";

const originD1 = {
  workspaceId: "ws_1",
  deviceId: "dev_1",
  userId: "lin@example.com",
  scopeEpoch: 1,
};

function Drafts({
  workspaceId,
  local,
}: {
  workspaceId: string;
  local: LocalRunBridge;
}) {
  const native = useProactivityNativeSettings({
    enabled: true,
    workspaceId,
    localRunBridge: local,
  });
  return (
    <ul>
      {native.readyDrafts?.map((draft) => (
        <li key={draft.draftId}>
          <button type="button" onClick={() => native.onOpenDraft?.(draft.draftId)}>
            {draft.title}
          </button>
        </li>
      ))}
    </ul>
  );
}

function Page({ local, enabled = true }: { local: LocalRunBridge; enabled?: boolean }) {
  const native = useProactivityNativeSettings({
    enabled,
    workspaceId: "ws_1",
    localRunBridge: local,
  });
  const category = useProactivitySettingsCategory({
    value: defaultProactivitySettings,
    runtime: undefined,
    supported: true,
    onChange: () => undefined,
    ...(native.localCli ? { localCli: native.localCli } : {}),
  });
  return (
    <>
      <SettingsDialog
        activeCategoryId={category.id}
        ariaLabel="Settings sections"
        closeLabel="Close settings"
        contentAriaLabel="Settings content"
        onClose={() => undefined}
        registry={createSettingsRegistry({
          groups: [{ id: "category", categories: [category] }],
        })}
        searchAriaLabel="Search settings"
        searchPlaceholder="Search"
      >
        {native.localCli ? <DeviceLocalCliSection localCli={native.localCli} /> : null}
      </SettingsDialog>
      {native.choiceDialog}
    </>
  );
}

type Drafts = {
  ok: boolean;
  drafts: {
    draftId: string;
    draftRev: number;
    rootKey: string;
    mailKey: string;
    title: string;
    expiresAtMs: number;
  }[];
};

const draft = (draftId: string, title: string) => ({
  draftId,
  draftRev: 1,
  rootKey: `root:${draftId}`,
  mailKey: `mail:${draftId}`,
  title,
  expiresAtMs: 0,
});

const row = (id: string) =>
  document.querySelector<HTMLElement>(`[data-setting-id="${id}"]`)!;
const toggle = (id: string) => within(row(id)).getByRole("switch");
const defaultToolTrigger = () =>
  within(row("proactivity.local-cli.choice")).getByRole("button", {
    name: /Default tool/i,
  });

async function openPage(local: ProactiveLocalRunState) {
  installNativeBridgeMock({
    platform: "electron",
    os: "macos",
    proactivity: {
      listDrafts: vi.fn(async () => ({ ok: true, drafts: [] })),
      previewDraft: vi.fn(async () => ({ ok: true })),
    },
  });
  const run = fakeLocalRun(local);
  const view = render(<Page local={run.bridge} />);
  await flush();
  return { ...run, view, user: userEvent.setup() };
}

it("shows only the drafts read for the workspace on screen, never a late answer for the one before", async () => {
  const answers: Record<string, (drafts: Drafts) => void> = {};
  const proactivity = {
    listDrafts: vi.fn(
      ({ workspaceId }: { workspaceId: string }) =>
        new Promise<Drafts>((resolve) => (answers[workspaceId] = resolve))
    ),
    previewDraft: vi.fn(async () => ({ ok: true })),
  };
  installNativeBridgeMock({ platform: "electron", os: "macos", proactivity });
  const local = fakeLocalRun({ scope: null }).bridge;

  const view = render(<Drafts workspaceId="ws-a" local={local} />);
  await flush();
  view.rerender(<Drafts workspaceId="ws-b" local={local} />);
  await flush();
  expect(proactivity.listDrafts).toHaveBeenLastCalledWith({ workspaceId: "ws-b" });

  await act(async () =>
    answers["ws-b"]!({ ok: true, drafts: [draft("d-b", "Billing PRD")] })
  );
  await act(async () =>
    answers["ws-a"]!({ ok: true, drafts: [draft("d-a", "Acme PRD")] })
  );
  expect(screen.getByText("Billing PRD")).toBeInTheDocument();
  expect(screen.queryByText("Acme PRD")).toBeNull();
  await userEvent.setup().click(screen.getByText("Billing PRD"));
  expect(proactivity.previewDraft).toHaveBeenCalledExactlyOnceWith({
    workspaceId: "ws-b",
    draftId: "d-b",
    draftRev: 1,
  });
});

it("draws this Mac's switches as Main has them, and each press names the scope drawn", async () => {
  const t = await openPage(ready(scopeD1));
  expect(t.bridge.refreshLocalRun).toHaveBeenCalledExactlyOnceWith(originD1);
  expect(toggle("proactivity.local-cli.claude")).toBeChecked();
  expect(toggle("proactivity.local-cli.agy")).toBeChecked();
  expect(toggle("proactivity.local-cli.cursor")).toBeDisabled();
  await t.user.click(toggle("proactivity.local-cli.claude"));
  expect(t.bridge.setLocalCliPreference).toHaveBeenCalledExactlyOnceWith({
    ...originD1,
    runtime: "claude",
    enabled: false,
  });
});

it("keeps a switch's late answer from the device Main has left off the device it is in now", async () => {
  const d1 = allTools.map((each) =>
    each.runtime === "codex" ? { ...each, enabled: false } : each
  );
  const t = await openPage(ready(scopeD1, { preferences: d1 }));
  const release = t.hold(t.bridge.setLocalCliPreference);
  await t.user.click(toggle("proactivity.local-cli.codex"));
  expect(toggle("proactivity.local-cli.codex")).toBeChecked();
  expect(toggle("proactivity.local-cli.codex")).toBeDisabled();

  await t.publish(ready(scopeD2, { preferences: d1 }));
  expect(toggle("proactivity.local-cli.codex")).not.toBeChecked();
  expect(toggle("proactivity.local-cli.codex")).toBeEnabled();
  await release({ ok: false, errorCode: "station_unavailable" });
  await flush();
  expect(row("proactivity.local-cli.codex")).not.toHaveTextContent(
    "Couldn’t save this change."
  );
  expect(toggle("proactivity.local-cli.codex")).not.toBeChecked();
  expect(toggle("proactivity.local-cli.codex")).toBeEnabled();
});

it("keeps a switch pressed for one account off the next one Main is in on this Mac", async () => {
  const t = await openPage(ready(scopeD1));
  const release = t.hold(t.bridge.setLocalCliPreference);
  await t.user.click(toggle("proactivity.local-cli.claude"));
  expect(toggle("proactivity.local-cli.claude")).not.toBeChecked();
  expect(toggle("proactivity.local-cli.claude")).toBeDisabled();

  await t.publish(
    ready({
      ...scopeD1,
      userId: "maya@example.com",
      userDisplay: "Maya Ito",
      scopeEpoch: 3,
    })
  );
  expect(toggle("proactivity.local-cli.claude")).toBeChecked();
  expect(toggle("proactivity.local-cli.claude")).toBeEnabled();
  await release({ ok: false, errorCode: "station_unavailable" });
  await flush();
  expect(row("proactivity.local-cli.claude")).not.toHaveTextContent(
    "Couldn’t save this change."
  );
  await t.user.click(toggle("proactivity.local-cli.codex"));
  expect(t.bridge.setLocalCliPreference).toHaveBeenLastCalledWith({
    ...originD1,
    userId: "maya@example.com",
    scopeEpoch: 3,
    runtime: "codex",
    enabled: false,
  });
});

it("shows this Mac's tools only while Main is in the workspace on screen", async () => {
  const t = await openPage(
    ready(
      { ...scopeD1, workspaceId: "ws_2" },
      { choice: { runtime: "claude", targetDir: "/sample/A" } }
    )
  );
  expect(
    document.querySelector('[data-setting-id="proactivity.local-cli.claude"]')
  ).toBeNull();
  expect(
    document.querySelector('[data-setting-id="proactivity.local-cli.choice"]')
  ).toBeNull();

  await t.publish(
    ready(scopeD1, { choice: { runtime: "claude", targetDir: "/sample/A" } })
  );
  expect(toggle("proactivity.local-cli.claude")).toBeChecked();
  expect(defaultToolTrigger()).toHaveTextContent("Claude Code");
  expect(row("proactivity.local-cli.folder")).toHaveTextContent("/sample/A");
});

it("says a switch did not save, in the scope it was pressed in", async () => {
  const t = await openPage(ready(scopeD1));
  t.bridge.setLocalCliPreference.mockResolvedValueOnce({
    ok: false,
    errorCode: "unavailable",
  });
  await t.user.click(toggle("proactivity.local-cli.claude"));
  await flush();
  expect(row("proactivity.local-cli.claude")).toHaveTextContent(
    "Couldn’t save this change. Try again."
  );
  expect(toggle("proactivity.local-cli.claude")).toBeChecked();
});

it("opens the local choose dialog on tool pick or folder change, saves with revision, and closes on scope change or leave", async () => {
  const t = await openPage(
    ready(scopeD1, {
      choice: { runtime: "claude", targetDir: "/sample/A" },
      revision: 11,
    })
  );
  // Picking another tool opens the local choose dialog with that tool preselected.
  await t.user.click(defaultToolTrigger());
  await t.user.click(screen.getByRole("option", { name: "Antigravity" }));
  const dialog = within(
    screen.getByRole("dialog", { name: "Run on Lin’s MacBook Pro" })
  );
  expect(dialog.getByRole("button", { name: /Coding tool/i })).toHaveTextContent(
    "Antigravity"
  );
  expect(dialog.getByText("/sample/A")).toBeInTheDocument();

  // Picking a new folder writes directly into local dialog state.
  await t.user.click(dialog.getByRole("button", { name: "Change…" }));
  await flush();
  expect(t.bridge.pickTargetDirectory).toHaveBeenCalledExactlyOnceWith(originD1);
  expect(dialog.getByText("/Users/lin/code/picked")).toBeInTheDocument();

  const release = t.hold(t.bridge.saveLocalCliChoice);
  await t.user.click(dialog.getByRole("button", { name: "Save" }));
  expect(t.bridge.saveLocalCliChoice).toHaveBeenCalledExactlyOnceWith({
    ...originD1,
    runtime: "agy",
    targetDir: "/Users/lin/code/picked",
    revision: 11,
  });

  // Switching device closes the local dialog and drops the late failure.
  await t.publish(ready(scopeD2));
  expect(screen.queryByRole("dialog", { name: /^Run on/ })).toBeNull();
  await release({ ok: false, errorCode: "station_unavailable" });
  await flush();
  expect(screen.queryByRole("dialog", { name: /^Run on/ })).toBeNull();
  expect(defaultToolTrigger()).toHaveTextContent("Ask on the next run");

  // Leaving Settings closes an open choose dialog.
  await t.user.click(defaultToolTrigger());
  await t.user.click(screen.getByRole("option", { name: "Codex" }));
  expect(
    screen.getByRole("dialog", { name: "Run on Lin’s Mac mini" })
  ).toBeInTheDocument();
  t.view.rerender(<Page local={t.bridge} enabled={false} />);
  expect(screen.queryByRole("dialog", { name: /^Run on/ })).toBeNull();
});

it("a grant names the station's revision of the snapshot that drew its control; a revoke names none", async () => {
  const codexOff = allTools.map((each) =>
    each.runtime === "codex" ? { ...each, enabled: false } : each
  );
  const t = await openPage(ready(scopeD1, { preferences: codexOff, revision: 11 }));
  await t.user.click(toggle("proactivity.local-cli.codex"));
  expect(t.bridge.setLocalCliPreference).toHaveBeenLastCalledWith({
    ...originD1,
    runtime: "codex",
    enabled: true,
    revision: 11,
  });
  await t.user.click(toggle("proactivity.local-cli.claude"));
  expect(t.bridge.setLocalCliPreference).toHaveBeenLastCalledWith({
    ...originD1,
    runtime: "claude",
    enabled: false,
  });
});

it("keeps the choose dialog open with an error when saveLocalCliChoice fails", async () => {
  const t = await openPage(
    ready(scopeD1, { choice: { runtime: "claude", targetDir: "/sample/A" } })
  );
  await t.user.click(
    within(row("proactivity.local-cli.folder")).getByRole("button", {
      name: "Change folder",
    })
  );
  t.bridge.saveLocalCliChoice.mockResolvedValueOnce({
    ok: false,
    errorCode: "stale_write",
  });
  await t.user.click(screen.getByRole("button", { name: "Save" }));
  await flush();
  expect(screen.getByRole("alert")).toHaveTextContent(
    "Couldn’t save this change. Try again."
  );
});

it("clears the remembered choice directly from Ask on the next run, including when remembered tool is off or no tools are offered", async () => {
  const choice = { runtime: "claude" as const, targetDir: "/Users/lin/code/acme-web" };
  // All tools turned off, yet a remembered choice still exists on Station.
  const allOff = allTools.map((each) => ({ ...each, enabled: false }));
  const t = await openPage(ready(scopeD1, { preferences: allOff, choice }));
  expect(
    document.querySelector('[data-setting-id="proactivity.local-cli.folder"]')
  ).toBeNull();
  const trigger = defaultToolTrigger();
  expect(trigger).toBeEnabled();
  await t.user.click(trigger);
  await t.user.click(screen.getByRole("option", { name: "Ask on the next run" }));
  expect(t.bridge.clearLocalCliChoice).toHaveBeenCalledExactlyOnceWith(originD1);
  expect(screen.queryByRole("dialog", { name: /^Run on/ })).toBeNull();
});

it("keeps Forget's late failure from the device Main has left off the device it is in now", async () => {
  const choice = { runtime: "claude" as const, targetDir: "/Users/lin/code/acme-web" };
  const t = await openPage(ready(scopeD1, { choice }));
  const release = t.hold(t.bridge.clearLocalCliChoice);
  await t.user.click(defaultToolTrigger());
  await t.user.click(screen.getByRole("option", { name: "Ask on the next run" }));
  expect(t.bridge.clearLocalCliChoice).toHaveBeenCalledExactlyOnceWith(originD1);
  await t.publish(ready(scopeD2, { choice }));
  await release({ ok: false, errorCode: "station_unavailable" });
  await flush();
  expect(row("proactivity.local-cli.choice")).not.toHaveTextContent("Couldn’t save");
});

it("clears a remembered choice projected as null by Station even when no tools are offered or another tool is on (B1)", async () => {
  // Case 1: agy was remembered then became unavailable; Station projects choice: null and no tools are offered.
  const onlyAgyUnavailable = allTools.map((each) => ({
    ...each,
    enabled: each.runtime === "agy",
    available: false,
  }));
  const t = await openPage(
    ready(scopeD1, { preferences: onlyAgyUnavailable, choice: null })
  );
  const trigger = defaultToolTrigger();
  expect(trigger).toBeEnabled();
  await t.user.click(trigger);
  await t.user.click(screen.getByRole("option", { name: "Ask on the next run" }));
  expect(t.bridge.clearLocalCliChoice).toHaveBeenCalledTimes(1);

  // Case 2: claude is enabled while agy is unavailable; Station projects choice: null.
  const claudeOnAgyUnavailable = allTools.map((each) => ({
    ...each,
    enabled: each.runtime === "claude" || each.runtime === "agy",
    available: each.runtime === "claude",
  }));
  await t.publish(
    ready(scopeD1, { preferences: claudeOnAgyUnavailable, choice: null })
  );
  await t.user.click(defaultToolTrigger());
  await t.user.click(screen.getByRole("option", { name: "Ask on the next run" }));
  expect(t.bridge.clearLocalCliChoice).toHaveBeenCalledTimes(2);
});

it("renders only the switches returned by a legacy 4-tool Station without adding Antigravity (S1)", async () => {
  const legacyFour = allTools.filter((each) => each.runtime !== "agy");
  await openPage(ready(scopeD1, { preferences: legacyFour }));
  for (const tool of ["claude", "codex", "cursor", "dsh"]) {
    expect(
      document.querySelector(`[data-setting-id="proactivity.local-cli.${tool}"]`)
    ).not.toBeNull();
  }
  expect(
    document.querySelector('[data-setting-id="proactivity.local-cli.agy"]')
  ).toBeNull();
});

it("shows loading and failed placeholders when choice is undefined, never pretending to be Ask on the next run", async () => {
  const t = await openPage({ scope: scopeD1, status: "reading" });
  expect(defaultToolTrigger()).toBeDisabled();
  expect(defaultToolTrigger()).toHaveTextContent("Loading…");
  expect(defaultToolTrigger()).not.toHaveTextContent("Ask on the next run");

  await t.publish({ scope: scopeD1, status: "failed" });
  expect(defaultToolTrigger()).toBeDisabled();
  expect(defaultToolTrigger()).toHaveTextContent("Unavailable");
  expect(defaultToolTrigger()).not.toHaveTextContent("Ask on the next run");
});
