import {
  baseLocale,
  formatDate,
  formatNumber,
  formatRelativeTime,
  messages,
  taskStatusBucket,
  type CommaLocale,
} from "@comma/i18n";
import { formatDisplayCredits } from "@comma/core/billing-display";
import type { ProductInboxItem, ProductInboxListResult } from "@comma/core/contract";
import {
  defaultCommaClientSettings,
  quickChatShortcutText,
  resolveQuickChatShortcut,
  type AppPreferences,
  type QuickChatShortcut,
} from "@comma/native-bridge";
import {
  sameSessionProductLease,
  type SessionProductLease,
} from "@comma/session-contract";
import type { StatusMenuRow } from "@comma/chat-contract";
import { realMainClock, type MainClock } from "./clock";
import type { StatusMenu } from "./native-status-menu";
import type { StatusTrayUsageSnapshot } from "./status-tray-usage";
import { shortcutAccelerator } from "./open-comma-shortcut";

export interface StatusTrayIconLike {
  crop(rect: { height: number; width: number; x: number; y: number }): this;
  getSize(): { height: number; width: number };
  resize(options: { height: number; quality?: "best"; width: number }): this;
  setTemplateImage(template: boolean): void;
  /** Four bytes a pixel, alpha last (BGRA or RGBA). */
  toBitmap(): Uint8Array;
  toPNG(): Buffer;
}

export interface StatusTrayIconFactory<Icon extends StatusTrayIconLike> {
  createFromBuffer(buffer: Buffer): Icon;
  createFromPath(path: string): Icon;
}

export interface StatusTrayTask {
  conversationId: string;
  groupId: string;
  title: string;
  workspaceId: string;
}

/** The menu-bar menu's changing rows; everything else in it is fixed. */
export interface StatusTrayContent {
  /** The accelerator of the global shortcut, while it is the one that opens Comma. */
  openCommaAccelerator?: string | undefined;
  /** The app's Settings chord, as the renderer publishes it for the app menu. */
  settingsAccelerator?: string | undefined;
  /** The In progress Tasks; without one, the menu has no Task section. */
  inProgressTasks: readonly StatusTrayTask[];
  /** Main's language, when the app language changed after the tray was created. */
  locale?: CommaLocale | undefined;
  /** Quick Chat runs: the menu has a row that starts it. */
  quickChat?: boolean | undefined;
  pointToAskEnabled?: boolean | undefined;
  /** The accelerator of Point to Ask's global shortcut, while it holds one. */
  pointToAskAccelerator?: string | undefined;
  /** What opens Quick Chat (`quickChatShortcut`); null is the platform's double tap. */
  quickChatShortcut?: QuickChatShortcut | null | undefined;
  /** The accelerator of Quick Chat's global shortcut, while it holds one. */
  quickChatAccelerator?: string | undefined;
  /** Quick CUA runs (macOS): the menu has a row that starts it. */
  quickCua?: boolean | undefined;
  /** The accelerator of Quick CUA's global shortcut, while it holds one. */
  quickCuaAccelerator?: string | undefined;
  /** Comma's credits and the person's own plans, for a signed-in session. */
  usage?: StatusTrayUsageSnapshot | undefined;
}

export interface StatusTrayMenuItem {
  accelerator?: string;
  click?: () => void;
  /** At the right: an item's status (a capsule), a meter's figure. */
  detail?: string;
  enabled?: boolean;
  /** A meter's bar, filled to this share (0–1). */
  fraction?: number;
  id?: string;
  label?: string;
  registerAccelerator?: boolean;
  role?: "quit";
  /** A gesture no accelerator can name ("Double-tap ⌘"), shown where a shortcut is. */
  shortcutText?: string;
  tone?: "normal" | "critical";
  /** A meter is a usage row that cannot be chosen. */
  type?: "header" | "separator" | "meter";
}

/** A row as Electron's Menu takes it: no meter, the detail or gesture in the label. */
export type StatusTrayElectronItem = Omit<
  StatusTrayMenuItem,
  "detail" | "fraction" | "shortcutText" | "tone" | "type"
> & { type?: "header" | "separator" };

export interface StatusTrayMenuLike {
  on(event: "menu-will-close" | "menu-will-show", listener: () => void): unknown;
}

export interface StatusTrayLike {
  destroy(): void;
  on(event: "click" | "right-click" | "mouse-enter", listener: () => void): unknown;
  popUpContextMenu(menu?: unknown): void;
  setContextMenu(menu: unknown): void;
  setToolTip(toolTip: string): void;
}

