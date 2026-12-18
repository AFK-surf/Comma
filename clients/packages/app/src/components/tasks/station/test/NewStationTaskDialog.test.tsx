import { defaultCommaClientSettings } from "@comma/native-bridge";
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
import userEvent from "@testing-library/user-event";
import type { ReactNode } from "react";
import { afterEach, expect, it, vi } from "vitest";
import { CommaWebClientSettingsProvider } from "../../../commaClientSettings";
import {
  CommaSettingsOverlayProvider,
  useCommaSettingsOverlay,
} from "../../../settingsOverlay";

/** A user whose waits run on the fake clock. */
const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
import { NewStationTaskDialog } from "../NewStationTaskDialog";
import { readNewTaskChoice, updateNewTaskChoice } from "../newTaskChoice";

afterEach(() => {
  act(() => toast.dismissAll());
});

const station = (id: string, name: string, state: "online" | "offline") => ({
  id,
  name,
  version: "1",
  present: state === "online",
  enrolledAt: null,
  enrolledBy: null,
  link: { state },
});

it("makes a Task on the chosen machine with a model of its profiles, shows its toast, and opens it on press", async () => {
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [
              station("st_mini", "Mac mini", "offline"),
              station("st_studio", "Studio", "online"),
            ],
          }
        : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "stations.profiles")
        return [
          {
            id: "work",
            name: "Work",
            runtimes: ["codex"],
            model: "gpt-5.5",
            models: ["gpt-5.5", "gpt-5.4"],
          },
        ];
      if (name === "stations.newTask")
        return {
          session: "s_codex_100",
          thread: 100,
          groupId: "g1",
          conversationId: "station:st_studio:100",
        };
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

  // The machine reached is chosen; its profiles' models are offered.
  await flush();
  expect(sent).toContainEqual([
    "stations.profiles",
    { station: "st_studio", workspace: "w1" },
  ]);
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the build"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  // Making it closes the panel and raises a toast without navigating away.
  expect(router.state.location.pathname).toBe("/");
  expect(sent.find(([name]) => name === "stations.newTask")?.[1]).toMatchObject({
    station: "st_studio",
    workspace: "w1",
    runtime: "codex",
    profile: "work",
    model: "gpt-5.5",
    text: "fix the build",
  });
  expect(onClose).toHaveBeenCalled();

  const createdToast = await screen.findByTestId("new-task-created-toast");
  expect(within(createdToast).getByText("Task created")).toBeVisible();
  expect(within(createdToast).getByText("fix the build")).toBeVisible();
  await user().click(within(createdToast).getByRole("button", { name: "Open task" }));
  await flush();
  expect(decodeURIComponent(router.state.location.pathname)).toBe(
    "/tasks/w1/g1/station:st_studio:100"
  );
});

it("makes the Task in Comma's cloud when no machine is reached, with a model of the workspace's catalog, on ⌘↵", async () => {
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
              models: [
                {
                  id: "gpt-5.5",
                  name: "GPT 5.5",
                  vendor: "openai",
                  efforts: [],
                  serving: ["p1"],
                },
                {
                  id: "unserved",
                  name: "Unserved",
                  vendor: "openai",
                  efforts: [],
                  serving: [],
                },
                {
                  id: "claude-opus-5-5",
                  name: "Claude Opus 5.5",
                  vendor: "anthropic",
                  efforts: [],
                  serving: ["p2"],
                },
              ],
              cloudTaskModels: [
                { id: "claude-opus-5-5", name: "Claude Opus 5.5", vendor: "anthropic" },
                { id: "gpt-5.5", name: "GPT 5.5", vendor: "openai" },
              ],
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
    calls: (name) => (name === "chat.startTask" ? cloudTask : null),
  });
  const onClose = vi.fn();
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(<NewStationTaskDialog onClose={onClose} workspace="w1" />),
  });
  const task = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks/$workspaceId/$groupId/$conversationId",
    component: () => null,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([task]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(
    <>
      <RouterProvider router={router} />
      <Toaster />
    </>
  );
  await flush();

  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the build"
  );
  // ⌘↵ from the message makes it, as the button does.
  await user().keyboard("{Meta>}{Enter}{/Meta}");
  await flush();
  // The workspace's default Task model, among those a profile serves.
  expect(core.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      model: { id: "claude-opus-5-5", name: "Claude Opus 5.5" },
      text: "fix the build",
    },
  ]);
  expect(core.sentTo("stations.profiles")).toEqual([]);

  // The panel closes and shows a toast without navigating away; clicking Open task opens it.
  await advance(50);
  expect(router.state.location.pathname).toBe("/");
  expect(onClose).toHaveBeenCalled();
  const createdToast = await screen.findByTestId("new-task-created-toast");
  await user().click(within(createdToast).getByRole("button", { name: "Open task" }));
  await flush();
  expect(router.state.location.pathname).toBe("/tasks/w1/g1/c_task");
});

it("makes a cloud Task with Comma's built-in model, sent as no model, where no profile serves one", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              models: [],
              cloudTaskModels: [{ id: null }],
              agents: {
                workspace_id: "w1",
                agents: { router: {} },
                task_model: { selection: { kind: "builtin" } },
                task_place: { place: { kind: "salix" } },
              },
            }
          : undefined,
    calls: (name) => (name === "chat.startTask" ? cloudTask : null),
  });
  renderDialog(core);
  await flush();

  const modelButton = screen.getByRole("button", { name: "Model" });
  expect(modelButton).toHaveTextContent("Comma built-in");
  expect(modelButton.querySelector('[data-slot="comma-mark"]')).toBeInTheDocument();
  expect(modelButton.querySelector("[data-comma-icon]")).toBeNull();
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "plan the offsite"
  );
  await user().keyboard("{Meta>}{Enter}{/Meta}");
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([
    { workspaceId: "w1", key: expect.any(String), text: "plan the offsite" },
  ]);
});

it('sends a catalog model whose id is "default" as that model, not as the built-in one', async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              models: [
                {
                  id: "default",
                  name: "My endpoint",
                  vendor: "openai",
                  efforts: [],
                  serving: ["p1"],
                },
              ],
              cloudTaskModels: [
                { id: null },
                { id: "default", name: "My endpoint", vendor: "openai" },
              ],
              agents: {
                workspace_id: "w1",
                agents: { router: {} },
                task_model: { selection: { kind: "builtin" } },
                task_place: { place: { kind: "salix" } },
              },
            }
          : undefined,
    calls: (name) => (name === "chat.startTask" ? cloudTask : null),
  });
  renderDialog(core);
  await flush();

  await user().click(screen.getByRole("button", { name: "Model" }));
  // The workspace's own choice is marked as its default; the others are not.
  const menu = within(screen.getByRole("menu"));
  expect(menu.getByRole("menuitemradio", { name: /Comma built-in/ })).toHaveTextContent(
    "Workspace default"
  );
  expect(
    menu.getByRole("menuitemradio", { name: "My endpoint" })
  ).not.toHaveTextContent("Workspace default");
  await user().click(screen.getByRole("menuitemradio", { name: "My endpoint" }));
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "plan the offsite"
  );
  await user().keyboard("{Meta>}{Enter}{/Meta}");
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      model: { id: "default", name: "My endpoint" },
      text: "plan the offsite",
    },
  ]);
});

/** The cloud Task `chat.startTask` made. */
const cloudTask = { groupId: "g1", conversationId: "c_task" };

/** The workspace's models as the core shows them: Claude Opus 5.5 served, and its default Task model. */
const workspaceModels = {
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

it("offers the cloud Task choices even when the Workspace has no profiles", async () => {
  const cloudModel = { id: "gpt-5.5", name: "GPT 5.5", vendor: "openai" };
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              models: [{ ...cloudModel, efforts: [], serving: [] }],
              cloudTaskModels: [{ id: null, explicit: true }, cloudModel],
            }
          : undefined,
    calls: (name) => (name === "chat.startTask" ? cloudTask : null),
  });
  renderDialog(core);
  await flush();

  await user().click(screen.getByRole("button", { name: "Model" }));
  const menu = within(screen.getByRole("menu"));
  expect(menu.getAllByRole("menuitemradio").map((item) => item.textContent)).toEqual([
    "Comma built-in",
    "GPT 5.5",
  ]);
  await user().click(menu.getByRole("menuitemradio", { name: "GPT 5.5" }));
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "Plan the offsite"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();

  expect(core.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      model: { id: "gpt-5.5", name: "GPT 5.5" },
      text: "Plan the offsite",
    },
  ]);
});

/** The window's hidden file input, as the composer's. */
const fileInput = () =>
  screen
    .getByTestId("new-station-task")
    .querySelector<HTMLInputElement>("input[type=file]")!;

