import { flush } from "@comma/test-utils/fake-clock";
import { render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { describe, expect, it } from "vitest";
import { useFollowWorkspace } from "../activeWorkspace";

const personal = {
  id: "ws_personal",
  groupId: "grp_p",
  name: "Personal",
  kind: "standard",
};
const team = { id: "ws_team", groupId: "grp_t", name: "Acme", kind: "team" };
const list = [personal, team];

function Follow({ workspaceId }: { workspaceId: string }) {
  useFollowWorkspace(workspaceId);
  return null;
}

/** Opens an address naming `workspaceId` while Personal is active; the selections it made. */
async function open(workspaceId: string) {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspace"
        ? {
            status: "ready",
            // As the core resolves a preference: the account's workspace, else the active one.
            workspace: list.find((w) => w.id === topic.prefer) ?? personal,
            ...(topic.prefer ? {} : { selected: true }),
          }
        : undefined,
  });
  render(core.wrap(<Follow workspaceId={workspaceId} />));
  await flush();
  return core.sentTo("workspace.select");
}

describe("an address that names a workspace", () => {
  it("makes the account's other workspace the active one", async () => {
    expect(await open("ws_team")).toEqual([{ workspace: "ws_team" }]);
  });

  it("changes nothing for the active workspace or one the account does not have", async () => {
    expect(await open("ws_personal")).toEqual([]);
    expect(await open("ws_elsewhere")).toEqual([]);
  });
});
