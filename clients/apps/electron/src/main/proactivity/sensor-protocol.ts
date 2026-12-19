// Protocol v2, newline-delimited JSON. Validate every message against the exact sensor wire shape.
import { z } from "zod";

export const SENSOR_PROTOCOL_VERSION = 2;
export const SENSOR_MAX_VALUE_CHARS = 2_000;

const rectSchema = z.strictObject({
  x: z.number().finite(),
  y: z.number().finite(),
  width: z.number().finite().nonnegative(),
  height: z.number().finite().nonnegative(),
});
export type SensorRect = z.infer<typeof rectSchema>;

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
  "not_allowlisted",
  "blocked_window",
]);
export type SensorVeto = z.infer<typeof sensorVetoSchema>;
// These exclude composers only. Keep the anchor and document, never the field value or origin.
export const ANCHOR_CARRYING_VETOES: ReadonlySet<SensorVeto | null> =
  new Set<SensorVeto | null>(["not_allowlisted", "no_focus", "ime_composing"]);

export const sensorFocusSchema = z
  .strictObject({
    type: z.literal("focus"),
    requestId: z.string().max(64).optional(),
    seq: z.number().int().nonnegative(),
    app: z
      .strictObject({
        bundleId: z.string().max(255),
        name: z.string().max(160),
        pid: z.number().int(),
        appVersion: z.string().max(64).nullable().optional(),
      })
      .nullable(),
    window: z
      .strictObject({
        windowId: z.number().int().nullable(),
        title: z.string().max(512).nullable(),
        frame: rectSchema.nullable(),
        documentPath: z.string().max(1024).nullable(),
        // Local exclusions only. Never log or transmit the origin.
        pageOrigin: z
          .string()
          .max(300)
          .regex(/^https?:\/\/[^/?#\s]+$/)
          .nullable(),
        fullscreen: z.boolean(),
        // Parse locally. Never log or send a raw URL.
        anchorUrl: z.string().max(2_048).nullable().optional(),
      })
      .nullable(),
    element: z
      .strictObject({
        role: z.string().max(64).nullable(),
        subrole: z.string().max(64).nullable(),
        editable: z.boolean(),
        value: z.string().max(SENSOR_MAX_VALUE_CHARS).nullable(),
        frame: rectSchema.nullable(),
        markedTextLength: z.number().int().nonnegative().nullable(),
        textBounds: rectSchema.nullable().optional(),
        selectedText: z.string().max(SENSOR_MAX_VALUE_CHARS).nullable().optional(),
        selectionBounds: rectSchema.nullable().optional(),
      })
      .nullable(),
    cjkInputSource: z.boolean(),
    focusChangeEpoch: z.number().int().nonnegative(),
    elementHash: z.number().int().nullable(),
    veto: sensorVetoSchema.nullable(),
  })
  .refine(
    (focus) =>
      focus.veto === null ||
      (focus.element?.value == null &&
        focus.element?.selectedText == null &&
        focus.element?.selectionBounds == null &&
        focus.window?.pageOrigin == null &&
        ((focus.window?.documentPath == null && focus.window?.anchorUrl == null) ||
          ANCHOR_CARRYING_VETOES.has(focus.veto))),
    {
      message:
        "A vetoed focus carries no value, selection, or page origin, and a document or an anchor URL only under a no-composer veto.",
    }
  );
export type SensorFocus = z.infer<typeof sensorFocusSchema>;

export const sensorToMainSchema = z.union([
  z.strictObject({
    type: z.literal("focus_moved"),
    focusChangeEpoch: z.number().int().nonnegative(),
  }),
  z.strictObject({
    type: z.literal("window_geometry"),
    windowId: z.number().int().positive(),
    frame: rectSchema.nullable(),
  }),
  z.strictObject({
    type: z.literal("hello"),
    token: z.string().min(16).max(256),
    protocol: z.literal(SENSOR_PROTOCOL_VERSION),
    pid: z.number().int(),
    accessibilityGranted: z.boolean(),
  }),
  sensorFocusSchema,
  z.strictObject({
    type: z.literal("clipboard"),
    changeCount: z.number().int(),
    filePaths: z.array(z.string().max(1024)).max(8),
  }),
  z.strictObject({
    type: z.literal("environment"),
    locked: z.boolean(),
    sessionActive: z.boolean(),
    screenSharing: z.boolean(),
    accessibilityGranted: z.boolean(),
    computerUseActive: z.boolean(),
  }),
  z.strictObject({
    type: z.literal("paste_result"),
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
    snapshotId: z.string().max(64).nullable(),
    writtenChangeCount: z.number().int().nullable(),
    changeCount: z.number().int().optional(),
  }),
  z.strictObject({
    type: z.literal("restore_result"),
    requestId: z.string().max(64),
    restored: z.boolean(),
    changeCount: z.number().int().optional(),
  }),
  z.strictObject({
    type: z.literal("copy_result"),
    requestId: z.string().max(64),
    ok: z.boolean(),
    changeCount: z.number().int(),
  }),
  z.strictObject({
    type: z.literal("clipboard_screenshot"),
    path: z.string().max(1024),
    changeCount: z.number().int(),
    bundleId: z.string().max(255).nullable(),
    appName: z.string().max(160).nullable(),
    windowTitle: z.string().max(512).nullable(),
  }),
]);
export type SensorToMain = z.infer<typeof sensorToMainSchema>;

export type MainToSensor =
  | { type: "sample"; requestId: string }
  | {
      type: "paste_file";
      requestId: string;
      path: string;
      expectedPid: number;
      expectedWindowId: number;
      expectedElementHash: number;
      expectedFocusChangeEpoch: number;
      expectedChangeCount: number;
    }
  | { type: "restore_clipboard"; requestId: string; snapshotId: string }
  | { type: "discard_clipboard"; snapshotId: string }
  | { type: "copy_file"; requestId: string; path: string }
  | {
      type: "configure";
      blockedBundleIds: string[];
      allowedBundleIds: string[];
      browserBundleIds: string[];
      allowedBrowserOriginHosts: string[];
      blockedWindowPatterns: string[];
      webAreaComposerBundleIds: string[];
      allowAllApps?: boolean;
    }
  | { type: "track_window"; windowId: number }
  | { type: "untrack_window" }
  | { type: "shutdown" };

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
