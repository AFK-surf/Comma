/* Comma home Tasks rail section (Figma Comma-App 1036:28913 / 1036:28957). */

export const homeTasksRoot = "flex h-full min-h-0 flex-col";

// min-h-7 keeps the header box the height of an icon button, so the title
// centre line matches the Routines rail header even without an add button.
export const homeTasksHeader =
  "mb-lg flex min-h-7 shrink-0 items-center justify-between px-xs";

export const homeTasksTitle =
  "m-0 text-sm font-medium leading-5 tracking-[-0.14px] text-secondary";

export const homeTasksAddButton =
  "flex size-7 shrink-0 cursor-pointer items-center justify-center rounded-sm border-none bg-transparent p-0 text-sidebar-icon-primary outline-none transition-[background-color,box-shadow,scale] hover:bg-sidebar-bg-item focus-visible:shadow-focus-gray active:scale-[var(--motion-scale-tactile-pressed)]";

export const homeTasksAddIcon =
  "comma-icon-slot inline-flex size-5 items-center justify-center [&_svg]:size-full";

/* One ScrollArea holds every group; clipped cards fade through the shared
   eased edge mask instead of hitting a hard line. */
export const homeTasksPanel = "comma-home-tasks-panel min-h-0 flex-1";

/* A group of the board: its header row, then its cards. */
export const homeTasksGroup = "flex flex-col pb-lg";

export const homeTasksGroupRow = "relative flex items-center";

export const homeTasksGroupHeader =
  "flex h-7 w-full min-w-0 cursor-pointer items-center gap-sm rounded-sm border-0 bg-transparent px-xs text-left text-xs font-medium leading-4 text-tertiary outline-none transition-[background-color,color] hover:text-secondary focus-visible:shadow-focus-gray";

export const homeTasksGroupReviewAction =
  "absolute right-7 top-1/2 -translate-y-1/2 h-5 shrink-0 cursor-pointer rounded-full border-[0.5px] border-primary bg-primary px-sm text-xs font-medium leading-4 text-secondary shadow-xs outline-none transition-[background-color,color,border-color] hover:bg-secondary-hover hover:text-primary focus-visible:shadow-focus-gray";

export const homeTasksSnoozedRestore =
  "ml-auto shrink-0 cursor-pointer rounded-sm border-0 bg-transparent px-xs text-xs font-medium leading-4 text-tertiary outline-none hover:text-primary focus-visible:shadow-focus-gray";

export const homeTasksGroupCount = "tabular-nums text-quaternary";

/* Points down while the group is open, right once it is folded. */
export const homeTasksGroupChevron =
  "comma-home-tasks-group-chevron comma-icon-slot ml-auto inline-flex size-4 items-center justify-center text-quaternary [&_svg]:size-full";

export const homeTasksHeaderActions = "flex shrink-0 items-center gap-xs";

export const homeTasksShowAll =
  "h-7 cursor-pointer rounded-sm border-0 bg-transparent px-xs text-xs font-medium leading-4 text-tertiary outline-none hover:text-secondary focus-visible:shadow-focus-gray";

/* Horizontal padding keeps card focus rings inside the scrollport. */
export const homeTasksList = "m-0 flex list-none flex-col gap-md p-0 px-xs py-xs";

export const homeTasksItem = "comma-home-tasks-item";

/* Centered and balanced like the Tasks route's empty states, so the filtered
   copy stays readable if the rail is narrow enough to wrap it. */
export const homeTasksEmpty =
  "comma-home-tasks-empty m-0 flex h-full items-center justify-center px-xs text-balance text-center text-sm font-normal leading-5 text-quaternary";

/* The rail card is the Tasks board card: the button owns the click target and
   the card's interactive affordances reach it through the shared group. */
export const homeTaskCardButton =
  "group/task-card w-full cursor-pointer border-0 bg-transparent p-0 text-left";
