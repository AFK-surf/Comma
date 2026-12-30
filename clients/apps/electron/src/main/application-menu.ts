import { applicationMenuIcons } from "./generated/application-menu-icons";
import {
  app,
  Menu,
  nativeImage,
  type Input,
  type MenuItemConstructorOptions,
} from "electron";
import type {
  ApplicationMenuCommand,
  ApplicationMenuItems,
} from "@comma/native-bridge";
import { applicationMenuProvider } from "./application-menu-provider";

type Options = {
  isMainFocused: () => boolean;
  dispatch: (id: ApplicationMenuCommand) => void;
  openMain: () => unknown;
};
const accelerators = (entries: ApplicationMenuItems) =>
  JSON.stringify(
    entries
      .filter((item) => item.accelerator)
      .map((item) => [item.id, item.accelerator])
      .toSorted(([left], [right]) => left!.localeCompare(right!))
  );

/** ⌃Tab, ⌃⇧Tab and ⌘W (Ctrl+W off macOS) as the Chat sidebar's tab commands. */
export function sidebarTabCommand(
  input: Pick<Input, "type" | "key" | "control" | "meta" | "alt" | "shift">,
  platform: NodeJS.Platform = process.platform
): ApplicationMenuCommand | undefined {
  if (input.type !== "keyDown" || input.alt) return undefined;
  if (input.key === "Tab" && input.control && !input.meta)
    return input.shift ? "browser-previous-tab" : "browser-next-tab";
  const command =
    platform === "darwin" ? input.meta && !input.control : input.control && !input.meta;
  return command && !input.shift && input.key.toLowerCase() === "w"
    ? "browser-close-tab"
    : undefined;
}

