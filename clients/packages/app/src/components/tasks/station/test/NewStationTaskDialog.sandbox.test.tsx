import { renderWithLocale } from "../../../../test/renderWithLocale";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { act, cleanup, render, screen, within } from "@comma/test-utils/render";
import { Toaster, toast } from "@comma/ui/components/toast";
import {
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { afterEach, expect, it, vi } from "vitest";
import { NewStationTaskDialog } from "../NewStationTaskDialog";
import {
  fileInput,
  fillPrompt,
  renderDialog,
  station,
  subscription,
  user,
  workspaceModels,
} from "../../../../test/newStationTaskDialogHarness";

afterEach(() => {
  act(() => toast.dismissAll());
});

it("starts a coding session in a cloud sandbox with a repository, its base branch and a runtime, and shows its toast", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : undefined,
    calls: (name) => {
      if (name === "coding.repos")
        return [
          { owner: "acme", name: "web", defaultBranch: "main", private: false },
          { owner: "acme", name: "api", defaultBranch: "trunk", private: true },
        ];
      if (name === "coding.branches") return ["trunk", "release/2.1"];
      if (name === "coding.start") return { taskId: "cnv_code", groupId: "grp_1" };
      return null;
    },
  });
  const onClose = vi.fn();
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(<NewStationTaskDialog onClose={onClose} workspace="w1" />),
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
  await flush();

  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Code" }));
  await flush();
  // The account's repositories, recently pushed first; another is chosen, and its branches read.
  await user().click(screen.getByRole("button", { name: "Repository" }));
  await user().click(screen.getByRole("menuitemradio", { name: "acme/api" }));
  await flush();
  expect(core.sentTo("coding.branches")).toContainEqual({
    workspaceId: "w1",
    owner: "acme",
    name: "api",
  });
  await user().click(screen.getByRole("button", { name: "Base branch" }));
  await user().click(screen.getByRole("menuitemradio", { name: "from release/2.1" }));
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().hover(screen.getByRole("menuitem", { name: "Claude Code" }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "Claude Code" })).getByRole(
      "menuitemradio",
      { name: "Default" }
    )
  );
  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the flaky test"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("coding.start")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      text: "fix the flaky test",
      repo: { owner: "acme", name: "api", baseRef: "release/2.1" },
      model: { provider: "claude" },
    },
  ]);
  expect(router.state.location.pathname).toBe("/");
  expect(onClose).toHaveBeenCalled();
  const createdToast = await screen.findByTestId("new-task-created-toast");
  await user().click(within(createdToast).getByRole("button", { name: "Open task" }));
  await flush();
  expect(router.state.location.pathname).toBe("/tasks/w1/grp_1/cnv_code");
});

it("closes at once on a coding Task, and its failure toast retries the same Task with the same key", async () => {
  let startCalls = 0;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : undefined,
    calls: (name) => {
      if (name === "coding.repos")
        return [{ owner: "acme", name: "web", defaultBranch: "main", private: false }];
      if (name === "coding.branches") return ["main"];
      if (name === "coding.start") {
        startCalls += 1;
        if (startCalls === 1)
          throw Object.assign(new Error("slow down"), { code: "rate_limited" });
        return { taskId: "cnv_code", groupId: "grp_1" };
      }
      return null;
    },
  });
  const onClose = vi.fn();
  const { switchLocale: setLocale } = renderWithLocale(
    <>
      {core.wrap(<NewStationTaskDialog onClose={onClose} workspace="w1" />)}
      <Toaster />
    </>
  );
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Code" }));
  await flush();
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().hover(screen.getByRole("menuitem", { name: "Claude Code" }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "Claude Code" })).getByRole(
      "menuitemradio",
      { name: "Default" }
    )
  );
  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the flaky test"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  // The window closed on the Task; its failure is a toast with a retry.
  expect(onClose).toHaveBeenCalledTimes(1);
  const retry = await screen.findByRole("button", { name: "Retry" });
  setLocale("zh-CN");
  expect(screen.getByText("请求过于频繁，稍后再试。")).toBeVisible();
  expect(screen.getByRole("button", { name: "重试" })).toBe(retry);
  setLocale("en");
  expect(
    screen.getByText("Too many requests right now. Try again in a moment.")
  ).toBeVisible();
  await user().click(retry);
  await flush();
  // Retrying makes the same Task again, as the window made it: the same words and key.
  const starts = core.sentTo("coding.start");
  expect(starts).toHaveLength(2);
  expect(starts[1]).toEqual(starts[0]);
  expect(onClose).toHaveBeenCalledTimes(1);
  expect(await screen.findByTestId("new-task-created-toast")).toBeTruthy();
});

