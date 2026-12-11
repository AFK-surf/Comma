// The wire between Main and the proactivity sensor (`CommaComputerUseDaemon --proactivity-sensor`, ComputerUseHost
// `ProactivitySensorRuntime.swift`). Main listens on a Unix socket in a 0700 directory of its own; LaunchServices
// starts the sensor as the Comma Computer Use helper (its Accessibility grant) with `--socket <path>` and the token in
// `COMMA_PROACTIVITY_SENSOR_TOKEN` (`open --env`), and the sensor connects. One JSON object per line, both ways. The
// first sensor line is `hello` with the token; Main drops a connection whose first line is anything else.
//
// The sensor never reads file contents, never asks for Screen Recording, never writes `AXEnhancedUserInterface` or
// `AXManualAccessibility`, reads `AXValue` only after the role check passed (a vetoed focus carries no value), and
// never synthesizes Enter or Return.
import { z } from "zod";

export const SENSOR_PROTOCOL_VERSION = 2;
/** The longest text the sensor sends of a focused field; the engine reads at most 500 characters of it. */
export const SENSOR_MAX_VALUE_CHARS = 2_000;

const rectSchema = z
  .object({
    x: z.number().finite(),
    y: z.number().finite(),
    width: z.number().finite().nonnegative(),
    height: z.number().finite().nonnegative(),
  })
  .strict();
export type SensorRect = z.infer<typeof rectSchema>;

/** Why the sensor withheld a focus's value. A veto always comes with `element.value: null`. */
export const sensorVetoSchema = z.enum([
  "secure_field",
  "unknown_privacy",
  "blocked_app",
  "fullscreen",
  "screen_locked",
  "screen_sharing",
  "ime_composing",
  "no_focus",
  "ax_timeout",
  "ax_denied",
  /** Not an allowlisted composer app (or a browser page without composer evidence): no value read at all. */
  "not_allowlisted",
  /** The person excluded this window or site (`blockedWindowPatterns`): no value read. */
  "blocked_window",
]);
export type SensorVeto = z.infer<typeof sensorVetoSchema>;
/**
 * The vetoes that say only "no composer here": the focus may still name its anchor URL (ProactivityAnchorURL) and its
 * window's local document (any app's: Preview, Keynote, an editor), never a value or a page origin.
 */
export const ANCHOR_CARRYING_VETOES: ReadonlySet<SensorVeto | null> =
  new Set<SensorVeto | null>(["not_allowlisted", "no_focus", "ime_composing"]);