function renderDialog(core: ReturnType<typeof createScriptedCore>, workspace = "w1") {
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

const spec = () => new File(["%PDF"], "spec.pdf", { type: "application/pdf" });

it("uploads a file to the cloud as it is added, and makes a cloud Task of the files alone", async () => {
  const path = `/uploads/${"f".repeat(22)}-spec.pdf`;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) =>
      name === "chat.uploadTaskFile"
        ? { name: "spec.pdf", path, size: 4 }
        : name === "chat.startTask"
          ? cloudTask
          : null,
  });
  renderDialog(core);
  await flush();
  expect(screen.getByRole("button", { name: "Create task" })).toBeDisabled();

  await user().upload(fileInput(), spec());
  await flush();
  expect(core.sentTo("chat.uploadTaskFile")).toEqual([
    { workspaceId: "w1", name: "spec.pdf", bytes: expect.any(Uint8Array) },
  ]);
  expect(screen.getByText("spec.pdf")).toBeVisible();

  // The file alone is something to make the Task of.
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      model: { id: "claude-opus-5-5", name: "Claude Opus 5.5" },
      text: "",
      uploads: [{ name: "spec.pdf", path }],
    },
  ]);
});

it("holds the Task while a file failed to reach its station, and uploads it again where another place is chosen", async () => {
  const path = `/uploads/${"f".repeat(22)}-spec.pdf`;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_mac", "MacBook", "online")],
          }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => {
      if (name === "stations.upload") throw new Error("The file is larger than 8 MB.");
      if (name === "chat.uploadTaskFile") return { name: "spec.pdf", path, size: 4 };
      if (name === "stations.profiles")
        return [
          {
            id: "work",
            name: "Work",
            runtimes: ["codex"],
            model: "gpt-5.5",
            models: [],
          },
        ];
      return null;
    },
  });
  renderDialog(core);
  await flush();
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "read the spec"
  );
  await user().upload(fileInput(), spec());
  // jsdom reads the file for its base64 on a timer.
  await advance(50);
  expect(core.sentTo("stations.upload")).toEqual([
    { workspace: "w1", station: "st_mac", name: "spec.pdf", bytes: "JVBERg==" },
  ]);
  expect(screen.getByText("Upload failed")).toBeVisible();
  expect(screen.getByRole("button", { name: "Create" })).toBeDisabled();

  // In the cloud the same file goes up again, there.
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Cloud computer" }));
  await flush();
  expect(core.sentTo("chat.uploadTaskFile")).toHaveLength(1);
  expect(screen.queryByText("Upload failed")).toBeNull();
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      model: { id: "claude-opus-5-5", name: "Claude Opus 5.5" },
      text: "read the spec",
      uploads: [{ name: "spec.pdf", path }],
    },
  ]);
});

it("says why no cloud Task was made, and tries again as another Task", async () => {
  let refuse = true;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => {
      if (name !== "chat.startTask") return null;
      if (!refuse) return cloudTask;
      refuse = false;
      throw Object.assign(new Error("no plan serves claude-opus-5-5"), {
        code: "refused",
      });
    },
  });
  renderDialog(core);
  await flush();
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the build"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  await advance(50);
  expect(screen.getByRole("alert")).toHaveTextContent("no plan serves claude-opus-5-5");

  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  const [first, again] = core.sentTo("chat.startTask") as { key: string }[];
  expect(again?.key).toBeDefined();
  expect(again?.key).not.toBe(first?.key);
});

it("localizes 402 billing denials with a fresh retry key and never leaks raw selection error codes", async () => {
  let attempt = 0;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => {
      if (name !== "chat.startTask") return null;
      attempt += 1;
      if (attempt === 1) {
        throw Object.assign(new Error("billing_unavailable"), {
          code: "billing_unavailable",
          status: 402,
          detail: { error: "billing_unavailable", reason: "insufficient_credits" },
        });
      }
      if (attempt === 2) {
        throw Object.assign(new Error("task_model_selection_failed"), {
          code: "task_model_selection_failed",
          status: 503,
        });
      }
      return cloudTask;
    },
  });
  renderDialog(core);
  await flush();
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the build"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  await advance(50);
  expect(screen.getByRole("alert")).toHaveTextContent(
    "Unable to create task: out of Comma credits. Add credits, then retry."
  );

  // Billing refusal rotates the key; a non-refusal selection outage stays localized and keeps the key.
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  await advance(50);
  expect(screen.getByRole("alert")).not.toHaveTextContent(
    "task_model_selection_failed"
  );
  expect(screen.getByRole("alert")).toHaveTextContent("Could not create the task.");

  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  const [first, second, third] = core.sentTo("chat.startTask") as { key: string }[];
  expect(second?.key).not.toBe(first?.key);
  expect(third?.key).toBe(second?.key);
});

it("tries a cloud Task that failed without a refusal again as the same Task", async () => {
  let fail = true;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => {
      if (name !== "chat.startTask") return null;
      if (!fail) return cloudTask;
      fail = false;
      throw Object.assign(new Error("task_unavailable"), { code: "task_unavailable" });
    },
  });
  renderDialog(core);
  await flush();
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the build"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  await advance(50);
  expect(screen.getByRole("alert")).toHaveTextContent("Could not create the task.");

  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  const [first, again] = core.sentTo("chat.startTask") as { key: string }[];
  expect(again?.key).toBe(first?.key);
});

it("holds the files until the machines are known, then sends them to the one reached", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: true, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) =>
      name === "stations.upload"
        ? { name: "spec.pdf", path: "/uploads/spec.pdf", size: 4 }
        : name === "stations.profiles"
          ? [
              {
                id: "claude",
                name: "Claude",
                runtimes: ["claude"],
                model: "claude-sonnet-4-6",
                models: ["claude-sonnet-4-6"],
              },
            ]
          : null,
  });
  renderDialog(core);
  await flush();
  await user().upload(fileInput(), spec());
  await advance(50);
  expect(core.sentTo("chat.uploadTaskFile")).toEqual([]);
  expect(core.sentTo("stations.upload")).toEqual([]);

  core.emit("stations", {
    workspace: "w1",
    loading: false,
    stations: [station("st_mac", "MacBook", "online")],
  });
  // The machine is chosen, then the file is read for its base64 on a timer.
  await flush();
  await advance(50);
  expect(core.sentTo("chat.uploadTaskFile")).toEqual([]);
  expect(core.sentTo("stations.upload")).toEqual([
    { workspace: "w1", station: "st_mac", name: "spec.pdf", bytes: "JVBERg==" },
  ]);
});

it("turns away a file over a station's 8 MB before reading it, and takes it in the cloud", async () => {
  const path = `/uploads/${"f".repeat(22)}-big.pdf`;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_mac", "MacBook", "online")],
          }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) =>
      name === "chat.uploadTaskFile"
        ? { name: "big.pdf", path, size: 8 * 1024 * 1024 + 1 }
        : name === "stations.profiles"
          ? [
              {
                id: "claude",
                name: "Claude",
                runtimes: ["claude"],
                model: "claude-sonnet-4-6",
                models: ["claude-sonnet-4-6"],
              },
            ]
          : null,
  });
  renderDialog(core);
  await flush();
  await user().upload(
    fileInput(),
    new File([new Uint8Array(8 * 1024 * 1024 + 1)], "big.pdf", {
      type: "application/pdf",
    })
  );
  await advance(50);
  expect(core.sentTo("stations.upload")).toEqual([]);
  expect(screen.getByText("Upload failed")).toBeVisible();

  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Cloud computer" }));
  await flush();
  expect(core.sentTo("chat.uploadTaskFile")).toHaveLength(1);
  expect(screen.queryByText("Upload failed")).toBeNull();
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
  await user().type(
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
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(<NewStationTaskDialog onClose={onClose} workspace="w1" />),
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([]),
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
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().hover(screen.getByRole("menuitem", { name: "Claude Code" }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "Claude Code" })).getByRole(
      "menuitemradio",
      { name: "Default" }
    )
  );
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the flaky test"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  // The window closed on the Task; its failure is a toast with a retry.
  expect(onClose).toHaveBeenCalledTimes(1);
  await user().click(await screen.findByRole("button", { name: "Retry" }));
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
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(
        <NewStationTaskDialog
          onClose={onClose}
          onEditFailed={onEditFailed}
          workspace="w1"
        />
      ),
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([]),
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
  await user().type(box, "fix it");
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

