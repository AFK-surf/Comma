import { renderWithLocale } from "../../../test/renderWithLocale";
import { messages, initializeCommaI18n } from "@comma/i18n";
import type { CallFn } from "@comma/core-client";
import { downloadDriveFile, downloadDriveFiles } from "../driveTransfers";
import type {
  DriveBatchDownloaded,
  DriveDownloaded,
  DriveFile,
  DriveSpace,
  DriveValue,
} from "@comma/core/contract";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import {
  act,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { Toaster, toast } from "@comma/ui/components/toast";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { HomeSpacesScope } from "../../homeSpacesFlag";
import { resetDriveStoreForTest } from "../driveStore";

// Drive's page over a scripted core: what it shows of the core's `drive` and which calls it makes.
// What those calls do — the node, the hosted Drive, System Files — is tested in packages/core/test/drive-files.test.ts.

vi.mock("@tanstack/react-router", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@tanstack/react-router")>()),
  useNavigate: () => vi.fn(),
  useSearch: () => ({}),
}));
vi.mock("../../chat/ChatProvider", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../../chat/ChatProvider")>()),
  useChatRegistry: () => ({}),
}));
vi.mock("../../chat-sidebar/ChatSidebarContext", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../../chat-sidebar/ChatSidebarContext")>()),
  useChatSidebarActions: () => ({
    closeDrivePreview: vi.fn(),
    openDrivePreview: vi.fn(),
  }),
  useRegisterChatSidebarHost: () => {},
}));

const { DriveRoute } = await import("../DriveRoute");
const { DrivePreviewPanel } = await import("../DrivePreviewPanel");

const file = (
  id: string,
  name: string,
  sizeBytes: number,
  extra: Partial<DriveFile> = {}
) =>
  ({
    contentsHash: `hash-${id}`,
    deviceId: "this-mac",
    id,
    modifiedAt: 1_750_000_000_000,
    name,
    sizeBytes,
    spaceId: "space-a",
    ...extra,
  }) satisfies DriveFile;

const folderA: DriveSpace = {
  id: "space-a",
  name: "Folder A",
  originPath: "/Users/me/Folder A",
  synced: false,
  writable: true,
};
const shared: DriveSpace = { id: "space-shared", name: "Shared", writable: false };

function deviceDrive(): DriveValue {
  return {
    node: { status: "ready" },
    devices: [{ id: "this-mac", label: "This Mac", current: true }],
    spaces: [folderA, shared],
    files: [
      file("pdf", "Openai.pdf", 900_000),
      file("logo", "logo.svg", 300),
      file("shot", "Screenshot.png", 40_000),
    ],
    originDeviceId: "this-mac",
    versionPolicy: "newest",
    localSyncEnabled: false,
    localSyncRoot: "/Users/me/Drive",
    syncHistory: [],
    transfers: [],
  };
}

/** The page over a core holding `drive`; `answer` answers each call and may change `drive`, which the page is then sent. */
function renderDrive(
  drive: DriveValue,
  answer: (name: string, params: Record<string, unknown>) => unknown = () => null,
  { homeSpaces = true } = {}
) {
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "drive" ? drive : undefined),
    calls: async (name, params) => {
      const result = await answer(name, params as Record<string, unknown>);
      core.changed("drive");
      return result;
    },
  });
  const user = userEvent.setup();
  const { switchLocale } = renderWithLocale(
    core.wrap(
      <>
        <HomeSpacesScope enabled={homeSpaces}>
          <DriveRoute />
        </HomeSpacesScope>
        <Toaster />
      </>
    )
  );
  return { core, user, switchLocale };
}

beforeEach(() => {
  // jsdom has no layout; the virtualized file list renders rows for an 800px viewport.
  vi.spyOn(HTMLElement.prototype, "clientHeight", "get").mockReturnValue(800);
  vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(800);
  installNativeBridgeMock({ platform: "electron" });
  resetDriveStoreForTest();
});