it("keeps a coding Task too long to send in the window, and Edit on a failure hands its words back", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : undefined,
    calls: (name) => {
      if (name === "coding.repos")
        return [{ owner: "acme", name: "web", defaultBranch: "main", private: false }];
      if (name === "coding.branches") return ["main"];
      if (name === "coding.start")
        throw Object.assign(new Error("no"), { code: "conflict" });
      return null;
    },
  });
  const onClose = vi.fn();
  const onEditFailed = vi.fn();
  render(
    <>
      {core.wrap(
        <NewStationTaskDialog
          onClose={onClose}
          onEditFailed={onEditFailed}
          workspace="w1"
        />
      )}
      <Toaster />
    </>
  );
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Code" }));
  await flush();
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().hover(screen.getByRole("menuitem", { name: "Claude Code" }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "Claude Code" })).getByRole(
      "menuitemradio",
      { name: "Default" }
    )
  );
  const box = screen.getByRole("textbox", { name: "What should it do?" });
  await user().click(box);
  await user().paste("x".repeat(16_001));
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  // Too long to send: the window stays with its error, and nothing is started.
  expect(onClose).not.toHaveBeenCalled();
  expect(core.sentTo("coding.start")).toHaveLength(0);
  expect(await screen.findByText(/too long to send/)).toBeTruthy();
  await user().clear(box);
  await user().paste("fix it");
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  await user().click(await screen.findByRole("button", { name: "Edit" }));
  expect(onEditFailed).toHaveBeenCalledWith("fix it");
});

it("offers Cloud computer, Code and the computers, and brings a remembered plain sandbox back to Cloud computer", async () => {
  localStorage.setItem(
    "comma.newTaskChoice",
    JSON.stringify({ w1: { machine: "plain_sandbox", sandboxRun: "codex" } })
  );
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [
              station("st_studio_a1b2", "Studio Mac", "online"),
              station("st_studio_c3d4", "Studio Mac", "online"),
              station("st_studio_e5f6", "Studio Mac", "offline"),
              station("st_linux", "Work Linux", "offline"),
            ],
          }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              agents: {
                workspace_id: "w1",
                agents: {},
                task_model: { selection: { kind: "builtin" } },
                task_place: { place: { kind: "salix" }, sandboxes: true },
              },
            }
          : undefined,
  });
  renderDialog(core);
  await flush();
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  await user().click(screen.getByRole("button", { name: "Machine" }));
  const rows = screen.getAllByRole("menuitemradio");
  expect(rows.map((row) => row.getAttribute("aria-label") ?? row.textContent)).toEqual(
    expect.not.arrayContaining([expect.stringMatching(/^Sandbox/)])
  );
  // Only the computers reached are offered: an offline one is seen in Settings › Devices. Add device ends the list.
  expect(rows).toHaveLength(4);
  expect(screen.getByRole("menuitem", { name: /Add device/ })).toBeVisible();
  // Two computers of one name reached each carry a short form of their id; an offline twin adds none.
  expect(rows[2]).toHaveTextContent("ID a1b2");
  expect(rows[3]).toHaveTextContent("ID c3d4");
  expect(screen.queryByText("ID e5f6")).toBeNull();
  expect(screen.queryByText("Offline")).toBeNull();
  // The person's own computers stand under one heading, after Comma's own places.
  const devices = within(screen.getByRole("group", { name: "Your devices" }));
  expect(devices.getAllByRole("menuitemradio", { name: "Studio Mac" })).toHaveLength(2);
  expect(devices.queryByRole("menuitemradio", { name: "Work Linux" })).toBeNull();
  expect(devices.queryByRole("menuitemradio", { name: "Cloud computer" })).toBeNull();
  localStorage.removeItem("comma.newTaskChoice");
});

it("uploads a coding session's image as a cloud Task's, and starts the session with it alone", async () => {
  const path = `/uploads/${"f".repeat(22)}-shot.png`;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : undefined,
    calls: (name) => {
      if (name === "chat.uploadTaskFile") return { name: "shot.png", path, size: 3 };
      if (name === "coding.repos")
        return [{ owner: "acme", name: "web", defaultBranch: "main", private: false }];
      if (name === "coding.branches") return ["main"];
      if (name === "coding.start") return { taskId: "cnv_code", groupId: "grp_1" };
      return null;
    },
  });
  renderDialog(core);
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Code" }));
  await flush();

  await user().upload(
    fileInput(),
    new File(["png"], "shot.png", { type: "image/png" })
  );
  // jsdom reads the file's bytes on a timer.
  await advance(50);
  expect(core.sentTo("chat.uploadTaskFile")).toEqual([
    { workspaceId: "w1", name: "shot.png", bytes: expect.any(Uint8Array) },
  ]);
  expect(
    screen.getByTestId("new-station-task").querySelector('[data-state="loading"]')
  ).toBeNull();

  // The image alone is something to start the session from.
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("coding.start")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      text: "",
      uploads: [{ name: "shot.png", path }],
      repo: { owner: "acme", name: "web", baseRef: "main" },
      model: { provider: "codex" },
    },
  ]);
});