it("opens Add device over the window from Your devices, asks for its command only then, and comes back to the Task as it was", async () => {
  localStorage.removeItem("comma.newTaskChoice");
  const path = `/uploads/${"f".repeat(22)}-spec.pdf`;
  const command = "curl -fsSL https://example.com/install.sh | sh -s -- tok_example";
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) =>
      name === "chat.uploadTaskFile"
        ? { name: "spec.pdf", path, size: 4 }
        : name === "chat.startTask"
          ? cloudTask
          : name === "devices.enroll"
            ? { command, expiresAt: 2_000_000_000 }
            : null,
  });
  renderDialog(core);
  await flush();
  await user().upload(fileInput(), spec());
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the build"
  );
  await flush();

  // No computer yet: Your devices still holds Add device, and the open menu asks for nothing.
  await user().click(screen.getByRole("button", { name: "Machine" }));
  const devices = within(screen.getByRole("group", { name: "Your devices" }));
  const add = devices.getByRole("menuitem", { name: /Add device/ });
  expect(core.sentTo("devices.enroll")).toEqual([]);
  await user().click(add);
  await advance(50);
  await flush();
  const dialog = screen.getByRole("dialog", { name: "Add device" });
  expect(within(dialog).getByTestId("device-install-command")).toHaveTextContent(
    command
  );
  expect(within(dialog).getByRole("button", { name: "More options" })).toBeVisible();
  expect(core.sentTo("devices.enroll")).toEqual([{ workspace: "w1" }]);
  expect(screen.queryByRole("menu")).toBeNull();

  // ⌘↵ in Add device makes no Task.
  await user().keyboard("{Meta>}{Enter}{/Meta}");
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([]);

  // Escape closes Add device alone; the window keeps its words and file, and the devices are read again once.
  await user().keyboard("{Escape}");
  await flush();
  expect(screen.queryByRole("dialog", { name: "Add device" })).toBeNull();
  expect(screen.getByRole("textbox", { name: "What should it do?" })).toHaveValue(
    "fix the build"
  );
  expect(screen.getByText("spec.pdf")).toBeVisible();
  expect(core.sentTo("devices.refresh")).toEqual([{}]);
  // Nothing chosen or kept: the place stays Comma's cloud.
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(readNewTaskChoice("w1")?.machine).not.toBe("add-computer");

  // Opened again it asks anew; its Close comes back too.
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitem", { name: /Add device/ }));
  await advance(50);
  await flush();
  expect(core.sentTo("devices.enroll")).toHaveLength(2);
  await user().click(
    within(screen.getByRole("dialog", { name: "Add device" })).getByRole("button", {
      name: "Close",
    })
  );
  await flush();
  expect(screen.queryByRole("dialog", { name: "Add device" })).toBeNull();
  expect(core.sentTo("devices.refresh")).toHaveLength(2);
  expect(core.sentTo("chat.startTask")).toEqual([]);

  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([
    expect.objectContaining({
      text: "fix the build",
      uploads: [{ name: "spec.pdf", path }],
    }),
  ]);
});

it("goes on from Add device's More options to a Comma device's setup, and reads the devices again once as that closes", async () => {
  localStorage.removeItem("comma.newTaskChoice");
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : topic.topic === "deviceSetup"
            ? { supported: true }
            : undefined,
    calls: (name) =>
      name === "devices.enroll"
        ? {
            command: "curl -fsSL https://example.com/install.sh | sh",
            expiresAt: 2_000_000_000,
          }
        : null,
  });
  renderDialog(core);
  await flush();
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the build"
  );
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitem", { name: /Add device/ }));
  await advance(50);
  await flush();
  const add = screen.getByRole("dialog", { name: "Add device" });
  await user().click(within(add).getByRole("button", { name: "More options" }));
  await user().click(within(add).getByRole("button", { name: "Set up" }));
  await advance(50);
  await flush();
  expect(screen.queryByRole("dialog", { name: "Add device" })).toBeNull();
  expect(screen.getByRole("dialog", { name: "Looking for your device" })).toBeVisible();
  expect(core.sentTo("deviceSetup.start")).toEqual([{ workspace: "w1" }]);
  expect(core.sentTo("devices.refresh")).toEqual([]);

  await user().keyboard("{Escape}");
  await advance(50);
  await flush();
  expect(screen.queryByRole("dialog", { name: "Looking for your device" })).toBeNull();
  expect(core.sentTo("devices.refresh")).toEqual([{}]);
  expect(screen.getByRole("textbox", { name: "What should it do?" })).toHaveValue(
    "fix the build"
  );
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
});

it("holds Create while the chosen computer is offline, without choosing another, and lets it go once it is reached again", async () => {
  localStorage.removeItem("comma.newTaskChoice");
  let studio: "online" | "offline" = "online";
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [
              station("st_studio", "Studio", studio),
              station("st_mini", "Mac mini", "online"),
            ],
          }
        : undefined,
    calls: (name) => {
      if (name === "stations.profiles")
        return [
          {
            id: "work",
            name: "Work",
            runtimes: ["codex"],
            model: "gpt-5.5",
            models: ["gpt-5.5"],
          },
        ];
      if (name === "stations.newTask")
        return {
          session: "s_codex_1",
          thread: 1,
          groupId: "g1",
          conversationId: "station:st_studio:1",
        };
      return null;
    },
  });
  renderDialog(core);
  await flush();
  expect(core.sentTo("stations.profiles")).toEqual([
    { station: "st_studio", workspace: "w1" },
  ]);
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the build"
  );
  expect(screen.getByRole("button", { name: "Create" })).toBeEnabled();

  // It goes offline: the menu no longer offers it, and Create holds, by the button and by ⌘↵.
  studio = "offline";
  act(() => core.changed("stations"));
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  expect(screen.queryByRole("menuitemradio", { name: "Studio" })).toBeNull();
  expect(screen.getByRole("menuitemradio", { name: "Mac mini" })).toBeInTheDocument();
  await user().keyboard("{Escape}");
  expect(screen.getByRole("button", { name: "Create" })).toBeDisabled();
  await user().click(screen.getByRole("textbox", { name: "What should it do?" }));
  await user().keyboard("{Meta>}{Enter}{/Meta}{Control>}{Enter}{/Control}");
  await flush();
  expect(core.sentTo("stations.newTask")).toEqual([]);
  // Nothing else was chosen for it.
  expect(core.sentTo("stations.profiles")).toEqual([
    { station: "st_studio", workspace: "w1" },
  ]);

  // Reached again, it takes the Task.
  studio = "online";
  act(() => core.changed("stations"));
  await flush();
  expect(screen.getByRole("button", { name: "Create" })).toBeEnabled();
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  expect(core.sentTo("stations.newTask")).toEqual([
    expect.objectContaining({ station: "st_studio", text: "fix the build" }),
  ]);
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

/** A signed-in subscription as the core shows it. */
const subscription = (id: string, source: string, name: string) => ({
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
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(<NewStationTaskDialog onClose={vi.fn()} workspace="w1" />),
  });
  const page = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks/$workspaceId/$groupId/$conversationId",
    component: () => null,
  });
  render(
    <RouterProvider
      router={createRouter({
        routeTree: rootRoute.addChildren([page]),
        history: createMemoryHistory({ initialEntries: ["/"] }),
      })}
    />
  );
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

  await user().type(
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
  await user().type(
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
  await user().type(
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

it("as a request's card, declines it or accepts it with the chosen model", async () => {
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
              models: [
                {
                  id: "gpt-5.5",
                  name: "GPT 5.5",
                  vendor: "openai",
                  efforts: [],
                  serving: ["p1"],
                },
              ],
              cloudTaskModels: [{ id: "gpt-5.5", name: "GPT 5.5", vendor: "openai" }],
            }
          : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "taskRequests.accept") return { task: { group_id: "g1", id: "c9" } };
      return null;
    },
  });
  const onClose = vi.fn();
  const request = { id: "trq_1", title: "From Sam", content: "Summarize Q3" };
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(
        <NewStationTaskDialog onClose={onClose} request={request} workspace="w1" />
      ),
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

  // A card, not a dialog, opening with the request's words; no files can be added.
  expect(screen.getByTestId("task-request-card")).toBeTruthy();
  expect(screen.queryByRole("dialog")).toBeNull();
  expect(screen.getByRole("textbox", { name: "What should it do?" })).toHaveProperty(
    "value",
    "Summarize Q3"
  );
  expect(screen.queryByTestId("new-station-task-attach")).toBeNull();

  await user().click(screen.getByRole("button", { name: "Decline" }));
  await flush();
  expect(sent.find(([name]) => name === "taskRequests.decline")?.[1]).toEqual({
    workspace: "w1",
    request: "trq_1",
  });
  expect(onClose).toHaveBeenCalledTimes(1);

  sent.length = 0;
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(sent.find(([name]) => name === "taskRequests.accept")?.[1]).toEqual({
    workspace: "w1",
    request: "trq_1",
    content: "Summarize Q3",
    run: { kind: "cloud", model: "gpt-5.5" },
  });
  expect(decodeURIComponent(router.state.location.pathname)).toBe("/tasks/w1/g1/c9");
});