/** What draws the menu-bar menu: the menu-bar helper on macOS, Electron's Tray elsewhere. */
export interface StatusTrayHost {
  /** How a Task title, whitespace already collapsed, reads in this menu. */
  taskLabel(title: string): string;
  /**
   * Shows these rows; rows that land while the menu is open wait until it
   * closes. `open` runs as the menu opens.
   */
  setMenu(items: StatusTrayMenuItem[], open?: () => void): void;
  destroy(): void;
}

export const statusTrayTaskLimit = 5;
// The macOS menu is this many points wide. It has no key-equivalent column,
// so a Task title runs to the right edge, where every shortcut ends.
export const statusMenuWidth = 260;
/** The ids the helper reports as the menu opens and once it has closed. */
const statusMenuOpenId = "status-menu:open";
const statusMenuCloseId = "status-menu:close";
// More of a title than the menu can show: the helper cuts it at the edge.
const statusMenuTitleLength = 256;
// A menu Electron draws has one column for every title and one for every
// accelerator. A Task row cannot use the accelerator column, so each point of
// title widens the menu. Long titles end at this edge: about 26 Latin or 13 CJK
// characters of the 13 pt menu font.
const taskTitleWidth = 170;
// Main cannot measure the font such a menu uses, so approximate it: a CJK glyph
// or an emoji takes one em, and other glyphs average about half an em.
const approximateWideGlyphWidth = 13;
const approximateGlyphWidth = 6.6;
const wideCharacter =
  /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}　-〿！-｠]|\p{Extended_Pictographic}/u;

export function createCommaStatusTrayIcon<Icon extends StatusTrayIconLike>({
  iconPath,
  nativeImage,
  platform,
  trayIconSize,
}: {
  iconPath: string;
  nativeImage: StatusTrayIconFactory<Icon>;
  platform: NodeJS.Platform;
  /** The tray's icon size in device pixels, outside macOS. */
  trayIconSize: number;
}) {
  const icon = nativeImage.createFromPath(iconPath);
  if (platform === "darwin") {
    icon.setTemplateImage(true);
    return icon;
  }
  // Elsewhere the tray shows the app icon, a macOS icon with a wide transparent
  // margin around its tile. Windows scales the whole image to the small-icon
  // size, so the margin makes Comma smaller than the tray icons beside it.
  const bounds = opaqueSquareBounds(icon.getSize(), icon.toBitmap());
  // A crop keeps the whole icon's row stride, which the Windows tray's icon
  // conversion does not follow: it draws the tile as diagonal stripes. Decoding
  // the cropped PNG gives an image of its own.
  const tile = bounds ? nativeImage.createFromBuffer(icon.crop(bounds).toPNG()) : icon;
  // Windows shrinks a large icon to the tray's size by itself, with jagged
  // edges. Resampled here, the tile is smooth.
  return tile.resize({ height: trayIconSize, quality: "best", width: trayIconSize });
}

/** The smallest square, centred on the opaque pixels, that holds them all. */
function opaqueSquareBounds(
  { height, width }: { height: number; width: number },
  bitmap: Uint8Array
) {
  let left = width;
  let top = height;
  let right = -1;
  let bottom = -1;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      // Half opaque or more: a shadow's faint edge does not count.
      if ((bitmap[(y * width + x) * 4 + 3] ?? 0) < 128) continue;
      left = Math.min(left, x);
      right = Math.max(right, x);
      top = Math.min(top, y);
      bottom = Math.max(bottom, y);
    }
  }
  if (right < 0) return undefined;
  const side = Math.min(Math.max(right - left, bottom - top) + 1, width, height);
  const clamp = (start: number, size: number) =>
    Math.max(0, Math.min(Math.round(start), size - side));
  return {
    height: side,
    width: side,
    x: clamp((left + right + 1 - side) / 2, width),
    y: clamp((top + bottom + 1 - side) / 2, height),
  };
}

/** The Tasks in the In progress column of the Tasks page, newest first. */
export function inProgressStatusTrayTasks(
  items: readonly ProductInboxItem[]
): StatusTrayTask[] {
  return items
    .filter(
      (item) =>
        item.kind === "agent_task" &&
        taskStatusBucket(item.status, {
          loopState: item.loop?.state,
        }) === "in_progress"
    )
    .toSorted((left, right) => right.updatedAt - left.updatedAt)
    .slice(0, statusTrayTaskLimit)
    .map(({ conversationId, groupId, title, workspaceId }) => ({
      conversationId,
      groupId,
      title,
      workspaceId,
    }));
}

