import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createBftApi, projectOverviewSchema } from "../src/api";
import { messages } from "../src/messages";
import { ProjectOverviewPage } from "../src/ProjectOverviewPage";
import { ApiContext } from "../src/resource";

afterEach(cleanup);

const overview = (kind: string) =>
  projectOverviewSchema.parse({
    project: {
      id: "prj_1",
      name: "Ops",
      slug: "ops",
      status: "active",
      created_at: "2026-12-01T00:00:00Z",
      created_by: "Maya",
      role: "admin",
      kind,
      operator_role_template: null,
    },
    usage: {
      conversation_count: 0,
      token_total: 0,
      refreshed_at: null,
      status: "ready",
    },
    recent_conversations: [],
    connected_providers: [],
    agents: { status: "ok", items: [], truncated: false },
  });

function renderPage(kind: string) {
  const api = createBftApi();
  vi.spyOn(api, "swarmWebsites").mockResolvedValue({
    status: "ok",
    items: [],
    total: 0,
  });
  render(
    <ApiContext value={api}>
      <ProjectOverviewPage
        onRetry={() => undefined}
        org="acme"
        overview={{ state: "ready", data: overview(kind) }}
        project="prj_1"
      />
    </ApiContext>
  );
}

describe("ProjectOverviewPage AI colleague mode", () => {
  it("offers it to the admin of a standard Swarm", () => {
    renderPage("standard");
    expect(
      screen.getByRole("button", { name: messages.operators.enable })
    ).toBeInTheDocument();
  });

  it("does not offer it on a privacy or CXO Swarm", () => {
    renderPage("privacy");
    expect(
      screen.queryByRole("button", { name: messages.operators.enable })
    ).toBeNull();
  });
});