it("as a request's card, accepts into Comma's cloud with the built-in Task model where no profile serves one", async () => {
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              models: [],
              cloudTaskModels: [{ id: null }],
              agents: {
                workspace_id: "w1",
                agents: { router: {} },
                task_model: { selection: { kind: "builtin" } },
                task_place: { place: { kind: "salix" } },
              },
            }
          : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "taskRequests.accept") return { task: { group_id: "g1", id: "c9" } };
      return null;
    },
  });
  const onClose = vi.fn();
  const request = { id: "trq_1", title: "From Sam", content: "Summarize Q3" };
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(
        <NewStationTaskDialog onClose={onClose} request={request} workspace="w1" />
      ),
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

  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Comma built-in"
  );
  expect(screen.getByRole("button", { name: "Model" })).toBeEnabled();
  expect(screen.getByRole("button", { name: "Create task" })).toBeEnabled();

  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(sent.find(([name]) => name === "taskRequests.accept")?.[1]).toEqual({
    workspace: "w1",
    request: "trq_1",
    content: "Summarize Q3",
    run: { kind: "cloud" },
  });
  expect(decodeURIComponent(router.state.location.pathname)).toBe("/tasks/w1/g1/c9");
});

/** A workspace whose invite the person accepted, as the core's `taskRequests` topic lists it. */
const requestTarget = (grant: string, owner: string, name: string, sentToday = 0) => ({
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

it("switches to a New request where the person may send them, and sends the words alone to the chosen owner", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : topic.topic === "taskRequests"
            ? {
                workspace: "w1",
                incoming: [],
                grants: [],
                targets: [
                  // Its day's requests are spent: it cannot be chosen.
                  requestTarget("trg_full", "Ann", "Ann's", 20),
                  requestTarget("trg_cat", "CatsJuice", "Cats"),
                  requestTarget("trg_bo", "Bo", "Bo's"),
                ],
                sent: [],
                links: [],
                error: false,
              }
            : undefined,
    calls: (name) => (name === "taskRequests.send" ? { status: "pending" } : null),
  });
  const onClose = vi.fn();
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(<NewStationTaskDialog onClose={onClose} workspace="w1" />),
  });
  render(
    <RouterProvider
      router={createRouter({
        routeTree: rootRoute,
        history: createMemoryHistory({ initialEntries: ["/"] }),
      })}
    />
  );
  await flush();

  await user().click(screen.getByRole("button", { name: "Request" }));
  // Whom it goes to leads the title, the first who can take one chosen; nothing of what runs it, and no files.
  expect(screen.getByRole("button", { name: "Send to" })).toHaveTextContent(
    "CatsJuice"
  );
  // Each person by name and avatar, read through the person's grant.
  expect(core.sentTo("files.read")).toContainEqual({
    source: "target-avatar",
    grant: "trg_cat",
    revision: "avt_trg_cat",
  });
  expect(screen.queryByRole("button", { name: "Model" })).toBeNull();
  expect(screen.queryByTestId("new-station-task-attach")).toBeNull();
  expect(screen.queryByRole("button", { name: "Create task" })).toBeNull();
  expect(screen.getByRole("button", { name: "Send" })).toBeDisabled();

  await user().click(screen.getByRole("button", { name: "Send to" }));
  expect(screen.getByRole("menuitemradio", { name: /Ann/ })).toHaveAttribute(
    "aria-disabled",
    "true"
  );
  await user().click(screen.getByRole("menuitemradio", { name: /Bo/ }));
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    " review the deck "
  );
  await user().click(screen.getByRole("button", { name: "Send" }));
  await flush();
  expect(core.sentTo("taskRequests.send")).toEqual([
    {
      grant: "trg_bo",
      content: "review the deck",
      key: expect.any(String),
      workspace: "w1",
    },
  ]);
  expect(core.sentTo("chat.startTask")).toEqual([]);
  expect(onClose).toHaveBeenCalled();
});

/** The window in a router, on a core whose person may send requests to `targets`. */
const inRouter = (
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
  return render(
    <RouterProvider
      router={createRouter({
        routeTree: createRootRoute({ component: () => core.wrap(dialog) }),
        history: createMemoryHistory({ initialEntries: ["/"] }),
      })}
    />
  );
};

it("keeps a plain title where the person may send no requests, and opens as a request to the target it is given", async () => {
  const { unmount } = inRouter(
    [],
    <NewStationTaskDialog onClose={() => {}} workspace="w1" />
  );
  await flush();
  expect(screen.queryByRole("button", { name: "Request" })).toBeNull();
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  unmount();

  inRouter(
    [
      requestTarget("trg_cat", "CatsJuice", "Cats"),
      requestTarget("trg_bo", "Bo", "Bo's"),
    ],
    <NewStationTaskDialog onClose={() => {}} requestTo="trg_bo" workspace="w1" />
  );
  await flush();
  expect(screen.getByRole("button", { name: "Request" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(screen.getByRole("button", { name: "Send to" })).toHaveTextContent("Bo");
});

it("keeps the recipient it was opened for when they can take no more today, and holds Send", async () => {
  inRouter(
    [
      requestTarget("trg_ann", "Ann", "Ann's", 20),
      requestTarget("trg_bo", "Bo", "Bo's"),
    ],
    <NewStationTaskDialog onClose={() => {}} requestTo="trg_ann" workspace="w1" />
  );
  await flush();
  expect(screen.getByRole("button", { name: "Send to" })).toHaveTextContent("Ann");
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "review the deck"
  );
  expect(screen.getByRole("button", { name: "Send" })).toBeDisabled();
});

const companyTargets = [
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

it.each([
  { targets: [], name: "empty" },
  { targets: [requestTarget("trg_ann", "Ann", "Ann's", 20)], name: "full" },
])(
  "requires an explicit company Swarm when personal recipients are $name",
  async ({ targets }) => {
    inRouter(
      targets,
      <NewStationTaskDialog onClose={() => {}} workspace="w1" />,
      companyTargets
    );
    await flush();

    await user().click(screen.getByRole("button", { name: "Request" }));
    await user().type(
      screen.getByRole("textbox", { name: "What should it do?" }),
      "Review the sample tickets"
    );

    expect(screen.getByRole("button", { name: "Send" })).toBeDisabled();

    const recipient = screen.getByRole("button", { name: /Send to/ });
    await user().click(recipient);
    const acme = screen.getByRole("group", {
      name: "Company Swarm / Acme Labs / Organization pays",
    });
    const sample = screen.getByRole("group", {
      name: "Company Swarm / Sample Studio / Organization pays",
    });
    expect(
      within(acme).getByRole("menuitemradio", { name: "Support Desk" })
    ).toBeVisible();
    await user().click(
      within(sample).getByRole("menuitemradio", { name: "Support Desk" })
    );
    expect(recipient).toHaveTextContent("Support Desk");
    expect(screen.getByTestId("swarm-request-destination")).toHaveTextContent(
      "Company Swarm / Sample Studio / Organization pays"
    );
    expect(screen.getByRole("button", { name: "Send" })).toBeEnabled();
  }
);

it.each([
  {
    refusal: { code: "inbound_whitelist_denied", status: 403 },
    says: "This Swarm only takes requests from people with access to it. Ask a Swarm admin to add you under Access, then try again.",
  },
  {
    refusal: { code: "forbidden", status: 403 },
    says: "You can't send requests to this Swarm now.",
  },
])(
  "says in words why a company Swarm refused the request ($refusal.code)",
  async ({ refusal, says }) => {
    const onClose = vi.fn();
    inRouter(
      [],
      <NewStationTaskDialog onClose={onClose} workspace="w1" />,
      companyTargets,
      (name) => {
        if (name === "taskRequests.sendSwarm")
          throw Object.assign(new Error(refusal.code), refusal);
        return null;
      }
    );
    await flush();
    await user().click(screen.getByRole("button", { name: "Request" }));
    await user().type(
      screen.getByRole("textbox", { name: "What should it do?" }),
      "Review the sample tickets"
    );
    await user().click(screen.getByRole("button", { name: /Send to/ }));
    const acme = screen.getByRole("group", {
      name: "Company Swarm / Acme Labs / Organization pays",
    });
    await user().click(
      within(acme).getByRole("menuitemradio", { name: "Support Desk" })
    );
    await user().click(screen.getByRole("button", { name: "Send" }));
    await flush();

    expect(screen.getByRole("alert")).toHaveTextContent(says);
    expect(screen.queryByText(refusal.code)).toBeNull();
    expect(onClose).not.toHaveBeenCalled();
  }
);

it("lists Monoid workspaces in the machine picker, runs on workspace default or a reported runtime model, and shows its toast", async () => {
  const path = `/uploads/${"f".repeat(22)}-spec.pdf`;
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
                    id: "dev_monoid_online",
                    name: "Acme · tokyo-mac",
                    connected: true,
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
                  {
                    id: "dev_monoid_offline",
                    name: "Staging · pvg-1",
                    connected: false,
                    connectedAt: "2026-11-24T00:00:00.000Z",
                    workspace: "Staging Lab",
                    emoji: null,
                    station: "pvg-1",
                    stationCount: 1,
                    taskModels: {},
                  },
                  {
                    id: "dev_monoid_waiting",
                    name: null,
                    connected: false,
                    connectedAt: null,
                    workspace: null,
                    emoji: null,
                    station: null,
                    stationCount: null,
                  },
                ],
                error: null,
                pending: null,
              }
            : undefined,
    calls: (name) =>
      name === "chat.uploadTaskFile"
        ? { name: "spec.pdf", path, size: 4 }
        : name === "chat.startTask"
          ? { groupId: "grp_1", conversationId: "cnv_monoid_1" }
          : null,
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
  expect(screen.getByRole("menuitemradio", { name: "Staging Lab" })).toHaveAttribute(
    "aria-disabled",
    "true"
  );
  expect(screen.getByRole("menuitemradio", { name: "Monoid" })).toHaveAttribute(
    "aria-disabled",
    "true"
  );
  await user().click(screen.getByRole("menuitemradio", { name: "Acme Engineering" }));
  await flush();

  // No sandbox repo picker is shown; the first reported model is chosen, by its catalog name.
  expect(screen.queryByRole("button", { name: "Repository" })).toBeNull();
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Claude Opus 5.5"
  );

  // The model picker lists only what the station reports, each runtime under Runtime: no Workspace default, and
  // a model the catalog knows by its name there.
  await user().click(screen.getByRole("button", { name: "Model" }));
  expect(screen.queryByRole("menuitemradio", { name: "Workspace default" })).toBeNull();
  expect(screen.getByRole("menuitemradio", { name: "Codex" })).toBeVisible();
  await user().hover(screen.getByRole("menuitem", { name: "Claude Code" }));
  await advance(250);
  const claudeMenu = within(screen.getByRole("menu", { name: "Claude Code" }));
  expect(
    claudeMenu.getByRole("menuitemradio", { name: "Claude Opus 5.5" })
  ).toBeVisible();
  await user().click(
    claudeMenu.getByRole("menuitemradio", { name: "claude-sonnet-5-5" })
  );
  await flush();

  await user().upload(fileInput(), spec());
  await flush();
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "run smoke tests"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();

  expect(core.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      stillfail: {
        deviceId: "dev_monoid_online",
        provider: "claude",
        model: "claude-sonnet-5-5",
      },
      text: "run smoke tests",
      uploads: [{ name: "spec.pdf", path }],
    },
  ]);
  expect(router.state.location.pathname).toBe("/");
  expect(onClose).toHaveBeenCalled();
  const createdToast = await screen.findByTestId("new-task-created-toast");
  await user().click(within(createdToast).getByRole("button", { name: "Open task" }));
  await flush();
  expect(router.state.location.pathname).toBe("/tasks/w1/grp_1/cnv_monoid_1");
});