/** Shows the chord only while it is the one that actually opens Comma. */
export function statusTrayPreferenceContent(
  preferences: AppPreferences
): Pick<
  StatusTrayContent,
  | "openCommaAccelerator"
  | "pointToAskAccelerator"
  | "quickChatAccelerator"
  | "quickChatShortcut"
> {
  const settings = preferences.clientSettings ?? defaultCommaClientSettings;
  const quickChat = settings.quickChatShortcut;
  return {
    openCommaAccelerator:
      preferences.openCommaShortcutStatus === "registered"
        ? shortcutAccelerator(settings.openCommaShortcut)
        : undefined,
    pointToAskAccelerator:
      preferences.pointToAskShortcutStatus === "registered"
        ? shortcutAccelerator(settings.pointToAskShortcut)
        : undefined,
    quickChatAccelerator:
      quickChat &&
      !("tap" in quickChat) &&
      preferences.quickChatShortcutStatus === "registered"
        ? shortcutAccelerator(quickChat)
        : undefined,
    quickChatShortcut: quickChat,
  };
}

/**
 * Keeps the menu's In progress Tasks current while the menu-bar item is shown
 * for a signed-in session, including while every Comma window is closed. It
 * holds one ProductInbox subscription, which shares the runtime's single Task
 * event stream and refresh slot with the windows: no timer or request of its own.
 */
export class StatusTrayInProgressTasks {
  readonly #onChanged: (tasks: readonly StatusTrayTask[]) => void;
  readonly #subscribe: (listener: (list: ProductInboxListResult) => void) => () => void;
  #session: SessionProductLease | undefined;
  #tasks: readonly StatusTrayTask[] = [];
  #unsubscribe: (() => void) | undefined;

  constructor({
    onChanged,
    subscribe,
  }: {
    onChanged(tasks: readonly StatusTrayTask[]): void;
    /** The client core's list (the workspace in focus) for the signed-in account. */
    subscribe(listener: (list: ProductInboxListResult) => void): () => void;
  }) {
    this.#onChanged = onChanged;
    this.#subscribe = subscribe;
  }

  get tasks() {
    return this.#tasks;
  }

  /** Follows `session`, or stops holding demand when it is undefined. */
  follow(session: SessionProductLease | undefined) {
    if (
      session === this.#session ||
      (session && this.#session && sameSessionProductLease(session, this.#session))
    ) {
      return;
    }
    this.#unsubscribe?.();
    this.#unsubscribe = undefined;
    this.#session = undefined;
    this.#publish([]);
    if (!session) return;
    this.#unsubscribe = this.#subscribe((list) => {
      this.#publish(inProgressStatusTrayTasks(list.items));
    });
    this.#session = session;
  }

  #publish(tasks: readonly StatusTrayTask[]) {
    if (JSON.stringify(tasks) === JSON.stringify(this.#tasks)) return;
    this.#tasks = tasks;
    this.#onChanged(tasks);
  }
}

export function statusTrayTaskRoute(task: StatusTrayTask) {
  return `/tasks/${[task.workspaceId, task.groupId, task.conversationId]
    .map(encodeURIComponent)
    .join("/")}`;
}

