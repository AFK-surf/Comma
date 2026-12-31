import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { act, render, screen, within } from "@comma/test-utils/render";
import { Toaster, toast } from "@comma/ui/components/toast";
import userEvent from "@testing-library/user-event";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type {
  RepoSnapshot,
  RepoSnapshotChanges,
  RepoSnapshotPrPreview,
  TaskFilesValue,
} from "@comma/core-client";
import type { CommaConversation } from "@comma/core/api-schemas";
import { TaskDetailsPanel } from "../TaskDetailsPanel";

const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

beforeEach(() => setInteractionModality("pointer"));
afterEach(() => {
  act(() => toast.dismissAll());
  vi.restoreAllMocks();
});

const conversation = {
  group_id: "grp_host",
  id: "cnv_1",
  kind: "agent_task",
  labels: [],
  status: "running",
  title: "Ship the release",
} as unknown as CommaConversation;

const BASE_SHA = "3f9c2a1b7d4e6f8091a2b3c4d5e6f708192a3b4c";
const PROPOSAL = "a1b2c3d4".repeat(8);

const snapshot: RepoSnapshot = {
  slug: "acme__web-app",
  owner: "acme",
  repo: "web-app",
  ref: "main",
  baseSha: BASE_SHA,
  sizeBytes: 4_404_019,
  importedBy: "usr_lin",
  importedAt: "2026-12-04T05:00:00Z",
  file: {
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
  },
  removable: true,
};

const change: RepoSnapshotChanges = {
  changesPath: "/task/cnv_1/changes.tar.gz",
  deletedPath: null,
};

const team = (changes: RepoSnapshotChanges[]): TaskFilesValue => ({
  status: "ready",
  files: [],
  nextCursor: null,
  repoSnapshots: { workspaceId: "wsp_own", snapshots: [snapshot], changes },
});

const preview = (unshown: string[] = []): RepoSnapshotPrPreview => ({
  proposalSha256: PROPOSAL,
  owner: "acme",
  repo: "web-app",
  baseRef: "main",
  baseSha: BASE_SHA,
  additions: 2,
  deletions: 1,
  files: [
    {
      path: "src/billing/retry.ts",
      status: "modified",
      additions: 2,
      deletions: 1,
      binary: false,
      truncated: false,
      patch:
        "@@ -1,2 +1,3 @@\n const tries = 3;\n-retry(tries);\n+retry(tries, { backoff: true });\n+log(tries);\n",
    },
    ...unshown.map((path) => ({
      path,
      status: "added" as const,
      additions: null,
      deletions: null,
      binary: true,
      truncated: false,
      patch: null,
    })),
  ],
  unshown,
});

async function renderPanel(
  answer: TaskFilesValue,
  calls: (name: string, params: unknown) => unknown = () => null
) {
  const core = createScriptedCore({
    calls: (name, params) => (name === "taskFiles.list" ? answer : calls(name, params)),
    values: (topic) => (topic.topic === "marks" ? { marks: {} } : undefined),
  });
  render(
    core.wrap(
      <TaskDetailsPanel
        conversation={conversation}
        groupId="grp_host"
        onOpenFile={vi.fn()}
        open
      />
    )
  );
  await flush();
  await flush();
  return core;
}

/** The call's answer arrives and the dialog's motion ends. */
async function settle() {
  await flush();
  await flush();
  await advance(500);
  await flush();
}

const submit = () => screen.getByRole("button", { name: /Open PR with my account/ });

it("offers the review only where a sandbox returned a change to a snapshot", async () => {
  await renderPanel(team([]));
  expect(screen.getByTestId("task-panel-snapshot")).toBeInTheDocument();
  expect(screen.queryByTestId("task-panel-snapshot-pr")).toBeNull();
});