it("allows submitting on a Monoid workspace with empty taskModels using Monoid default", async () => {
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
                    id: "dev_monoid_empty",
                    name: "Solo",
                    connected: true,
                    connectedAt: "2026-11-25T00:00:00.000Z",
                    workspace: "Solo Workspace",
                    emoji: null,
                    station: null,
                    stationCount: 1,
                    taskModels: {},
                  },
                ],
                error: null,
                pending: null,
              }
            : undefined,
    calls: (name) =>
      name === "chat.startTask"
        ? { groupId: "grp_1", conversationId: "cnv_monoid_default" }
        : null,
  });
  const router = renderDialog(core);
  await flush();

  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Solo Workspace" }));
  await flush();
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Monoid default"
  );
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "check status"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();

  expect(core.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      stillfail: { deviceId: "dev_monoid_empty" },
      text: "check status",
    },
  ]);
  expect(router.state.location.pathname).toBe("/");
  expect(await screen.findByTestId("new-task-created-toast")).toBeVisible();
});

it("starts a Task together, closes the panel, shows its toast, and opens it on press", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : topic.topic === "taskRequests"
            ? {
                workspace: "w1",
                incoming: [],
                grants: [],
                targets: [],
                sent: [],
                links: [],
                people: [
                  {
                    id: "usr_sam",
                    name: "Sam",
                    email: "sam@example.com",
                    avatar: null,
                  },
                ],
                error: false,
              }
            : undefined,
    calls: (name) =>
      name === "collaborations.start"
        ? { task: { id: "cnv_together", group_id: "grp_1" } }
        : null,
  });
  const onClose = vi.fn();
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(
        <CommaWebClientSettingsProvider
          initialSettings={{ ...defaultCommaClientSettings, peopleEnabled: true }}
        >
          <NewStationTaskDialog onClose={onClose} workspace="w1" />
        </CommaWebClientSettingsProvider>
      ),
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

  await user().click(screen.getByRole("button", { name: "Group" }));
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "plan launch together"
  );
  await user().click(screen.getByRole("button", { name: "Send" }));
  await flush();

  expect(core.sentTo("collaborations.start")).toEqual([
    {
      workspace: "w1",
      people: ["usr_sam"],
      content: "plan launch together",
      key: expect.any(String),
    },
  ]);
  expect(onClose).toHaveBeenCalled();
  expect(router.state.location.pathname).toBe("/");
  const createdToast = await screen.findByTestId("new-task-created-toast");
  await user().click(within(createdToast).getByRole("button", { name: "Open task" }));
  await flush();
  expect(router.state.location.pathname).toBe("/tasks/w1/grp_1/cnv_together");
});

it("calls onCreated and still raises the created toast without navigating", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => (name === "chat.startTask" ? cloudTask : null),
  });
  const onClose = vi.fn();
  const onCreated = vi.fn();
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(
        <NewStationTaskDialog onClose={onClose} onCreated={onCreated} workspace="w1" />
      ),
  });
  const router = createRouter({
    routeTree: rootRoute,
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(
    <>
      <RouterProvider router={router} />
      <Toaster />
    </>
  );
  await flush();

  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "refresh the feed"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();

  expect(onClose).toHaveBeenCalled();
  expect(onCreated).toHaveBeenCalledWith({ conversationId: "c_task", groupId: "g1" });
  expect(router.state.location.pathname).toBe("/");
  expect(await screen.findByTestId("new-task-created-toast")).toBeVisible();
});

it("truncates long toast previews at grapheme boundaries without splitting emoji surrogate pairs", async () => {
  const boundaryEmoji = `${"a".repeat(159)}😀`;
  const overLimit = `${boundaryEmoji}tail`;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => (name === "chat.startTask" ? cloudTask : null),
  });
  renderDialog(core);
  await flush();

  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    overLimit
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();

  const createdToast = await screen.findByTestId("new-task-created-toast");
  expect(within(createdToast).getByText(`${boundaryEmoji}…`)).toBeVisible();
});

const monoidTopic = (connected = true) => ({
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

it("remembers the chosen Monoid workspace and model across reopening the dialog", async () => {
  const makeCore = (
    stationsValue:
      | ReturnType<typeof monoidTopic>
      | {
          stations: null;
          error: null;
          pending: null;
        }
  ) =>
    createScriptedCore({
      values: (topic) =>
        topic.topic === "stations"
          ? { workspace: topic.workspace, loading: false, stations: [] }
          : topic.topic === "models"
            ? workspaceModels
            : topic.topic === "pluginStations" && topic.plugin === "stillfail"
              ? stationsValue
              : undefined,
      calls: (name) =>
        name === "chat.startTask"
          ? { groupId: "grp_1", conversationId: "cnv_monoid_saved" }
          : null,
    });

  const firstCore = makeCore(monoidTopic(true));
  renderDialog(firstCore);
  await flush();

  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Acme Engineering" }));
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().hover(screen.getByRole("menuitem", { name: "Claude Code" }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "Claude Code" })).getByRole(
      "menuitemradio",
      { name: "Claude Opus 5.5" }
    )
  );
  await flush();
  cleanup();

  // Reopening waits on pluginStations if stations settles first, then restores Monoid and its model.
  const secondCore = makeCore({
    stations: null,
    error: null,
    pending: null,
  });
  renderDialog(secondCore);
  await flush();
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "false"
  );

  secondCore.emit("pluginStations", monoidTopic(true));
  await flush();

  expect(screen.getByRole("button", { name: "Acme Engineering" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Claude Opus 5.5"
  );

  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "run again"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  expect(secondCore.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      stillfail: {
        deviceId: "dev_monoid_online",
        provider: "claude",
        model: "claude-opus-5-5",
      },
      text: "run again",
    },
  ]);
  cleanup();

  // Another workspace keeps its own default without reading w1's remembered Monoid choice.
  renderDialog(makeCore(monoidTopic(true)), "w2");
  await flush();
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
});