it("shows a staged video as its first frame and plays it in the preview", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : undefined,
    calls: (name) =>
      name === "chat.uploadTaskFile"
        ? { name: "clip.mp4", path: `/uploads/${"f".repeat(22)}-clip.mp4`, size: 3 }
        : null,
  });
  renderDialog(core);
  await flush();

  await user().upload(
    fileInput(),
    new File(["mp4"], "clip.mp4", { type: "video/mp4" })
  );
  await advance(50);

  const tile = screen.getByTestId("video-attachment");
  const frame = tile.querySelector("video")!;
  expect(frame.getAttribute("src")).toMatch(/^blob:.*#t=/);

  await user().click(within(tile).getByRole("button", { name: "Preview clip.mp4" }));
  const preview = await screen.findByRole("dialog", { name: "clip.mp4" });
  expect(
    within(preview).getByLabelText("clip.mp4", { selector: "video" })
  ).toHaveAttribute("src", frame.getAttribute("src")!.replace(/#.*$/, ""));
});

it("runs a coding session on the subscription and model chosen, or the runtime's default", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              profiles: [
                subscription("acct_work", "codex", "Work ChatGPT"),
                subscription("acct_home", "codex", "Home ChatGPT"),
              ],
              sandboxTaskRuns: [
                {
                  runtime: "codex",
                  accountId: "acct_work",
                  accountName: "Work ChatGPT",
                },
                {
                  runtime: "codex",
                  accountId: "acct_work",
                  accountName: "Work ChatGPT",
                  model: "gpt-5.6-sol",
                  modelName: "GPT-5.6 Sol",
                },
                {
                  runtime: "codex",
                  accountId: "acct_work",
                  accountName: "Work ChatGPT",
                  model: "gpt-6-sol",
                  modelName: "GPT-6 Sol",
                },
                {
                  runtime: "codex",
                  accountId: "acct_home",
                  accountName: "Home ChatGPT",
                },
                {
                  runtime: "codex",
                  accountId: "acct_home",
                  accountName: "Home ChatGPT",
                  model: "gpt-5.6-sol",
                },
                { runtime: "claude" },
              ],
              models: [
                {
                  id: "gpt-5.6-sol",
                  name: "GPT-5.6 Sol",
                  vendor: "openai",
                  efforts: [],
                  serving: ["acct_work", "acct_home"],
                },
                {
                  id: "gpt-6-sol",
                  name: "GPT-6 Sol",
                  vendor: "openai",
                  efforts: [],
                  serving: ["acct_work"],
                },
              ],
            }
          : undefined,
    calls: (name) => {
      if (name === "coding.repos")
        return [{ owner: "acme", name: "api", defaultBranch: "trunk", private: true }];
      if (name === "coding.branches") return ["trunk"];
      if (name === "coding.start") return { taskId: "cnv_code", groupId: "grp_1" };
      return null;
    },
  });
  render(core.wrap(<NewStationTaskDialog onClose={vi.fn()} workspace="w1" />));
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Code" }));
  await flush();

  // Each subscription's default and the models it serves; Claude Code, with no subscription, on its default.
  await user().click(screen.getByRole("button", { name: "Model" }));
  const rootMenu = screen.getByRole("menu", { name: "Model" });
  const offered = Array.from(
    rootMenu.querySelectorAll('[role="menuitem"],[role="menuitemradio"]')
  ).map((item) => item.textContent);
  expect(offered).toEqual([
    "CodexWork ChatGPTDefault",
    "GPT-5.6 SolWork ChatGPT",
    "GPT-6 SolWork ChatGPT",
    "CodexHome ChatGPT",
    "gpt-5.6-solHome ChatGPT",
    "Claude Code",
  ]);
  await user().click(screen.getByRole("menuitemradio", { name: /gpt-5\.6-sol/ }));

  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix it"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("coding.start")).toEqual([
    expect.objectContaining({
      model: { provider: "codex", model: "gpt-5.6-sol" },
      accountId: "acct_home",
    }),
  ]);
});

