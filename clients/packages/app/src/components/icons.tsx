import {
  ArrowLeftIcon,
  ArrowRightIcon,
  ArrowUpIcon,
  BellFilledIcon,
  BellIcon,
  ChevronDownIcon,
  ClockIcon,
  EditBigIcon,
  ExpandSimpleIcon,
  HomeIcon,
  HomeFilledIcon,
  Folder2Icon,
  Folder2FilledIcon,
  InboxIcon,
  InboxFilledIcon,
  ListChecksIcon,
  ListChecksFilledIcon,
  MicrophoneIcon,
  PeopleGroupFilledIcon,
  PeopleGroupIcon,
  ListBulletsIcon,
  PanelLeftIcon,
  PanelRightIcon,
  PlusIcon,
  PuzzleIcon,
  PuzzleFilledIcon,
  ReloadIcon,
  SearchIcon,
  SettingsIcon,
  SidebarSimpleLeftSquareFilledIcon,
  SidebarSimpleRightSquareFilledIcon,
  SparklesIcon,
  SquareGridCircleIcon,
  WindowCloseIcon,
  WindowMaximizeIcon,
  WindowMinimizeIcon,
  WindowRestoreIcon,
} from "@comma/ui/components/icons";
import type { ComponentType } from "react";

type CentralAppIcon = ComponentType<{
  className?: string;
  mode?: "masked" | "raw";
}>;

export type AppIconName =
  | "apps"
  | "arrow-left"
  | "arrow-right"
  | "arrow-up"
  | "bell"
  | "chevron-down"
  | "clock"
  | "drive"
  | "edit"
  | "expand"
  | "home"
  | "inbox"
  | "layout-left"
  | "layout-right"
  | "list-bullets"
  | "mic"
  | "people"
  | "plus"
  | "plugins"
  | "reload"
  | "search"
  | "settings"
  | "sidebar-left-filled"
  | "sidebar-right-filled"
  | "sparkles"
  | "tasks"
  | "window-close"
  | "window-maximize"
  | "window-minimize"
  | "window-restore";

const appIcons: Record<AppIconName, CentralAppIcon> = {
  apps: SquareGridCircleIcon,
  "arrow-left": ArrowLeftIcon,
  "arrow-right": ArrowRightIcon,
  "arrow-up": ArrowUpIcon,
  bell: BellIcon,
  "chevron-down": ChevronDownIcon,
  clock: ClockIcon,
  drive: Folder2Icon,
  edit: EditBigIcon,
  expand: ExpandSimpleIcon,
  home: HomeIcon,
  inbox: InboxIcon,
  "layout-left": PanelLeftIcon,
  "layout-right": PanelRightIcon,
  "list-bullets": ListBulletsIcon,
  mic: MicrophoneIcon,
  people: PeopleGroupIcon,
  plus: PlusIcon,
  plugins: PuzzleIcon,
  reload: ReloadIcon,
  search: SearchIcon,
  settings: SettingsIcon,
  "sidebar-left-filled": SidebarSimpleLeftSquareFilledIcon,
  "sidebar-right-filled": SidebarSimpleRightSquareFilledIcon,
  sparkles: SparklesIcon,
  tasks: ListChecksIcon,
  "window-close": WindowCloseIcon,
  "window-maximize": WindowMaximizeIcon,
  "window-minimize": WindowMinimizeIcon,
  "window-restore": WindowRestoreIcon,
};

const filledAppIcons: Partial<Record<AppIconName, CentralAppIcon>> = {
  bell: BellFilledIcon,
  drive: Folder2FilledIcon,
  home: HomeFilledIcon,
  inbox: InboxFilledIcon,
  people: PeopleGroupFilledIcon,
  plugins: PuzzleFilledIcon,
  tasks: ListChecksFilledIcon,
};

export function AppIcon({
  className,
  filled = false,
  name,
}: {
  className?: string;
  filled?: boolean;
  name: AppIconName;
}) {
  const Icon = (filled && filledAppIcons[name]) || appIcons[name];
  return (
    <Icon
      {...(className !== undefined ? { className } : {})}
      {...(name === "tasks" ? { mode: "raw" as const } : {})}
    />
  );
}