/** The machine chip names the Monoid workspace, then its station in grey. */
function expectChip(stationName: string) {
  const chip = screen.getByRole("button", { name: "Acme Lab" });
  expect(chip).toHaveAttribute("aria-pressed", "true");
  void stationName;
}

const acmeLab = (stations: { id: string; name: string }[]) => ({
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

it("chooses a station of a Monoid workspace in its submenu, keeps the model, and falls back once it is gone", async () => {
  localStorage.removeItem("comma.newTaskChoice");
  const studio = { id: "st_studio", name: "Studio Mac" };
  const linux = { id: "st_linux", name: "Linux Build" };
  const mini = { id: "st_mini", name: "Office Mini" };
  const makeCore = (stations: { id: string; name: string }[]) =>
    createScriptedCore({
      values: (topic) =>
        topic.topic === "stations"
          ? { workspace: topic.workspace, loading: false, stations: [] }
          : topic.topic === "models"
            ? workspaceModels
            : topic.topic === "pluginStations" && topic.plugin === "stillfail"
              ? acmeLab(stations)
              : undefined,
      calls: (name) =>
        name === "chat.startTask"
          ? { groupId: "grp_1", conversationId: "cnv_monoid_station" }
          : null,
    });

  // The station Comma reaches the workspace through is listed first and marked.
  renderDialog(makeCore([linux, studio, mini]));
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  const root = screen.getByRole("menu", { name: "Machine" });
  expect(
    within(root)
      .getAllByRole("menuitemradio")
      .map((row) => row.textContent)
  ).toEqual(expect.arrayContaining(["Studio Mac", "Linux Build", "Office Mini"]));
  await user().click(within(root).getByRole("menuitemradio", { name: "Linux Build" }));
  await flush();
  expectChip("Linux Build");
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().hover(screen.getByRole("menuitem", { name: "Claude Code" }));
  await advance(250);
  await user().click(
    within(screen.getByRole("menu", { name: "Claude Code" })).getByRole(
      "menuitemradio",
      {
        name: "Claude Opus 5.5",
      }
    )
  );
  await flush();
  cleanup();

  // Reopened, the station and the model stay chosen, and the Task goes to that station.
  const again = makeCore([linux, studio, mini]);
  renderDialog(again);
  await flush();
  expectChip("Linux Build");
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Claude Opus 5.5"
  );
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "build"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  expect(again.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      stillfail: {
        deviceId: "dev_acme",
        station: "st_linux",
        provider: "claude",
        model: "claude-opus-5-5",
      },
      text: "build",
    },
  ]);
  cleanup();

  // Once that station is gone, the workspace stays chosen on its own station, with its model.
  const gone = makeCore([studio, mini]);
  renderDialog(gone);
  await flush();
  expectChip("Studio Mac");
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Claude Opus 5.5"
  );
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "build"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  expect(gone.sentTo("chat.startTask")).toEqual([
    expect.objectContaining({
      stillfail: expect.objectContaining({
        deviceId: "dev_acme",
        station: "st_studio",
      }),
    }),
  ]);
  cleanup();

  // With one station it is chosen as a whole, as before.
  const single = makeCore([studio]);
  renderDialog(single);
  await flush();
  expect(screen.getByRole("button", { name: "Acme Lab" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  await user().click(screen.getByRole("button", { name: "Machine" }));
  expect(screen.getByRole("menuitemradio", { name: "Acme Lab" })).toBeVisible();
  localStorage.removeItem("comma.newTaskChoice");
});

it("falls back when the remembered Monoid workspace is offline without erasing the preference", async () => {
  const coreWith = (connected: boolean) =>
    createScriptedCore({
      values: (topic) =>
        topic.topic === "stations"
          ? { workspace: "w1", loading: false, stations: [] }
          : topic.topic === "models"
            ? workspaceModels
            : topic.topic === "pluginStations" && topic.plugin === "stillfail"
              ? monoidTopic(connected)
              : undefined,
    });

  renderDialog(coreWith(true));
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Acme Engineering" }));
  await flush();
  cleanup();

  renderDialog(coreWith(false));
  await flush();
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  cleanup();

  renderDialog(coreWith(true));
  await flush();
  expect(screen.getByRole("button", { name: "Acme Engineering" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Claude Opus 5.5"
  );
});

it("remembers Cloud computer or Comma station selections even when another station is online", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_studio", "Studio", "online")],
          }
        : topic.topic === "models"
          ? {
              ...workspaceModels,
              models: [
                ...workspaceModels.models,
                {
                  id: "gpt-5.5",
                  name: "GPT 5.5",
                  vendor: "openai",
                  efforts: [],
                  serving: ["p1"],
                },
              ],
              cloudTaskModels: [
                ...workspaceModels.cloudTaskModels,
                { id: "gpt-5.5", name: "GPT 5.5", vendor: "openai" },
              ],
            }
          : undefined,
    calls: (name) =>
      name === "stations.profiles"
        ? [
            {
              id: "work",
              name: "Work",
              runtimes: ["codex"],
              model: "gpt-5.5",
              models: ["gpt-5.5", "gpt-5.4"],
            },
          ]
        : null,
  });

  renderDialog(core);
  await flush();
  expect(screen.getByRole("button", { name: "Studio" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );

  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Cloud computer" }));
  await user().click(screen.getByRole("button", { name: "Model" }));
  await user().click(screen.getByRole("menuitemradio", { name: "GPT 5.5" }));
  await flush();
  cleanup();

  renderDialog(core);
  await flush();
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent("GPT 5.5");
});

it("keeps New task preference separate from accepting a Task request", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_studio", "Studio", "online")],
          }
        : topic.topic === "models"
          ? workspaceModels
          : topic.topic === "pluginStations" && topic.plugin === "stillfail"
            ? monoidTopic(true)
            : undefined,
  });

  renderDialog(core);
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Acme Engineering" }));
  await flush();
  cleanup();

  render(
    <RouterProvider
      router={createRouter({
        routeTree: createRootRoute({
          component: () =>
            core.wrap(
              <NewStationTaskDialog
                onClose={() => {}}
                request={{ id: "req_1", title: "Review deck", content: "Please check" }}
                workspace="w1"
              />
            ),
        }),
        history: createMemoryHistory({ initialEntries: ["/"] }),
      })}
    />
  );
  await flush();
  expect(screen.getByRole("button", { name: "Machine" })).toHaveTextContent("Studio");
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Cloud computer" }));
  await flush();
  cleanup();

  renderDialog(core);
  await flush();
  expect(screen.getByRole("button", { name: "Acme Engineering" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
});

it("offers a Team Workspace's Tasks both the cloud and connected machines and submits via Cloud computer when online stations have no local CLI profiles", async () => {
  const read: string[] = [];
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    onSubscribe: (topic) => read.push(String(topic.topic)),
    values: (topic) =>
      topic.topic === "workspaces"
        ? {
            status: "ready",
            activeWorkspaceId: "w_team",
            workspaces: [
              { id: "w_team", groupId: "g_team", name: "Acme", kind: "team" },
            ],
          }
        : topic.topic === "stations"
          ? {
              workspace: "w_team",
              loading: false,
              stations: [station("st_studio", "Studio", "online")],
            }
          : topic.topic === "models"
            ? {
                workspace: "w_team",
                catalog: { sources: {}, models: [] },
                presets: [],
                profiles: [],
                moreProfiles: false,
                models: [],
                cloudTaskModels: [
                  { id: null, explicit: true },
                  { id: "gpt-5.5", name: "GPT-5.5", vendor: "openai" },
                ],
                error: false,
              }
            : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "chat.startTask") {
        return { conversationId: "task_team_1", groupId: "g_team" };
      }
      return {};
    },
  });
  renderDialog(core, "w_team");
  await flush();
  expect(read).toContain("stations");
  expect(read).toContain("pluginStations");
  // Machine picker lists both Cloud computer and the online Studio, with Cloud computer selected by default.
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await flush();
  const cloudRadio = screen.getByRole("menuitemradio", { name: "Cloud computer" });
  expect(cloudRadio).toBeVisible();
  expect(cloudRadio).toHaveAttribute("aria-checked", "true");
  expect(screen.getByRole("menuitemradio", { name: /Studio/ })).toBeVisible();
  await user().keyboard("{Escape}");
  await flush();
  // Typing a prompt submits cleanly without needing any local CLI profile.
  await user().type(screen.getByRole("textbox"), "Summarize local report");
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(sent.some(([name]) => name === "chat.startTask")).toBe(true);
});