it("offers a sandbox a runtime without its own subscription only where the accounts Salix lends it run that runtime", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              models: [],
              cloudTaskModels: [{ id: null }],
              sandboxTaskRuns: [{ runtime: "codex" }],
              agents: {
                workspace_id: "w1",
                agents: {},
                task_model: { selection: { kind: "builtin" } },
                task_place: {
                  place: { kind: "salix" },
                  sandboxes: true,
                  sandbox_runtimes: ["codex"],
                },
              },
            }
          : undefined,
    calls: (name) =>
      name === "coding.repos"
        ? [{ owner: "acme", name: "web", defaultBranch: "main", private: false }]
        : name === "coding.branches"
          ? ["main"]
          : name === "coding.start"
            ? { taskId: "cnv_box", groupId: "grp_1" }
            : null,
  });
  renderDialog(core);
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Code" }));
  await flush();

  // Claude Code has no subscription here, and Salix lends the sandbox nothing that runs it: it is not offered.
  // Codex runs on the platform's model.
  await user().click(screen.getByRole("button", { name: "Model" }));
  const codexItem = within(screen.getByRole("menu", { name: "Model" })).getByRole(
    "menuitem",
    { name: /Codex/ }
  );
  expect(codexItem).toBeVisible();
  expect(
    within(screen.getByRole("menu", { name: "Model" })).queryByRole("menuitem", {
      name: /Claude Code/,
    })
  ).toBeNull();
  await user().hover(codexItem);
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "Codex" })).getByRole("menuitemradio", {
      name: "Default",
    })
  );
  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "convert the videos to mp4"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("coding.start")).toEqual([
    expect.objectContaining({ model: { provider: "codex" } }),
  ]);
});

it("reads the models again as it opens, and holds a sandbox Task that nothing lent can run, saying why", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              models: [],
              cloudTaskModels: [{ id: null }],
              sandboxTaskRuns: [],
              agents: {
                workspace_id: "w1",
                agents: {},
                task_model: { selection: { kind: "builtin" } },
                task_place: {
                  place: { kind: "salix" },
                  sandboxes: true,
                  sandbox_runtimes: [],
                },
              },
            }
          : undefined,
    calls: () => null,
  });
  renderDialog(core);
  await flush();
  expect(core.sentTo("models.refresh")).toEqual([{}]);
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Code" }));
  await flush();
  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "convert the videos to mp4"
  );
  expect(screen.getByRole("alert")).toHaveTextContent(
    "No account here can run a sandbox. Add one in Settings › Model & API."
  );
  expect(screen.getByRole("button", { name: "Create task" })).toBeDisabled();
  await user().keyboard("{Meta>}{Enter}{/Meta}");
  await flush();
  expect(core.sentTo("coding.start")).toEqual([]);
});

it("collapses multi-version cloud model families into submenus while keeping single-version models flat", async () => {
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              workspace: "w1",
              catalog: { sources: {}, models: [] },
              presets: [],
              profiles: [],
              moreProfiles: false,
              models: [],
              cloudTaskModels: [
                {
                  id: "claude-opus-5-5",
                  name: "Opus 5.5",
                  vendor: "anthropic",
                  family: "Opus",
                },
                {
                  id: "claude-fable-5-1",
                  name: "Fable 5.1",
                  vendor: "anthropic",
                  family: "Fable",
                },
                {
                  id: "claude-fable-5-2",
                  name: "Fable 5.2",
                  vendor: "anthropic",
                  family: "Fable",
                },
                {
                  id: "claude-opus-4-5",
                  name: "Opus 4.5",
                  vendor: "anthropic",
                  family: "Opus",
                },
                {
                  id: "claude-opus-5",
                  name: "Opus 5",
                  vendor: "anthropic",
                  family: "Opus",
                },
                {
                  id: "gpt-6-astra",
                  name: "GPT-6 Astra",
                  vendor: "openai",
                  family: "GPT Astra",
                },
              ],
              sandboxTaskRuns: [],
              agents: {
                workspace_id: "w1",
                agents: { router: {} },
                task_model: {
                  selection: {
                    kind: "catalog",
                    model: "claude-opus-5-5",
                    reasoning_effort: null,
                    allow_paid: true,
                    profile_id: null,
                  },
                },
                task_place: { place: { kind: "salix" } },
              },
              error: false,
            }
          : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "chat.startTask") return { conversationId: "c_fam", groupId: "g1" };
      return null;
    },
  });
  renderDialog(core);
  await flush();

  const modelButton = screen.getByRole("button", { name: "Model" });
  expect(modelButton).toHaveTextContent("Opus 5.5");

  await user().click(modelButton);
  const rootMenu = screen.getByRole("menu", { name: "Model" });
  // Multi-version families collapse into one trigger row; single-version stays flat.
  expect(within(rootMenu).getByRole("menuitem", { name: "Opus" })).toBeVisible();
  expect(within(rootMenu).getByRole("menuitem", { name: "Fable" })).toBeVisible();
  expect(
    within(rootMenu).getByRole("menuitemradio", { name: "GPT-6 Astra" })
  ).toBeVisible();
  expect(
    within(rootMenu).queryByRole("menuitemradio", { name: "Opus 4.5" })
  ).toBeNull();

  // Open the Fable submenu: newest version (Fable 5.2) comes first.
  await user().hover(within(rootMenu).getByRole("menuitem", { name: "Fable" }));
  await advance(250);
  const fableMenu = screen.getByRole("menu", { name: "Fable" });
  const fableOptions = within(fableMenu)
    .getAllByRole("menuitemradio")
    .map((el) => el.textContent);
  expect(fableOptions).toEqual(["Fable 5.2", "Fable 5.1"]);

  // Choosing a model in the submenu updates the chip and submits that model.
  await user().click(
    within(fableMenu).getByRole("menuitemradio", { name: "Fable 5.1" })
  );
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent("Fable 5.1");

  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "draft release notes"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(sent.find(([name]) => name === "chat.startTask")?.[1]).toMatchObject({
    model: { id: "claude-fable-5-1", name: "Fable 5.1" },
  });
});