it("shows the server's diff and the CI notice, and opens what was reviewed with the person's own account", async () => {
  render(<Toaster />);
  const core = await renderPanel(team([change]), (name) => {
    if (name === "collaborations.previewRepoSnapshotPr") return preview();
    if (name === "collaborations.createRepoSnapshotPr")
      return {
        url: "https://github.com/acme/web-app/pull/42",
        number: 42,
        branch: "fix/billing-retry",
      };
    return null;
  });
  await user().click(screen.getByTestId("task-panel-snapshot-pr"));
  await settle();
  expect(core.sentTo("collaborations.previewRepoSnapshotPr")).toEqual([
    {
      group: "grp_host",
      task: "cnv_1",
      slug: "acme__web-app",
      baseSha: BASE_SHA,
      changes: change,
    },
  ]);
  const dialog = screen.getByTestId("repo-snapshot-pr-dialog");
  expect(within(dialog).getByTestId("repo-snapshot-pr-target")).toHaveTextContent(
    /acme\/web-app.*main.*3f9c2a1.*1 files.*\+2.*−1/
  );
  expect(within(dialog).getByTestId("repo-snapshot-pr-ci-notice")).toHaveTextContent(
    /your own GitHub account.*CI secrets/
  );
  expect(within(dialog).getByTestId("repo-snapshot-pr-file")).toHaveTextContent(
    "retry(tries, { backoff: true });"
  );
  expect(screen.queryByTestId("repo-snapshot-pr-unshown")).toBeNull();

  // A title is required; the branch starts named after the change and is checked as it is typed.
  expect(submit()).toBeDisabled();
  const branch = within(dialog).getByRole("textbox", { name: /New branch/ });
  expect(branch).toHaveValue("comma/changes-a1b2c3d4");
  await user().clear(branch);
  await user().type(branch, "main");
  expect(dialog).toHaveTextContent("The new branch cannot be main");
  await user().clear(branch);
  await user().type(branch, "fix/billing-retry");
  await user().type(
    within(dialog).getByRole("textbox", { name: /Title/ }),
    "Retry failed billing webhooks"
  );
  expect(submit()).toBeEnabled();
  await user().click(submit());
  await settle();
  expect(core.sentTo("collaborations.createRepoSnapshotPr")).toEqual([
    {
      group: "grp_host",
      task: "cnv_1",
      slug: "acme__web-app",
      baseSha: BASE_SHA,
      changes: change,
      proposalSha256: PROPOSAL,
      branch: "fix/billing-retry",
      title: "Retry failed billing webhooks",
      body: "",
    },
  ]);
  expect(screen.queryByTestId("repo-snapshot-pr-dialog")).toBeNull();
  const notice = await screen.findByTestId("repo-snapshot-pr-opened");
  expect(notice).toHaveTextContent("Pull request #42 opened");
  expect(within(notice).getByRole("button", { name: "Open PR" })).toBeVisible();
});

it("holds the pull request until the person confirms the files not shown whole", async () => {
  await renderPanel(team([change]), (name) =>
    name === "collaborations.previewRepoSnapshotPr"
      ? preview(["assets/logo.png"])
      : null
  );
  await user().click(screen.getByTestId("task-panel-snapshot-pr"));
  await settle();
  await user().type(screen.getByRole("textbox", { name: /Title/ }), "Update logo");
  const unshown = screen.getByTestId("repo-snapshot-pr-unshown");
  expect(unshown).toHaveTextContent("assets/logo.png");
  expect(submit()).toBeDisabled();
  await user().click(within(unshown).getByRole("checkbox"));
  expect(submit()).toBeEnabled();
});

it("reads the diff again when the change moved during the review, and opens nothing stale", async () => {
  let previews = 0;
  const core = await renderPanel(team([change]), (name) => {
    if (name === "collaborations.previewRepoSnapshotPr") {
      previews += 1;
      return { ...preview(), proposalSha256: (previews === 1 ? "a" : "b").repeat(64) };
    }
    if (name === "collaborations.createRepoSnapshotPr")
      throw { code: "proposal_changed", status: 409, message: "proposal_changed" };
    return null;
  });
  await user().click(screen.getByTestId("task-panel-snapshot-pr"));
  await settle();
  await user().type(screen.getByRole("textbox", { name: /Title/ }), "Retry");
  await user().click(submit());
  await settle();
  const failure = screen.getByTestId("repo-snapshot-pr-failure");
  expect(failure).toHaveTextContent("modified during your review");
  expect(submit()).toBeDisabled();
  await user().click(within(failure).getByRole("button", { name: "Reload diff" }));
  await settle();
  expect(core.sentTo("collaborations.previewRepoSnapshotPr")).toHaveLength(2);
  expect(screen.queryByTestId("repo-snapshot-pr-failure")).toBeNull();
  expect(submit()).toBeEnabled();
});

it("sends a person with no GitHub connection to connect their own", async () => {
  await renderPanel(team([change]), (name) => {
    if (name === "collaborations.previewRepoSnapshotPr") return preview();
    if (name === "collaborations.createRepoSnapshotPr")
      throw {
        code: "github_not_connected",
        status: 409,
        message: "github_not_connected",
      };
    return null;
  });
  await user().click(screen.getByTestId("task-panel-snapshot-pr"));
  await settle();
  await user().type(screen.getByRole("textbox", { name: /Title/ }), "Retry");
  await user().click(submit());
  await settle();
  const failure = screen.getByTestId("repo-snapshot-pr-failure");
  expect(failure).toHaveTextContent("Connect GitHub in your own Team Workspace");
  expect(
    within(failure).getByRole("button", { name: "Connect GitHub" })
  ).toBeInTheDocument();
});

it("names the taken branch the person asked for, which the server's refusal does not name", async () => {
  await renderPanel(team([change]), (name) => {
    if (name === "collaborations.previewRepoSnapshotPr") return preview();
    if (name === "collaborations.createRepoSnapshotPr")
      throw { code: "branch_exists", status: 409, message: "branch_exists" };
    return null;
  });
  await user().click(screen.getByTestId("task-panel-snapshot-pr"));
  await settle();
  await user().type(screen.getByRole("textbox", { name: /Title/ }), "Retry");
  await user().click(submit());
  await settle();
  expect(screen.getByTestId("repo-snapshot-pr-failure")).toHaveTextContent(
    "Branch comma/changes-a1b2c3d4 already exists"
  );
});