export function createCommaStatusTray({
  content,
  createHost,
  locale = baseLocale,
  onCheckForUpdates,
  onOpenMainApp,
  onOpenSettings,
  onOpenTask,
  onOpenTasks,
  onOpenUsageSettings,
  onMenuOpened,
  onPointToAsk,
  onQuickChat,
  onQuickCua,
  onRefreshUsage,
  clock = realMainClock,
  platform = process.platform,
  productName,
  version,
}: {
  content: StatusTrayContent;
  /**
   * Shows the menu-bar item with this tooltip. A host that changes how it draws
   * the menu calls `reinstall` to receive the rows again.
   */
  createHost(toolTip: string, reinstall: () => void): StatusTrayHost;
  locale?: CommaLocale;
  /** Check for Updates...: Settings › About checks, as the application menu's command does. */
  onCheckForUpdates(): void;
  onOpenMainApp(): void;
  onOpenSettings(): void;
  onOpenTask(task: StatusTrayTask): void;
  /** Opens the Tasks page, which lists every Task. */
  onOpenTasks(): void;
  /** Usage settings...: Settings › Usage & billing. */
  onOpenUsageSettings(): void;
  /** The menu opened: the usage it shows may be read again. */
  onMenuOpened(): void;
  /** The Quick Chat row, shown while `content.quickChat`: Quick Chat listens. */
  onQuickChat(): void;
  /** The Quick CUA row, shown while `content.quickCua`: Quick CUA listens for work on this Mac. */
  onQuickCua?: () => void;
  /** Point & Ask: enters screen selection mode on macOS, independent of Proactivity. */
  onPointToAsk?: () => void;
  /** Refresh: the usage is read again now. */
  onRefreshUsage(): void;
  clock?: MainClock;
  platform?: NodeJS.Platform;
  productName: string;
  /** The version the app runs, shown above Check for Updates. */
  version: string;
}) {
  const host = createHost(productName, () => {
    installedKey = undefined;
    install();
  });
  let current = content;
  let destroyed = false;
  let installedKey: string | undefined;

  function template(next: StatusTrayContent): StatusTrayMenuItem[] {
    const language = { locale: next.locale ?? locale };
    const tasks = next.inProgressTasks.map((task) => {
      const title = task.title.trim().replace(/\s+/g, " ");
      return {
        click: () => onOpenTask(task),
        id: `task:${task.groupId}/${task.conversationId}`,
        label: title
          ? host.taskLabel(title)
          : messages.electron_tray_untitled_task({}, language),
      };
    });
    return [
      {
        click: onOpenMainApp,
        id: "open-comma",
        label: messages.electron_tray_open({ productName }, language),
        ...shortcut(next.openCommaAccelerator),
      },
      // Its shortcut starts it too: a double tap shows as text, a chord as the row's own.
      ...(next.quickChat
        ? [
            {
              click: onQuickChat,
              id: "quick-chat",
              label: messages.electron_tray_quick_chat({}, language),
              ...quickChatShortcutRow(next, platform, language),
            },
          ]
        : []),
      ...((platform === "darwin" || platform === "win32") &&
      next.quickCua === true &&
      onQuickCua
        ? [
            {
              click: onQuickCua,
              id: "quick-cua",
              label: messages.electron_tray_quick_control_computer({}, language),
              ...shortcut(next.quickCuaAccelerator),
            },
          ]
        : []),
      ...(platform === "darwin" && next.pointToAskEnabled === true && onPointToAsk
        ? [
            {
              click: onPointToAsk,
              id: "point-to-ask",
              label: messages.electron_tray_point_to_ask({}, language),
              ...shortcut(next.pointToAskAccelerator),
            },
          ]
        : []),
      ...(tasks.length > 0
        ? [
            { type: "separator" as const },
            // A section title on macOS; a disabled row elsewhere keeps it grey.
            {
              enabled: false,
              label: messages.tasks_in_progress({}, language),
              type: "header" as const,
            },
            ...tasks,
            {
              click: onOpenTasks,
              id: "more-tasks",
              label: messages.electron_tray_more_tasks({}, language),
            },
          ]
        : []),
      ...(next.usage
        ? [
            { type: "separator" as const },
            ...usageRows(next.usage, {
              locale: next.locale ?? locale,
              now: clock.now(),
              onOpenUsageSettings,
              onRefreshUsage,
              productName,
            }),
          ]
        : []),
      { type: "separator" },
      {
        click: onOpenSettings,
        id: "settings",
        label: messages.electron_tray_settings({}, language),
        ...shortcut(next.settingsAccelerator),
      },
      { type: "separator" },
      // Windows has no application menu: its About and Check for Updates are here and in Settings.
      {
        enabled: false,
        label: messages.electron_tray_version({ productName, version }, language),
        type: "header",
      },
      {
        click: onCheckForUpdates,
        id: "check-updates",
        label: messages.electron_tray_check_updates({}, language),
      },
      { type: "separator" },
      {
        id: "quit",
        label: messages.electron_tray_quit({ productName }, language),
        role: "quit",
      },
    ];
  }

  // The rows as shown, times included: the same rows are not sent again.
  function install() {
    if (destroyed) return;
    const items = template(current);
    const key = JSON.stringify(items);
    if (key === installedKey) return;
    installedKey = key;
    host.setMenu(items, opened);
  }

  // Times are said from now as the menu opens; its usage may be read again.
  function opened() {
    install();
    onMenuOpened();
  }

  install();
  return {
    destroy() {
      destroyed = true;
      host.destroy();
    },
    update(next: StatusTrayContent) {
      current = next;
      install();
    },
  };
}

/** A meter whose plan has less than this left (in percent) draws its bar red, as Settings does. */
const criticalPercentLeft = 10;

function header(label: string): StatusTrayMenuItem {
  return { enabled: false, label, type: "header" };
}

/** A meter row: its figure, and a bar when `used` (in percent) is known. */
function meter(
  id: string,
  label: string,
  detail: string,
  used?: number
): StatusTrayMenuItem {
  return {
    detail,
    enabled: false,
    id,
    label,
    type: "meter",
    ...(used === undefined
      ? {}
      : {
          fraction: Math.min(1, Math.max(0, used / 100)),
          tone: 100 - used < criticalPercentLeft ? "critical" : "normal",
        }),
  };
}