it("collapses multi-version sandbox subscription model families into submenus", async () => {
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              workspace: "w1",
              catalog: { sources: {}, models: [] },
              presets: [],
              profiles: [],
              moreProfiles: false,
              models: [],
              cloudTaskModels: [{ id: null }],
              sandboxTaskRuns: [
                { runtime: "codex" },
                {
                  runtime: "codex",
                  model: "gpt-5.6-sol",
                  modelName: "GPT-5.6 Sol",
                  modelFamily: "GPT Sol",
                },
                {
                  runtime: "codex",
                  model: "gpt-6-sol",
                  modelName: "GPT-6 Sol",
                  modelFamily: "GPT Sol",
                },
                { runtime: "claude", accountId: "a1", accountName: "Work" },
                {
                  runtime: "claude",
                  accountId: "a1",
                  accountName: "Work",
                  model: "claude-opus-4-8",
                  modelName: "Opus 4.8",
                  modelFamily: "Opus",
                },
                {
                  runtime: "claude",
                  accountId: "a1",
                  accountName: "Work",
                  model: "claude-opus-5-5",
                  modelName: "Opus 5.5",
                  modelFamily: "Opus",
                },
              ],
              agents: {
                workspace_id: "w1",
                agents: { router: {} },
                task_model: { selection: { kind: "builtin" } },
                task_place: { place: { kind: "salix" }, sandboxes: true },
              },
              error: false,
            }
          : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "coding.start") return { taskId: "t_sb", groupId: "g1" };
      return null;
    },
  });
  renderDialog(core);
  await flush();

  // Switch machine to Code.
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Code" }));

  await user().click(screen.getByRole("button", { name: "Model" }));
  const rootMenu = screen.getByRole("menu", { name: "Model" });
  expect(within(rootMenu).getByRole("menuitem", { name: /Claude Code/ })).toBeVisible();
  expect(within(rootMenu).getByRole("menuitem", { name: "Opus" })).toBeVisible();

  await user().hover(within(rootMenu).getByRole("menuitem", { name: "Opus" }));
  await advance(250);
  const opusMenu = screen.getByRole("menu", { name: "Opus" });
  const opusOptions = within(opusMenu)
    .getAllByRole("menuitemradio")
    .map((el) => el.textContent);
  expect(opusOptions).toEqual(["Opus 5.5", "Opus 4.8"]);

  await user().click(within(opusMenu).getByRole("menuitemradio", { name: "Opus 5.5" }));
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent("Opus 5.5");

  // The chosen family's row names the version without the family's words, wherever they stand in the model's name.
  await user().click(screen.getByRole("button", { name: "Model" }));
  const reopened = screen.getByRole("menu", { name: "Model" });
  expect(
    within(within(reopened).getByRole("menuitem", { name: "Opus" })).getByText("5.5")
  ).toBeVisible();
  await user().hover(within(reopened).getByRole("menuitem", { name: "GPT Sol" }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "GPT Sol" })).getByRole("menuitemradio", {
      name: "GPT-6 Sol",
    })
  );
  await user().click(screen.getByRole("button", { name: "Model" }));
  expect(
    within(
      within(screen.getByRole("menu", { name: "Model" })).getByRole("menuitem", {
        name: "GPT Sol",
      })
    ).getByText("6")
  ).toBeVisible();
});

it("explains each place in a tooltip beside its row while the pointer is over it", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              agents: {
                workspace_id: "w1",
                agents: {},
                task_model: { selection: { kind: "builtin" } },
                task_place: { place: { kind: "salix" }, sandboxes: true },
              },
            }
          : undefined,
  });
  renderDialog(core);
  await flush();

  await user().click(screen.getByRole("button", { name: "Machine" }));
  for (const [name, hint] of [
    ["Cloud computer", "Runs on Comma's cloud computer."],
    ["Code", "For coding. It clones the repo, makes the changes, and opens a PR."],
  ] as const) {
    const row = screen.getByRole("menuitemradio", { name });
    await user().hover(row);
    // The open menu is modal, so assistive tech is kept out of the tooltip around it.
    // Only the sentence: no title line repeating the row's name.
    expect((await screen.findByRole("tooltip", { hidden: true })).textContent).toBe(
      hint
    );
    // The hint lives outside the row, so the row keeps its own name.
    expect(row).not.toHaveTextContent(hint);
  }
  // Moving off the menu takes the tooltip away.
  await user().hover(
    screen.getByRole("textbox", { name: "What should it do?", hidden: true })
  );
  expect(screen.queryByRole("tooltip", { hidden: true })).toBeNull();
});

