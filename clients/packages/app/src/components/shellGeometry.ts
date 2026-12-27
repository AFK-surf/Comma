import { LEFT_RAIL_WIDTH } from "@comma/ui/components/left-rail";
import {
  RIGHT_SIDEBAR_DEFAULT_WIDTH,
  RIGHT_SIDEBAR_MAX_WIDTH,
  RIGHT_SIDEBAR_MIN_WIDTH,
} from "@comma/ui/components/right-sidebar";

// The app sidebar is a fixed icon rail beside the content panel; the window
// bar above both spans the whole frame, so no shell width depends on sidebar
// state.
export const commaSidebarRailWidth = LEFT_RAIL_WIDTH;
export const commaChatSidebarDefaultWidth = RIGHT_SIDEBAR_DEFAULT_WIDTH;
export const commaChatSidebarMinWidth = RIGHT_SIDEBAR_MIN_WIDTH;
export const commaChatSidebarMaxWidth = RIGHT_SIDEBAR_MAX_WIDTH;
export const commaSplitPanelGap = 8;
export const commaDefaultPrimaryContentMinWidth = 240;
// Home keeps its chat column at least this wide; below that the rails are
// eaten by the drag (see .comma-home-layout in styles.css) and the Chat Sidebar
// yields once the route would drop below chat-min plus the layout's two
// gutters.
export const commaHomeChatMinWidth = 393;
export const commaHomeLayoutGutter = 16;
export const commaHomeContentMinWidth =
  commaHomeChatMinWidth + commaHomeLayoutGutter * 2;
// Home rails may shrink below their preferred width without squeezing chat.
export const commaHomeRailMinWidth = 240;
export const commaHomeGreetPreferredMinWidth = 300;
export const commaHomeTasksPreferredWidth = 300;
/** What the route keeps beside the trailing rail's surface: the chat's floor, the route inset and the rail's gutter. */
const commaHomeTasksFoldInset = commaHomeContentMinWidth + commaHomeLayoutGutter;
/** Home's Router thread sidebar rides the trailing rail at this width when the route can hold it. */
export const commaHomeThreadSidebarWidth = 380;
/** The narrowest a reader may drag Home's thread: the right sidebar's, the Inbox's and Drive's floor. */
export const commaHomeThreadSidebarMinWidth = RIGHT_SIDEBAR_MIN_WIDTH;
/** The widest a reader may drag Home's thread (`--container-lg`): its text runs as wide as the chat's. */
export const commaHomeThreadSidebarMaxWidth = 640;
/**
 * The canvas Home's thread needs to stand beside the chat in the Home Spaces shell; the page's sidebar gives way to it.
 */
export const commaHomeThreadCanvasWidth =
  commaHomeTasksFoldInset + commaHomeThreadSidebarWidth;

/** Whether the route can hold the thread beside the chat, with the page's sidebar out of the way. */
export const homeThreadFitsBeside = (routeWidth: number) =>
  routeWidth >= commaHomeThreadCanvasWidth;

/** What the drawer leaves of the chat beside it (`--spacing-4xl`, router-threads.css). */
export const commaHomeThreadDrawerInset = 32;

/**
 * The widest Home's thread may get beside the chat, as `.comma-home-layout` lays the trailing rail out
 * (shell-layout.css): the chat keeps its 393px floor and both gutters, and an open Greeting keeps its column.
 * Every input is a settled value, so a seam grabbed while a fold still moves is bounded as at rest.
 */
export function commaHomeThreadDockMaxWidth({
  routeWidth,
  greetWidth,
}: {
  routeWidth: number;
  /** Greeting's preferred width, or undefined while it is out of the layout. */
  greetWidth: number | undefined;
}) {
  const greetTrack =
    greetWidth === undefined
      ? 0
      : Math.min(
          Math.max(commaHomeRailMinWidth, routeWidth - commaHomeTasksFoldInset),
          greetWidth
        ) + commaHomeLayoutGutter;
  return clampHomeThreadWidth(
    Math.floor(routeWidth - commaHomeTasksFoldInset - greetTrack),
    commaHomeThreadSidebarMaxWidth
  );
}

/**
 * The widest Home's thread drawer may get: it leaves `commaHomeThreadDrawerInset` of the chat showing.
 */
export function commaHomeThreadDrawerMaxWidth(routeWidth: number) {
  return clampHomeThreadWidth(
    Math.floor(routeWidth - commaHomeThreadDrawerInset),
    commaHomeThreadSidebarMaxWidth
  );
}

/** A thread width within the reader's bounds and the layout's current room. */
export function clampHomeThreadWidth(width: number, maxWidth: number) {
  return Math.min(
    Math.max(commaHomeThreadSidebarMinWidth, maxWidth),
    Math.max(commaHomeThreadSidebarMinWidth, Math.round(width))
  );
}
export const commaHomeGreetFoldWidth =
  commaHomeContentMinWidth + commaHomeRailMinWidth + commaHomeLayoutGutter;
export const commaHomeTasksFoldWidth =
  commaHomeGreetFoldWidth + commaHomeGreetPreferredMinWidth + commaHomeLayoutGutter;

