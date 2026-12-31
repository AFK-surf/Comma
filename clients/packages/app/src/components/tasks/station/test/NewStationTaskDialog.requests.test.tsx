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
import {
  CommaSettingsOverlayProvider,
  useCommaSettingsOverlay,
} from "../../../settingsOverlay";
import { NewStationTaskDialog } from "../NewStationTaskDialog";
import { readNewTaskChoice } from "../newTaskChoice";
import {
  acmeLab,
  cloudTask,
  companyTargets,
  expectChip,
  fileInput,
  fillPrompt,
  monoidTopic,
  renderDialog,
  renderDialogWithRouter,
  renderRequestDialog,
  requestTarget,
  spec,
  station,
  user,
  workspaceModels,
} from "../../../../test/newStationTaskDialogHarness";

afterEach(() => {
  act(() => toast.dismissAll());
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
  await fillPrompt(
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
  await fillPrompt(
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
    { station: "st_mini", workspace: "w1" },
  ]);
  await fillPrompt(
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
  // Nothing else was chosen for it (no additional profile load beyond the initial online overview prefetch).
  expect(core.sentTo("stations.profiles")).toEqual([
    { station: "st_studio", workspace: "w1" },
    { station: "st_mini", workspace: "w1" },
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

  // A card, not a dialog, opening focused with the request's immutable read-only words; no files can be added.
  const card = screen.getByTestId("task-request-card");
  expect(card).toBeTruthy();
  expect(screen.queryByRole("dialog")).toBeNull();
  const textbox = screen.getByRole("textbox", { name: "What should it do?" });
  expect(textbox).toHaveProperty("value", "Summarize Q3");
  expect(textbox).toHaveAttribute("readonly");
  expect(textbox).toHaveAttribute("aria-readonly", "true");
  expect(textbox).toHaveFocus();
  await user().type(textbox, " edited");
  expect(textbox).toHaveValue("Summarize Q3");
  expect(within(card).queryByRole("heading", { level: 2 })).toBeNull();
  expect(within(card).queryByText("From Sam")).toBeNull();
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
    run: { kind: "cloud" },
  });
  expect(decodeURIComponent(router.state.location.pathname)).toBe("/tasks/w1/g1/c9");
});

it("as a request's card on a local station, maps station_id to device_id, ignores dropped and pasted files, submits on Cmd+Enter, and localizes task_run_refused", async () => {
  const sent: [string, unknown][] = [];
  let acceptAttempt = 0;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "stations"
        ? {
            workspace: "w1",
            loading: false,
            stations: [station("st_sam", "sam.mac", "online")],
            ownComputers: [{ id: "st_sam", deviceId: "dev_sam", name: "sam.mac" }],
          }
        : topic.topic === "devices"
          ? {
              workspace: "w1",
              loading: false,
              devices: [
                {
                  device_id: "dev_sam",
                  station_id: "st_sam",
                  name: "sam.mac",
                  status: "connected",
                  isStillfailStation: false,
                  tasks_readiness: "ready",
                },
              ],
            }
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
      if (name === "stations.profiles") {
        return [
          {
            id: "work",
            name: "Claude",
            runtimes: ["claude"],
            model: "claude-fable-5-2",
            models: ["claude-fable-5-2"],
          },
        ];
      }
      if (name === "taskRequests.accept") {
        acceptAttempt += 1;
        if (acceptAttempt === 1) {
          throw Object.assign(new Error("task_run_refused"), {
            code: "task_run_refused",
            detail: {
              error: "task_run_refused",
              code: "task_run_refused",
              reason: "device_not_found",
              message: "that station is not known in this Group; check device.list",
            },
          });
        }
        if (acceptAttempt === 2) {
          throw Object.assign(new Error("task_run_refused"), {
            code: "task_run_refused",
            detail: {
              error: "task_run_refused",
              code: "task_run_refused",
              reason: "device_offline",
              message: "that station is not connected now; the Task was not made",
            },
          });
        }
        return { task: { group_id: "g1", id: "c9" } };
      }
      return null;
    },
  });
  const onClose = vi.fn();
  const request = { id: "trq_local", title: "Package Lite", content: "Package Lite" };
  const rootRoute = createRootRoute({
    component: () =>
      core.wrap(
        <NewStationTaskDialog onClose={onClose} request={request} workspace="w1" />
      ),
  });
  const pageRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks/$workspaceId/$groupId/$conversationId",
    component: () => null,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([pageRoute]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });
  render(
    <>
      <RouterProvider router={router} />
      <Toaster />
    </>
  );
  await flush();

  // Dropping or pasting a file on the request card does not start an upload or disable Create task.
  const card = screen.getByTestId("new-station-task");
  const textbox = screen.getByRole("textbox", { name: "What should it do?" });
  expect(textbox).toHaveFocus();
  const file = new File(["emoji"], "smirk.png", { type: "image/png" });
  const dropEvent = new Event("drop", { bubbles: true, cancelable: true });
  Object.defineProperty(dropEvent, "dataTransfer", {
    value: {
      files: [file],
      items: [{ kind: "file", getAsFile: () => file }],
      types: ["Files"],
    },
  });
  card.dispatchEvent(dropEvent);
  const pasteEvent = new Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(pasteEvent, "clipboardData", {
    value: {
      files: [file],
      items: [{ kind: "file", getAsFile: () => file }],
      types: ["Files"],
    },
  });
  textbox.dispatchEvent(pasteEvent);
  await flush();
  expect(sent.some(([name]) => name === "uploads.start")).toBe(false);
  expect(screen.getByRole("button", { name: "Create task" })).toBeEnabled();

  // Cmd+Enter works right after opening without clicking any other control, and shows localized reason (not raw agent text).
  await user().keyboard("{Meta>}{Enter}{/Meta}");
  await flush();
  expect(screen.getByRole("alert")).toHaveTextContent(
    "That computer is no longer available in this workspace."
  );
  expect(screen.getByRole("alert")).not.toHaveTextContent("device.list");
  expect(sent.find(([name]) => name === "taskRequests.accept")?.[1]).toEqual({
    workspace: "w1",
    request: "trq_local",
    run: {
      kind: "station",
      station: "dev_sam",
      provider: "claude",
      model: "claude-fable-5-2",
    },
  });

  // Offline reason maps to localized offline copy.
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  await advance(50);
  expect(screen.getByRole("alert")).toHaveTextContent(
    "That computer isn't connected now."
  );

  // Retrying succeeds with the same mapped device_id.
  await user().click(screen.getByRole("button", { name: "Create task" }));
  await flush();
  expect(decodeURIComponent(router.state.location.pathname)).toBe("/tasks/w1/g1/c9");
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
  render(core.wrap(<NewStationTaskDialog onClose={onClose} workspace="w1" />));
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
  await fillPrompt(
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

it("keeps a plain title where the person may send no requests, and opens as a request to the target it is given", async () => {
  const { unmount } = renderRequestDialog(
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

  renderRequestDialog(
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
  renderRequestDialog(
    [
      requestTarget("trg_ann", "Ann", "Ann's", 20),
      requestTarget("trg_bo", "Bo", "Bo's"),
    ],
    <NewStationTaskDialog onClose={() => {}} requestTo="trg_ann" workspace="w1" />
  );
  await flush();
  expect(screen.getByRole("button", { name: "Send to" })).toHaveTextContent("Ann");
  await fillPrompt(
    screen.getByRole("textbox", { name: "What should it do?" }),
    "review the deck"
  );
  expect(screen.getByRole("button", { name: "Send" })).toBeDisabled();
});

it.each([
  { targets: [], name: "empty" },
  { targets: [requestTarget("trg_ann", "Ann", "Ann's", 20)], name: "full" },
])(
  "requires an explicit company Swarm when personal recipients are $name",
  async ({ targets }) => {
    renderRequestDialog(
      targets,
      <NewStationTaskDialog onClose={() => {}} workspace="w1" />,
      companyTargets
    );
    await flush();

    await user().click(screen.getByRole("button", { name: "Request" }));
    await fillPrompt(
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
    refusal: { code: "timeout", status: 408 },
    says: "The request timed out. Try again.",
    zh: "请求超时，重试。",
  },
  {
    refusal: { code: "http_503", status: 503 },
    says: "The request failed (error 503).",
    zh: "请求失败（错误 503）。",
  },
  {
    refusal: { code: "inbound_whitelist_denied", status: 403 },
    says: "This Swarm only takes requests from people with access to it. Ask a Swarm admin to add you under Access, then try again.",
  },
  {
    refusal: { code: "forbidden", status: 403 },
    says: "You can’t send requests to this Swarm right now. Refresh the target list and try again, or ask a Swarm admin for access.",
    zh: "你目前无法向该 Swarm 发送请求。刷新目标列表后重试；若仍不可用，联系 Swarm 管理员确认权限。",
  },
])(
  "says in words why a company Swarm refused the request ($refusal.code)",
  async ({ refusal, says, zh }) => {
    const onClose = vi.fn();
    const { switchLocale } = renderRequestDialog(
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
    await fillPrompt(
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
    if (zh) {
      const alert = screen.getByRole("alert");
      switchLocale("zh-CN");
      expect(alert).toHaveTextContent(zh);
      switchLocale("en");
      expect(alert).toHaveTextContent(says);
    }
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
  await fillPrompt(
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
  const router = renderDialogWithRouter(core);
  await flush();

  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Solo Workspace" }));
  await flush();
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Monoid default"
  );
  await fillPrompt(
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

const makeMonoidChoiceCore = (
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

it("remembers the chosen Monoid workspace and model across reopening the dialog", async () => {
  const firstCore = makeMonoidChoiceCore(monoidTopic(true));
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
  const secondCore = makeMonoidChoiceCore({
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

  await fillPrompt(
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
  renderDialog(makeMonoidChoiceCore(monoidTopic(true)), "w2");
  await flush();
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
});

const makeAcmeStationCore = (stations: { id: string; name: string }[]) =>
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

it("chooses a station of a Monoid workspace in its submenu, keeps the model, and falls back once it is gone", async () => {
  localStorage.removeItem("comma.newTaskChoice");
  const studio = { id: "st_studio", name: "Studio Mac" };
  const linux = { id: "st_linux", name: "Linux Build" };
  const mini = { id: "st_mini", name: "Office Mini" };

  // The station Comma reaches the workspace through is listed first and marked.
  renderDialog(makeAcmeStationCore([linux, studio, mini]));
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
  const again = makeAcmeStationCore([linux, studio, mini]);
  renderDialog(again);
  await flush();
  expectChip("Linux Build");
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Claude Opus 5.5"
  );
  await fillPrompt(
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
  const gone = makeAcmeStationCore([studio, mini]);
  renderDialog(gone);
  await flush();
  expectChip("Studio Mac");
  expect(screen.getByRole("button", { name: "Model" })).toHaveTextContent(
    "Claude Opus 5.5"
  );
  await fillPrompt(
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
  const single = makeAcmeStationCore([studio]);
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

const makeOfflineMonoidCore = (connected: boolean) =>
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

it("falls back when the remembered Monoid workspace is offline without erasing the preference", async () => {
  renderDialog(makeOfflineMonoidCore(true));
  await flush();
  await user().click(screen.getByRole("button", { name: "Machine" }));
  await user().click(screen.getByRole("menuitemradio", { name: "Acme Engineering" }));
  await flush();
  cleanup();

  renderDialog(makeOfflineMonoidCore(false));
  await flush();
  expect(screen.getByRole("button", { name: "Task" })).toHaveAttribute(
    "aria-pressed",
    "true"
  );
  cleanup();

  renderDialog(makeOfflineMonoidCore(true));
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
    core.wrap(
      <NewStationTaskDialog
        onClose={() => {}}
        request={{ id: "req_1", title: "Review deck", content: "Please check" }}
        workspace="w1"
      />
    )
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