function percent(value: number) {
  return Math.round(Math.min(100, Math.max(0, value)));
}

/** The usage block: Comma's credits, each of the person's plans, Refresh and Usage settings. */
function usageRows(
  usage: StatusTrayUsageSnapshot,
  {
    locale,
    now,
    onOpenUsageSettings,
    onRefreshUsage,
    productName,
  }: {
    locale: CommaLocale;
    now: number;
    onOpenUsageSettings(): void;
    onRefreshUsage(): void;
    productName: string;
  }
): StatusTrayMenuItem[] {
  const language = { locale };
  const credits = (value: number) => formatDisplayCredits(value, locale);
  // How much is used, with its bar, and when it resets. Past its reset the
  // figure is from before it: the row says it reset (or ended) instead, with
  // no figure or bar, until a read lands.
  const usedMeter = (
    id: string,
    label: string,
    used: number,
    resetAt: string | null | undefined,
    ends: boolean | null = false
  ) => {
    const until = resetAt ? Date.parse(resetAt) - now : Number.NaN;
    if (ends === null) {
      if (!Number.isFinite(until) || !resetAt)
        return meter(
          id,
          label,
          messages.electron_tray_usage_used({ percent: used }, language),
          used
        );
      const date = formatDate(new Date(resetAt), locale, { dateStyle: "medium" });
      if (until <= 0)
        return meter(
          id,
          label,
          messages.electron_tray_usage_expired_on({ date }, language)
        );
      return meter(
        id,
        label,
        messages.electron_tray_usage_used_expires({ date, percent: used }, language),
        used
      );
    }
    if (until <= 0)
      return meter(
        id,
        label,
        ends
          ? messages.electron_tray_usage_ended({}, language)
          : messages.electron_tray_usage_reset({}, language)
      );
    if (!Number.isFinite(until))
      return meter(
        id,
        label,
        messages.electron_tray_usage_used({ percent: used }, language),
        used
      );
    const duration = durationText(until, locale);
    return meter(
      id,
      label,
      ends
        ? messages.electron_tray_usage_used_ends({ duration, percent: used }, language)
        : messages.electron_tray_usage_used_resets(
            { duration, percent: used },
            language
          ),
      used
    );
  };

  const comma = usage.comma;
  const commaRows: StatusTrayMenuItem[] =
    comma.status !== "ready"
      ? [
          header(messages.electron_tray_usage_header({ productName }, language)),
          meter(
            "usage:comma",
            messages.electron_tray_usage_credits({}, language),
            comma.status === "loading"
              ? messages.electron_tray_usage_loading({}, language)
              : messages.electron_tray_usage_unavailable({}, language)
          ),
        ]
      : [
          header(
            comma.plan ?? messages.electron_tray_usage_header({ productName }, language)
          ),
          ...(comma.usage
            ? [
                usedMeter(
                  "usage:comma",
                  messages.electron_tray_usage_monthly_credits({}, language),
                  percent(comma.usage.usedPercent),
                  comma.usage.resetsAt,
                  comma.usage.ends
                ),
                ...(comma.usage.otherCredits > 0
                  ? [
                      meter(
                        "usage:extra",
                        messages.electron_tray_usage_extra_credits({}, language),
                        messages.electron_tray_usage_credits_left(
                          { credits: credits(comma.usage.otherCredits) },
                          language
                        )
                      ),
                    ]
                  : []),
              ]
            : [
                meter(
                  "usage:comma",
                  messages.electron_tray_usage_credits({}, language),
                  comma.unlimited
                    ? messages.electron_tray_usage_unlimited({}, language)
                    : comma.credits > 0
                      ? messages.electron_tray_usage_credits_left(
                          { credits: credits(comma.credits) },
                          language
                        )
                      : messages.electron_tray_usage_credits_none({}, language)
                ),
              ]),
        ];

  // Two plans with the same title are told apart by their account.
  const titles = usage.accounts.map((account) =>
    account.plan
      ? messages.electron_tray_usage_account(
          { plan: capitalized(account.plan, locale), provider: account.provider },
          language
        )
      : account.provider
  );
  // Each plan is a section of its own, under a line.
  const accountRows = usage.accounts.flatMap((account, index): StatusTrayMenuItem[] => [
    { type: "separator" },
    header(
      titles.indexOf(titles[index]!) === titles.lastIndexOf(titles[index]!)
        ? titles[index]!
        : messages.electron_tray_usage_account(
            { plan: account.name, provider: account.provider },
            language
          )
    ),
    ...account.meters.map((window) =>
      usedMeter(
        `usage:${account.id}:${window.window}${window.model ? `:${window.model}` : ""}`,
        window.window === "5h"
          ? messages.electron_tray_usage_5h({}, language)
          : window.window === "model" && window.model
            ? `${window.model} · ${messages.electron_tray_usage_week({}, language)}`
            : messages.electron_tray_usage_week({}, language),
        percent(100 - window.percent),
        window.resetAt
      )
    ),
  ]);

  const refresh = usage.refresh;
  const refreshDetail =
    refresh.state === "updating"
      ? messages.electron_tray_usage_updating({}, language)
      : refresh.state === "failed"
        ? messages.electron_tray_usage_update_failed({}, language)
        : refresh.updatedAt === null
          ? undefined
          : now - refresh.updatedAt < 60_000
            ? messages.electron_tray_usage_updated_now({}, language)
            : messages.electron_tray_usage_updated(
                { time: formatRelativeTime(refresh.updatedAt, locale, now) },
                language
              );
  return [
    ...commaRows,
    ...accountRows,
    {
      click: onRefreshUsage,
      id: "usage:refresh",
      label: messages.electron_tray_usage_refresh({}, language),
      ...(refreshDetail ? { detail: refreshDetail } : {}),
    },
    {
      click: onOpenUsageSettings,
      id: "usage:settings",
      label: messages.electron_tray_usage_settings({}, language),
    },
  ];
}

