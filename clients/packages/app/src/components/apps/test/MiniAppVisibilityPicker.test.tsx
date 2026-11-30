import { render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { describe, expect, it } from "vitest";
import { MiniAppVisibilityPicker } from "../MiniAppVisibilityPicker";

function renderPicker(kind: "team" | "standard") {
  const workspace = { id: "wsp", groupId: "grp", name: "One", kind };
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspaces"
        ? { status: "ready", activeWorkspaceId: "wsp", workspaces: [workspace] }
        : topic.topic === "workspace"
          ? { status: "ready", selected: true, workspace }
          : undefined,
  });
  render(
    core.wrap(
      <MiniAppVisibilityPicker
        onChange={() => {}}
        value="workspace"
        workspaceId="wsp"
      />
    )
  );
}

describe("who can open a published app", () => {
  it("has no public link in a team workspace, and says why", async () => {
    renderPicker("team");
    expect(
      await screen.findByText("Public links aren't available in team workspaces.")
    ).toBeVisible();
    expect(screen.getByRole("radio", { name: "Workspace" })).toBeChecked();
    expect(screen.queryByRole("radio", { name: "Anyone with the link" })).toBeNull();
  });

  it("offers anyone with the link in a Personal workspace", async () => {
    renderPicker("standard");
    expect(
      await screen.findByRole("radio", { name: "Anyone with the link" })
    ).toBeInTheDocument();
  });
});
