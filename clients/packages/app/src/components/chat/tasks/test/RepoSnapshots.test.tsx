import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { render, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";
import { beforeEach, expect, it, vi } from "vitest";
import type { RepoSnapshot, TaskFile, TaskFilesValue } from "@comma/core-client";
import type { CommaConversation } from "@comma/core/api-schemas";
import { TaskDetailsPanel } from "../TaskDetailsPanel";

const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

beforeEach(() => setInteractionModality("pointer"));

const conversation = {
  group_id: "grp_host",
  id: "cnv_1",
  kind: "agent_task",
  labels: [],
  status: "running",
  title: "Ship the release",
} as unknown as CommaConversation;

const tarball: TaskFile = {
  conversation_id: "cnv_1",
  task_title: "",
  message_id: "",
  seq: 0,
  index: 0,
  type: "file",
  file_name: "repo-acme__web-app.tar.gz",
  mime_type: null,
  size: 4_404_019,
  created_at: 0,
  path: "/task/cnv_1/imports/repo-acme__web-app.tar.gz",
};

const snapshot = (removable: boolean): RepoSnapshot => ({
  slug: "acme__web-app",
  owner: "acme",
  repo: "web-app",
  ref: "main",
  baseSha: "3f9c2a1b7d4e6f8091a2b3c4d5e6f708192a3b4c",
  sizeBytes: 4_404_019,
  importedBy: "usr_lin",
  importedAt: "2026-12-04T05:00:00Z",
  file: tarball,
  removable,
});

const team = (snapshots: RepoSnapshot[]): TaskFilesValue => ({
  status: "ready",
  files: [],
  nextCursor: null,
  repoSnapshots: { workspaceId: "wsp_own", snapshots },
});

/** The call's answer arrives and the dialog's motion ends. */
async function settle() {
  await flush();
  await flush();
  await advance(500);
  await flush();
}

async function renderPanel(
  answer: TaskFilesValue,
  calls: (name: string, params: unknown) => unknown = () => null
) {
  const core = createScriptedCore({
    calls: (name, params) => (name === "taskFiles.list" ? answer : calls(name, params)),
    values: (topic) => (topic.topic === "marks" ? { marks: {} } : undefined),
  });
  const onOpenFile = vi.fn();
  render(
    core.wrap(
      <TaskDetailsPanel
        conversation={conversation}
        groupId="grp_host"
        onOpenFile={onOpenFile}
        open
      />
    )
  );
  await flush();
  await flush();
  return { core, onOpenFile };
}

it("shows a snapshot as one read-only row, opens its tarball, and refreshes it at its ref", async () => {
  const { core, onOpenFile } = await renderPanel(team([snapshot(false)]));
  const row = screen.getByTestId("task-panel-snapshot");
  expect(row).toHaveTextContent("acme/web-app");
  expect(row).toHaveTextContent("main");
  expect(row).toHaveTextContent("3f9c2a1");
  expect(row).toHaveTextContent("Read-only");
  expect(screen.queryByTestId("task-panel-file")).toBeNull();

  await user().click(within(row).getByRole("button", { name: /Open snapshot/ }));
  expect(onOpenFile).toHaveBeenCalledWith(tarball);

  // A member who did not import it may refresh it, not remove it.
  await user().click(within(row).getByTestId("task-panel-snapshot-menu"));
  expect(screen.queryByRole("menuitem", { name: "Remove snapshot" })).toBeNull();
  await user().click(screen.getByRole("menuitem", { name: "Refresh snapshot" }));
  await flush();
  expect(core.sentTo("collaborations.importRepoSnapshot")).toEqual([
    { group: "grp_host", task: "cnv_1", owner: "acme", repo: "web-app", ref: "main" },
  ]);
});

it("lets the importer or the host remove a snapshot", async () => {
  const { core } = await renderPanel(team([snapshot(true)]));
  await user().click(screen.getByTestId("task-panel-snapshot-menu"));
  await user().click(screen.getByRole("menuitem", { name: "Remove snapshot" }));
  await flush();
  expect(core.sentTo("collaborations.deleteRepoSnapshot")).toEqual([
    { group: "grp_host", task: "cnv_1", slug: "acme__web-app" },
  ]);
});

it("imports a repository's branch from the person's own Workspace once they confirm what it shares", async () => {
  const { core } = await renderPanel(team([]), (name) => {
    if (name === "coding.repos")
      return [
        { owner: "acme", name: "web-app", defaultBranch: "main", private: true },
        { owner: "acme", name: "api", defaultBranch: "trunk", private: true },
      ];
    if (name === "coding.branches") return ["main", "release/2.1"];
    return null;
  });
  await user().click(screen.getByTestId("task-panel-snapshot-import"));
  await flush();
  expect(core.sentTo("coding.repos")).toEqual([{ workspaceId: "wsp_own" }]);
  expect(core.sentTo("coding.branches")).toEqual([
    { workspaceId: "wsp_own", owner: "acme", name: "web-app" },
  ]);
  expect(screen.getByTestId("repo-snapshot-notice")).toHaveTextContent(
    /with none of your GitHub credentials.*including colleagues who join later/
  );
  expect(core.sentTo("collaborations.importRepoSnapshot")).toEqual([]);

  await user().click(screen.getByRole("button", { name: /Import snapshot/ }));
  await settle();
  expect(core.sentTo("collaborations.importRepoSnapshot")).toEqual([
    { group: "grp_host", task: "cnv_1", owner: "acme", repo: "web-app", ref: "main" },
  ]);
  expect(screen.queryByTestId("repo-snapshot-dialog")).toBeNull();
});

it("says to connect GitHub first, and what a refused import means", async () => {
  let refusal: { code: string; status: number } | null = null;
  await renderPanel(team([]), (name) => {
    if (name === "coding.repos")
      return [{ owner: "acme", name: "web-app", defaultBranch: "main", private: true }];
    if (name === "coding.branches") return ["main"];
    if (name === "collaborations.importRepoSnapshot" && refusal)
      throw Object.assign(new Error(refusal.code), refusal);
    return null;
  });
  await user().click(screen.getByTestId("task-panel-snapshot-import"));
  await flush();
  refusal = { code: "repository_too_large", status: 413 };
  await user().click(screen.getByRole("button", { name: /Import snapshot/ }));
  await settle();
  expect(screen.getByTestId("repo-snapshot-failure")).toHaveTextContent(
    "larger than 50 MB"
  );

  refusal = { code: "ref is not a branch, tag or commit", status: 400 };
  await user().click(screen.getByRole("button", { name: /Import snapshot/ }));
  await settle();
  expect(screen.getByTestId("repo-snapshot-failure")).toHaveTextContent(
    "Choose another branch"
  );

  refusal = { code: "github_not_connected", status: 409 };
  await user().click(screen.getByRole("button", { name: /Import snapshot/ }));
  await settle();
  expect(screen.getByRole("dialog")).toHaveTextContent(
    "Connect GitHub in your Team Workspace first"
  );
  expect(screen.getByRole("button", { name: /Connect GitHub/ })).toBeInTheDocument();
});

it("says when a repository's branches could not be read, and reads them again on Retry", async () => {
  let failing = true;
  const { core } = await renderPanel(team([]), (name) => {
    if (name === "coding.repos")
      return [{ owner: "acme", name: "web-app", defaultBranch: null, private: true }];
    if (name === "coding.branches") {
      if (failing) throw Object.assign(new Error("github_failed"), { status: 502 });
      return ["main"];
    }
    return null;
  });
  await user().click(screen.getByTestId("task-panel-snapshot-import"));
  await settle();
  expect(screen.getByTestId("repo-snapshot-branches-failed")).toHaveTextContent(
    "Couldn't load this repository's branches."
  );
  expect(screen.getByRole("button", { name: /Import snapshot/ })).toBeDisabled();

  failing = false;
  await user().click(screen.getByRole("button", { name: "Retry" }));
  await settle();
  expect(core.sentTo("coding.branches")).toHaveLength(2);
  expect(screen.queryByTestId("repo-snapshot-branches-failed")).toBeNull();
  expect(screen.getByRole("button", { name: /Import snapshot/ })).toBeEnabled();
});

it("offers no import in a Task without snapshots to offer, and shows no empty Files section", async () => {
  await renderPanel({ status: "ready", files: [], nextCursor: null });
  expect(screen.queryByTestId("task-panel-files")).toBeNull();
  expect(screen.queryByTestId("task-panel-snapshot-import")).toBeNull();
});