/** How long until a reset, in its largest whole unit ("3h", "4d"; at least a minute). */
function durationText(ms: number, locale: CommaLocale) {
  const minutes = Math.max(1, Math.round(ms / 60_000));
  const [value, unit] =
    minutes >= 24 * 60
      ? [Math.round(minutes / (24 * 60)), "day"]
      : minutes >= 60
        ? [Math.round(minutes / 60), "hour"]
        : [minutes, "minute"];
  return formatNumber(value, locale, { style: "unit", unit, unitDisplay: "narrow" });
}

/** A provider's plan name as Settings shows it ("max" → "Max"). */
function capitalized(plan: string, locale: CommaLocale) {
  return plan.charAt(0).toLocaleUpperCase(locale) + plan.slice(1);
}

/** The helper process that draws the macOS menu-bar item. */
export interface StatusMenuHelper {
  hideStatusMenu(): void;
  showStatusMenu(
    menu: StatusMenu,
    onSelect: (id: string) => void,
    onLost: () => void
  ): void;
}

/**
 * `primary` until it loses the menu, then `fallback` for good. The menu-bar
 * item must outlive a helper that keeps failing, for example one whose saved
 * shortcut another app has taken: its Settings and Quit rows are how to recover.
 */
export function fallbackStatusTrayHost({
  createFallback,
  createPrimary,
  reinstall,
}: {
  createFallback(): StatusTrayHost;
  createPrimary(onLost: () => void): StatusTrayHost;
  /** Sends the rows again, labeled for the fallback. */
  reinstall(): void;
}): StatusTrayHost {
  let destroyed = false;
  let current: StatusTrayHost;
  const primary = createPrimary(() => {
    if (destroyed || current !== primary) return;
    current = createFallback();
    reinstall();
  });
  current = primary;
  return {
    taskLabel: (title) => current.taskLabel(title),
    setMenu: (items, open) => current.setMenu(items, open),
    destroy() {
      destroyed = true;
      current.destroy();
    },
  };
}