export function installApplicationMenu(options: Options) {
  const images = new Map(
    Object.entries(applicationMenuIcons).map(([id, data]) => {
      const image = nativeImage.createFromBuffer(Buffer.from(data, "base64"), {
        scaleFactor: 2,
      });
      image.setTemplateImage(true);
      return [id, image];
    })
  );
  let items: ApplicationMenuItems = [];
  let locale = "en";
  const translations: Record<string, string> = {
    Drive: "云盘",
    Routines: "例行任务",
    File: "文件",
    View: "显示",
    Window: "窗口",
    "Settings…": "设置…",
    "Start Recording": "开始录音",
    "Pause Recording": "暂停录音",
    "Resume Recording": "继续录音",
    "Stop and Save Recording": "停止并保存录音",
    "Recording Settings…": "录音设置…",
    "Upload Files…": "上传文件…",
    "Upload Folder…": "上传文件夹…",
    "Add Local Folder to Drive…": "添加本地文件夹到云盘…",
    "Download Selected Files": "下载选中文件",
    "New Browser Tab": "新建浏览器标签页",
    "Close Tab": "关闭标签页",
    Home: "首页",
    Inbox: "收件箱",
    Tasks: "任务",
    Stations: "工作站",
    Plugins: "插件",
    "Search Tasks…": "搜索任务…",
    "New Task": "新建任务",
    Back: "后退",
    Forward: "前进",
    "Show Left Sidebar": "显示左侧栏",
    "Show Right Sidebar": "显示右侧栏",
    "Open Comma": "打开 Comma",
    "Show Comma": "显示 Comma",
    "Keyboard Shortcuts…": "快捷键…",
    "Check for Updates…": "检查更新…",
  };
  const t = (label: string) =>
    locale === "zh-CN" ? (translations[label] ?? label) : label;
  let menu: Menu | undefined;
  const labels = new Map<ApplicationMenuCommand, string>();

  function update() {
    if (!menu) return;
    const focused = options.isMainFocused();
    for (const [id, label] of labels) {
      const item = menu.getMenuItemById(id);
      if (!item) continue;
      const state = items.find((candidate) => candidate.id === id);
      item.enabled = (state?.enabled ?? false) && focused;
      item.label = state?.shortcutLabel
        ? `${t(label)}    ${state.shortcutLabel}`
        : t(label);
      if (item.type === "checkbox") item.checked = state?.checked ?? false;
      if (id === "record-resume") item.visible = state?.enabled ?? false;
      if (id === "toggle-page-sidebar") item.visible = state !== undefined;
      if (id === "record-pause") {
        item.visible = !items.some(
          (candidate) => candidate.id === "record-resume" && candidate.enabled
        );
      }
    }
  }

  function build() {
    const command = (
      id: ApplicationMenuCommand,
      label: string
    ): MenuItemConstructorOptions => {
      labels.set(id, label);
      const state = items.find((item) => item.id === id);
      return {
        ...(images.has(id) ? { icon: images.get(id)! } : {}),
        id,
        label: state?.shortcutLabel
          ? `${t(label)}    ${state.shortcutLabel}`
          : t(label),
        enabled: (state?.enabled ?? false) && options.isMainFocused(),
        // Shown only where it can be used: resuming a paused recording.
        ...(id === "record-resume" ? { visible: state?.enabled ?? false } : {}),
        // Shown only by the shell that has page sidebars, which publishes the command.
        ...(id === "toggle-page-sidebar" ? { visible: state !== undefined } : {}),
        ...(id === "record-pause"
          ? {
              visible: !items.some(
                (item) => item.id === "record-resume" && item.enabled
              ),
            }
          : {}),
        ...(id === "toggle-page-sidebar" || id === "toggle-right-sidebar"
          ? { type: "checkbox", checked: state?.checked ?? false }
          : {}),
        ...(state?.accelerator
          ? { accelerator: state.accelerator, acceleratorWorksWhenHidden: false }
          : {}),
        click: (menuItem) => {
          // Electron's checkbox MenuItem flips `checked` synchronously before
          // running `click`, ahead of the renderer's async IPC round-trip. Keep
          // the renderer's last-published value until the renderer commits the
          // new state and publishes it back.
          const target = menuItem ?? menu?.getMenuItemById(id);
          if (target?.type === "checkbox") {
            const current = items.find((item) => item.id === id);
            target.checked = current?.checked ?? false;
          }
          options.dispatch(id);
        },
      };
    };
    const separator: MenuItemConstructorOptions = { type: "separator" };
    const template: MenuItemConstructorOptions[] = [
      {
        label: app.name,
        submenu: [
          { role: "about" },
          command("check-updates", "Check for Updates…"),
          separator,
          command("go-settings", "Settings…"),
          separator,
          { role: "services" },
          separator,
          { role: "hide" },
          { role: "hideOthers" },
          { role: "unhide" },
          separator,
          { role: "quit" },
        ],
      },
      {
        label: t("File"),
        submenu: [
          command("new-task", "New Task"),
          separator,
          command("record-start", "Start Recording"),
          command("record-pause", "Pause Recording"),
          command("record-resume", "Resume Recording"),
          command("record-stop", "Stop and Save Recording"),
          command("go-recording-settings", "Recording Settings…"),
          separator,
          command("drive-upload", "Upload Files…"),
          command("drive-upload-folder", "Upload Folder…"),
          command("drive-add-folder", "Add Local Folder to Drive…"),
          command("drive-download", "Download Selected Files"),
          separator,
          command("browser-new-tab", "New Browser Tab"),
          command("browser-close-tab", "Close Tab"),
          separator,
          { role: "close" },
        ],
      },
      { role: "editMenu" },
      {
        label: t("View"),
        submenu: [
          command("go-comma-assistant", "Home"),
          command("go-inbox", "Inbox"),
          command("go-drive", "Drive"),
          command("go-tasks", "Tasks"),
          command("go-plugins", "Plugins"),
          command("go-routines", "Routines"),
          command("go-search", "Search Tasks…"),
          separator,
          command("history-back", "Back"),
          command("history-forward", "Forward"),
          separator,
          command("toggle-page-sidebar", "Show Left Sidebar"),
          command("toggle-right-sidebar", "Show Right Sidebar"),
          command("toggle-comma-chat", "Open Comma"),
          separator,
          { id: "toggle-devtools", role: "toggleDevTools" },
          separator,
          { role: "zoomIn" },
          { role: "zoomOut" },
          { role: "resetZoom" },
          separator,
          { role: "togglefullscreen" },
        ],
      },
      {
        role: "windowMenu",
        label: t("Window"),
        submenu: [
          {
            label: t("Show Comma"),
            click: () => {
              void options.openMain();
            },
          },
          separator,
          { role: "minimize" },
          { role: "zoom" },
          separator,
          { role: "front" },
        ],
      },
      { role: "help", submenu: [command("go-shortcuts", "Keyboard Shortcuts…")] },
    ];
    menu = Menu.buildFromTemplate(template);
    Menu.setApplicationMenu(menu);
  }
  applicationMenuProvider.subscribe((next) => {
    const structureChanged =
      locale !== next.locale || accelerators(items) !== accelerators(next.items);
    items = next.items;
    locale = next.locale;
    if (structureChanged) build();
    else update();
  });
  app.on("browser-window-focus", update);
  app.on("browser-window-blur", update);
  // The sidebar's tab keys show in no menu. They act wherever the main
  // window's focus is, a browser tab's page included, and only while the
  // sidebar has a tab for them, so ⌘W otherwise closes the window as before.
  // Preventing the input also keeps it from the menu.
  app.on("web-contents-created", (_event, contents) => {
    contents.on("before-input-event", (inputEvent, input) => {
      const id = sidebarTabCommand(input);
      if (!id || !options.isMainFocused()) return;
      if (!items.some((item) => item.id === id && item.enabled)) return;
      inputEvent.preventDefault();
      options.dispatch(id);
    });
  });
  build();
}