it("groups Monoid runtime models into submenus with brand sections and virtualizes long submenus", async () => {
  const sent: [string, unknown][] = [];
  const agyModels = [
    ...Array.from({ length: 42 }, (_, index) => `gemini-model-${index + 1}`),
    "claude-opus-5-5",
  ];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : topic.topic === "pluginStations" && topic.plugin === "stillfail"
            ? {
                stations: [
                  {
                    id: "dev_monoid_many",
                    name: "Acme · gt1",
                    connected: true,
                    connectedAt: "2026-12-01T00:00:00.000Z",
                    workspace: "Acme Engineering",
                    emoji: null,
                    station: "gt1",
                    stationCount: 1,
                    taskModels: {
                      agy: agyModels,
                      cursor: [
                        "gemini-4-neon",
                        "claude-opus-5-5",
                        "gpt-6.2-astra",
                        "custom-local-1",
                      ],
                      codex: [],
                    },
                  },
                ],
                error: null,
                pending: null,
              }
            : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "chat.startTask")
        return { groupId: "grp_1", conversationId: "cnv_many_1" };
      return null;
    },
  });
  renderDialog(core);
  await flush();

  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Acme Engineering" }));
  await user().click(screen.getByRole("button", { name: "Model" }));

  const rootMenu = screen.getByRole("menu", { name: "Model" });
  expect(within(rootMenu).getByText("Runtime")).toBeVisible();
  expect(
    within(rootMenu).getByRole("menuitem", { name: "Antigravity CLI" })
  ).toBeVisible();
  expect(within(rootMenu).getByRole("menuitem", { name: "Cursor" })).toBeVisible();
  expect(within(rootMenu).getByRole("menuitemradio", { name: "Codex" })).toBeVisible();

  // Multi-brand runtime submenu groups models into brand sections with Other last.
  await user().hover(within(rootMenu).getByRole("menuitem", { name: "Cursor" }));
  await advance(250);
  const cursorMenu = screen.getByRole("menu", { name: "Cursor" });
  expect(within(cursorMenu).getByText("Gemini")).toBeVisible();
  expect(within(cursorMenu).getByText("Claude")).toBeVisible();
  expect(within(cursorMenu).getByText("OpenAI")).toBeVisible();
  expect(within(cursorMenu).getByText("Other")).toBeVisible();

  // Long single-brand runtime submenu virtualizes its items and selects a model.
  await user().hover(
    within(rootMenu).getByRole("menuitem", { name: "Antigravity CLI" })
  );
  await advance(250);
  const agyMenu = screen.getByRole("menu", { name: "Antigravity CLI" });
  expect(agyMenu.querySelector('[role="presentation"]')).not.toBeNull();
  await user().click(
    within(agyMenu).getByRole("menuitemradio", { name: "gemini-model-40" })
  );

  // Reopening shows the selected model name verbatim on the parent runtime row.
  await user().click(screen.getByRole("button", { name: "Model" }));
  const reopened = screen.getByRole("menu", { name: "Model" });
  expect(
    within(
      within(reopened).getByRole("menuitem", { name: "Antigravity CLI" })
    ).getByText("gemini-model-40")
  ).toBeVisible();
  await user().keyboard("{Escape}");

  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "Run checks"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();

  expect(sent.find(([name]) => name === "chat.startTask")?.[1]).toMatchObject({
    stillfail: {
      deviceId: "dev_monoid_many",
      provider: "agy",
      model: "gemini-model-40",
    },
  });
});