/** The macOS menu-bar item, drawn by the menu-bar helper (`NativeStatusMenuService`). */
export function helperStatusTrayHost({
  helper,
  iconPath,
  onLost,
  onQuit,
  toolTip,
}: {
  helper: StatusMenuHelper;
  iconPath: string;
  /** The helper is gone and with it the menu-bar item. */
  onLost(): void;
  onQuit(): void;
  toolTip: string;
}): StatusTrayHost {
  // The open menu can still show rows sent before the latest update, which
  // wait for it to close. A row chosen from it runs the click it had: while
  // it is open, every row sent since it opened keeps its click, and so do the
  // rows before the latest, which it can open with as the latest is on its
  // way. The helper reports the close after the chosen row.
  let clicks = new Map<string, () => void>();
  let previousClicks = clicks;
  let openClicks: Map<string, () => void> | undefined;
  const select = (id: string) => {
    if (id === statusMenuCloseId) {
      openClicks = undefined;
      return;
    }
    if (id === statusMenuOpenId) openClicks = new Map(previousClicks);
    (clicks.get(id) ?? openClicks?.get(id) ?? previousClicks.get(id))?.();
  };
  return {
    // The helper ends a long title at the menu's right edge.
    taskLabel: (title) => graphemes(title).slice(0, statusMenuTitleLength).join(""),
    setMenu(items, open) {
      if (openClicks) for (const [id, click] of clicks) openClicks.set(id, click);
      previousClicks = clicks;
      clicks = new Map();
      if (open) clicks.set(statusMenuOpenId, open);
      const rows = items.map((item, index): StatusMenuRow => {
        if (item.type === "separator") return { kind: "separator" };
        const title = item.label ?? "";
        if (item.type === "header") return { kind: "header", title };
        const detail = item.detail ? { detail: item.detail.slice(0, 128) } : {};
        if (item.type === "meter") {
          return {
            ...detail,
            ...(item.fraction === undefined
              ? {}
              : { fraction: Math.min(1, Math.max(0, item.fraction)) }),
            ...(item.id ? { id: item.id } : {}),
            kind: "meter",
            title,
            ...(item.tone ? { tone: item.tone } : {}),
          };
        }
        const id = item.id ?? `row:${index}`;
        const quit = item.role === "quit";
        const click = quit ? onQuit : item.click;
        if (click) clicks.set(id, click);
        const accelerator = quit ? "CommandOrControl+Q" : item.accelerator;
        const shortcutText = accelerator
          ? menuShortcutText(accelerator)
          : item.shortcutText;
        return {
          ...detail,
          id,
          kind: "item",
          title,
          ...(shortcutText ? { shortcut: shortcutText } : {}),
        };
      });
      helper.showStatusMenu(
        {
          ...(open ? { closeId: statusMenuCloseId, openId: statusMenuOpenId } : {}),
          iconPath,
          rows,
          toolTip,
          width: statusMenuWidth,
        },
        select,
        onLost
      );
    },
    destroy: () => helper.hideStatusMenu(),
  };
}

/** Electron's Tray and Menu: Windows and Linux, and a Mac without the menu-bar helper. */
export function electronStatusTrayHost({
  buildMenu,
  createTray,
  platform = process.platform,
  // The next turn of the event loop, not a time: a test clock that stands still does not hold it.
  schedule = (task) => setImmediate(task),
  toolTip,
}: {
  buildMenu(template: StatusTrayElectronItem[]): StatusTrayMenuLike;
  createTray(): StatusTrayLike;
  platform?: NodeJS.Platform;
  schedule?: (task: () => void) => void;
  toolTip: string;
}): StatusTrayHost {
  const tray = createTray();
  tray.setToolTip(toolTip);
  let destroyed = false;
  if (platform === "win32") {
    // Electron 42 loses the tooltip when Explorer rebuilds the tray (#54624).
    // Restore it before Windows shows the tooltip on hover.
    tray.on("mouse-enter", () => {
      if (!destroyed) tray.setToolTip(toolTip);
    });
  }
  let menuOpen = false;
  let pending:
    | {
        items: StatusTrayMenuItem[];
        open: (() => void) | undefined;
      }
    | undefined;
  let open: (() => void) | undefined;
  let menu: StatusTrayMenuLike | undefined;
  // macOS and Windows report the item's clicks, and the menu pops up from
  // here with its rows built as it opens (times are said from then). Linux
  // shows the tray's context menu itself; its rows were built when they last
  // changed.
  const popsUp = platform !== "linux";
  const popUp = () => {
    open?.();
    if (menu) tray.popUpContextMenu(menu);
  };
  // Either click opens the menu, as a menu-bar item does.
  tray.on("click", () => {
    if (popsUp) popUp();
  });
  tray.on("right-click", () => {
    if (popsUp) popUp();
  });

  function install() {
    // Swapping the menu while it is open drops the rows under the pointer; a
    // change that lands then is installed once the menu closes.
    if (destroyed || menuOpen || !pending) return;
    const next = buildMenu(pending.items.map(electronItem));
    open = pending.open;
    pending = undefined;
    next.on("menu-will-show", () => {
      menuOpen = true;
      // A menu popped up from here was told already.
      if (!popsUp) open?.();
    });
    next.on("menu-will-close", () => {
      menuOpen = false;
      // AppKit delivers the chosen row's click after this event. Replacing
      // the menu inside it would release that row before it fires.
      schedule(install);
    });
    menu = next;
    tray.setContextMenu(popsUp ? null : next);
  }

  return {
    // Electron reads a single "&" as a Windows mnemonic marker and drops it.
    taskLabel: (title) => fittedTaskTitle(title).replaceAll("&", "&&"),
    setMenu(items, onOpen) {
      pending = { items, open: onOpen };
      install();
    },
    destroy() {
      destroyed = true;
      tray.destroy();
    },
  };
}

