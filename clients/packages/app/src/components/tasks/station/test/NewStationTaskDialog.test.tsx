import { renderWithLocale } from "../../../../test/renderWithLocale";
import {
  defaultCommaClientSettings,
  type NativeStateBridge,
  type ConnectorRuntimeScopeSnapshot,
} from "@comma/native-bridge";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { advance, flush } from "@comma/test-utils/fake-clock";
import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  within,
} from "@comma/test-utils/render";
import { Toaster, toast } from "@comma/ui/components/toast";
import {
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { afterEach, expect, it, vi } from "vitest";
import { CommaWebClientSettingsProvider } from "../../../commaClientSettings";
import { NewStationTaskDialog } from "../NewStationTaskDialog";
import { readNewTaskChoice, updateNewTaskChoice } from "../newTaskChoice";
import {
  cloudTask,
  fileInput,
  fillPrompt,
  renderDialog,
  renderDialogWithToaster,
  spec,
  station,
  user,
  workspaceModels,
} from "../../../../test/newStationTaskDialogHarness";

afterEach(() => {
  act(() => toast.dismissAll());
  Reflect.deleteProperty(globalThis, "commaNative");
  vi.unstubAllGlobals();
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
  await fillPrompt(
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

  await fillPrompt(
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
  await fillPrompt(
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
  await fillPrompt(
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
  await fillPrompt(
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

function stationWithUploadTimeout(path?: string) {
  return createScriptedCore({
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
      if (name === "stations.upload")
        throw Object.assign(new Error("The station did not answer."), {
          code: "timeout",
        });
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
}

it.each([
  ["en", "zh-CN", true],
  ["zh-CN", "en", true],
  ["zh-CN", "en", false],
] as const)(
  "updates the same station failure from %s to %s and back (over limit %s)",
  async (from, to, large) => {
    const core = stationWithUploadTimeout();
    const { switchLocale: setLocale } = renderWithLocale(
      <>
        {core.wrap(<NewStationTaskDialog onClose={() => {}} workspace="w1" />)}
        <Toaster />
      </>,
      from
    );
    await flush();

    const file = spec();
    if (large) Object.defineProperty(file, "size", { value: 8 * 1024 * 1024 + 1 });
    await user().upload(fileInput(), file);
    await advance(50);
    const notice = screen.getByTestId("chat-upload-error");
    const action = within(notice).getByRole("button", {
      name: from === "en" ? "Remove attachment" : "移除附件",
    });
    for (const [index, lang] of [from, to, from].entries()) {
      if (index > 0) setLocale(lang);
      const en = lang === "en";
      expect(screen.getByTestId("chat-upload-error")).toBe(notice);
      expect(notice).toHaveTextContent(
        en ? "spec.pdf upload failed" : "spec.pdf 上传失败"
      );
      expect(notice).toHaveTextContent(
        large
          ? en
            ? "This file is larger than 8 MB."
            : "文件超过 8 MB。"
          : en
            ? "Upload timed out"
            : "上传超时"
      );
      expect(notice).not.toHaveTextContent("The station did not answer.");
      expect(
        within(notice).getByRole("button", {
          name: en ? "Remove attachment" : "移除附件",
        })
      ).toBe(action);
      expect(
        !!within(notice).queryByRole("button", {
          name: en ? "Retry upload" : "重试上传",
        })
      ).toBe(!large);
    }
    await user().click(
      within(notice).getByRole("button", {
        name: from === "en" ? "Dismiss notification" : "关闭通知",
      })
    );
    await advance(600);
    for (const lang of [to, from]) {
      setLocale(lang);
      await advance(600);
      expect(screen.queryByTestId("chat-upload-error")).toBeNull();
    }
    expect(core.sentTo("stations.upload")).toHaveLength(large ? 0 : 1);
  }
);

it("holds the Task while a file failed to reach its station, and uploads it again where another place is chosen", async () => {
  const path = `/uploads/${"f".repeat(22)}-spec.pdf`;
  const core = stationWithUploadTimeout(path);
  const { switchLocale: setLocale } = renderWithLocale(
    <>
      {core.wrap(<NewStationTaskDialog onClose={() => {}} workspace="w1" />)}
      <Toaster />
    </>
  );
  await flush();
  await fillPrompt(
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

  const notice = await screen.findByTestId("chat-upload-error");
  setLocale("zh-CN");
  expect(notice).toHaveTextContent("spec.pdf 上传失败");
  expect(screen.getByTestId("chat-upload-error")).toBe(notice);
  setLocale("en");
  expect(notice).toHaveTextContent("spec.pdf upload failed");
  await user().click(
    within(notice).getByRole("button", { name: "Dismiss notification" })
  );
  await advance(600);
  for (const language of ["zh-CN", "en"] as const) {
    setLocale(language);
    await advance(600);
    expect(screen.queryByTestId("chat-upload-error")).toBeNull();
  }
  expect(core.sentTo("stations.upload")).toHaveLength(1);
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
      throw Object.assign(new Error("refused"), {
        code: "refused",
        detail: { message: "no plan serves claude-opus-5-5" },
      });
    },
  });
  renderDialog(core);
  await flush();
  await fillPrompt(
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

it("translates the same task creation timeout while the dialog stays open", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name) => {
      if (name === "chat.startTask")
        throw Object.assign(new Error("POST /v1/ took too long"), { code: "timeout" });
      return null;
    },
  });
  const { switchLocale } = renderWithLocale(
    core.wrap(<NewStationTaskDialog onClose={() => {}} workspace="w1" />)
  );
  await flush();
  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "fix the build"
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  await advance(50);
  const alert = screen.getByRole("alert");
  expect(alert).toHaveTextContent("The request timed out. Try again.");
  switchLocale("zh-CN");
  expect(alert).toHaveTextContent("请求超时，重试。");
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
  await fillPrompt(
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
  await fillPrompt(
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
  await fillPrompt(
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

  await fillPrompt(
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
  renderDialogWithToaster(core);
  await flush();

  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    overLimit
  );
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();

  const createdToast = await screen.findByTestId("new-task-created-toast");
  expect(within(createdToast).getByText(`${boundaryEmoji}…`)).toBeVisible();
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
  await fillPrompt(screen.getByRole("textbox"), "Summarize local report");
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
  await fillPrompt(screen.getByRole("textbox"), "Open my report folder");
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
  await fillPrompt(screen.getByRole("textbox"), "Open my report folder");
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
  await fillPrompt(screen.getByRole("textbox"), "Open my report folder");
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  expect(sent.find(([name]) => name === "chat.startTask")?.[1]).toMatchObject({
    workspaceId: "w_team",
    computer: { deviceId: "dev_laptop" },
  });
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
  await fillPrompt(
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
        Object.assign(err, { detail: { message: "no claude profile configured" } });
        return Promise.reject(err);
      }
      return null;
    },
  });
  renderDialog(core);
  await flush();

  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "check why this failed"
  );
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();

  expect(screen.getByRole("alert")).toHaveTextContent("no claude profile configured");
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

  await fillPrompt(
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

it("falls back non-destructively when a remembered online local station has no profiles, while preserving it in choiceEditor", async () => {
  updateNewTaskChoice("w1", { machine: "st_empty" });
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
  // Falls back from remembered 0-model st_empty to runnable st_ready without overwriting saved choice.
  expect(screen.getByRole("button", { name: "Studio" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(readNewTaskChoice("w1")?.machine).toBe("st_empty");

  cleanup();

  // In Settings › General choiceEditor, preserves the remembered station so the user can see and edit it.
  render(
    core.wrap(<NewStationTaskDialog choiceEditor onClose={() => {}} workspace="w1" />)
  );
  await flush();
  expect(screen.getByRole("button", { name: "Machine" })).toHaveTextContent("MacBook");
  localStorage.clear();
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

it("hoists This computer ahead of an orphaned CLI station on the same machine, prefetches overview facts without calling connectorRuntime.scope, and explains legacy CLI / expired credentials", async () => {
  localStorage.clear();
  const cliId = "c".repeat(64);
  const localId = "d".repeat(64);
  const snapshot: ConnectorRuntimeScopeSnapshot = {
    revision: 1,
    scopes: [{ available: true, scope: "", workspaceId: "w1", deviceId: "dev_local" }],
    legacyCliStationId: cliId,
  };
  const get = vi.fn(async () => snapshot);
  const state = Object.assign(get, {
    get,
    subscribe: vi.fn((listener: (s: ConnectorRuntimeScopeSnapshot) => void) => {
      queueMicrotask(() => listener(snapshot));
      return () => {};
    }),
  }) as NativeStateBridge<ConnectorRuntimeScopeSnapshot>;
  const scopeSpy = vi.fn(async () => snapshot.scopes[0]!);
  installNativeBridgeMock({
    platform: "electron",
    connectorRuntime: {
      scope: scopeSpy,
      setScope: vi.fn(async () => snapshot.scopes[0]!),
      state,
    },
  });

  let stationsValue = {
    workspace: "w1",
    loading: false,
    // Start WITHOUT pre-baked connectorAuthRequired/noModels: the dialog's overview prefetch must discover them!
    stations: [station(cliId, "Lin Mac", "online")],
    ownComputers: [
      {
        id: localId,
        name: "Lin Mac",
        deviceId: "dev_local",
        link: { state: "online" as const },
      },
    ],
  };

  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "workspaces") {
        return {
          status: "ready",
          workspaces: [
            { id: "w1", groupId: "g1", name: "Main", kind: "standard" as const },
          ],
          activeWorkspaceId: "w1",
        };
      }
      if (topic.topic === "stations") {
        return stationsValue;
      }
      if (topic.topic === "models") return workspaceModels;
      return undefined;
    },
    calls: (name, params) => {
      if (name === "stations.profiles") {
        const st = (params as { station?: string } | undefined)?.station;
        if (st === localId) {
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
        // Mirror Core's stations.profiles side-effect when /overview returns connectorState: "auth_required", profiles: [].
        stationsValue = {
          ...stationsValue,
          stations: stationsValue.stations.map((s) =>
            s.id === cliId ? { ...s, connectorAuthRequired: true, noModels: true } : s
          ),
        };
        core.emit("stations", stationsValue);
        return [];
      }
      return null;
    },
  });

  renderDialog(core);
  await flush();

  // Read-only state subscription never spawns/evicts workspace connectors via connectorRuntime.scope.
  expect(scopeSpy).not.toHaveBeenCalled();

  // `This computer` (localId) was hoisted ahead of enrolled `cliId` and queried first, while `cliId` was prefetched too!
  expect(core.sentTo("stations.profiles")[0]).toEqual({
    station: localId,
    workspace: "w1",
  });
  expect(core.sentTo("stations.profiles")).toContainEqual({
    station: cliId,
    workspace: "w1",
  });

  // Open the `···` Machine menu: both rows have clear, distinct badges discovered via live prefetch.
  await user().click(screen.getByRole("button", { name: "Machine" }));
  const items = screen.getAllByRole("menuitemradio", { name: "Lin Mac" });
  expect(items).toHaveLength(2);
  expect(within(items[0]!).getByText("This computer")).toBeVisible();
  expect(
    within(items[1]!).getByText("CLI station · Credentials expired")
  ).toBeVisible();

  // Clicking the legacy CLI station keeps it selected and explains how to stop and remove surf.comma.station.
  await user().click(items[1]!);
  await flush();
  expect(
    screen.getByText(/standalone CLI station \(~\/\.comma-station\)/i)
  ).toBeVisible();
});

it("promotes a cold-start computer that arrives online after a 0-model station fell back to Cloud computer", async () => {
  localStorage.clear();
  const emptyId = "e".repeat(64);
  const localId = "f".repeat(64);

  let stationsValue = {
    workspace: "w1",
    loading: false,
    stations: [station(emptyId, "Old CLI", "online")],
    ownComputers: [] as Array<{
      id: string;
      name: string;
      deviceId: string;
      link: { state: "online" };
    }>,
  };

  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "stations") return stationsValue;
      if (topic.topic === "models") return workspaceModels;
      return undefined;
    },
    calls: (name, params) => {
      if (name === "stations.profiles") {
        const st = (params as { station?: string } | undefined)?.station;
        return st === localId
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

  // `emptyId` returned 0 models, so the dialog fell back to Cloud computer (`Task`).
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );

  // Built-in `This computer` finishes cold-starting and links online.
  act(() => {
    stationsValue = {
      ...stationsValue,
      ownComputers: [
        {
          id: localId,
          name: "Built-in Mac",
          deviceId: "dev_local",
          link: { state: "online" as const },
        },
      ],
    };
    core.emit("stations", stationsValue);
  });
  await flush();

  // The dialog automatically promotes to `Built-in Mac` and loads its runnable Claude model!
  expect(screen.getByRole("button", { name: "Built-in Mac" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  expect(core.sentTo("stations.profiles")).toContainEqual({
    station: localId,
    workspace: "w1",
  });
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    /claude-sonnet-4-6|Claude Sonnet/i
  );
});

it("compacts an opaque PNG over 1.5 MB to JPEG via fitImageAttachment before uploading to cloud or station", async () => {
  const createBitmap = vi.fn(async () => ({
    width: 2592,
    height: 1158,
    close: vi.fn(),
  }));
  const jpegBytes = new Uint8Array([0xff, 0xd8, 0xff, 0xd9]);
  vi.stubGlobal("createImageBitmap", createBitmap);
  vi.stubGlobal(
    "OffscreenCanvas",
    class {
      constructor(
        readonly width: number,
        readonly height: number
      ) {}
      getContext() {
        return {
          drawImage: () => undefined,
          getImageData: () => ({
            data: new Uint8ClampedArray([255, 255, 255, 255]),
          }),
        };
      }
      async convertToBlob({ type }: { quality?: number; type: string }) {
        return new Blob([jpegBytes], { type });
      }
    }
  );
  try {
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
      calls: (name, params) => {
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
        if (name === "stations.upload") {
          const p = params as { name: string };
          return { name: p.name, path: `/tmp/${p.name}`, size: jpegBytes.length };
        }
        if (name === "chat.uploadTaskFile") {
          const p = params as { name: string };
          return { name: p.name, path: `/uploads/${p.name}`, size: jpegBytes.length };
        }
        return null;
      },
    });
    renderDialog(core);
    await flush();

    const bigPng = new File(
      [new Uint8Array([0x89, 0x50, 0x4e, 0x47])],
      "screenshot.png",
      {
        type: "image/png",
      }
    );
    Object.defineProperty(bigPng, "size", { value: 6_000_000 });
    await user().upload(fileInput(), bigPng);
    await flush();
    await advance(50);
    await flush();

    expect(core.sentTo("stations.upload")).toEqual([
      {
        workspace: "w1",
        station: "st_mac",
        name: "screenshot.jpg",
        bytes: "/9j/2Q==",
      },
    ]);
    expect(createBitmap).toHaveBeenCalledTimes(1);

    // Switching to Cloud reuses the cached fitted JPEG without re-decoding.
    await user().click(screen.getByRole("button", { name: "Task" }));
    await flush();
    await advance(50);
    await flush();
    expect(core.sentTo("chat.uploadTaskFile")).toEqual([
      {
        workspaceId: "w1",
        name: "screenshot.jpg",
        bytes: jpegBytes,
      },
    ]);
    expect(createBitmap).toHaveBeenCalledTimes(1);
  } finally {
    vi.unstubAllGlobals();
  }
});

it("transcodes HEIC to JPEG via whiteboard.transcodeImage on macOS New Task without unsupported toast", async () => {
  const heicBytes = new Uint8Array([0x00, 0x00, 0x00, 0x18]);
  const jpegBytes = new Uint8Array([0xff, 0xd8, 0xff, 0xd9]);

  installNativeBridgeMock({ os: "macos" });
  const coreMac = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name, params) => {
      if (name === "whiteboard.transcodeImage") {
        return {
          bytes: jpegBytes,
          name: "IMG_1.jpg",
          mediaType: "image/jpeg",
        };
      }
      if (name === "chat.uploadTaskFile") {
        const p = params as { name: string };
        return { name: p.name, path: `/uploads/${p.name}`, size: jpegBytes.length };
      }
      return null;
    },
  });
  renderDialogWithToaster(coreMac);
  await flush();

  const heic = new File([heicBytes], "IMG_1.HEIC", { type: "image/heic" });
  fireEvent.change(fileInput(), { target: { files: [heic] } });
  await flush();
  await advance(50);
  await flush();

  expect(coreMac.sentTo("whiteboard.transcodeImage")).toEqual([
    {
      bytes: heicBytes,
      name: "IMG_1.HEIC",
      mediaType: "image/heic",
    },
  ]);
  expect(coreMac.sentTo("chat.uploadTaskFile")).toEqual([
    {
      workspaceId: "w1",
      name: "IMG_1.jpg",
      bytes: jpegBytes,
    },
  ]);
  expect(screen.queryByTestId("chat-heic-unsupported")).toBeNull();
});

it("turns HEIC away with chat-heic-unsupported toast on non-macOS browsers", async () => {
  const heicBytes = new Uint8Array([0x00, 0x00, 0x00, 0x18]);
  const coreWeb = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: () => null,
  });
  renderDialogWithToaster(coreWeb);
  await flush();

  const heicWeb = new File([heicBytes], "IMG_1.HEIC", { type: "image/heic" });
  fireEvent.change(fileInput(), { target: { files: [heicWeb] } });
  await flush();

  expect(coreWeb.sentTo("whiteboard.transcodeImage")).toEqual([]);
  expect(coreWeb.sentTo("chat.uploadTaskFile")).toEqual([]);
  expect(screen.getByTestId("chat-heic-unsupported")).toBeVisible();
});

it("unmounting NewStationTaskDialog during delayed macOS HEIC transcode cancels upload with zero RPCs and zero leaked blob URLs", async () => {
  const heicBytes = new Uint8Array([0x00, 0x00, 0x00, 0x18]);
  const jpegBytes = new Uint8Array([0xff, 0xd8, 0xff, 0xd9]);
  let resolveTranscode!: (value: {
    bytes: Uint8Array;
    name: string;
    mediaType: string;
  }) => void;
  const transcodePending = new Promise<{
    bytes: Uint8Array;
    name: string;
    mediaType: string;
  }>((resolve) => {
    resolveTranscode = resolve;
  });

  installNativeBridgeMock({ os: "macos" });
  const createObjectURL = vi.spyOn(URL, "createObjectURL");
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? { workspace: "w1", loading: false, stations: [] }
        : topic.topic === "models"
          ? workspaceModels
          : undefined,
    calls: (name, params) => {
      if (name === "whiteboard.transcodeImage") return transcodePending;
      if (name === "chat.uploadTaskFile") {
        const p = params as { name: string };
        return { name: p.name, path: `/uploads/${p.name}`, size: jpegBytes.length };
      }
      return null;
    },
  });
  const { unmount } = renderDialogWithToaster(core);
  await flush();

  const heic = new File([heicBytes], "IMG_UNMOUNT.HEIC", { type: "image/heic" });
  fireEvent.change(fileInput(), { target: { files: [heic] } });
  await flush();
  expect(core.sentTo("whiteboard.transcodeImage")).toHaveLength(1);

  // Close/unmount dialog while HEIC transcode is still in flight, then resolve transcode.
  unmount();
  resolveTranscode({
    bytes: jpegBytes,
    name: "IMG_UNMOUNT.jpg",
    mediaType: "image/jpeg",
  });
  await flush();
  await advance(50);
  await flush();

  expect(core.sentTo("chat.uploadTaskFile")).toEqual([]);
  expect(core.sentTo("stations.upload")).toEqual([]);
  expect(createObjectURL).not.toHaveBeenCalled();
  createObjectURL.mockRestore();
});

it("scopes station CAS to one uncommitted draft while reusing immutable cloud VFS receipts across tasks", async () => {
  let stationUploadCount = 0;
  const imgBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47]);
  const makeImg = () => new File([imgBytes], "snap.png", { type: "image/png" });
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
    calls: (name, params) => {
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
      if (name === "stations.upload") {
        stationUploadCount += 1;
        const p = params as { name: string };
        return {
          name: p.name,
          path: `/tmp/staging-${stationUploadCount}-${p.name}`,
          size: imgBytes.length,
        };
      }
      if (name === "stations.newTask") {
        return {
          session: `s_codex_${stationUploadCount}`,
          thread: stationUploadCount,
          groupId: "g1",
          conversationId: `station:st_mac:${stationUploadCount}`,
        };
      }
      if (name === "chat.uploadTaskFile") {
        const p = params as { name: string };
        return { name: p.name, path: `/uploads/${p.name}`, size: imgBytes.length };
      }
      if (name === "chat.startTask") return cloudTask;
      return null;
    },
  });

  // 1) Task A on MacBook: switch MacBook -> Cloud -> MacBook within one uncommitted draft reuses draftStationCas (1 station upload), then submit Task A.
  const first = renderDialog(core);
  await flush();
  await user().upload(fileInput(), makeImg());
  await flush();
  await advance(50);
  await flush();
  expect(core.sentTo("stations.upload")).toHaveLength(1);

  await user().click(screen.getByRole("button", { name: "Task" }));
  await flush();
  expect(core.sentTo("chat.uploadTaskFile")).toHaveLength(1);

  await user().click(screen.getByRole("button", { name: "MacBook" }));
  await flush();
  await advance(50);
  await flush();
  expect(core.sentTo("stations.upload")).toHaveLength(1);

  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  expect(core.sentTo("stations.newTask")).toHaveLength(1);
  first.unmount();

  // 2) Reopen New Task for Task B on MacBook with identical image: MUST re-upload fresh staging file (stations.upload called 2 times).
  const second = renderDialog(core);
  await flush();
  await user().upload(fileInput(), makeImg());
  await flush();
  await advance(50);
  await flush();
  expect(core.sentTo("stations.upload")).toHaveLength(2);
  await user().click(screen.getByRole("button", { name: "Create" }));
  await flush();
  expect(core.sentTo("stations.newTask")).toHaveLength(2);
  second.unmount();

  // 3) Reopen New Task on Cloud with identical image across tasks A & B: immutable Router VFS receipt reused (chat.uploadTaskFile stays 1).
  const third = renderDialog(core);
  await flush();
  await user().click(screen.getByRole("button", { name: "Task" }));
  await flush();
  await user().upload(fileInput(), makeImg());
  await flush();
  expect(core.sentTo("chat.uploadTaskFile")).toHaveLength(1);
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(core.sentTo("chat.startTask")).toHaveLength(1);
  third.unmount();
});