export const sensorFocusSchema = z
  .object({
    type: z.literal("focus"),
    /** Answers Main's `sample` with this id; absent on a focus the sensor sent on its own. */
    requestId: z.string().max(64).optional(),
    seq: z.number().int().nonnegative(),
    app: z
      .object({
        bundleId: z.string().max(255),
        name: z.string().max(160),
        pid: z.number().int(),
        /** `CFBundleShortVersionString`, for a paste adapter's verified version range; null when unknown. */
        appVersion: z.string().max(64).nullable().optional(),
      })
      .strict()
      .nullable(),
    window: z
      .object({
        /** The CGWindowID matched strictly by pid and bounds; null when no single window matched. */
        windowId: z.number().int().nullable(),
        title: z.string().max(512).nullable(),
        frame: rectSchema.nullable(),
        /**
         * `AXDocument` as a local path; null when it is absent or not a file URL, and under every privacy veto. A
         * no-composer veto (`ANCHOR_CARRYING_VETOES`) still carries it.
         */
        documentPath: z.string().max(1024).nullable(),
        /**
         * A browser page's `scheme://host` only (no path, query or fragment), for the person's own site exclusions.
         * Never leaves Main and is never logged. Null outside browsers or when the focus is vetoed.
         */
        pageOrigin: z
          .string()
          .max(300)
          .regex(/^https?:\/\/[^/?#\s]+$/)
          .nullable(),
        fullscreen: z.boolean(),
        /**
         * The focused browser tab's URL (no fragment), only when its host is one of lanes T and R's six anchor hosts
         * (Slack, GitHub, Linear, Notion, Google Docs and Drive); null otherwise, and under every privacy veto. A
         * no-composer veto (`ANCHOR_CARRYING_VETOES`: a page is read, not a draft box) still carries it. Read from the
         * window's `AXDocument`, never the page's text. Main takes only its strong anchor (anchor-trigger.ts) and never
         * sends or logs it.
         */
        anchorUrl: z.string().max(2_048).nullable().optional(),
      })
      .strict()
      .nullable(),
    element: z
      .object({
        role: z.string().max(64).nullable(),
        subrole: z.string().max(64).nullable(),
        editable: z.boolean(),
        value: z.string().max(SENSOR_MAX_VALUE_CHARS).nullable(),
        /** AX screen space (top-left origin of the main display). */
        frame: rectSchema.nullable(),
        /** Length of `AXMarkedTextRange`; null when the app does not expose it. */
        markedTextLength: z.number().int().nonnegative().nullable(),
        /** Where a mail body's text is (bounds only, AX screen space); null or absent elsewhere. */
        textBounds: rectSchema.nullable().optional(),
      })
      .strict()
      .nullable(),
    /** The current keyboard input source is a CJK input method. */
    cjkInputSource: z.boolean(),
    /**
     * Moves on every focused-element, focused-window or main-window change and app activation, so two inputs or two
     * tabs of one window with the same title are told apart.
     */
    focusChangeEpoch: z.number().int().nonnegative(),
    /** `CFHash` of the focused element in the target process: an in-process identity, never sent off this Mac. */
    elementHash: z.number().int().nullable(),
    veto: sensorVetoSchema.nullable(),
  })
  .strict()
  .refine(
    (focus) =>
      focus.veto === null ||
      (focus.element?.value == null &&
        focus.window?.pageOrigin == null &&
        ((focus.window?.documentPath == null && focus.window?.anchorUrl == null) ||
          ANCHOR_CARRYING_VETOES.has(focus.veto))),
    {
      message:
        "A vetoed focus carries no value or page origin, and a document or an anchor URL only under a no-composer veto.",
    }
  );
export type SensorFocus = z.infer<typeof sensorFocusSchema>;

export const sensorToMainSchema = z.union([
  z
    .object({
      /**
       * The focus moved to another element (or none), told as soon as the sensor saw it, before it reads the new
       * element: a card for the old one goes at once. The full `focus` follows.
       */
      type: z.literal("focus_moved"),
      focusChangeEpoch: z.number().int().nonnegative(),
    })
    .strict(),
  z
    .object({
      /** The tracked window (`track_window`) moved or was resized, or left the screen (`frame: null`). */
      type: z.literal("window_geometry"),
      windowId: z.number().int().positive(),
      frame: rectSchema.nullable(),
    })
    .strict(),
  z
    .object({
      type: z.literal("hello"),
      token: z.string().min(16).max(256),
      protocol: z.literal(SENSOR_PROTOCOL_VERSION),
      pid: z.number().int(),
      accessibilityGranted: z.boolean(),
    })
    .strict(),
  sensorFocusSchema,
  z
    .object({
      type: z.literal("clipboard"),
      changeCount: z.number().int(),
      /** Local file URLs on the pasteboard as paths, at most 8; empty for concealed or transient content. */
      filePaths: z.array(z.string().max(1024)).max(8),
    })
    .strict(),
  z
    .object({
      type: z.literal("environment"),
      locked: z.boolean(),
      sessionActive: z.boolean(),
      screenSharing: z.boolean(),
      accessibilityGranted: z.boolean(),
      /**
       * A Computer Use run is driving this Mac: the Computer Use daemon (another process of the same helper app) has
       * windows on screen, which it shows only while it works. An explicit surface that lane F gives way to.
       */
      computerUseActive: z.boolean(),
    })
    .strict(),
  z
    .object({
      type: z.literal("paste_result"),
      /** The `paste_file` command this answers. */
      requestId: z.string().max(64),
      status: z.enum(["posted", "rejected"]),
      reason: z
        .enum([
          "clipboard_changed",
          "focus_moved",
          "element_moved",
          "app_moved",
          "write_failed",
          "not_trusted",
        ])
        .nullable(),
      /** The clipboard snapshot the paste kept, for a later `restore_clipboard` or `discard_clipboard`. */
      snapshotId: z.string().max(64).nullable(),
      writtenChangeCount: z.number().int().nullable(),
    })
    .strict(),
  z
    .object({
      type: z.literal("restore_result"),
      requestId: z.string().max(64),
      restored: z.boolean(),
    })
    .strict(),
  z
    .object({
      type: z.literal("copy_result"),
      requestId: z.string().max(64),
      ok: z.boolean(),
      changeCount: z.number().int(),
    })
    .strict(),
]);
export type SensorToMain = z.infer<typeof sensorToMainSchema>;

export type MainToSensor =
  /** Answer with a fresh `focus` carrying this `requestId`. */
  | { type: "sample"; requestId: string }
  /**
   * Only when `changeCount` still equals `expectedChangeCount`, the frontmost app is `expectedPid`, its focused
   * window is `expectedWindowId`, its focused element still has `expectedElementHash` and the focus has not moved
   * since `expectedFocusChangeEpoch` (checked again right
   * before the write): snapshot the pasteboard (bounded, sensitive types skipped), write the file URL, post ⌘V to
   * that pid once, and answer `paste_result` with a `snapshotId` and the count after the write. Never Enter or Return.
   */
  | {
      type: "paste_file";
      requestId: string;
      path: string;
      expectedPid: number;
      expectedWindowId: number;
      expectedElementHash: number;
      /** The sensor's `focusChangeEpoch` when the card showed: any focus move since refuses the paste. */
      expectedFocusChangeEpoch: number;
      expectedChangeCount: number;
    }
  /**
   * Put snapshot `snapshotId` back only while `changeCount` still equals that paste's written count and the same
   * app is frontmost; answers `restore_result` for this command's own `requestId`.
   */
  | { type: "restore_clipboard"; requestId: string; snapshotId: string }
  /** Drop snapshot `snapshotId` without restoring it. */
  | { type: "discard_clipboard"; snapshotId: string }
  /** Write the file URL to the pasteboard for the person to paste (the card's Copy). */
  | { type: "copy_file"; requestId: string; path: string }
  /**
   * The sensor reads a field's value only in `allowedBundleIds`, or in `browserBundleIds` when the page's origin host
   * is (a subdomain of) one of `allowedBrowserOriginHosts` and the field is a multiline text area; never in
   * `blockedBundleIds` (on top of its built-in list), never in a window whose title or page origin contains one of
   * `blockedWindowPatterns` (lower-case), never in a private window. In `webAreaComposerBundleIds` (allowlisted mail
   * apps whose message body is a WebKit `AXWebArea`) it reads that web area's text before the caret, never in a
   * browser. Until the first `configure` it reads no value at all. Main sends it again whenever these settings change.
   */
  | {
      type: "configure";
      blockedBundleIds: string[];
      allowedBundleIds: string[];
      browserBundleIds: string[];
      allowedBrowserOriginHosts: string[];
      blockedWindowPatterns: string[];
      webAreaComposerBundleIds: string[];
    }
  /**
   * Follow this window's frame at the display's pace while lanes R and T's rows sit beside it: a `window_geometry` on
   * each change; `untrack_window` stops it.
   */
  | { type: "track_window"; windowId: number }
  | { type: "untrack_window" }
  | { type: "shutdown" };

/** Parses one line from the sensor; undefined for anything that is not a known message. */
export function parseSensorLine(line: string): SensorToMain | undefined {
  let value: unknown;
  try {
    value = JSON.parse(line);
  } catch {
    return undefined;
  }
  const parsed = sensorToMainSchema.safeParse(value);
  return parsed.success ? parsed.data : undefined;
}