/**
 * A row as Electron's Menu takes it. A meter is a grey row without a bar, and
 * a figure follows its title (a sublabel needs macOS 14.4).
 */
function electronItem(item: StatusTrayMenuItem): StatusTrayElectronItem {
  const {
    detail,
    fraction: _fraction,
    shortcutText,
    tone: _tone,
    type,
    ...rest
  } = item;
  const shown = type === "meter" ? { ...rest, enabled: false } : rest;
  const kind = type === "header" || type === "separator" ? { type } : {};
  const trailing = detail ?? shortcutText;
  return trailing
    ? { ...shown, ...kind, label: `${rest.label ?? ""} · ${trailing}` }
    : { ...shown, ...kind };
}

function quickChatShortcutRow(
  content: StatusTrayContent,
  platform: NodeJS.Platform,
  language: { locale: CommaLocale }
) {
  const system = platform === "win32" ? "windows" : "macos";
  const quickChat = resolveQuickChatShortcut(content.quickChatShortcut, system);
  if (!("tap" in quickChat)) return shortcut(content.quickChatAccelerator);
  return {
    shortcutText: messages.quick_chat_trigger_double_tap(
      { key: quickChatShortcutText(quickChat, system) },
      language
    ),
  };
}

function shortcut(accelerator: string | undefined) {
  // Another owner registers the chord (a global shortcut or the app menu);
  // the row only shows it.
  return accelerator ? { accelerator, registerAccelerator: false } : {};
}

// What macOS draws for a key equivalent: the modifiers in ⌃⌥⇧⌘ order, then the key.
const shortcutModifiers: ReadonlyArray<readonly [string, readonly string[]]> = [
  ["⌃", ["control", "ctrl"]],
  ["⌥", ["alt", "option", "altgr"]],
  ["⇧", ["shift"]],
  ["⌘", ["super", "command", "cmd", "meta", "commandorcontrol", "cmdorctrl"]],
];
const shortcutKeys: Readonly<Record<string, string>> = {
  arrowdown: "↓",
  arrowleft: "←",
  arrowright: "→",
  arrowup: "↑",
  backquote: "`",
  backslash: "\\",
  backspace: "⌫",
  delete: "⌦",
  down: "↓",
  end: "↘",
  enter: "↩",
  equal: "=",
  esc: "⎋",
  escape: "⎋",
  home: "↖",
  left: "←",
  minus: "-",
  pagedown: "⇟",
  pageup: "⇞",
  period: ".",
  plus: "+",
  quote: "'",
  return: "↩",
  right: "→",
  semicolon: ";",
  slash: "/",
  space: "Space",
  tab: "⇥",
  up: "↑",
};

/** An Electron accelerator ("Control+Alt+Space") as the menu shows it ("⌃⌥ Space"). */
export function menuShortcutText(accelerator: string) {
  const parts = accelerator.split("+");
  const key = parts.pop() ?? "";
  const modifiers = new Set(parts.map((part) => part.toLowerCase()));
  const glyphs = shortcutModifiers
    .filter(([, names]) => names.some((name) => modifiers.has(name)))
    .map(([glyph]) => glyph)
    .join("");
  const keyText = shortcutKeys[key.toLowerCase()] ?? key.toUpperCase();
  return glyphs ? `${glyphs} ${keyText}` : keyText;
}

const graphemes = (text: string) =>
  Array.from(
    new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(text),
    ({ segment }) => segment
  );

function approximateMenuTextWidth(text: string) {
  return graphemes(text).reduce(
    (width, glyph) =>
      width +
      (wideCharacter.test(glyph) ? approximateWideGlyphWidth : approximateGlyphWidth),
    0
  );
}

/** The whole title, or its longest prefix whose "…" form fits the column. */
function fittedTaskTitle(title: string) {
  if (approximateMenuTextWidth(title) <= taskTitleWidth) return title;
  const glyphs = graphemes(title);
  const truncated = (count: number) => `${glyphs.slice(0, count).join("").trimEnd()}…`;
  // Binary search: `fits` always fits, `tooLong` never does.
  let fits = 0;
  let tooLong = glyphs.length;
  while (tooLong - fits > 1) {
    const middle = Math.floor((fits + tooLong) / 2);
    if (approximateMenuTextWidth(truncated(middle)) <= taskTitleWidth) fits = middle;
    else tooLong = middle;
  }
  return truncated(fits);
}
