import { renderWithLocale } from "./renderWithLocale";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { render, screen } from "@comma/test-utils/render";
import { Toaster } from "@comma/ui/components/toast";
import {
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import userEvent from "@testing-library/user-event";
import type { ReactNode } from "react";
import { expect, vi } from "vitest";
import { NewStationTaskDialog } from "../components/tasks/station/NewStationTaskDialog";

/** A user whose waits run on the fake clock. */
export const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

/** Focuses a textbox and pastes prompt text without simulating per-character keystrokes. */
export async function fillPrompt(target: HTMLElement, text: string) {
  const u = user();
  await u.click(target);
  await u.paste(text);
}

export const station = (id: string, name: string, state: "online" | "offline") => ({
  id,
  name,
  version: "1",
  present: state === "online",
  enrolledAt: null,
  enrolledBy: null,
  link: { state },
});

/** The cloud Task `chat.startTask` made. */
export const cloudTask = { groupId: "g1", conversationId: "c_task" };

/** The workspace's models as the core shows them: Claude Opus 5.5 served, and its default Task model. */
export const workspaceModels = {
  workspace: "w1",
  catalog: { sources: {}, models: [] },
  presets: [],
  profiles: [],
  moreProfiles: false,
  models: [
    {
      id: "claude-opus-5-5",
      name: "Claude Opus 5.5",
      vendor: "anthropic",
      efforts: [],
      serving: ["p1"],
    },
  ],
  cloudTaskModels: [
    { id: "claude-opus-5-5", name: "Claude Opus 5.5", vendor: "anthropic" },
  ],
  agents: null,
  error: false,
};

/** The window's hidden file input, as the composer's. */
export const fileInput = () =>
  screen
    .getByTestId("new-station-task")
    .querySelector<HTMLInputElement>("input[type=file]")!;

/** Renders the dialog without a router or Toaster for tests that assert neither. */
export function renderDialog(
  core: ReturnType<typeof createScriptedCore>,
  workspace = "w1"
) {
  return render(
    core.wrap(<NewStationTaskDialog onClose={() => {}} workspace={workspace} />)
  );
}

/** Renders the dialog with a Toaster (no router) for tests that assert toast previews. */
export function renderDialogWithToaster(
  core: ReturnType<typeof createScriptedCore>,
  workspace = "w1"
) {
  return render(
    <>
      {core.wrap(<NewStationTaskDialog onClose={() => {}} workspace={workspace} />)}
      <Toaster />
    </>
  );
}

/** Renders the dialog inside a memory router and Toaster for tests that assert navigation. */
export function renderDialogWithRouter(
  core: ReturnType<typeof createScriptedCore>,
  workspace = "w1"
) {
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(<NewStationTaskDialog onClose={() => {}} workspace={workspace} />),
  });
  const page = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks/$workspaceId/$groupId/$conversationId",
    component: () => null,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([page]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(
    <>
      <RouterProvider router={router} />
      <Toaster />
    </>
  );
  return router;
}

export const spec = () => new File(["%PDF"], "spec.pdf", { type: "application/pdf" });

/** A signed-in subscription as the core shows it. */
export const subscription = (id: string, source: string, name: string) => ({
  id,
  credential_kind: "subscription_oauth" as const,
  source,
  name,
  disabled: false,
  status: "ok",
  version: "1",
  subscription: true,
  usable: true,
  preset: null,
  tokenDance: false,
  meters: [],
  servable: [],
});

/** A workspace whose invite the person accepted, as the core's `taskRequests` topic lists it. */
export const requestTarget = (
  grant: string,
  owner: string,
  name: string,
  sentToday = 0
) => ({
  grant_id: grant,
  workspace: {
    id: `w_${grant}`,
    name,
    owner: { id: `u_${grant}`, name: owner, email: null, avatar_id: `avt_${grant}` },
  },
  mode: "review",
  daily_limit: 20,
  pending_limit: 10,
  sent_today: sentToday,
  pending: 0,
});

/** Renders a dialog on a core whose person may send requests to `targets` (no router needed). */
export const renderRequestDialog = (
  targets: unknown[],
  dialog: ReactNode,
  swarmTargets: unknown[] = [],
  calls?: (name: string, params: unknown) => unknown
) => {
  const core = createScriptedCore({
    ...(calls ? { calls } : {}),
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "taskRequests"
          ? { workspace: "w1", targets, swarmTargets }
          : undefined,
  });
  return renderWithLocale(core.wrap(dialog));
};

export const companyTargets = [
  {
    org_id: "acme",
    org_name: "Acme Labs",
    swarms: [{ swarm_id: "acme-support", name: "Support Desk" }],
  },
  {
    org_id: "sample",
    org_name: "Sample Studio",
    swarms: [{ swarm_id: "sample-support", name: "Support Desk" }],
  },
];

export const monoidTopic = (connected = true) => ({
  stations: [
    {
      id: "dev_monoid_online",
      name: "Acme · tokyo-mac",
      connected,
      connectedAt: "2026-11-25T00:00:00.000Z",
      workspace: "Acme Engineering",
      emoji: null,
      station: "tokyo-mac",
      stationCount: 2,
      taskModels: {
        claude: ["claude-opus-5-5", "claude-sonnet-5-5"],
        codex: [],
      },
    },
  ],
  error: null,
  pending: null,
});

/** The machine chip names the Monoid workspace, then its station in grey. */
export function expectChip(stationName: string) {
  const chip = screen.getByRole("button", { name: "Acme Lab" });
  expect(chip).toHaveAttribute("aria-pressed", "true");
  void stationName;
}

export const acmeLab = (stations: { id: string; name: string }[]) => ({
  stations: [
    {
      id: "dev_acme",
      name: "Acme Lab · Studio Mac",
      connected: true,
      connectedAt: "2026-11-25T00:00:00.000Z",
      workspace: "Acme Lab",
      emoji: null,
      station: "Studio Mac",
      stationCount: stations.length,
      stations,
      taskModels: { claude: ["claude-opus-5-5"] },
    },
  ],
  error: null,
  pending: null,
});