it("filters GitHub repositories by search query and organization (defaulting to All) and picks remote search results", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : undefined,
    calls: (name, params) => {
      if (name === "coding.repos")
        return [
          { owner: "acme", name: "web", defaultBranch: "main", private: true },
          { owner: "acme", name: "api", defaultBranch: "main", private: true },
          { owner: "lin", name: "notes", defaultBranch: "main", private: false },
        ];
      if (name === "coding.repoOwners")
        return {
          owners: [
            { login: "lin", kind: "user", avatarUrl: null, avatarRef: null },
            {
              login: "acme",
              kind: "organization",
              avatarUrl: "https://avatars.githubusercontent.com/u/2?v=4",
              avatarRef: "v1.YQ.Yg",
            },
          ],
          hasMore: false,
        };
      if (name === "coding.repoSearch") {
        const p = params as { owner: string; kind: string; query?: string };
        if (p.owner === "acme" && p.query === "legacy") {
          return {
            repos: [
              {
                owner: "acme",
                name: "legacy-cli",
                defaultBranch: "develop",
                private: true,
              },
            ],
            hasMore: false,
            limited: false,
          };
        }
        if (p.owner === "acme") {
          return {
            repos: [
              { owner: "acme", name: "web", defaultBranch: "main", private: true },
              {
                owner: "acme",
                name: "api",
                defaultBranch: "main",
                private: true,
              },
            ],
            hasMore: false,
            limited: false,
          };
        }
        return { repos: [], hasMore: false, limited: false };
      }
      if (name === "coding.branches") return ["develop", "main"];
      if (name === "coding.start") return { taskId: "cnv_org", groupId: "grp_1" };
      return null;
    },
  });
  renderDialog(core);
  await flush();

  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Code" }));
  await flush();

  await user().click(screen.getByRole("button", { name: "Repository" }));
  await flush();

  const picker = screen.getByTestId("coding-repo-picker");
  // Organization defaults to All and lists repositories across all owners.
  expect(within(picker).getByTestId("coding-repo-org-trigger")).toHaveTextContent(
    "All"
  );
  expect(
    within(picker)
      .getAllByRole("menuitemradio")
      .map((el) => el.textContent)
  ).toEqual(["acme/web", "acme/api", "lin/notes"]);

  // Typing in the top search box filters the All list immediately.
  const searchBox = within(picker).getByRole("textbox", {
    name: "Search repositories…",
  });
  await user().type(searchBox, "notes");
  expect(
    within(picker)
      .getAllByRole("menuitemradio")
      .map((el) => el.textContent)
  ).toEqual(["lin/notes"]);

  // Clearing restores the full list.
  await user().click(within(picker).getByRole("button", { name: "Clear search" }));
  expect(within(picker).getAllByRole("menuitemradio")).toHaveLength(3);

  // Choosing a specific organization loads that organization's repositories via coding.repoSearch.
  await user().click(within(picker).getByTestId("coding-repo-org-trigger"));
  const orgMenu = screen.getByTestId("coding-repo-org-menu");
  expect(
    within(orgMenu)
      .getAllByRole("menuitemradio")
      .map((el) => el.textContent)
  ).toEqual(["All", "lin", "acme"]);
  // An owner's real avatar is read through the core by the server's reference; none without one.
  expect(core.sentTo("files.read")).toContainEqual({
    source: "link-preview-avatar",
    ref: "v1.YQ.Yg",
  });
  await user().click(within(orgMenu).getByRole("menuitemradio", { name: "acme" }));
  await advance(50);

  expect(within(picker).getByTestId("coding-repo-org-trigger")).toHaveTextContent(
    "acme"
  );
  expect(core.sentTo("coding.repoSearch")).toContainEqual({
    workspaceId: "w1",
    owner: "acme",
    kind: "organization",
    query: "",
    page: 1,
  });
  expect(
    within(picker)
      .getAllByRole("menuitemradio")
      .map((el) => el.textContent)
  ).toEqual(["acme/web", "acme/api"]);

  // Typing within a chosen organization runs a debounced server-side search and finds repos outside page 1.
  await user().type(
    within(picker).getByRole("textbox", { name: "Search in acme…" }),
    "legacy"
  );
  await advance(300);
  await flush();
  expect(core.sentTo("coding.repoSearch")).toContainEqual({
    workspaceId: "w1",
    owner: "acme",
    kind: "organization",
    query: "legacy",
    page: 1,
  });

  await user().click(
    within(picker).getByRole("menuitemradio", { name: "acme/legacy-cli" })
  );
  await flush();

  // The selected repo from remote search stays active, loads its branches, and starts the session.
  expect(screen.getByRole("button", { name: "Repository" })).toHaveTextContent(
    "acme/legacy-cli"
  );
  expect(core.sentTo("coding.branches")).toContainEqual({
    workspaceId: "w1",
    owner: "acme",
    name: "legacy-cli",
  });

  // Reopening resets organization back to All and keeps the picked repo visible and checked.
  await user().click(screen.getByRole("button", { name: "Repository" }));
  await flush();
  const reopened = screen.getByTestId("coding-repo-picker");
  expect(within(reopened).getByTestId("coding-repo-org-trigger")).toHaveTextContent(
    "All"
  );
  expect(
    within(reopened).getByRole("menuitemradio", { name: "acme/legacy-cli" })
  ).toHaveAttribute("aria-checked", "true");
  await user().keyboard("{Escape}");

  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "update legacy cli"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("coding.start")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      text: "update legacy cli",
      repo: { owner: "acme", name: "legacy-cli", baseRef: "develop" },
      model: { provider: "codex" },
    },
  ]);
});

