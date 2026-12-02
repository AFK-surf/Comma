import type { WorkspacesValue } from "@comma/core/contract";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { render, screen, waitFor } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { expect, it } from "vitest";
import { LostWorkspaceDialog } from "../components/LostWorkspaceDialog";

// The team workspace the app worked in left the account: the core resolves none (`lost`), and the app says so until
// the person chooses their own workspace; nothing switches on its own.

const own = {
  id: "wsp_own",
  groupId: "grp_own",
  name: "Own",
  kind: "standard" as const,
};
const team = {
  id: "wsp_team",
  groupId: "grp_team",
  name: "Team",
  kind: "team" as const,
  orgName: "Acme",
};

function open(value: WorkspacesValue) {
  installNativeBridgeMock({ platform: "electron" });
  let current = value;
  const made: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "workspaces" ? current : undefined),
    calls: (name, params) => {
      made.push([name, params]);
      if (name === "workspace.select") {
        const { lost: _lost, ...rest } = current;
        current = {
          ...rest,
          activeWorkspaceId: (params as { workspace: string }).workspace,
        };
        core.changed("workspaces");
      }
      return null;
    },
  });
  render(core.wrap(<LostWorkspaceDialog />));
  return {
    user: userEvent.setup(),
    called: (name: string) => made.filter(([n]) => n === name).map(([, p]) => p),
  };
}

it("blocks, naming the organization, until the person switches to their own workspace", async () => {
  const t = open({
    status: "ready",
    activeWorkspaceId: null,
    workspaces: [own],
    lost: team,
  });
  const dialog = await screen.findByRole("dialog", { name: "Workspace unavailable" });
  expect(dialog).toHaveTextContent("You no longer have access to Acme.");
  expect(t.called("workspace.select")).toEqual([]);

  await t.user.click(
    screen.getByRole("button", { name: /Switch to personal workspace/ })
  );
  expect(t.called("workspace.select")).toEqual([{ workspace: own.id }]);
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
});

it("can be closed when the account has no workspace to offer instead", async () => {
  const t = open({
    status: "ready",
    activeWorkspaceId: null,
    workspaces: [],
    lost: team,
  });
  await screen.findByRole("dialog", { name: "Workspace unavailable" });
  await t.user.click(screen.getByRole("button", { name: /Close/ }));
  await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
  expect(t.called("workspace.select")).toEqual([]);
});

it("shows nothing while the workspace the app works in is there", () => {
  open({ status: "ready", activeWorkspaceId: team.id, workspaces: [own, team] });
  expect(screen.queryByRole("dialog")).toBeNull();
});