/**
 * The widest Greeting a drag or key step may reach: the chat column keeps its
 * 393px floor beside the Tasks track as it is at rest (styles.css,
 * `.comma-home-layout`). With Tasks open that is its preferred width plus
 * gutter, unless Greeting already squeezes it, and then Greeting keeps its
 * current width. With Tasks shut only its shell clearance stays.
 *
 * Every input is a settled value, so a seam grabbed while a fold or the Chat
 * Sidebar is still moving gets the same bound as one grabbed after it.
 */
export function commaHomeGreetMaxWidth({
  routeWidth,
  greetWidth,
  tasks,
}: {
  routeWidth: number;
  greetWidth: number;
  tasks: { shut: boolean; width: number; clearance: number };
}) {
  const spare = routeWidth - commaHomeContentMinWidth - commaHomeLayoutGutter;
  return Math.max(
    commaHomeRailMinWidth,
    tasks.shut
      ? spare - tasks.clearance
      : Math.max(greetWidth, spare - tasks.width - commaHomeLayoutGutter)
  );
}

export type CommaHomeRailName = "greet" | "tasks";

export interface CommaHomeRailFolds {
  greet: boolean;
  tasks: boolean;
}

export const commaHomeRailFoldsOpen: CommaHomeRailFolds = {
  greet: false,
  tasks: false,
};

/**
 * A rail is out of the layout when the route cannot hold it (`folds`) or when
 * the reader shut it from its edge handle (`collapsed`). The layout combines
 * both causes before it assigns space. Both use the same fold transition.
 */
export function mergeHomeRailFolds(
  folds: CommaHomeRailFolds,
  collapsed: CommaHomeRailFolds
): CommaHomeRailFolds {
  if (!collapsed.greet && !collapsed.tasks) return folds;
  return {
    greet: folds.greet || collapsed.greet,
    tasks: folds.tasks || collapsed.tasks,
  };
}

/**
 * A rail folds exactly at the route width where it can no longer hold its
 * 240px content floor beside the chat column's, and comes back the moment it
 * fits again.
 *
 * No hysteresis: the threshold is a hard geometric constraint in both
 * directions, and holding a rail shut at a width it fits in is a worse lie
 * than the wobble a hand parked on the threshold could produce. Folding does
 * not change the route width either, so there is no feedback loop to damp —
 * only literal jitter, which the fold's own transition smooths.
 */
export function resolveHomeRailFolds({
  previous,
  routeWidth,
  greetWidth = commaHomeGreetPreferredMinWidth,
  greetCollapsed = false,
  tasksCollapsed = false,
  tasksFirst = false,
  tasksMinWidth = commaHomeRailMinWidth,
}: {
  greetWidth?: number;
  greetCollapsed?: boolean;
  previous: CommaHomeRailFolds;
  routeWidth: number;
  tasksCollapsed?: boolean;
  /**
   * Tasks keeps its column and Greeting yields first. Set while the Chat
   * Sidebar is open: a Task opened there sits beside the board it came from.
   */
  tasksFirst?: boolean;
  /** The trailing rail's preferred width (Home's thread sidebar is wider than a Tasks rail). */
  tasksWidth?: number;
  /**
   * The narrowest the trailing rail may get beside the chat. Home's thread sidebar holds its whole width or
   * leaves the layout (a drawer over the chat), rather than squeeze its replies and composer.
   */
  tasksMinWidth?: number;
}): CommaHomeRailFolds {
  const noRailFits = routeWidth < commaHomeGreetFoldWidth;
  // The trailing rail's floor beside the chat: a Tasks rail narrows to 240px, Home's thread holds its 380px.
  const tasksTrack =
    Math.max(commaHomeRailMinWidth, tasksMinWidth) + commaHomeLayoutGutter;
  // Greeting keeps its preferred width until the route is short of it (styles.css, `.comma-home-layout`).
  const greetTrack = greetWidth + commaHomeLayoutGutter;
  const tasks =
    routeWidth <
    commaHomeContentMinWidth +
      tasksTrack +
      (tasksFirst || greetCollapsed ? 0 : greetTrack);
  // Beside an open trailing rail Greeting keeps its preferred width (the layout gives the rail what is left), so it
  // folds first while both do not fit; alone, it narrows to its floor. A trailing rail that has left the layout
  // itself (Home's thread as a drawer over the chat) takes no room from it.
  const greet =
    tasksFirst && !tasksCollapsed && !tasks
      ? routeWidth < commaHomeContentMinWidth + greetTrack + tasksTrack
      : noRailFits;
  if (greet === previous.greet && tasks === previous.tasks) return previous;
  return { greet, tasks };
}

/**
 * The Chat Sidebar may grow until the product route reaches its declared
 * minimum (e.g. Home's 393px chat column + gutters). Derived from the window
 * frame rather than the content box, minus the fixed app rail. An unmeasured
 * frame leaves the sidebar at its default maximum.
 */
export function chatSidebarMaxWidthForFrame({
  appSidebarFloor,
  frameWidth,
  primaryContentMinWidth,
}: {
  appSidebarFloor: number;
  frameWidth: number;
  primaryContentMinWidth: number;
}) {
  if (frameWidth <= 0) return undefined;
  return Math.max(
    commaChatSidebarMinWidth,
    Math.floor(
      frameWidth - appSidebarFloor - primaryContentMinWidth - commaSplitPanelGap
    )
  );
}

export const commaInboxConversationRailWidth = 320;
/** Drive's space rail; the file list keeps the default minimum beside it. */
export const commaDriveSpaceRailWidth = 320;
