import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { render, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { TaskDocSnapshot, TaskFile, TaskFilesValue } from "@comma/core-client";
import type { CommaConversation } from "@comma/core/api-schemas";
import { cleanup } from "@testing-library/react";
import { TaskDetailsPanel } from "../TaskDetailsPanel";
import { DocImportPrompt } from "../DocImportPrompt";

const navigate = vi.hoisted(() => vi.fn());
vi.mock("@tanstack/react-router", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@tanstack/react-router")>()),
  useNavigate: () => navigate,
}));

const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

beforeEach(() => {
  setInteractionModality("pointer");
  navigate.mockReset();
});
// The dialogs these tests open are the page's: none outlives its test.
afterEach(cleanup);

const conversation = (status = "running") =>
  ({
    group_id: "g_collab",
    id: "cnv_t",
    kind: "agent_task",
    labels: [],
    status,
    title: "Q4 Launch",
  }) as unknown as CommaConversation;

const folderFile = (name: string, path: string): TaskFile => ({
  conversation_id: "cnv_t",
  task_title: "",
  message_id: "",
  seq: 0,
  index: 0,
  type: "file",
  file_name: name,
  mime_type: null,
  size: 2_048,
  created_at: 0,
  path,
});

const snapshot = (
  slug: string,
  title: string | null,
  removable: boolean
): TaskDocSnapshot => ({
  slug,
  provider: slug.startsWith("lark-") ? "lark" : "feishu",
  title,
  sourceUrl: `https://acme.feishu.cn/docx/${slug.split("-")[1]}`,
  importedBy: removable ? "user-1" : "user-9",
  importedAt: "2026-12-04T06:00:00Z",
  removable,
  file: folderFile(`doc-${slug}.md`, `/task/cnv_t/imports/doc-${slug}.md`),
});

const teamValue = (snapshots: TaskDocSnapshot[]): TaskFilesValue => ({
  status: "ready",
  files: [folderFile("brief.pdf", "/task/cnv_t/uploads/brief.pdf")],
  nextCursor: null,
  docImports: { host: false, snapshots },
});

async function renderPanel(
  value: TaskFilesValue,
  calls: (name: string, params: unknown) => unknown = () => null,
  status = "running"
) {
  const core = createScriptedCore({
    calls: (name, params) => (name === "taskFiles.list" ? value : calls(name, params)),
    values: (topic) => (topic.topic === "marks" ? { marks: {} } : undefined),
  });
  const onOpenFile = vi.fn();
  render(
    core.wrap(
      <TaskDetailsPanel
        conversation={conversation(status)}
        groupId="g_collab"
        onOpenFile={onOpenFile}
        open
      />
    )
  );
  await flush();
  await flush();
  return { core, onOpenFile };
}

it("shows a Team Task's document snapshots as read-only documents apart from its files, and opens one", async () => {
  const { onOpenFile } = await renderPanel(
    teamValue([snapshot("feishu-AbCdEf123456", "Q4 Launch Spec", true)])
  );
  const files = screen.getByTestId("task-panel-files");
  const [row] = within(files).getAllByTestId("task-panel-doc-snapshot");
  expect(row).toHaveTextContent("Q4 Launch Spec");
  expect(row).toHaveTextContent("Read-only");
  // The snapshot's file is not listed again by its raw name.
  expect(within(files).queryByText("doc-feishu-AbCdEf123456.md")).toBeNull();
  expect(within(files).getByText("brief.pdf")).toBeTruthy();

  await user().click(within(row!).getByRole("button", { name: "Open Q4 Launch Spec" }));
  expect(onOpenFile).toHaveBeenCalledWith(
    expect.objectContaining({ path: "/task/cnv_t/imports/doc-feishu-AbCdEf123456.md" })
  );
});

it("imports a pasted link only after the person confirms what it means, and says how to connect when they cannot", async () => {
  let refusal: unknown = {
    code: "doc_scope_missing",
    status: 403,
    detail: { scope: null },
  };
  const { core } = await renderPanel(teamValue([]), (name) => {
    if (name !== "collaborations.importDocSnapshot") return null;
    if (refusal) {
      const error = refusal;
      refusal = undefined;
      return Promise.reject(error);
    }
    return { path: "/task/cnv_t/imports/doc-feishu-AbCdEf123456.md", title: "Q4" };
  });
  await user().click(screen.getByTestId("task-panel-doc-import"));
  const dialog = await screen.findByTestId("doc-import-dialog");
  expect(within(dialog).getByTestId("doc-import-notice")).toHaveTextContent(
    "Only your own Feishu/Lark account reads this one document"
  );
  expect(within(dialog).getByTestId("doc-import-notice")).toHaveTextContent(
    "including people who join later"
  );
  const confirm = screen.getByRole("button", { name: /Import snapshot/ });
  expect(confirm).toBeDisabled();

  const field = within(dialog).getByRole("textbox");
  await user().type(field, "https://acme.feishu.cn/sheets/AbCdEf123456");
  expect(within(dialog).getByText(/Paste a Feishu or Lark document/)).toBeTruthy();
  expect(confirm).toBeDisabled();

  await user().clear(field);
  await user().type(field, "https://acme.feishu.cn/docx/AbCdEf123456");
  await user().click(confirm);
  await flush();
  // A scope the server could not name still reads as a missing permission, with the way to connect again.
  const failure = await screen.findByTestId("doc-import-failure");
  expect(failure).toHaveTextContent("missing a permission this document needs");
  await user().click(within(failure).getByRole("button", { name: "Open Plugins" }));
  expect(navigate).toHaveBeenCalledWith({ to: "/plugins" });

  await user().click(screen.getByTestId("task-panel-doc-import"));
  await user().type(
    within(await screen.findByTestId("doc-import-dialog")).getByRole("textbox"),
    "https://acme.feishu.cn/docx/AbCdEf123456"
  );
  await user().click(screen.getByRole("button", { name: /Import snapshot/ }));
  await flush();
  expect(core.sentTo("collaborations.importDocSnapshot")).toEqual([
    {
      group: "g_collab",
      task: "cnv_t",
      url: "https://acme.feishu.cn/docx/AbCdEf123456",
    },
    {
      group: "g_collab",
      task: "cnv_t",
      url: "https://acme.feishu.cn/docx/AbCdEf123456",
    },
  ]);
  // The dialog closes, its exit played out.
  await advance(1_000);
  expect(screen.queryByTestId("doc-import-dialog")).toBeNull();
  // The Files read again once the snapshot is in.
  expect(core.sentTo("taskFiles.list")).toHaveLength(2);
});

