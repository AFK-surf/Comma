import {
  chordKeybinding,
  sequenceKeybinding,
  type AppKeybinding,
  type AppKeybindingPlatform,
} from "@comma/ui/components/settings-shortcut";

export type AppShortcutId =
  | "go-settings"
  | "go-comma-assistant"
  | "go-search"
  | "go-inbox"
  | "go-drive"
  | "go-tasks"
  | "go-plugins"
  | "new-task"
  | "history-back"
  | "history-forward"
  | "toggle-page-sidebar"
  | "toggle-right-sidebar"
  | "toggle-comma-chat";

export type AppShortcutDefinition = {
  id: AppShortcutId;
  /** Stable settings row id under keyboard-shortcuts. */
  settingsItemId: string;
};

export const appShortcutDefinitions = [
  { id: "go-settings", settingsItemId: "keyboard.go-settings" },
  { id: "go-comma-assistant", settingsItemId: "keyboard.go-comma-assistant" },
  { id: "go-search", settingsItemId: "keyboard.go-search" },
  { id: "go-inbox", settingsItemId: "keyboard.go-inbox" },
  { id: "go-drive", settingsItemId: "keyboard.go-drive" },
  { id: "go-tasks", settingsItemId: "keyboard.go-tasks" },
  { id: "go-plugins", settingsItemId: "keyboard.go-plugins" },
  { id: "new-task", settingsItemId: "keyboard.new-task" },
  { id: "history-back", settingsItemId: "keyboard.history-back" },
  { id: "history-forward", settingsItemId: "keyboard.history-forward" },
  { id: "toggle-page-sidebar", settingsItemId: "keyboard.toggle-page-sidebar" },
  { id: "toggle-right-sidebar", settingsItemId: "keyboard.toggle-right-sidebar" },
  { id: "toggle-comma-chat", settingsItemId: "keyboard.toggle-comma-chat" },
] as const satisfies readonly AppShortcutDefinition[];

export type AppShortcutBindings = Record<AppShortcutId, AppKeybinding | null>;
export type AppShortcutPlatform = AppKeybindingPlatform;

export const createDefaultAppShortcutBindings = (
  platform: AppShortcutPlatform,
  {
    browser = false,
    homeSpaces = false,
  }: { browser?: boolean; homeSpaces?: boolean } = {}
): AppShortcutBindings => {
  const primary =
    platform === "macos" ? ({ meta: true } as const) : ({ control: true } as const);

  return {
    "go-settings": chordKeybinding("Comma", primary),
    "go-comma-assistant": sequenceKeybinding("KeyG", "KeyC"),
    "go-search": chordKeybinding("KeyK", primary),
    "go-inbox": sequenceKeybinding("KeyG", "KeyI"),
    "go-drive": sequenceKeybinding("KeyG", "KeyD"),
    "go-tasks": sequenceKeybinding("KeyG", "KeyT"),
    "go-plugins": sequenceKeybinding("KeyG", "KeyP"),
    // A browser keeps ⌘/Ctrl+N for its own new window: the page never sees it.
    "new-task": browser ? null : chordKeybinding("KeyN", primary),
    "history-back": chordKeybinding("BracketLeft", primary),
    "history-forward": chordKeybinding("BracketRight", primary),
    // Only the Home Spaces shell has page sidebars to fold: elsewhere the command takes no chord from another.
    "toggle-page-sidebar": homeSpaces ? chordKeybinding("KeyB", primary) : null,
    "toggle-right-sidebar": chordKeybinding("KeyB", {
      ...primary,
      alt: true,
    }),
    "toggle-comma-chat": chordKeybinding("KeyJ", primary),
  };
};

export const appShortcutIds = appShortcutDefinitions.map(
  (definition) => definition.id
) as AppShortcutId[];
