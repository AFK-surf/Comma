import { fireEvent, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { describe, expect, it } from "vitest";
import { TaskShareButton } from "../TaskShareButton";

const personal = {
  id: "ws_personal",
  groupId: "grp_p",
  name: "Personal",
  kind: "standard",
};
const team = { id: "ws_team", groupId: "grp_t", name: "Acme", kind: "team" };

/** Opens the share dialog of a Task of the active workspace. */
function openShare(active: typeof personal) {
  const workspaceId = active.id;
  const groupId = active.groupId;
  const subscribed: string[] = [];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspaces"
        ? {
            status: "ready",
            activeWorkspaceId: active.id,
            workspaces: [personal, team],
          }
        : topic.topic === "workspace"
          ? { status: "ready", selected: true, workspace: active }
          : topic.topic === "taskShare"
            ? { status: "ready", share: null }
            : undefined,
    onSubscribe: (topic) => subscribed.push(String(topic.topic)),
  });
  render(
    core.wrap(
      <TaskShareButton
        conversationId="cnv"
        groupId={groupId}
        title="Plan"
        workspaceId={workspaceId}
      />
    )
  );
  fireEvent.click(screen.getByRole("button", { name: "Share" }));
  return subscribed;
}

describe("a Task's public link", () => {
  it("is not offered for a team workspace's Task, which says why", async () => {
    const subscribed = openShare(team);
    expect(await screen.findByTestId("task-share-team-unavailable")).toHaveTextContent(
      "Public links aren't available in team workspaces."
    );
    expect(screen.queryByRole("button", { name: "Create public link" })).toBeNull();
    expect(subscribed).not.toContain("taskShare");
  });

  it("is offered for a Personal workspace's Task", async () => {
    const subscribed = openShare(personal);
    expect(
      await screen.findByRole("button", { name: "Create public link" })
    ).toBeVisible();
    expect(subscribed).toContain("taskShare");
    expect(screen.queryByTestId("task-share-team-unavailable")).toBeNull();
  });
});