afterEach(() => {
  act(() => toast.dismissAll());
  initializeCommaI18n(["en"]);
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

const openMenu = (user: ReturnType<typeof userEvent.setup>, target: Element) =>
  user.pointer({ keys: "[MouseRight]", target });

const menuItems = async () =>
  within(await screen.findByRole("menu"))
    .getAllByRole("menuitem")
    .map((item) => item.textContent);

const fileRows = () => screen.getAllByTestId(/^drive-file-(pdf|logo|shot)$/);

it("sorts by the header, and deletes the selection through the core", async () => {
  const drive = deviceDrive();
  const { core, user } = renderDrive(drive, (name, params) => {
    if (name === "drive.delete") {
      const gone = new Set(params.files as string[]);
      drive.files = drive.files.filter((entry) => !gone.has(entry.id));
    }
    return null;
  });
  const byName = await screen.findByTestId("drive-sort-name");
  // Name ascending is the resting sort, case-insensitive and natural.
  expect(byName).toHaveAttribute("data-sort-direction", "asc");
  await waitFor(() =>
    expect(fileRows()[0]).toHaveAttribute("data-testid", "drive-file-logo")
  );
  await user.click(screen.getByTestId("drive-sort-size"));
  await user.click(screen.getByTestId("drive-sort-size"));
  expect(screen.getByTestId("drive-sort-size")).toHaveAttribute(
    "data-sort-direction",
    "desc"
  );
  expect(fileRows()[0]).toHaveAttribute("data-testid", "drive-file-pdf");

  await user.click(screen.getByRole("checkbox", { name: "Select all files" }));
  expect(await screen.findByTestId("drive-selection-bar")).toHaveTextContent(
    "3 selected"
  );
  await user.click(await screen.findByTestId("drive-delete-selected"));
  // The selection is confirmed as a list, so "3 files" is never a guess.
  const dialog = await screen.findByRole("dialog", { name: "Delete 3 files?" });
  expect(
    within(within(dialog).getByTestId("drive-delete-files")).getAllByRole("listitem")
  ).toHaveLength(3);
  await user.click(within(dialog).getByRole("button", { name: "Delete" }));
  expect(await screen.findByText("Folder is empty")).toBeInTheDocument();
  expect(core.sentTo("drive.delete")).toEqual([{ files: ["pdf", "logo", "shot"] }]);
  expect(screen.queryByTestId("drive-selection-bar")).toBeNull();
});

it("keeps files offline and deletes one from its row menu", async () => {
  const drive = deviceDrive();
  const { core, user } = renderDrive(drive, (name, params) => {
    const ids = new Set(params.files as string[]);
    if (name === "drive.keepOffline")
      drive.files = drive.files.map((entry) =>
        ids.has(entry.id)
          ? { ...entry, keepOffline: params.keepOffline as boolean }
          : entry
      );
    if (name === "drive.delete")
      drive.files = drive.files.filter((entry) => !ids.has(entry.id));
    return null;
  });
  await openMenu(user, await screen.findByTestId("drive-file-pdf"));
  expect(await menuItems()).toEqual([
    "Ask Comma",
    "Download",
    "Keep Offline",
    "Delete",
  ]);

  // Keep Offline pins the file; the menu then offers to undo it.
  await user.click(screen.getByRole("menuitem", { name: "Keep Offline" }));
  expect(await screen.findByTestId("drive-file-pinned-pdf")).toBeInTheDocument();
  await openMenu(user, screen.getByTestId("drive-file-pdf"));
  expect(
    await screen.findByRole("menuitem", { name: "Stop Keeping Offline" })
  ).toBeInTheDocument();
  await user.keyboard("{Escape}");

  // Delete asks first; Escape keeps the file, and only the sheet's Delete removes it.
  await openMenu(user, screen.getByTestId("drive-file-pdf"));
  await user.click(await screen.findByRole("menuitem", { name: "Delete" }));
  await screen.findByRole("dialog", { name: "Delete “Openai.pdf”?" });
  await user.keyboard("{Escape}");
  await waitFor(() =>
    expect(screen.queryByRole("dialog", { name: "Delete “Openai.pdf”?" })).toBeNull()
  );
  expect(core.sentTo("drive.delete")).toEqual([]);
  await openMenu(user, screen.getByTestId("drive-file-pdf"));
  await user.click(await screen.findByRole("menuitem", { name: "Delete" }));
  const dialog = await screen.findByRole("dialog", { name: "Delete “Openai.pdf”?" });
  await user.click(within(dialog).getByRole("button", { name: "Delete" }));
  await waitFor(() => expect(screen.queryByTestId("drive-file-pdf")).toBeNull());
  expect(await screen.findByTestId("comma-drive-delete")).toHaveTextContent(
    "“Openai.pdf” was removed from the space."
  );

  // A selected row's menu acts on the whole selection.
  await user.click(within(screen.getByTestId("drive-file-shot")).getByRole("checkbox"));
  await user.click(within(screen.getByTestId("drive-file-logo")).getByRole("checkbox"));
  await openMenu(user, screen.getByTestId("drive-file-shot"));
  expect(await menuItems()).toEqual([
    "Ask Comma",
    "Download all",
    "Keep Offline",
    "Delete",
  ]);
  await user.click(screen.getByRole("menuitem", { name: "Keep Offline" }));
  expect(
    await screen.findByTestId("comma-drive-keep-offline-selection")
  ).toHaveTextContent("2 files stay on this");
  expect(core.sentTo("drive.keepOffline")).toEqual([
    { files: ["pdf"], keepOffline: true },
    { files: ["logo", "shot"], keepOffline: true },
  ]);
});

it("deletes a space only after its name is typed", async () => {
  const drive = deviceDrive();
  const { core, user } = renderDrive(drive, (name, params) => {
    if (name === "drive.removeSpace")
      drive.spaces = drive.spaces.filter((space) => space.id !== params.space);
    return null;
  });
  await openMenu(user, await screen.findByTestId("drive-space-space-shared"));
  await user.click(await screen.findByRole("menuitem", { name: "Delete" }));
  const dialog = await screen.findByRole("dialog", { name: "Delete “Shared”?" });
  const field = within(dialog).getByRole("textbox");
  await user.type(field, "Share");
  expect(within(dialog).getByRole("button", { name: "Delete" })).toBeDisabled();
  await user.type(field, "d");
  await user.click(within(dialog).getByRole("button", { name: "Delete" }));
  await waitFor(() =>
    expect(screen.queryByTestId("drive-space-space-shared")).toBeNull()
  );
  expect(core.sentTo("drive.removeSpace")).toEqual([{ space: "space-shared" }]);
  expect(await screen.findByTestId("comma-drive-stop-sharing")).toBeInTheDocument();
});

it("adds a folder picked on this device as a space, and shows it", async () => {
  const drive = deviceDrive();
  const { core, user } = renderDrive(drive, (name) => {
    if (name !== "drive.addSpace") return null;
    drive.spaces = [
      ...drive.spaces,
      { id: "space-photos", name: "Photos", writable: true },
    ];
    return { space: "space-photos", name: "Photos", path: "/Users/me/Photos" };
  });
  await openMenu(user, await screen.findByTestId("drive-space-rail"));
  expect(await menuItems()).toEqual(["New folder", "Upload folder"]);
  await user.click(screen.getByRole("menuitem", { name: "New folder" }));
  await waitFor(() =>
    expect(screen.getByTestId("drive-space-space-photos")).toHaveAttribute(
      "data-selected",
      "true"
    )
  );
  expect(core.sentTo("drive.addSpace")).toEqual([{}]);
  expect(await screen.findByTestId("comma-drive-space-added")).toHaveTextContent(
    "/Users/me/Photos"
  );
});

it("renames a space and turns its sync on through the core", async () => {
  const drive = deviceDrive();
  const { core, user, switchLocale } = renderDrive(drive, (name, params) => {
    const change = (update: Partial<DriveSpace>) =>
      (drive.spaces = drive.spaces.map((space) =>
        space.id === params.space ? { ...space, ...update } : space
      ));
    if (name === "drive.renameSpace") change({ name: params.name as string });
    if (name === "drive.setSpaceSynced") {
      change({ synced: params.synced as boolean });
      return { adopt: 1, keep: 0, conflict: 0 };
    }
    return null;
  });
  const space = await screen.findByTestId("drive-space-space-a");
  await openMenu(user, space);
  expect(await menuItems()).toEqual(["Rename…", "Delete"]);
  await user.click(screen.getByRole("menuitem", { name: "Rename…" }));
  const rename = await screen.findByRole("dialog", { name: "Rename folder" });
  expect(within(rename).getByRole("textbox")).toHaveValue("Folder A");
  await user.clear(within(rename).getByRole("textbox"));
  await user.type(within(rename).getByRole("textbox"), "Folder B");
  await user.click(within(rename).getByRole("button", { name: "Rename" }));
  await waitFor(() => expect(space).toHaveTextContent("Folder B"));
  expect(core.sentTo("drive.renameSpace")).toEqual([
    { space: "space-a", name: "Folder B" },
  ]);

  await openMenu(user, space);
  await user.click(
    within(screen.getByTestId("drive-space-sync-row-space-a")).getByRole("switch")
  );
  const notice = await screen.findByTestId("comma-drive-space-sync-space-a");
  expect(notice).toHaveTextContent("1 files copied to this");
  switchLocale("zh-CN");
  expect(notice).toHaveTextContent("已开始同步“Folder B”");
  expect(notice).toHaveTextContent("拷贝 1 个文件");
  switchLocale("en");
  expect(notice).toHaveTextContent("1 files copied to this");
  expect(core.sentTo("drive.setSpaceSynced")).toEqual([
    { space: "space-a", synced: true },
  ]);
});

const GROUP = "grp_1";
const system = (path: string, writable: boolean, hash?: string): DriveFile => {
  const slash = path.lastIndexOf("/");
  return {
    contentsHash: hash ?? path,
    deviceId: "",
    id: `system:${path}`,
    modifiedAt: 1_750_000_000_000,
    name: path.slice(slash + 1),
    sizeBytes: 10,
    spaceId: "comma-system-files",
    system: { kind: "vfs", group: GROUP, path: `/${path}`, hash },
    writable,
    ...(slash === -1 ? {} : { folderPath: path.slice(0, slash) }),
  };
};

function webDrive(): DriveValue {
  return {
    ...deviceDrive(),
    node: { status: "off" },
    devices: [],
    localSyncRoot: "",
    spaces: [
      { id: "comma-drive", name: "Drive", remote: true, writable: false, synced: true },
      { id: "comma-system-files", name: "", remote: true, writable: false },
    ],
    files: [
      file("comma-drive:a.txt", "a.txt", 3, {
        deviceId: "",
        spaceId: "comma-drive",
        writable: false,
      }),
      file("comma-drive:b.txt", "b.txt", 3, {
        deviceId: "",
        spaceId: "comma-drive",
        writable: false,
      }),
      file("comma-drive:c.txt", "c.txt", 3, {
        deviceId: "",
        spaceId: "comma-drive",
        writable: false,
      }),
      system("memory/semantic/user.md", true, "u1"),
      system("imports/REPORT.md", false, "r1"),
    ],
  };
}

it("shows the Workspace's Drive read-only on the web, and downloads a selection as a zip archive", async () => {
  installNativeBridgeMock({ platform: "web" });
  vi.stubGlobal("URL", Object.assign(URL, { createObjectURL: () => "blob:drive" }));
  vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {});
  const saved = vi.spyOn(HTMLAnchorElement.prototype, "download", "set");
  const { core, user } = renderDrive(webDrive(), (name) => {
    if (name !== "drive.downloadBatch") return null;
    return {
      saved: 2,
      failed: 1,
      archive: {
        bytes: new Uint8Array([0x50, 0x4b, 0x05, 0x06]),
        fileName: "Drive.zip",
      },
    };
  });
  await screen.findByTestId("drive-file-comma-drive:a.txt");
  // Nothing is uploaded, synced or removed here.
  expect(screen.getByRole("button", { name: "Add files" })).toBeDisabled();
  expect(screen.queryByTestId("drive-space-sync-row-comma-drive")).toBeNull();
  await openMenu(user, screen.getByTestId("drive-file-comma-drive:a.txt"));
  expect(await menuItems()).toEqual(["Ask Comma", "Download"]);
  await user.keyboard("{Escape}");

  await user.click(screen.getByRole("checkbox", { name: "Select all files" }));
  await user.click(await screen.findByTestId("drive-download-selected"));
  await waitFor(() =>
    expect(screen.getByTestId("comma-drive-download-all")).toHaveTextContent(
      "2 files were downloaded; 1 could not be."
    )
  );
  expect(core.sentTo("drive.downloadBatch")).toEqual([
    {
      files: ["comma-drive:a.txt", "comma-drive:b.txt", "comma-drive:c.txt"],
      rootFolderName: "Drive",
    },
  ]);
  // The browser saves one .zip archive instead of loose files.
  expect(saved.mock.calls.map(([name]) => name)).toEqual(["Drive.zip"]);
  expect(screen.queryByTestId("drive-selection-bar")).toBeNull();
});

it("uploads raw bytes directly without staging when the selected space is a writable remote Drive", async () => {
  const bridge = installNativeBridgeMock({ platform: "electron" });
  const stageImport = vi.fn();
  bridge.synchronicity.stageImport = stageImport;
  const drive: DriveValue = {
    ...deviceDrive(),
    node: { status: "off" },
    spaces: [
      {
        id: "comma-drive",
        name: "Acme",
        remote: true,
        writable: true,
        synced: true,
        workspaceId: "ws_acme",
      },
    ],
    files: [],
  };
  const { core, user } = renderDrive(drive, () => null);
  await screen.findByTestId("drive-space-comma-drive");
  expect(screen.getByTestId("drive-add-files")).not.toBeDisabled();
  expect(screen.getByTestId("drive-empty-upload")).not.toBeDisabled();

  const input = document.querySelector<HTMLInputElement>(
    'input[type="file"]:not([data-testid])'
  )!;
  await user.upload(input, [new File(["hello"], "team.txt")]);
  await waitFor(() => expect(core.sentTo("drive.upload")).toHaveLength(1));
  expect(stageImport).not.toHaveBeenCalled();
  const [sent] = core.sentTo("drive.upload") as [
    {
      space: string;
      workspaceId?: string;
      files: { bytes: Uint8Array; name: string }[];
    },
  ];
  expect(sent.space).toBe("comma-drive");
  expect(sent.workspaceId).toBe("ws_acme");
  expect(sent.files).toHaveLength(1);
  expect(sent.files[0]!.name).toBe("team.txt");
  expect(new TextDecoder().decode(sent.files[0]!.bytes)).toBe("hello");
});

it("batches large remote folder uploads and stops cleanly on workspace-switch cancellation", async () => {
  installNativeBridgeMock({ platform: "web" });
  const { uploadDriveFiles } = await import("../driveTransfers");
  const batches: number[] = [];
  const files = Array.from(
    { length: 1001 },
    (_, i) => new File(["x"], `file-${i}.txt`)
  );
  await uploadDriveFiles(
    files,
    { spaceId: "comma-drive", remote: true, workspaceId: "ws_acme" },
    {
      call: (async (
        _name: string,
        params: { files: unknown[]; workspaceId?: string }
      ) => {
        expect(params.workspaceId).toBe("ws_acme");
        expect(params.files.length).toBeLessThanOrEqual(16);
        batches.push(params.files.length);
        return { uploaded: params.files.length, failed: 0 };
      }) as never,
    }
  );
  expect(batches.reduce((a, b) => a + b, 0)).toBe(1001);
  expect(batches.length).toBe(Math.ceil(1001 / 16));

  // Workspace-switch cancellation stops remaining batches immediately.
  let callsAfterCancel = 0;
  await uploadDriveFiles(
    files.slice(0, 40),
    { spaceId: "comma-drive", remote: true, workspaceId: "ws_acme" },
    {
      call: (async () => {
        callsAfterCancel += 1;
        throw Object.assign(new Error("cancelled"), { code: "cancelled" });
      }) as never,
    }
  );
  expect(callsAfterCancel).toBe(1);
});

it("stages picked files with Main and has the core upload them; the panel shows the core's transfers", async () => {
  const bridge = installNativeBridgeMock({ platform: "electron" });
  bridge.synchronicity.stageImport = vi.fn(async ({ source }: { source: unknown }) => {
    const picked = source as File;
    return picked.name === "gone.txt"
      ? { status: "unavailable" as const }
      : {
          status: "staged" as const,
          ref: `ref-${picked.name}`,
          name: picked.name,
          size: 1,
        };
  });
  const drive = deviceDrive();
  drive.transfers = [
    {
      id: "t1",
      direction: "upload",
      fileName: "old.txt",
      spaceId: "space-a",
      status: "error",
    },
  ];
  const { core, user } = renderDrive(drive, () => null);
  await screen.findByTestId("drive-file-pdf");
  const input = document.querySelector<HTMLInputElement>(
    'input[type="file"]:not([data-testid])'
  )!;
  await user.upload(input, [
    new File(["a"], "a.txt"),
    new File(["b"], "b.txt"),
    new File(["c"], "gone.txt"),
  ]);
  await waitFor(() =>
    expect(core.sentTo("drive.upload")).toEqual([
      {
        space: "space-a",
        files: [
          { ref: "ref-a.txt", name: "a.txt" },
          { ref: "ref-b.txt", name: "b.txt" },
        ],
      },
    ])
  );
  // A file Main could not keep is said at once; it never became a transfer.
  expect(await screen.findByTestId("comma-drive-upload-failed")).toBeInTheDocument();

  const row = await screen.findByTestId("drive-transfer-t1");
  expect(row).toHaveAttribute("data-status", "error");
  await user.click(within(row).getByRole("button", { name: "Retry" }));
  expect(core.sentTo("drive.retryTransfer")).toEqual([{ transfer: "t1" }]);

  // Closed, the finished rows go as the panel opens next.
  await user.click(screen.getByTestId("drive-transfer-close"));
  expect(core.sentTo("drive.dismissTransfers")).toEqual([]);
  await user.upload(input, [new File(["d"], "d.txt")]);
  await waitFor(() => expect(core.sentTo("drive.dismissTransfers")).toEqual([{}]));
});

it("deletes a memory file in System Files, and asks again when the Router changed it", async () => {
  installNativeBridgeMock({ platform: "web" });
  const drive = webDrive();
  let changed = true;
  const { core, user } = renderDrive(drive, (name, params) => {
    if (name !== "drive.delete") return null;
    if (changed) {
      changed = false;
      throw Object.assign(new Error("changed"), { code: "changed" });
    }
    const gone = new Set(params.files as string[]);
    drive.files = drive.files.filter((entry) => !gone.has(entry.id));
    return null;
  });
  await user.click(await screen.findByTestId("drive-space-comma-system-files"));
  await user.click(await screen.findByTestId("drive-folder-imports"));
  await openMenu(
    user,
    await screen.findByTestId("drive-file-system:imports/REPORT.md")
  );
  expect(await menuItems()).toEqual(["Ask Comma", "Download"]);
  await user.keyboard("{Escape}");

  await user.click(screen.getByTestId("drive-space-comma-system-files"));
  await user.click(await screen.findByTestId("drive-folder-memory"));
  await user.click(await screen.findByTestId("drive-folder-semantic"));
  const row = await screen.findByTestId("drive-file-system:memory/semantic/user.md");
  await openMenu(user, row);
  expect(await menuItems()).toEqual(["Ask Comma", "Download", "Delete"]);
  await user.click(screen.getByRole("menuitem", { name: "Delete" }));
  await user.click(
    within(await screen.findByRole("dialog", { name: "Delete “user.md”?" })).getByRole(
      "button",
      { name: "Delete" }
    )
  );
  expect(await screen.findByTestId("comma-drive-delete")).toHaveTextContent(
    "was not deleted"
  );
  expect(
    screen.getByTestId("drive-file-system:memory/semantic/user.md")
  ).toBeInTheDocument();

  await openMenu(user, screen.getByTestId("drive-file-system:memory/semantic/user.md"));
  await user.click(await screen.findByRole("menuitem", { name: "Delete" }));
  await user.click(
    within(await screen.findByRole("dialog", { name: "Delete “user.md”?" })).getByRole(
      "button",
      { name: "Delete" }
    )
  );
  await waitFor(() =>
    expect(screen.queryByTestId("drive-file-system:memory/semantic/user.md")).toBeNull()
  );
  expect(core.sentTo("drive.delete")).toEqual([
    { files: ["system:memory/semantic/user.md"] },
    { files: ["system:memory/semantic/user.md"] },
  ]);
});

it("edits a memory file in the preview, and saves over what the Router wrote once told", async () => {
  installNativeBridgeMock({ platform: "web" });
  const drive = webDrive();
  const { core, user } = renderDrive(drive, (name) => {
    if (name === "drive.read")
      return {
        bytes: new TextEncoder().encode("Old day.\n"),
        mediaType: "text/markdown",
      };
    if (name !== "drive.write") return null;
    // The Router appended while the user typed: the first save is refused with the version now there.
    if (core.sentTo("drive.write").length === 1)
      throw Object.assign(new Error("changed"), {
        code: "changed",
        detail: { hash: "u2" },
      });
    return { file: "system:memory/semantic/user.md" };
  });
  await screen.findByTestId("drive-space-comma-system-files");
  render(
    core.wrap(
      <DrivePreviewPanel
        fileId="system:memory/semantic/user.md"
        onOpenBrowser={() => {}}
        panelId="memory"
      />
    )
  );
  const edit = await screen.findByTestId("drive-preview-edit");
  await waitFor(() => expect(edit).toBeEnabled());
  await user.click(edit);
  const text = await screen.findByTestId("drive-file-editor-text");
  expect(text).toHaveValue("Old day.\n");
  await user.clear(text);
  await user.type(text, "Rewritten.");
  await user.click(screen.getByTestId("drive-file-editor-save"));
  expect(
    await screen.findByTestId("comma-drive-save-system:memory/semantic/user.md")
  ).toHaveTextContent("changed since you opened it");
  expect(screen.getByTestId("drive-file-editor-text")).toHaveValue("Rewritten.");

  await waitFor(() =>
    expect(screen.getByTestId("drive-file-editor-save")).toBeEnabled()
  );
  await user.click(screen.getByTestId("drive-file-editor-save"));
  await waitFor(() =>
    expect(
      screen.getByTestId("comma-drive-save-system:memory/semantic/user.md")
    ).toHaveTextContent("Saved")
  );
  const bytes = new TextEncoder().encode("Rewritten.");
  const write = {
    space: "comma-system-files",
    folderPath: "memory/semantic",
    name: "user.md",
    bytes,
  };
  expect(core.sentTo("drive.write")).toEqual([
    { ...write, expectedHash: "u1" },
    { ...write, expectedHash: "u2" },
  ]);
});

it("hides local sync controls, empty upload prompt, and rail mutations when the local node is off on Electron", async () => {
  const drive: DriveValue = {
    ...deviceDrive(),
    node: { status: "off" },
    spaces: [
      { id: "comma-system-files", name: "", remote: true, writable: false },
      { id: "comma-task-files", name: "", remote: true, writable: false },
    ],
    files: [],
    devices: [],
    localSyncEnabled: false,
    localSyncRoot: "",
  };
  const { user } = renderDrive(drive);
  await user.click(await screen.findByTestId("drive-space-comma-task-files"));
  expect(await screen.findByText("Folder is empty")).toBeInTheDocument();
  expect(screen.queryByTestId("drive-sync-trigger")).toBeNull();
  expect(screen.queryByTestId("drive-filter-trigger")).toBeNull();
  expect(screen.getByTestId("drive-add-files")).toBeDisabled();
  expect(screen.queryByTestId("drive-empty-upload")).toBeNull();
  expect(
    screen.queryByText(
      "After creating a new folder or uploading files, the content will be displayed here."
    )
  ).toBeNull();
  await openMenu(user, screen.getByTestId("drive-space-rail"));
  expect(screen.queryByRole("menu")).toBeNull();
});

const droppedDirEntry = (name: string, entries: unknown[]) => ({
  name,
  isDirectory: true,
  createReader() {
    let first = true;
    return {
      readEntries(resolve: (entries: unknown[]) => void) {
        resolve(first ? entries : []);
        first = false;
      },
    };
  },
});

it("bounds byte reads across all subdirectories in one dropped folder and preserves relative paths", async () => {
  installNativeBridgeMock({ platform: "web" });
  let release!: () => void;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  let reading = 0;
  const uploadedPaths: string[] = [];
  const drive: DriveValue = {
    ...deviceDrive(),
    node: { status: "off" },
    spaces: [
      {
        id: "comma-drive",
        name: "Team",
        remote: true,
        writable: true,
        workspaceId: "ws_team",
      },
    ],
    files: [],
  };
  renderDrive(drive, async (name, params) => {
    if (name !== "drive.upload") return null;
    await gate;
    const files = params.files as { name: string; relativeDir?: string }[];
    for (const entry of files) {
      uploadedPaths.push(
        entry.relativeDir ? `${entry.relativeDir}/${entry.name}` : entry.name
      );
    }
    return { uploaded: files.length, failed: 0 };
  });

  const dirs = Array.from({ length: 24 }, (_, i) =>
    droppedDirEntry(`sub-${i}`, [
      {
        isFile: true,
        file(resolve: (file: File) => void) {
          const entry = new File(["x"], "one.txt");
          Object.defineProperty(entry, "arrayBuffer", {
            value: async () => {
              reading += 1;
              return Uint8Array.of(1).buffer;
            },
          });
          resolve(entry);
        },
      },
    ])
  );

  const pane = await screen.findByTestId("drive-file-pane");
  await waitFor(() => expect(screen.getByTestId("drive-add-files")).not.toBeDisabled());
  fireEvent.drop(pane, {
    dataTransfer: {
      types: ["Files"],
      items: [{ webkitGetAsEntry: () => droppedDirEntry("root", dirs) }],
      files: [],
    },
  });

  await waitFor(() => expect(reading).toBeGreaterThan(0));
  expect(reading).toBeLessThanOrEqual(16);

  release();
  await waitFor(() => expect(uploadedPaths).toHaveLength(24));
  expect(uploadedPaths[0]).toBe("root/sub-0/one.txt");
  expect(uploadedPaths[23]).toBe("root/sub-23/one.txt");
});

it("shows a generic truncation notice for partial listings below the 50,000-file cap", async () => {
  const drive = webDrive();
  const { core } = renderDrive(drive);
  await screen.findByTestId("drive-space-comma-drive");
  expect(screen.queryByTestId("drive-listing-truncated")).toBeNull();

  drive.spaces = drive.spaces.map((space) =>
    space.id === "comma-drive" ? { ...space, truncated: true } : space
  );
  core.changed("drive");

  const notice = await screen.findByTestId("drive-listing-truncated");
  expect(notice).toHaveTextContent("Some files in this space are not listed.");
  expect(notice).not.toHaveTextContent("50,000");
});

it("tells the user to select the file again when retrying an evicted upload", async () => {
  const drive: DriveValue = {
    ...deviceDrive(),
    transfers: [
      {
        id: "transfer-old",
        direction: "upload",
        fileName: "old.txt",
        spaceId: "comma-drive",
        status: "error",
      },
    ],
  };
  const { core, user } = renderDrive(drive, async (name) => {
    if (name === "drive.retryTransfer") {
      throw Object.assign(new Error("The upload's file is no longer kept."), {
        code: "not_found",
      });
    }
    return null;
  });

  await user.click(await screen.findByTestId("drive-transfer-toggle"));
  const row = await screen.findByTestId("drive-transfer-transfer-old");
  await user.click(within(row).getByRole("button", { name: "Retry" }));

  await waitFor(() => expect(core.sentTo("drive.retryTransfer")).toHaveLength(1));
  expect(await screen.findByText(/select the file again/i)).toBeInTheDocument();
});

it("shows node error banner with Retry and hides local sync status when node fails beside System Files", async () => {
  const drive: DriveValue = {
    ...deviceDrive(),
    node: { status: "ready" },
    spaces: [{ id: "comma-system-files", name: "", remote: true, writable: false }],
    files: [system("Instructions.md", false, "i1")],
  };
  const { core, user } = renderDrive(drive);
  expect(
    await screen.findByTestId("drive-file-system:Instructions.md")
  ).toBeInTheDocument();
  expect(screen.getByTestId("drive-sync-trigger")).toBeInTheDocument();
  expect(screen.getByTestId("drive-filter-trigger")).toBeInTheDocument();
  expect(screen.queryByTestId("drive-node-state")).not.toBeInTheDocument();

  drive.node = { status: "error", reason: "synch daemon start timed out" };
  core.changed("drive");

  const banner = await screen.findByTestId("drive-node-state");
  expect(banner).toHaveAttribute("data-node-status", "error");
  expect(banner).toHaveTextContent("synch daemon start timed out");
  expect(screen.getByTestId("drive-file-system:Instructions.md")).toBeInTheDocument();
  expect(screen.getByTestId("drive-filter-trigger")).toBeInTheDocument();
  expect(screen.queryByTestId("drive-sync-trigger")).not.toBeInTheDocument();

  await user.click(within(banner).getByTestId("drive-node-retry"));
  await waitFor(() => expect(core.sentTo("drive.restart")).toHaveLength(1));
});

it("puts the folders beside the canvas in Home Spaces, the filter in its header and local sync over the folders", async () => {
  const { core, user } = renderDrive(deviceDrive(), undefined, { homeSpaces: true });
  const filter = await screen.findByTestId("drive-filter-trigger");
  const canvas = within(screen.getByTestId("drive-canvas"));
  const sidebar = within(screen.getByTestId("drive-sidebar"));

  expect(canvas.getByTestId("drive-filter-trigger")).toBe(filter);
  expect(sidebar.getByTestId("drive-sync-trigger")).toBeInTheDocument();
  expect(sidebar.getByTestId("drive-space-rail")).toBeInTheDocument();
  // First in the row it shares with the transfer button.
  expect(
    filter.compareDocumentPosition(canvas.getByTestId("drive-transfer-toggle")) &
      Node.DOCUMENT_POSITION_FOLLOWING
  ).toBeTruthy();

  await user.click(filter);
  expect(await screen.findByRole("menu")).toBeInTheDocument();
  expect(core.sentTo("drive.setView")).toHaveLength(0);
});

it("toggles folder selection instead of opening the folder while multi-selecting", async () => {
  installNativeBridgeMock({ platform: "web" });
  const drive = webDrive();
  const { user } = renderDrive(drive);
  await user.click(await screen.findByTestId("drive-space-comma-system-files"));

  const importsFolder = await screen.findByTestId("drive-folder-imports");
  const memoryFolder = screen.getByTestId("drive-folder-memory");

  // Enter multi-select via imports folder checkbox.
  await user.click(within(importsFolder).getByRole("checkbox"));
  expect(importsFolder).toHaveAttribute("data-selected", "true");
  expect(screen.getByTestId("drive-selection-bar")).toHaveTextContent("1 selected");

  // Clicking another folder row selects it instead of navigating into it.
  await user.click(memoryFolder);
  expect(memoryFolder).toHaveAttribute("data-selected", "true");
  expect(screen.getByTestId("drive-folder-imports")).toBeInTheDocument();
  expect(screen.getByTestId("drive-selection-bar")).toHaveTextContent("2 selected");

  // Clicking a selected folder row deselects it instead of navigating into it.
  await user.click(memoryFolder);
  expect(memoryFolder).not.toHaveAttribute("data-selected", "true");
  expect(screen.getByTestId("drive-folder-imports")).toBeInTheDocument();
  expect(screen.getByTestId("drive-selection-bar")).toHaveTextContent("1 selected");

  // Deselecting the last selected folder exits multi-select, so clicking opens again.
  await user.click(importsFolder);
  expect(screen.queryByTestId("drive-selection-bar")).toBeNull();
  await user.click(importsFolder);
  expect(
    await screen.findByTestId("drive-file-system:imports/REPORT.md")
  ).toBeInTheDocument();
});

it.each([
  ["single", "en", "zh-CN"],
  ["single", "zh-CN", "en"],
  ["batch", "en", "zh-CN"],
  ["batch", "zh-CN", "en"],
] as const)(
  "finishes a %s download across %s → %s and keeps the saved action live",
  async (kind, start, end) => {
    const batch = kind === "batch";
    const actionResult = Promise.withResolvers<{ status: "unavailable" }>();
    const openDownload = vi.fn(() => actionResult.promise);
    const revealDownload = vi.fn(() => actionResult.promise);
    installNativeBridgeMock({
      platform: "electron",
      os: "macos",
      files: { openDownload, revealDownload },
    });
    const { switchLocale: setLocale } = renderWithLocale(<Toaster />, start);
    const files = [
      { id: "doc", name: "doc.txt" },
      { id: "notes", name: "notes.txt" },
    ];
    const pending = Promise.withResolvers<DriveDownloaded | DriveBatchDownloaded>();
    const deps = { call: (() => pending.promise) as CallFn };
    const done = batch
      ? downloadDriveFiles(files, deps)
      : downloadDriveFile(files[0]!, deps);
    const id = batch ? "comma-drive-download-all" : "comma-drive-download-doc";
    const progress = await screen.findByTestId(id);
    expect(progress).toHaveTextContent(
      messages.ui_file_downloading(undefined, { locale: start })
    );
    setLocale(end);
    expect(progress).toHaveTextContent(
      messages.ui_file_downloading(undefined, { locale: end })
    );
    await act(async () => {
      pending.resolve(
        batch
          ? {
              saved: 2,
              failed: 0,
              folder: { downloadRef: "folder", folderName: "Reports" },
            }
          : { transfer: "doc", saved: { downloadRef: "one", fileName: "doc.txt" } }
      );
      await done;
    });
    const action = batch
      ? messages.file_download_reveal_in_finder
      : messages.file_download_open;
    const button = await screen.findByRole("button", {
      name: action(undefined, { locale: end }),
    });
    const notice = screen.getByTestId(id);
    expect(notice).toHaveTextContent(
      messages.file_download_complete_title(undefined, { locale: end })
    );
    setLocale(start);
    expect(screen.getByTestId(id)).toBe(notice);
    expect(notice).toHaveTextContent(
      messages.file_download_complete_title(undefined, { locale: start })
    );
    expect(
      screen.getByRole("button", { name: action(undefined, { locale: start }) })
    ).toBe(button);
    fireEvent.click(button);
    setLocale(end);
    if (start === "en") actionResult.resolve({ status: "unavailable" });
    else actionResult.reject(new Error("Transfer unavailable"));
    const failure = batch
      ? messages.file_download_missing_title
      : messages.file_download_open_failed_title;
    expect(await screen.findByTestId("comma-drive-reveal-failed")).toHaveTextContent(
      failure(undefined, { locale: end })
    );
    expect(batch ? revealDownload : openDownload).toHaveBeenCalledWith({
      downloadRef: batch ? "folder" : "one",
    });
    setLocale("en");
  }
);
