/**
 * The window shell: one ground (the chrome) under the window bar, the icon rail and a page's sidebar, with the
 * page's content on a card (the canvas) beside them. Every client lays the shell out from these.
 */
export const shellLayout = {
  /** The sidebar Home, Inbox, People and Drive share: one width for all four, so the canvas never jumps between them. */
  sidebarWidth: 336,
  sidebarMinWidth: 312,
  sidebarMaxWidth: 456,
  /** Dragged narrower than this, the sidebar folds away. */
  sidebarFoldWidth: 240,
  /** The sidebar's own insets; its resize handle takes the trailing one. */
  sidebarInsetStart: 4,
  sidebarInsetEnd: 12,
  /** The canvas keeps this much beside the sidebar, which narrows to its own minimum first. */
  canvasMinWidth: 425,
  /** Up to this width (an 820px window) a page shows its sidebar or its canvas, not both. */
  singlePageWidth: 772,
  /** The row at the foot of the chrome: a sidebar's footer and the rail's avatar share its middle, the composer's. */
  footerHeight: 34,
  footerInset: 2,
  /** Home's Space bar stands this much under the middle of that row so its 16px icons (14px optical glyph) bottom-align with the 24px rail avatar. */
  spaceBarDrop: 5,
} as const;

export type ShellLayoutKey = keyof typeof shellLayout;

/**
 * How much of the chrome's ink (%: black on a light ground, white on a dark one) each thing on it takes, so a Space's
 * colour or gradient shows through all of them. The words' shares are for the plain ground, a selected row's tint
 * included: at least 7:1 for `primary`, 4.5:1 for the rest. A Space whose ground needs more gives its own.
 */
export const shellInk = {
  hover: 5,
  selected: 10,
  line: 10,
  disabled: 30,
  primary: 90,
  secondary: 72,
  tertiary: 64,
  primaryDark: 96,
  secondaryDark: 82,
  tertiaryDark: 64,
} as const;

export type ShellInkKey = keyof typeof shellInk;