it("lets the importer or host remove a snapshot after asking, a closed Task's too, and offers no import there", async () => {
  const { core } = await renderPanel(
    teamValue([
      snapshot("feishu-AbCdEf123456", "Q4 Launch Spec", true),
      snapshot("lark-ZyXwVu654321", "Pricing FAQ", false),
    ]),
    (name) => (name === "collaborations.deleteDocSnapshot" ? null : null),
    "cancelled"
  );
  expect(screen.queryByTestId("task-panel-doc-import")).toBeNull();
  const [mine, theirs] = screen.getAllByTestId("task-panel-doc-snapshot");

  await user().click(within(theirs!).getByTestId("task-panel-doc-snapshot-menu"));
  let menu = await screen.findByRole("menu");
  expect(within(menu).queryByRole("menuitem", { name: "Remove" })).toBeNull();
  expect(within(menu).queryByRole("menuitem", { name: "Refresh snapshot" })).toBeNull();
  expect(within(menu).getByRole("menuitem", { name: "Open in Lark" })).toBeTruthy();
  await user().keyboard("{Escape}");

  await user().click(within(mine!).getByTestId("task-panel-doc-snapshot-menu"));
  menu = await screen.findByRole("menu");
  await user().click(within(menu).getByRole("menuitem", { name: "Remove" }));
  expect(await screen.findByText("Remove “Q4 Launch Spec”?")).toBeTruthy();
  expect(core.sentTo("collaborations.deleteDocSnapshot")).toEqual([]);
  await user().click(screen.getByRole("button", { name: /^Remove/ }));
  await flush();
  expect(core.sentTo("collaborations.deleteDocSnapshot")).toEqual([
    { group: "g_collab", task: "cnv_t", slug: "feishu-AbCdEf123456" },
  ]);
});

it("refreshes a snapshot from its link with the person's own sign-in", async () => {
  const { core } = await renderPanel(
    teamValue([snapshot("feishu-AbCdEf123456", "Q4 Launch Spec", false)]),
    (name) =>
      name === "collaborations.importDocSnapshot"
        ? { path: "/task/cnv_t/imports/doc-feishu-AbCdEf123456.md", title: "Q4" }
        : null
  );
  const [row] = screen.getAllByTestId("task-panel-doc-snapshot");
  await user().click(within(row!).getByTestId("task-panel-doc-snapshot-menu"));
  await user().click(
    within(await screen.findByRole("menu")).getByRole("menuitem", {
      name: "Refresh snapshot",
    })
  );
  await flush();
  expect(core.sentTo("collaborations.importDocSnapshot")).toEqual([
    {
      group: "g_collab",
      task: "cnv_t",
      url: "https://acme.feishu.cn/docx/AbCdEf123456",
    },
  ]);
});

it("offers a link written in the message, and imports it only from the dialog that says what it means", async () => {
  const core = createScriptedCore({
    calls: (name) =>
      name === "collaborations.importDocSnapshot"
        ? { path: "/task/cnv_t/imports/doc-lark-AbCdEf123456.md", title: "Q4" }
        : null,
  });
  const onDismiss = vi.fn();
  render(
    core.wrap(
      <DocImportPrompt
        conversationId="cnv_t"
        groupId="g_collab"
        link={{ url: "https://acme.larksuite.com/docx/AbCdEf123456", provider: "lark" }}
        onDismiss={onDismiss}
      />
    )
  );
  const prompt = screen.getByTestId("doc-import-prompt");
  expect(prompt).toHaveTextContent("Lark document link");
  await user().click(within(prompt).getByTestId("doc-import-prompt-import"));
  const dialog = await screen.findByTestId("doc-import-dialog");
  expect(within(dialog).getByTestId("doc-import-link")).toHaveTextContent(
    "https://acme.larksuite.com/docx/AbCdEf123456"
  );
  expect(core.sentTo("collaborations.importDocSnapshot")).toEqual([]);
  await user().click(screen.getByRole("button", { name: /Import snapshot/ }));
  await flush();
  expect(core.sentTo("collaborations.importDocSnapshot")).toEqual([
    {
      group: "g_collab",
      task: "cnv_t",
      url: "https://acme.larksuite.com/docx/AbCdEf123456",
    },
  ]);
  expect(onDismiss).toHaveBeenCalled();
});