it("runs a Team Workspace's Task on a member's computer in its cloud: the org's model, the computer as where it works", async () => {
  const read: string[] = [];
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    onSubscribe: (topic) => read.push(String(topic.topic)),
    values: (topic) =>
      topic.topic === "workspaces"
        ? {
            status: "ready",
            activeWorkspaceId: "w_team",
            workspaces: [
              { id: "w_team", groupId: "g_team", name: "Acme", kind: "team" },
            ],
          }
        : topic.topic === "stations"
          ? {
              workspace: "w_team",
              loading: false,
              stations: [],
              ownComputers: [
                {
                  id: "st_studio",
                  name: "Studio",
                  deviceId: "dev_studio",
                  link: { state: "online" },
                },
              ],
            }
          : topic.topic === "models"
            ? {
                workspace: "w_team",
                catalog: { sources: {}, models: [] },
                presets: [],
                profiles: [],
                moreProfiles: false,
                models: [],
                cloudTaskModels: [{ id: null, explicit: true }],
                error: false,
              }
            : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "chat.startTask")
        return { conversationId: "task_team_2", groupId: "g_team" };
      return {};
    },
  });
  renderDialog(core, "w_team");
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await flush();
  await user().click(screen.getByRole("menuitemradio", { name: /Studio/ }));
  await flush();
  await user().type(screen.getByRole("textbox"), "Open my report folder");
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  // No personal CLI profile is read or used: the Task is made in the cloud and works on the computer.
  expect(sent.map(([name]) => name)).not.toContain("stations.profiles");
  expect(sent.map(([name]) => name)).not.toContain("stations.newTask");
  expect(sent.find(([name]) => name === "chat.startTask")?.[1]).toMatchObject({
    workspaceId: "w_team",
    model: null,
    computer: { deviceId: "dev_studio" },
    text: "Open my report folder",
  });
});

it("holds a Team Workspace's Task while its chosen computer is offline, and lets it go once it is reached again", async () => {
  let studio: "online" | "offline" = "online";
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspaces"
        ? {
            status: "ready",
            activeWorkspaceId: "w_team",
            workspaces: [
              { id: "w_team", groupId: "g_team", name: "Acme", kind: "team" },
            ],
          }
        : topic.topic === "stations"
          ? {
              workspace: "w_team",
              loading: false,
              stations: [],
              ownComputers: [
                {
                  id: "st_studio",
                  name: "Studio",
                  deviceId: "dev_studio",
                  link: { state: studio },
                },
              ],
            }
          : topic.topic === "models"
            ? {
                workspace: "w_team",
                catalog: { sources: {}, models: [] },
                presets: [],
                profiles: [],
                moreProfiles: false,
                models: [],
                cloudTaskModels: [{ id: null, explicit: true }],
                error: false,
              }
            : undefined,
    calls: (name) =>
      name === "chat.startTask"
        ? { conversationId: "task_team_3", groupId: "g_team" }
        : {},
  });
  renderDialog(core, "w_team");
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await flush();
  await user().click(screen.getByRole("menuitemradio", { name: /Studio/ }));
  await flush();
  await user().type(screen.getByRole("textbox"), "Open my report folder");
  expect(screen.getByRole("button", { name: "Create" })).toBeEnabled();

  studio = "offline";
  act(() => core.changed("stations"));
  await flush();
  expect(screen.getByRole("button", { name: "Create" })).toBeDisabled();
  await user().click(screen.getByRole("textbox"));
  await user().keyboard("{Meta>}{Enter}{/Meta}{Control>}{Enter}{/Control}");
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([]);

  studio = "online";
  act(() => core.changed("stations"));
  await flush();
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([
    expect.objectContaining({
      computer: { deviceId: "dev_studio" },
      text: "Open my report folder",
    }),
  ]);
});

it("runs a Team Workspace's Task on a connected computer that has no station, without installing one", async () => {
  const sent: [string, unknown][] = [];
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspaces"
        ? {
            status: "ready",
            activeWorkspaceId: "w_team",
            workspaces: [
              { id: "w_team", groupId: "g_team", name: "Acme", kind: "team" },
            ],
          }
        : topic.topic === "stations"
          ? { workspace: "w_team", loading: false, stations: [] }
          : topic.topic === "devices"
            ? {
                devices: [
                  {
                    device_id: "dev_laptop",
                    name: "Laptop",
                    status: "connected",
                    tasks_readiness: "device_needs_station",
                  },
                ],
              }
            : topic.topic === "models"
              ? {
                  workspace: "w_team",
                  catalog: { sources: {}, models: [] },
                  presets: [],
                  profiles: [],
                  moreProfiles: false,
                  models: [],
                  cloudTaskModels: [{ id: null, explicit: true }],
                  error: false,
                }
              : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "chat.startTask")
        return { conversationId: "task_team_3", groupId: "g_team" };
      return {};
    },
  });
  renderDialog(core, "w_team");
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await flush();
  await user().click(screen.getByRole("menuitemradio", { name: /Laptop/ }));
  await flush();
  await user().type(screen.getByRole("textbox"), "Open my report folder");
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  expect(sent.find(([name]) => name === "chat.startTask")?.[1]).toMatchObject({
    workspaceId: "w_team",
    computer: { deviceId: "dev_laptop" },
  });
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
  const router = createRouter({
    routeTree: createRootRoute({
      component: () =>
        core.wrap(<NewStationTaskDialog onClose={() => {}} workspace="w1" />),
    }),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(<RouterProvider router={router} />);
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

  await user().type(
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
  const router = createRouter({
    routeTree: createRootRoute({
      component: () =>
        core.wrap(<NewStationTaskDialog onClose={() => {}} workspace="w1" />),
    }),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(<RouterProvider router={router} />);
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

  await user().type(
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

  await user().type(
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

it("lists connected connector-only computers under Your devices with an install prompt that opens Devices settings", async () => {
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "stations")
        return { workspace: "w1", loading: false, stations: [] };
      if (topic.topic === "devices")
        return {
          workspace: "w1",
          cloud: null,
          hasMore: false,
          loading: false,
          failed: false,
          checks: {},
          devices: [
            {
              device_id: "dev_conn_1",
              name: "Lin's MacBook",
              status: "connected",
              allows_operations: true,
              tasks_readiness: "device_needs_station",
              device_runtimes: [],
            },
            // Below Full access its station reports no Tasks: the server says device_needs_station, yet it has a
            // station; its user raises Access instead of installing one.
            {
              device_id: "dev_read_1",
              name: "Read-only Mac",
              status: "connected",
              allows_operations: false,
              access: "read",
              station_id: "station-read-1",
              tasks_readiness: "device_needs_station",
              device_runtimes: [],
            },
            // An old connector reports no access; the server says "read" when it allows no operations. It still
            // needs a station, not more access.
            {
              device_id: "dev_old_1",
              name: "Old connector PC",
              status: "connected",
              allows_operations: false,
              access: "read",
              tasks_readiness: "device_needs_station",
              device_runtimes: [],
            },
            {
              device_id: "dev_offline_1",
              name: "Offline Mac",
              status: "disconnected",
              allows_operations: true,
              tasks_readiness: "offline",
              device_runtimes: [],
            },
          ],
        };
      return undefined;
    },
  });
  const onClose = vi.fn();
  let overlayState: { open: boolean; category: string | undefined } = {
    open: false,
    category: undefined,
  };
  function OverlaySpy() {
    const overlay = useCommaSettingsOverlay();
    overlayState = { open: overlay.open, category: overlay.category };
    return null;
  }
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(
        <CommaSettingsOverlayProvider>
          <OverlaySpy />
          <NewStationTaskDialog onClose={onClose} workspace="w1" />
        </CommaSettingsOverlayProvider>
      ),
  });
  const router = createRouter({
    routeTree: rootRoute,
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(<RouterProvider router={router} />);
  await flush();

  // Does not auto-select the connector-only computer as an execution station.
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );

  await user().click(screen.getByRole("button", { name: "Machine" }));
  const devices = within(screen.getByRole("group", { name: "Your devices" }));
  const item = devices.getByRole("menuitemradio", { name: "Lin's MacBook" });
  expect(item).toHaveTextContent("Station not installed · Install");
  const readOnly = devices.getByRole("menuitemradio", { name: "Read-only Mac" });
  expect(readOnly).toHaveTextContent("Access not Full · Change");
  expect(readOnly).not.toHaveTextContent("Station not installed");
  expect(
    devices.getByRole("menuitemradio", { name: "Old connector PC" })
  ).toHaveTextContent("Station not installed · Install");
  expect(devices.queryByRole("menuitemradio", { name: "Offline Mac" })).toBeNull();

  // Choosing it closes the dialog and opens Settings > Devices.
  await user().click(item);
  await flush();
  expect(onClose).toHaveBeenCalledTimes(1);
  expect(overlayState).toEqual({ open: true, category: "devices" });
});

it("enables the Create task button once text is entered and submits on mod+enter from focused chips, not open menus", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => (name === "chat.startTask" ? cloudTask : null),
  });
  renderDialog(core);
  await flush();

  const createButton = screen.getByRole("button", { name: "Create task" });
  expect(createButton).toBeDisabled();

  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "ship shortcut hint"
  );
  expect(createButton).toBeEnabled();

  // While a chip menu popover is open, ⌘↵ does not submit the dialog.
  await user().click(screen.getByRole("button", { name: "Model" }));
  expect(screen.getByRole("menu")).toBeVisible();
  await user().keyboard("{Meta>}{Enter}{/Meta}");
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([]);

  // Closing the menu leaves focus on the chip; ⌘↵ submits from there.
  await user().keyboard("{Escape}");
  expect(screen.queryByRole("menu")).toBeNull();
  act(() => {
    screen.getByRole("button", { name: "Machine" }).focus();
  });
  await user().keyboard("{Meta>}{Enter}{/Meta}");
  await flush();
  expect(core.sentTo("chat.startTask")).toEqual([
    {
      workspaceId: "w1",
      key: expect.any(String),
      model: { id: "claude-opus-5-5", name: "Claude Opus 5.5" },
      text: "ship shortcut hint",
    },
  ]);
});