it("lets the user pick thinking effort from the Model submenu for a station Task, remembers it, and keeps effort-less models flat", async () => {
  const sent: [string, unknown][] = [];
  const makeCore = () =>
    createScriptedCore({
      values: (topic) =>
        topic.topic === "stations"
          ? {
              workspace: "w1",
              loading: false,
              stations: [station("st_mac", "Lin's Mac", "online")],
            }
          : undefined,
      calls: (name, params) => {
        sent.push([name, params]);
        if (name === "stations.profiles")
          return [
            {
              id: "codex",
              name: "Codex",
              runtimes: ["codex"],
              model: "gpt-6-astra",
              models: ["gpt-6-astra", "gpt-no-effort"],
              modelEfforts: {
                codex: {
                  "gpt-6-astra": ["low", "medium", "high", "xhigh"],
                  "gpt-no-effort": [],
                },
              },
            },
          ];
        if (name === "stations.newTask")
          return {
            session: "s_codex_1",
            thread: 1,
            groupId: "g1",
            conversationId: "station:st_mac:1",
          };
        return null;
      },
    });

  renderDialog(makeCore());
  await flush();

  // Single Model chip only (no separate effort chip).
  expect(screen.queryByRole("button", { name: "Thinking effort" })).toBeNull();
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "gpt-6-astra"
  );
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().hover(screen.getByRole("menuitem", { name: /gpt-6-astra/ }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "gpt-6-astra" })).getByRole(
      "menuitemradio",
      { name: "xhigh" }
    )
  );
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "gpt-6-astraxhigh"
  );

  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "audit the scheduler"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();

  expect(sent.find(([name]) => name === "stations.newTask")?.[1]).toMatchObject({
    station: "st_mac",
    runtime: "codex",
    profile: "codex",
    model: "gpt-6-astra",
    effort: "xhigh",
    text: "audit the scheduler",
  });
  cleanup();

  // Reopening restores the remembered xhigh effort for this machine on the single Model chip.
  renderDialog(makeCore());
  await flush();
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "gpt-6-astraxhigh"
  );

  // Switching to a model with no supported efforts picks it as a flat leaf and omits effort.
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().click(screen.getByRole("menuitemradio", { name: "gpt-no-effort" }));
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "gpt-no-effort"
  );
});

it("sends chosen thinking effort from the Model submenu for cloud and sandbox Tasks", async () => {
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "stations")
        return { workspace: "w1", loading: false, stations: [] };
      if (topic.topic === "models")
        return {
          workspace: "w1",
          catalog: { sources: {}, models: [] },
          presets: [],
          profiles: [],
          moreProfiles: false,
          models: [
            {
              id: "gpt-6-astra",
              name: "GPT-6 Astra",
              vendor: "openai",
              efforts: ["low", "medium", "high", "xhigh"],
              routes: {},
              serving: ["p1"],
            },
          ],
          cloudTaskModels: [
            {
              id: "gpt-6-astra",
              name: "GPT-6 Astra",
              vendor: "openai",
              efforts: ["low", "medium", "high", "xhigh"],
            },
          ],
          sandboxTaskRuns: [
            {
              runtime: "codex",
              accountId: "p1",
              accountName: "Work",
              model: "gpt-6-astra",
              modelName: "GPT-6 Astra",
              efforts: ["low", "medium", "high", "xhigh"],
            },
          ],
          agents: null,
          error: false,
        };
      return undefined;
    },
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "chat.startTask") return { groupId: "g1", conversationId: "t1" };
      if (name === "coding.repos")
        return [{ owner: "acme", name: "app", defaultBranch: "main" }];
      if (name === "coding.branches") return ["main"];
      if (name === "coding.start") return { groupId: "g1", taskId: "t2" };
      return null;
    },
  });

  renderDialog(core);
  await flush();

  // Cloud Task with xhigh effort via Model submenu.
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().hover(screen.getByRole("menuitem", { name: /GPT-6 Astra/ }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "GPT-6 Astra" })).getByRole(
      "menuitemradio",
      { name: "xhigh" }
    )
  );
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "GPT-6 Astraxhigh"
  );
  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "summarize incidents"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(sent.find(([name]) => name === "chat.startTask")?.[1]).toMatchObject({
    workspaceId: "w1",
    model: { id: "gpt-6-astra", name: "GPT-6 Astra", effort: "xhigh" },
    text: "summarize incidents",
  });
  cleanup();

  // Switch to Sandbox and send with high effort via Model submenu.
  renderDialog(core);
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: /Code/i }));
  await flush();
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().hover(screen.getByRole("menuitem", { name: /GPT-6 Astra/ }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "GPT-6 Astra" })).getByRole(
      "menuitemradio",
      { name: "high" }
    )
  );
  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "patch the parser"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(sent.find(([name]) => name === "coding.start")?.[1]).toMatchObject({
    workspaceId: "w1",
    model: { provider: "codex", model: "gpt-6-astra", effort: "high" },
    text: "patch the parser",
  });
});