it("auto-selects an online own computer with no enrolled stations and creates a Task on it", async () => {
  const sent: [string, unknown][] = [];
  const ownId = "ab".repeat(32);
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [],
            ownComputers: [
              {
                id: ownId,
                name: "Lin's MacBook",
                deviceId: "dev_own",
                link: { state: "online", via: "direct" },
              },
            ],
          }
        : undefined,
    calls: (name, params) => {
      sent.push([name, params]);
      if (name === "stations.profiles")
        return [
          {
            id: "work",
            name: "Work",
            runtimes: ["claude"],
            model: "claude-fable-5-2",
            models: ["claude-fable-5-2"],
          },
        ];
      if (name === "stations.newTask")
        return {
          session: "s_claude_1",
          thread: 1,
          groupId: "g1",
          conversationId: `station:${ownId}:1`,
        };
      return null;
    },
  });
  renderDialog(core);
  await flush();

  expect(screen.getByRole("button", { name: "Lin's MacBook" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(sent).toContainEqual([
    "stations.profiles",
    { station: ownId, workspace: "w1" },
  ]);
  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "run local tests"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();

  expect(sent.find(([name]) => name === "stations.newTask")?.[1]).toMatchObject({
    station: ownId,
    workspace: "w1",
    runtime: "claude",
    profile: "work",
    model: "claude-fable-5-2",
    text: "run local tests",
  });
});

it("surfaces the station's 4xx error message when creating a Task fails", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_mac", "Lin's Mac", "online")],
          }
        : undefined,
    calls: (name) => {
      if (name === "stations.profiles")
        return [
          {
            id: "cloud",
            name: "Workspace Cloud",
            runtimes: ["claude"],
            model: "claude-fable-5-2",
            models: ["claude-fable-5-2"],
          },
        ];
      if (name === "stations.newTask") {
        const err = new Error("no claude profile configured") as Error & {
          code?: string;
        };
        err.code = "http_400";
        return Promise.reject(err);
      }
      return null;
    },
  });
  renderDialog(core);
  await flush();

  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "check why this failed"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();

  expect(screen.getByRole("alert")).toHaveTextContent("no claude profile configured");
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

  await user().type(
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
  await user().type(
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
  await user().type(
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

it("falls back to Cloud computer without persisting when the auto-picked online station has no runnable profiles", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_empty", "MacBook", "online")],
          }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => {
      if (name === "stations.profiles") return [];
      if (name === "chat.startTask") return { groupId: "g1", conversationId: "t1" };
      return null;
    },
  });

  renderDialog(core);
  await flush();
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  // Auto-fallback must not persist to localStorage.
  expect(readNewTaskChoice("w1")).toBeUndefined();

  await user().type(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "run in cloud"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("chat.startTask")).toHaveLength(1);
});

it("skips an auto-picked online station with no profiles and selects the next online station that has profiles", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [
              station("st_empty", "MacBook", "online"),
              station("st_ready", "Studio", "online"),
            ],
          }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name, params) => {
      if (name === "stations.profiles") {
        const st = (params as { station?: string } | undefined)?.station;
        return st === "st_ready"
          ? [
              {
                id: "claude",
                name: "Claude",
                runtimes: ["claude"],
                model: "claude-sonnet-4-6",
                models: ["claude-sonnet-4-6"],
              },
            ]
          : [];
      }
      return null;
    },
  });

  renderDialog(core);
  await flush();
  expect(screen.getByRole("button", { name: "Studio" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(readNewTaskChoice("w1")).toBeUndefined();
});

it("does not bounce away when the user manually picks a local station with no profiles", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_empty", "MacBook", "online")],
          }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => (name === "stations.profiles" ? [] : null),
  });

  renderDialog(core);
  await flush();
  // Auto-picked fell back to Cloud computer.
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );

  // User explicitly chooses the empty local station.
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: /MacBook/ }));
  await flush();
  expect(screen.getByRole("button", { name: "MacBook" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
});

it("preserves a remembered online local station even when it has no profiles", async () => {
  updateNewTaskChoice("w1", { machine: "st_empty" });
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_empty", "MacBook", "online")],
          }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => (name === "stations.profiles" ? [] : null),
  });

  renderDialog(core);
  await flush();
  expect(screen.getByRole("button", { name: "MacBook" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
});

it("holds attachments while probing an auto-picked station and uploads once to the final fallback target", async () => {
  // 1. Auto-picked station A delays and returns [] -> falls back to Cloud computer; 0 uploads to A, 1 to cloud.
  let resolveA!: (value: unknown) => void;
  const coreCloud = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_empty", "MacBook", "online")],
          }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => {
      if (name === "stations.profiles")
        return new Promise((resolve) => {
          resolveA = resolve;
        });
      if (name === "chat.uploadTaskFile")
        return { name: "spec.pdf", path: "/uploads/spec.pdf", size: 4 };
      if (name === "stations.upload")
        return { name: "spec.pdf", path: "/uploads/spec.pdf", size: 4 };
      return null;
    },
  });

  renderDialog(coreCloud);
  await flush();
  await user().upload(fileInput(), spec());
  await advance(50);
  // Still probing st_empty: no upload sent yet.
  expect(coreCloud.sentTo("stations.upload")).toEqual([]);
  expect(coreCloud.sentTo("chat.uploadTaskFile")).toEqual([]);

  resolveA([]);
  await flush();
  await advance(50);
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(coreCloud.sentTo("stations.upload")).toEqual([]);
  expect(coreCloud.sentTo("chat.uploadTaskFile")).toHaveLength(1);
  cleanup();

  // 2. Auto-picked station A delays and returns [] -> advances to station B; 0 uploads to A, 1 to B.
  let resolveA2!: (value: unknown) => void;
  const coreNext = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [
              station("st_empty", "MacBook", "online"),
              station("st_ready", "Studio", "online"),
            ],
          }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name, params) => {
      if (name === "stations.profiles") {
        const st = (params as { station?: string } | undefined)?.station;
        if (st === "st_empty")
          return new Promise((resolve) => {
            resolveA2 = resolve;
          });
        return [
          {
            id: "claude",
            name: "Claude",
            runtimes: ["claude"],
            model: "claude-sonnet-4-6",
            models: ["claude-sonnet-4-6"],
          },
        ];
      }
      if (name === "stations.upload")
        return { name: "spec.pdf", path: "/uploads/spec.pdf", size: 4 };
      return null;
    },
  });

  renderDialog(coreNext);
  await flush();
  await user().upload(fileInput(), spec());
  await advance(50);
  expect(coreNext.sentTo("stations.upload")).toEqual([]);

  resolveA2([]);
  await flush();
  await advance(50);
  expect(screen.getByRole("button", { name: "Studio" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(coreNext.sentTo("stations.upload")).toEqual([
    { workspace: "w1", station: "st_ready", name: "spec.pdf", bytes: "JVBERg==" },
  ]);
});
