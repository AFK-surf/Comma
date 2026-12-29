import { z } from "zod";
import {
  statusMenuClientFrameSchema,
  statusMenuHostFrameSchema,
  chatLeasedPickAttachmentsInputSchema,
  chatPickAttachmentsResultSchema,
  chatAttachmentDownloadMaxBytes,
  chatAttachmentUploadMaxBytes,
  chatAttachmentDownloadMaxFileNameBytes,
  chatImagePreviewMaxBytes,
} from "@comma/chat-contract";
import {
  indeterminateSessionSnapshotSchema,
  sessionLifecycleSnapshotSchema,
  sessionProductLeaseSchema,
  signedOutSessionSnapshotSchema,
  type SessionAdmissionFailure,
} from "@comma/session-contract";

export type CommaPlatform = "web" | "electron";
export type CommaOperatingSystem = "macos" | "windows" | "linux" | "unknown";

export type NativeSessionAdmission = "lifecycle" | "required" | "local_only";

export interface NativeCommandContract<Input, Output> {
  channel: string;
  id?: string;
  input: z.ZodType<Input>;
  output: z.ZodType<Output>;
  payloadClass?: NativePayloadClass;
  permission?: string;
  sessionAdmission: NativeSessionAdmission;
  sessionAdmissionRationale?: string;
  transport?: NativeCapabilityTransport;
}

export interface NativeCapabilityBridgeBinding {
  namespace: string;
  method: string;
}

export interface NativeCapabilityHandlerBinding {
  module: string;
  exportName: string;
  provider: string;
  member: string;
}

/**
 * How a command crosses from the renderer to Main: `ipc-rpc` waits for Main's answer; `ipc-send` is one way (the
 * renderer is not told whether Main took it), for frequent, void commands a lost one of which costs nothing, such as
 * a call's 20 ms microphone frames.
 */
export type NativeCapabilityTransport =
  | "ipc-rpc"
  | "ipc-send"
  | "message-port"
  | "file-handle"
  | "native-stream";

export type NativePayloadClass = "control" | "binary" | "blob-handle" | "stream";

export type NativeCapabilityPreloadTransform =
  | "file-path-from-file"
  | "chat-attachment-files";

export interface NativeCapabilityLeaf<Input, Output> {
  kind: "command";
  id: string;
  channel: string;
  bridge: NativeCapabilityBridgeBinding;
  handler: NativeCapabilityHandlerBinding;
  input: z.ZodType<Input>;
  output: z.ZodType<Output>;
  preloadInput?: z.ZodType<unknown>;
  preloadTransform?: NativeCapabilityPreloadTransform;
  permission: string;
  sessionAdmission: NativeSessionAdmission;
  sessionAdmissionRationale?: string;
  transport: NativeCapabilityTransport;
  payloadClass: NativePayloadClass;
  webFallback: Output;
  mock: Output;
  contract: NativeCommandContract<Input, Output>;
}

export type NativeEventTarget =
  | { type: "all" }
  | { type: "window"; windowId: string }
  | { type: "view"; viewId: string }
  | { type: "role"; role: string };

export interface NativeEventLeaf<Payload> {
  kind: "event";
  bridge?: NativeCapabilityBridgeBinding | undefined;
  id: string;
  channel: string;
  payload: z.ZodType<Payload>;
  permission?: string;
  target: NativeEventTarget;
  mock: Payload;
}

export interface NativeStateLeaf<Snapshot, GetInput = void> {
  kind: "state";
  id: string;
  bridge: NativeCapabilityBridgeBinding;
  get: NativeCapabilityLeaf<GetInput, Snapshot>;
  subscribe: NativeEventLeaf<Snapshot>;
  snapshot: z.ZodType<Snapshot>;
  permission: string;
  webFallback: Snapshot;
  mock: Snapshot;
}

export type NativeStateGetMethod<GetInput, Snapshot> = [GetInput] extends [void]
  ? () => Promise<Snapshot>
  : undefined extends GetInput
    ? (input?: GetInput) => Promise<Snapshot>
    : (input: GetInput) => Promise<Snapshot>;

export type NativeStateSubscribeMethod<GetInput, Snapshot> = [GetInput] extends [void]
  ? (listener: (snapshot: Snapshot) => void) => () => void
  : undefined extends GetInput
    ? (listener: (snapshot: Snapshot) => void, replayInput?: GetInput) => () => void
    : (listener: (snapshot: Snapshot) => void, replayInput: GetInput) => () => void;

export type NativeStateBridge<Snapshot, GetInput = void> = NativeStateGetMethod<
  GetInput,
  Snapshot
> & {
  get: NativeStateGetMethod<GetInput, Snapshot>;
  subscribe: NativeStateSubscribeMethod<GetInput, Snapshot>;
};

export type NativePartnerProtocolDirection =
  | "main-to-native"
  | "native-to-main"
  | "bidirectional";

export interface NativePartnerProtocolLeaf<Schema extends z.ZodType = z.ZodType> {
  direction: NativePartnerProtocolDirection;
  id: string;
  schema: Schema;
  swiftType: string;
}

export function defineNativePartnerProtocol<Schema extends z.ZodType>(
  leaf: NativePartnerProtocolLeaf<Schema>
): NativePartnerProtocolLeaf<Schema> {
  return leaf;
}

export type NativeBridgeError =
  | {
      code:
        | "BAD_REQUEST"
        | "FORBIDDEN"
        | "INTERNAL_ERROR"
        | "OPERATION_FAILED"
        | "COMPUTE_SETUP_FAILED"
        | "COMPUTE_SETUP_UNKNOWN"
        | "COMPUTE_CLOUD_UNAVAILABLE"
        | "COMPUTE_CONNECTION_FAILED"
        | "COMPUTE_RECOVERY_UNVERIFIED"
        /** The helper already exchanged the install request: the server refuses to close it. */
        | "COMPUTE_REQUEST_HANDED_OFF"
        /** This Mac's station did not answer in time (or at all): read again. */
        | "LOCAL_STATION_UNAVAILABLE"
        /** The station refused the change for its current state (409): read again. */
        | "LOCAL_STATION_CONFLICT";
      message: string;
    }
  | {
      admission: SessionAdmissionFailure;
      code: "SESSION_ADMISSION_FAILED";
      message: string;
    };

export type NativeCommandResult<Output> =
  | { ok: true; value: Output }
  | { ok: false; error: NativeBridgeError };

export function defineNativeCommand<Input, Output>(
  contract: NativeCommandContract<Input, Output>
): NativeCommandContract<Input, Output> {
  return contract;
}

export function defineNativeCapability<
  InputSchema extends z.ZodType,
  OutputSchema extends z.ZodType,
  PreloadInputSchema extends z.ZodType | undefined = undefined,
>({
  bridge,
  channel,
  handler,
  id,
  input,
  mock,
  output,
  payloadClass = "control",
  permission,
  preloadInput,
  preloadTransform,
  sessionAdmission,
  sessionAdmissionRationale,
  transport = "ipc-rpc",
  webFallback,
}: {
  bridge: NativeCapabilityBridgeBinding;
  channel: string;
  handler: NativeCapabilityHandlerBinding;
  id: string;
  input: InputSchema;
  mock: z.output<OutputSchema>;
  output: OutputSchema;
  payloadClass?: NativePayloadClass;
  permission: string;
  preloadInput?: PreloadInputSchema;
  preloadTransform?: NativeCapabilityPreloadTransform;
  sessionAdmission: NativeSessionAdmission;
  sessionAdmissionRationale?: string;
  transport?: NativeCapabilityTransport;
  webFallback: z.output<OutputSchema>;
}): NativeCapabilityLeaf<z.output<InputSchema>, z.output<OutputSchema>> &
  (PreloadInputSchema extends z.ZodType
    ? {
        preloadInput: PreloadInputSchema;
        preloadTransform: NativeCapabilityPreloadTransform;
      }
    : object) {
  const typedInput = input as z.ZodType<z.output<InputSchema>>;
  const typedOutput = output as z.ZodType<z.output<OutputSchema>>;

  if (preloadTransform && !preloadInput) {
    throw new Error(
      `Native capability ${id} declares preloadTransform without preloadInput.`
    );
  }

  parseLeafFixture({
    capabilityId: id,
    fixture: "webFallback",
    schema: output,
    value: webFallback,
  });
  parseLeafFixture({
    capabilityId: id,
    fixture: "mock",
    schema: output,
    value: mock,
  });

  if (
    transport === "ipc-send" &&
    (preloadTransform || output.safeParse(undefined).success !== true)
  ) {
    throw new Error(
      `One-way native capability ${id} must return nothing and take its input as it is.`
    );
  }

  if (sessionAdmission === "local_only" && !sessionAdmissionRationale?.trim()) {
    throw new Error(
      `Local-only native capability ${id} must declare sessionAdmissionRationale.`
    );
  }

  if (sessionAdmission !== "local_only" && sessionAdmissionRationale !== undefined) {
    throw new Error(
      `Native capability ${id} may declare sessionAdmissionRationale only when sessionAdmission is local_only.`
    );
  }

  const leaf = {
    bridge,
    channel,
    contract: defineNativeCommand({
      channel,
      id,
      input: typedInput,
      output: typedOutput,
      payloadClass,
      permission,
      sessionAdmission,
      ...(sessionAdmissionRationale ? { sessionAdmissionRationale } : {}),
      transport,
    }),
    handler,
    id,
    input: typedInput,
    kind: "command",
    mock,
    output: typedOutput,
    payloadClass,
    ...(preloadInput ? { preloadInput } : {}),
    ...(preloadTransform ? { preloadTransform } : {}),
    permission,
    sessionAdmission,
    ...(sessionAdmissionRationale ? { sessionAdmissionRationale } : {}),
    transport,
    webFallback,
  };

  return leaf as unknown as NativeCapabilityLeaf<
    z.output<InputSchema>,
    z.output<OutputSchema>
  > &
    (PreloadInputSchema extends z.ZodType
      ? {
          preloadInput: PreloadInputSchema;
          preloadTransform: NativeCapabilityPreloadTransform;
        }
      : object);
}

export function defineNativeEvent<PayloadSchema extends z.ZodType>({
  bridge,
  channel,
  id,
  mock,
  payload,
  permission,
  target,
}: {
  bridge?: NativeCapabilityBridgeBinding;
  channel: string;
  id: string;
  mock: z.output<PayloadSchema>;
  payload: PayloadSchema;
  permission?: string;
  target: NativeEventTarget;
}): NativeEventLeaf<z.output<PayloadSchema>> {
  const typedPayload = payload as z.ZodType<z.output<PayloadSchema>>;

  parseLeafFixture({
    capabilityId: id,
    fixture: "mock",
    schema: payload,
    value: mock,
  });

  return {
    ...(bridge ? { bridge } : {}),
    channel,
    id,
    kind: "event",
    mock,
    payload: typedPayload,
    ...(permission ? { permission } : {}),
    target,
  };
}

export function defineNativeState<Snapshot, GetInput = void>({
  bridge,
  get,
  id,
  subscribe,
}: {
  bridge: NativeCapabilityBridgeBinding;
  get: NativeCapabilityLeaf<GetInput, Snapshot>;
  id: string;
  subscribe: NativeEventLeaf<Snapshot>;
}): NativeStateLeaf<Snapshot, GetInput> {
  if (get.id !== id) {
    throw new Error(`State leaf ${id} must use a get capability with the same id.`);
  }

  if (
    get.bridge.namespace !== bridge.namespace ||
    get.bridge.method !== bridge.method
  ) {
    throw new Error(`State leaf ${id} bridge must match its get capability.`);
  }

  if (subscribe.permission !== get.permission) {
    throw new Error(
      `State leaf ${id} subscribe event must use the get capability permission.`
    );
  }

  return {
    bridge,
    get,
    id,
    kind: "state",
    mock: get.mock,
    permission: get.permission,
    snapshot: get.output,
    subscribe,
    webFallback: get.webFallback,
  };
}

export function validateNativeCapabilityFixtures(
  capabilities: readonly NativeCapabilityLeaf<unknown, unknown>[]
) {
  for (const capability of capabilities) {
    parseLeafFixture({
      capabilityId: capability.id,
      fixture: "webFallback",
      schema: capability.output,
      value: capability.webFallback,
    });
    parseLeafFixture({
      capabilityId: capability.id,
      fixture: "mock",
      schema: capability.output,
      value: capability.mock,
    });
  }
}

export interface NativeInfo {
  appVersion: string;
  desktopLaunch?:
    | {
        kind: "new_profile" | "existing_profile" | "version_changed" | "returning";
        eventId: string;
      }
    | undefined;
  os: CommaOperatingSystem;
  platform: CommaPlatform;
}

export interface NotchStatus {
  available: boolean;
  reason?: string | undefined;
  running?: boolean | undefined;
  hasActivity?: boolean | undefined;
}

export const notchTaskItemSchema = z.object({
  conversationId: z.string().min(1).max(256),
  groupId: z.string().min(1).max(256),
  id: z.string().min(1).max(256),
  /** Raw normalized live step or agent progress inside `subtitle`, when the row carries progress. */
  progressText: z.string().max(2_048).optional(),
  /** Quick Chat uses `sent` after Home accepts its message; settled rows show no progress. */
  /** When the Task's latest run started (Unix milliseconds); a row dismissed in the Notch comes back at its next run. */
  runStartedAt: z.number().int().min(1).optional(),
  status: z.enum(["in_progress", "failed", "sent"]),
  subtitle: z.string().max(2_048),
  title: z.string().max(2_048),
  updatedAt: z.number().finite(),
  workspaceId: z.string().min(1).max(256),
});

export type NotchTaskItem = z.infer<typeof notchTaskItemSchema>;

export const airDropFileKindSchema = z.enum([
  "image",
  "video",
  "document",
  "archive",
  "folder",
  "file",
]);
export type AirDropFileKind = z.infer<typeof airDropFileKindSchema>;
export const airDropTransferPhaseSchema = z.enum([
  "offer",
  "receiving",
  "completed",
  "failed",
]);
export type AirDropTransferPhase = z.infer<typeof airDropTransferPhaseSchema>;

// Main projects at most one AirDrop transfer into the Notch, ahead of tasks,
// while no Comma window showing its toast has focus. Main localizes the copy.
export const notchAirDropTransferSchema = z.object({
  /** Present only while the offer waits for a decision. */
  acceptLabel: z.string().max(64).optional(),
  declineLabel: z.string().max(64).optional(),
  phase: airDropTransferPhaseSchema,
  /**
   * Base64 bytes of Main's QuickLook thumbnail of the first received file.
   * Present only once the transfer completed.
   */
  preview: z.string().max(700_000).optional(),
  /** Received fraction while the upload runs, when the helper knows the size. */
  progress: z.number().min(0).max(1).optional(),
  requestId: z.string().min(1).max(64),
  /** The same status copy as the transfer's toast. */
  subtitle: z.string().max(512).optional(),
  title: z.string().max(256),
});

export type NotchAirDropTransfer = z.infer<typeof notchAirDropTransferSchema>;

export const notchScenePayloadSchema = z.object({
  title: z.string().optional(),
  subtitle: z.string().optional(),
  detail: z.string().optional(),
  /** Each row's dismiss button; Main keeps a dismissed row out until its Task runs anew (`runStartedAt`). */
  dismissTaskLabel: z.string().max(128).optional(),
  hasActivity: z.boolean().optional(),
  listSubtitle: z.string().max(2_048).optional(),
  listTitle: z.string().max(256).optional(),
  notify: z.boolean().optional(),
  openChatLabel: z.string().max(128).optional(),
  tasks: z.array(notchTaskItemSchema).max(100).optional(),
});

export type NotchScenePayload = z.infer<typeof notchScenePayloadSchema>;

/**
 * How far, in points, the compact Notch reaches past each side of the physical
 * notch (NotchKit's `compactSideWidth`). The default is the width the Notch
 * shipped with; the reader sets it in Settings > General.
 */
export const notchSideWidthRange = { min: 32, default: 156, max: 240 } as const;

const notchSideWidthSchema = z
  .number()
  .int()
  .min(notchSideWidthRange.min)
  .max(notchSideWidthRange.max);

/** The longest name nearby devices see for Comma in AirDrop, like a profile name. */
export const airDropNameMaxLength = 64;
export const airDropNameSchema = z
  .string()
  .trim()
  .min(1)
  .max(airDropNameMaxLength)
  .regex(/^\P{Cc}+$/u);
const airDropNameSuffix = "’s Comma";

/**
 * The AirDrop name Comma has until the user picks one, such as “Ada’s Comma”.
 * It is English in every locale, the way nearby devices show a device name.
 */
export function defaultAirDropName({
  email,
  name,
}: {
  email: string;
  name?: string | null | undefined;
}) {
  const owner =
    (name ?? "").replace(/\p{Cc}+/gu, " ").trim() || email.split("@")[0]!.trim();
  const room = airDropNameMaxLength - airDropNameSuffix.length;
  let head = "";
  for (const character of owner) {
    if (head.length + character.length > room) break;
    head += character;
  }
  return head ? `${head.trimEnd()}${airDropNameSuffix}` : "Comma";
}

// What Main writes to NotchHost: the renderer scene plus Main-owned AirDrop
// and layout, which no renderer `notch.update` can carry.
export const notchHostScenePayloadSchema = notchScenePayloadSchema.extend({
  /** Present only when Main changes the AirDrop projection; no transfer clears it. */
  airDrop: z.object({ transfer: notchAirDropTransferSchema.optional() }).optional(),
  /** Main's `configure` command: the reader's Notch width preference. */
  compactSideWidth: notchSideWidthSchema.optional(),
});

export type NotchHostScenePayload = z.infer<typeof notchHostScenePayloadSchema>;

/** A width the reader is trying in Settings, shown once where the Notch sits. */
export const notchPreviewInputSchema = z
  .object({
    sideWidth: notchSideWidthSchema,
    /** The sample Task title the Settings preview shows. */
    title: z.string().max(256),
  })
  .strict();

export type NotchPreviewInput = z.infer<typeof notchPreviewInputSchema>;

export const nativePartnerProtocolRegistry = [
  defineNativePartnerProtocol({
    direction: "main-to-native",
    id: "notch.scene-payload",
    schema: notchHostScenePayloadSchema,
    swiftType: "CommaNotchScenePayload",
  }),
  defineNativePartnerProtocol({
    direction: "main-to-native",
    id: "status-menu.host-frame",
    schema: statusMenuHostFrameSchema,
    swiftType: "CommaStatusMenuHostFrame",
  }),
  defineNativePartnerProtocol({
    direction: "native-to-main",
    id: "status-menu.client-frame",
    schema: statusMenuClientFrameSchema,
    swiftType: "CommaStatusMenuClientFrame",
  }),
] as const;

export const notchHostPayloadSchema = z
  .object({
    running: z.boolean().optional(),
    hasActivity: z.boolean().optional(),
    method: z.string().optional(),
    action: z.string().optional(),
    value: z.string().optional(),
  })
  .optional();

export const notchHostEventSchema = z.object({
  type: z.string(),
  id: z.string().optional(),
  payload: notchHostPayloadSchema,
  error: z.string().optional(),
});

export type NotchHostEvent = z.infer<typeof notchHostEventSchema>;

export interface SurfaceBounds {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface WindowSurface {
  id: string;
  surfaceId: string;
  owner: SurfaceOwner;
  role: string;
  lifecycle: SurfaceLifecycle;
  route: string;
  bounds: SurfaceBounds;
  displayId?: string | undefined;
  focused: boolean;
  visible: boolean;
  state: "normal" | "minimized" | "maximized" | "fullscreen";
}

export interface PanelSurface {
  id: string;
  surfaceId: string;
  owner: SurfaceOwner;
  ownerWindowId: string;
  role: string;
  lifecycle: SurfaceLifecycle;
  anchor?: string | undefined;
  bounds: SurfaceBounds;
  visible: boolean;
  zOrder?: number | undefined;
}

export interface ViewSurface {
  id: string;
  surfaceId: string;
  owner: SurfaceOwner;
  windowId: string;
  role: string;
  bounds: SurfaceBounds;
  partition?: string | undefined;
  lifecycle: "creating" | "ready" | "destroying" | "destroyed";
}

/**
 * The page view paints above the renderer's whole DOM, so a rounded panel
 * around it cannot clip it: the renderer sends the radii of the corners the
 * page shares with that panel, in whole CSS pixels.
 */
export interface BrowserSidebarCornerRadii {
  topLeft: number;
  topRight: number;
  bottomRight: number;
  bottomLeft: number;
}

export interface BrowserSidebarOpenInput {
  sessionId: string;
  /** Stable renderer-owned tab identity. `sessionId` remains the native view key. */
  tabId?: string | undefined;
  url: string;
  bounds: SurfaceBounds;
  /** The shape of `bounds`; absent: square corners. */
  cornerRadii?: BrowserSidebarCornerRadii | undefined;
  closeBeforeOpenSessionIds?: string[] | undefined;
  navigationRevision?: number | undefined;
  /**
   * Whether the view shows once it opens; absent: it shows. A page behind a
   * full-window overlay opens hidden, so it loads without painting over it.
   */
  visible?: boolean | undefined;
}

export interface BrowserSidebarUpdateInput {
  sessionId: string;
  url?: string | undefined;
  bounds?: SurfaceBounds | undefined;
  /** The shape of `bounds`, sent only with them; absent: square corners. */
  cornerRadii?: BrowserSidebarCornerRadii | undefined;
  visible?: boolean | undefined;
}

export interface BrowserSidebarCaptureInput {
  sessionId: string;
}

export interface BrowserSidebarOpenTabRequest {
  tabId: string;
  url: string;
}

export interface BrowserSidebarCloseTabRequest {
  tabId: string;
}

/**
 * A `WebContentsView` composites above the renderer's entire DOM, so a
 * full-window DOM overlay can only be shown by hiding the view — which would
 * leave a blank hole where it was. Capturing the live frame first lets the
 * renderer paint a stand-in that is pixel-identical to what the view was
 * showing, so the swap is invisible.
 *
 * Deliberately its own `binary`-class leaf rather than a flag on
 * `browserSidebar.update`: a full-viewport PNG is far too large for the
 * control channel.
 */
export type BrowserSidebarCaptureResult =
  | { pngImage: Uint8Array; status: "ready" }
  | { status: "unavailable" };

export interface BrowserSidebarNavigateInput {
  action: "back" | "forward" | "reload" | "stop";
  sessionId: string;
}

export interface BrowserSidebarCloseInput {
  sessionId: string;
}

export interface BrowserSidebarInspectInput {
  action: "cancel" | "start";
  sessionId: string;
}

export const browserInspectionComposerConsolePrefix =
  "COMMA_BROWSER_INSPECTION_COMPOSER:";

export const browserAgentControlConsolePrefix = "__COMMA_BROWSER_AGENT_CONTROL__:";

export interface BrowserSidebarInspectedElement {
  attributes: Record<string, string>;
  outerHTML?: string | undefined;
  rect: { height: number; width: number; x: number; y: number };
  selector: string;
  tagName: string;
  text?: string | undefined;
}

export type BrowserSidebarInspectResult =
  | { status: "cancelled" }
  | { reason: string; status: "unavailable" }
  | {
      element: BrowserSidebarInspectedElement;
      inspectionId: string;
      page: { title?: string | undefined; url: string };
      /** The element as the page showed it (PNG), when it was on screen. */
      screenshot?: Uint8Array | undefined;
      status: "selected";
      userMessage: string;
    };

export const maxBrowserSidebarSessionsPerOwner = 32;

/** Larger icons are skipped: the tab shows its generic globe instead. */
export const maxBrowserSidebarFaviconBytes = 64 * 1024;
export const maxBrowserSidebarFaviconDataUrlLength =
  Math.ceil(maxBrowserSidebarFaviconBytes / 3) * 4 + 128;

/**
 * A passkey request of the tab's page that a phone can answer. `scan` shows
 * the QR code; `failed` stays until the user closes it.
 */
export interface BrowserSidebarPasskeyPrompt {
  /** The relying party, which Main checked against the page's origin. */
  site: string;
  kind: "create" | "get";
  phase: "scan" | "connecting" | "phone" | "failed";
  qr?: string | undefined;
  bluetooth?: "on" | "off" | "denied" | "unsupported" | "pending" | undefined;
  /** A USB security key can answer the same request. */
  securityKey: boolean;
}

export type BrowserSidebarAgentControl = "agent" | "human";

export interface BrowserSidebarSetAgentControlInput {
  action: "take" | "return";
  sessionId: string;
}

export interface BrowserSidebarState {
  available: boolean;
  active: boolean;
  sessionId?: string | undefined;
  canGoBack?: boolean | undefined;
  canGoForward?: boolean | undefined;
  loading?: boolean | undefined;
  title?: string | undefined;
  /** The current document's icon as a `data:image/*` URL. */
  favicon?: string | undefined;
  visible?: boolean | undefined;
  url?: string | undefined;
  surface?: ViewSurface | undefined;
  reason?: string | undefined;
  reasonCode?: "capacity" | undefined;
  passkey?: BrowserSidebarPasskeyPrompt | undefined;
  /** Whether an agent currently holds this tab (`"agent"`) or the user took control (`"human"`). */
  agentControl?: BrowserSidebarAgentControl | undefined;
  /** Monotonic counter incremented when the user explicitly returns control to the agent. */
  agentControlReturnRevision?: number | undefined;
  /** True while Main's native floating agent-control overlay is mounted and visible for this tab. */
  agentControlOverlayActive?: boolean | undefined;
  /** True when the native floating agent-control overlay exhausted recovery retries and fell back to inline controls. */
  agentControlOverlayUnavailable?: boolean | undefined;
}

export type SurfaceLifecycle = "creating" | "ready" | "destroying" | "destroyed";

export interface SurfaceOwner {
  id: string;
  kind: "app" | "window" | "surface";
}

export interface SurfaceList {
  platform: NativeInfo;
  windows: WindowSurface[];
  panels: PanelSurface[];
  views: ViewSurface[];
  notch: NotchStatus;
}

export interface WindowCreateInput {
  route: string;
  /**
   * Where the window opens, in screen DIP: the place of what it takes over (a Mini App's right panel), so the content
   * stays where the viewer saw it. The window's default size and place otherwise.
   */
  bounds?: { x: number; y: number; width: number; height: number } | undefined;
}

export interface WindowTargetInput {
  windowId: string;
}

export interface WindowResizeSettled {
  height: number;
  width: number;
}

export type NativePeerTarget =
  | { role: Exclude<NativeRendererWindowRole, "unknown"> }
  | { windowId: string };

export interface NativePeerConnectInput {
  target: NativePeerTarget;
}

export interface NativePeerConnectResult {
  channelId: string;
}

export type NativePeerPortMessage =
  | {
      channelId: string;
      kind: "connected";
      peer: NativeRendererIdentity;
      side: "initiator" | "target";
    }
  | {
      channelId: string;
      kind: "closed";
      reason: "local-close" | "window-closed";
    };

export type NativePeerCloseReason = Extract<
  NativePeerPortMessage,
  { kind: "closed" }
>["reason"];

export type NativePeerConnectionSide = Extract<
  NativePeerPortMessage,
  { kind: "connected" }
>["side"];

export const nativePeerPortChannel = "comma:peers:port";

/** Where Main delivers a window's end of a core channel (`core.open`), and says it closed. */
export const nativeCorePortChannel = "comma:core:port";

export const nativeCorePortMessageSchema = z.discriminatedUnion("kind", [
  z.object({ channelId: z.string().min(1), kind: z.literal("connected") }),
  z.object({ channelId: z.string().min(1), kind: z.literal("closed") }),
]);

export type NativeRendererWindowRole =
  | "point-to-ask"
  | "site-permission-menu"
  | "meeting-recorder-window"
  | "main-window"
  | "onboarding-window"
  | "proactive-preview-window"
  | "unknown";

export interface NativeRendererIdentity {
  readonly role: NativeRendererWindowRole;
  readonly windowId: string;
}

export const nativeInfoSchema = z.object({
  appVersion: z.string(),
  desktopLaunch: z
    .object({
      kind: z.enum(["new_profile", "existing_profile", "version_changed", "returning"]),
      eventId: z.string().uuid(),
    })
    .optional(),
  os: z.enum(["macos", "windows", "linux", "unknown"]),
  platform: z.enum(["web", "electron"]),
});

export const appLaunchAtLoginStatusSchema = z.enum([
  "not-registered",
  "enabled",
  "requires-approval",
  "not-found",
]);
export type AppLaunchAtLoginStatus = z.output<typeof appLaunchAtLoginStatusSchema>;

// Whether the operating system lets Comma post notifications at all. Main reads
// this back from the platform (macOS notification authorization, notification
// support elsewhere); it is never persisted and the renderer never writes it.
// `undetermined`: macOS has not asked the user about Comma yet. It asks on the
// first banner, or when asked to through the request capability below.
// `unknown`: macOS could not be asked (no authorization reader, or the read
// failed); Electron decides when a banner is posted, so it reads like
// `available` where a banner is about to be sent, but nothing may claim the
// user allowed it.
export const systemNotificationsStatusSchema = z.enum([
  "available",
  "undetermined",
  "denied",
  "unsupported",
  "unknown",
]);
export type SystemNotificationsStatus = z.output<
  typeof systemNotificationsStatusSchema
>;

// macOS: whether Comma's sleep guard daemon may run. The user allows it once in
// System Settings › General › Login Items. Main reads this back from the
// system; it is never persisted and the renderer never writes it.
// `not-registered`: Comma has not asked yet. Turning the setting on registers
// the daemon, and macOS then waits for the user's approval.
// `requires-approval`: the user has not allowed the daemon yet, or turned it
// off in Login Items.
// `unavailable`: this build has no sleep guard.
export const keepAwakeWhenLidClosedStatusSchema = z.enum([
  "available",
  "not-registered",
  "requires-approval",
  "unavailable",
]);
export type KeepAwakeWhenLidClosedStatus = z.output<
  typeof keepAwakeWhenLidClosedStatusSchema
>;

// macOS: whether Comma may use a privacy-protected resource (location, the
// microphone). Main reads this back from the system on every state read; it is
// never persisted and the renderer never writes it. `notDetermined`: macOS has
// not asked about Comma yet, so a request shows its prompt. `denied`: off for
// Comma (or the whole Mac); only System Settings can turn it on. `unknown`:
// nothing to read on this system or build.
export const systemPermissionStatusSchema = z.enum([
  "authorized",
  "notDetermined",
  "denied",
  "unknown",
]);
export type SystemPermissionStatus = z.output<typeof systemPermissionStatusSchema>;

export const commaClientLocalePreferenceSchema = z.enum(["system", "en", "zh-CN"]);
export const commaClientThemePreferenceSchema = z.enum([
  "default",
  "light",
  "dark",
  "signal-light",
  "signal-dark",
  "custom",
]);
export const commaClientFontSizePreferenceSchema = z.enum([
  "smaller",
  "small",
  "default",
  "large",
  "larger",
]);
// An installed font family by name. Null keeps Comma's own typeface.
export const commaClientFontFamilyPreferenceSchema = z
  .string()
  .min(1)
  .max(256)
  .nullable();
// The macOS window ground: whether it shows the frosted material, and how
// much of the material shows through the window color (0 opaque, 100 clear).
export const commaClientWindowTranslucencyPreferenceSchema = z.boolean();
export const commaClientWindowTransparencyPreferenceSchema = z
  .number()
  .int()
  .min(0)
  .max(100);
export const commaClientCustomSchemePreferenceSchema = z.enum([
  "system",
  "light",
  "dark",
]);
export const commaClientAppearancePreferencesSchema = z
  .object({
    customChroma: z.number().finite().min(0).max(0.16),
    customHue: z.number().finite().min(0).max(360),
    customLightness: z.number().finite().min(0.36).max(0.64),
    customScheme: commaClientCustomSchemePreferenceSchema,
    // Settings saved before the font choice shipped have no family.
    fontFamily: commaClientFontFamilyPreferenceSchema.default(null),
    fontSize: commaClientFontSizePreferenceSchema,
    pointerCursors: z.boolean(),
    reducedMotion: z.boolean(),
    theme: commaClientThemePreferenceSchema,
    // Settings saved before the window ground choice shipped are translucent.
    windowTranslucency: commaClientWindowTranslucencyPreferenceSchema.default(true),
    windowTransparency: commaClientWindowTransparencyPreferenceSchema.default(50),
  })
  .strict();
export type CommaClientAppearancePreferences = z.output<
  typeof commaClientAppearancePreferencesSchema
>;

export const defaultCommaClientAppearancePreferences =
  commaClientAppearancePreferencesSchema.parse({
    customChroma: 0.025416203507169444,
    customHue: 263,
    customLightness: 0.5,
    customScheme: "system",
    fontFamily: null,
    fontSize: "default",
    pointerCursors: false,
    reducedMotion: false,
    theme: "default",
    windowTranslucency: true,
    windowTransparency: 50,
  });

export const commaClientAppShortcutIds = [
  "go-settings",
  "go-comma-assistant",
  "go-search",
  "go-inbox",
  "go-drive",
  "go-tasks",
  "go-plugins",
  "new-task",
  "history-back",
  "history-forward",
  "toggle-page-sidebar",
  "toggle-right-sidebar",
  "toggle-comma-chat",
] as const;
export const commaClientAppShortcutIdSchema = z.enum(commaClientAppShortcutIds);
export type CommaClientAppShortcutId = z.output<typeof commaClientAppShortcutIdSchema>;

const commaClientAppKeyCodeSchema = z.enum([
  "KeyA",
  "KeyB",
  "KeyC",
  "KeyD",
  "KeyE",
  "KeyF",
  "KeyG",
  "KeyH",
  "KeyI",
  "KeyJ",
  "KeyK",
  "KeyL",
  "KeyM",
  "KeyN",
  "KeyO",
  "KeyP",
  "KeyQ",
  "KeyR",
  "KeyS",
  "KeyT",
  "KeyU",
  "KeyV",
  "KeyW",
  "KeyX",
  "KeyY",
  "KeyZ",
  "Digit0",
  "Digit1",
  "Digit2",
  "Digit3",
  "Digit4",
  "Digit5",
  "Digit6",
  "Digit7",
  "Digit8",
  "Digit9",
  "Comma",
  "BracketLeft",
  "BracketRight",
]);
const commaClientAppKeyModifiersSchema = z
  .object({
    alt: z.boolean(),
    control: z.boolean(),
    meta: z.boolean(),
    shift: z.boolean(),
  })
  .strict();
export const commaClientAppKeybindingSchema = z.discriminatedUnion("kind", [
  z
    .object({
      kind: z.literal("chord"),
      stroke: z
        .object({
          code: commaClientAppKeyCodeSchema,
          modifiers: commaClientAppKeyModifiersSchema,
        })
        .strict(),
    })
    .strict()
    .refine(
      ({ stroke }) =>
        stroke.modifiers.alt || stroke.modifiers.control || stroke.modifiers.meta,
      "A chord requires Alt, Control, or Meta."
    )
    .refine(
      ({ stroke }) =>
        1 +
          Number(stroke.modifiers.alt) +
          Number(stroke.modifiers.control) +
          Number(stroke.modifiers.meta) +
          Number(stroke.modifiers.shift) <=
        3,
      "A shortcut may contain at most three keycaps."
    ),
  z
    .object({
      codes: z.array(commaClientAppKeyCodeSchema).min(2).max(3),
      kind: z.literal("sequence"),
    })
    .strict(),
]);
export type CommaClientAppKeybinding = z.output<typeof commaClientAppKeybindingSchema>;

export const commaClientAppShortcutOverridesSchema = z
  .object({
    "go-settings": commaClientAppKeybindingSchema.nullable().optional(),
    "go-comma-assistant": commaClientAppKeybindingSchema.nullable().optional(),
    "go-search": commaClientAppKeybindingSchema.nullable().optional(),
    "go-inbox": commaClientAppKeybindingSchema.nullable().optional(),
    "go-drive": commaClientAppKeybindingSchema.nullable().optional(),
    "go-tasks": commaClientAppKeybindingSchema.nullable().optional(),
    "go-plugins": commaClientAppKeybindingSchema.nullable().optional(),
    "new-task": commaClientAppKeybindingSchema.nullable().optional(),
    "history-back": commaClientAppKeybindingSchema.nullable().optional(),
    "history-forward": commaClientAppKeybindingSchema.nullable().optional(),
    "toggle-page-sidebar": commaClientAppKeybindingSchema.nullable().optional(),
    "toggle-right-sidebar": commaClientAppKeybindingSchema.nullable().optional(),
    "toggle-comma-chat": commaClientAppKeybindingSchema.nullable().optional(),
  })
  .strict();
export type CommaClientAppShortcutOverrides = z.output<
  typeof commaClientAppShortcutOverridesSchema
>;

/** A global shortcut: a physical key and at least one modifier. */
export const globalShortcutSchema = z.object({
  // Keys identify KeyboardEvent.code positions (KeyA/Digit1/Space/Comma),
  // not layout-dependent KeyboardEvent.key characters.
  key: z.enum([
    "space",
    "comma",
    "a",
    "b",
    "c",
    "d",
    "e",
    "f",
    "g",
    "h",
    "i",
    "j",
    "k",
    "l",
    "m",
    "n",
    "o",
    "p",
    "q",
    "r",
    "s",
    "t",
    "u",
    "v",
    "w",
    "x",
    "y",
    "z",
    "0",
    "1",
    "2",
    "3",
    "4",
    "5",
    "6",
    "7",
    "8",
    "9",
  ]),
  modifiers: z
    .object({
      alt: z.boolean(),
      control: z.boolean(),
      meta: z.boolean(),
      shift: z.boolean(),
    })
    .refine(
      ({ alt, control, meta, shift }) => alt || control || meta || shift,
      "A global shortcut requires at least one modifier."
    ),
});

export type GlobalShortcut = z.infer<typeof globalShortcutSchema>;
export const globalShortcutBindingSchema = globalShortcutSchema.nullable();
export type GlobalShortcutBinding = z.infer<typeof globalShortcutBindingSchema>;

export const defaultOpenCommaShortcut: GlobalShortcut = {
  key: "comma",
  modifiers: { alt: true, control: false, meta: false, shift: false },
};

export const defaultPointToAskShortcut: GlobalShortcut = {
  key: "space",
  modifiers: { alt: true, control: false, meta: true, shift: false },
};

export const defaultQuickControlComputerShortcut: GlobalShortcut = {
  key: "space",
  modifiers: { alt: true, control: false, meta: false, shift: false },
};

/** A modifier Quick Chat opens with when it is tapped twice. */
export const quickChatTapModifierSchema = z.enum(["alt", "control", "meta", "shift"]);
export type QuickChatTapModifier = z.infer<typeof quickChatTapModifierSchema>;

/**
 * What opens Quick Chat: a double tap of one modifier, or a global shortcut.
 * Null is the platform's own, a double tap of ⌘ on macOS and of Ctrl on Windows.
 */
export const quickChatShortcutSchema = z.union([
  z.object({ tap: quickChatTapModifierSchema }).strict(),
  globalShortcutSchema,
]);
export type QuickChatShortcut = z.infer<typeof quickChatShortcutSchema>;

export const defaultQuickChatShortcut = (
  platform: "macos" | "windows"
): QuickChatShortcut => ({
  tap: platform === "windows" ? "control" : "meta",
});

/** The stored Quick Chat shortcut, null read as the platform's own. */
export const resolveQuickChatShortcut = (
  stored: QuickChatShortcut | null | undefined,
  platform: "macos" | "windows"
): QuickChatShortcut => stored ?? defaultQuickChatShortcut(platform);

/**
 * The keys of a Quick Chat shortcut as this platform names them: ⌃⌥⇧⌘ and
 * Space on macOS, Ctrl Alt Shift Win elsewhere.
 */
export const quickChatShortcutKeys = (
  shortcut: QuickChatShortcut,
  platform: "macos" | "windows"
): string[] => {
  const names =
    platform === "macos"
      ? { alt: "⌥", control: "⌃", meta: "⌘", shift: "⇧" }
      : { alt: "Alt", control: "Ctrl", meta: "Win", shift: "Shift" };
  if ("tap" in shortcut) return [names[shortcut.tap]];
  return [
    ...(["control", "alt", "shift", "meta"] as const)
      .filter((modifier) => shortcut.modifiers[modifier])
      .map((modifier) => names[modifier]),
    shortcut.key === "space"
      ? "Space"
      : shortcut.key === "comma"
        ? ","
        : shortcut.key.toUpperCase(),
  ];
};

/** The shortcut's keys in one piece, as text names it: ⌥Space, Alt+Space. */
export const quickChatShortcutText = (
  shortcut: QuickChatShortcut,
  platform: "macos" | "windows"
) => quickChatShortcutKeys(shortcut, platform).join(platform === "macos" ? "" : "+");

/**
 * Client settings that builds with Side Chat require, at their defaults. Saved
 * settings keep carrying them so such a build, after a rollback, still parses
 * the file instead of resetting every setting; reads drop them before parsing.
 */
export const retiredCommaClientSettings = {
  sideChatAppearance: "auto",
  sideChatShortcut: {
    key: "z",
    modifiers: { alt: false, control: true, meta: false, shift: false },
  },
} as const;

/**
 * Stored client settings without the keys of `retiredCommaClientSettings` and retired app shortcuts
 * (`go-stations`, `toggle-left-sidebar`), which the strict schema refuses.
 */
export function withoutRetiredCommaClientSettings(stored: unknown): unknown {
  if (stored === null || typeof stored !== "object" || Array.isArray(stored))
    return stored;
  const settings: Record<string, unknown> = { ...stored };
  for (const key of Object.keys(retiredCommaClientSettings)) delete settings[key];
  const overrides = settings.appShortcutOverrides;
  if (
    overrides !== null &&
    typeof overrides === "object" &&
    !Array.isArray(overrides)
  ) {
    const {
      "go-stations": _stations,
      "toggle-left-sidebar": _toggleLeftSidebar,
      ...kept
    } = overrides as Record<string, unknown>;
    settings.appShortcutOverrides = kept;
  }
  return settings;
}

/**
 * Stored app preferences without the keys earlier builds wrote, which the strict
 * schema refuses: Side Chat's (Main writes it back for those builds) and the
 * Stations switch (those builds default it when it is missing).
 */
export function withoutRetiredAppPreferences(
  stored: Record<string, unknown>
): Record<string, unknown> {
  const {
    showComputerUseInNotch: _showComputerUseInNotch,
    sideChatEnabled: _sideChatEnabled,
    stationsEnabled: _stationsEnabled,
    ...preferences
  } = stored;
  if (!("clientSettings" in preferences)) return preferences;
  return {
    ...preferences,
    clientSettings: withoutRetiredCommaClientSettings(preferences.clientSettings),
  };
}

export const commaDefaultHomeViewSchema = z.enum([
  "home",
  "inbox",
  "people",
  "tasks",
  "drive",
  "apps",
  "plugins",
]);

// Cross-space proactivity on this device (Settings › Proactivity). Everything starts off or local: the sensor is off,
// the local file match runs only while it is on, and nothing goes to the cloud ranker. PR 1 reads native chat and
// mail apps only; browsers stay off until real-device data can tell a web message box from an editor. Local CLI runtimes are not
// a device setting: they are scoped to (user, workspace, device, runtime) on the server (REQ-GOV-05, PR 2).
export const PROACTIVITY_MAX_AUTHORIZED_DOC_ROOTS = 16;
const docRoots = z
  .array(z.string().max(1024))
  .max(PROACTIVITY_MAX_AUTHORIZED_DOC_ROOTS);
/** The most exclusions a patch may save; the sensor refuses (and reads nothing) past them. */
export const PROACTIVITY_MAX_BLOCKED_APPS = 256;
export const PROACTIVITY_MAX_BLOCKED_WINDOW_PATTERNS = 128;
export const proactivitySettingsSchema = z
  .object({
    sensorEnabled: z.boolean().default(false),
    fileLocalMatchEnabled: z.boolean().default(true),
    fileCloudRankEnabled: z.boolean().default(true),
    authorizedDocRoots: docRoots.default([]),
    blockedAppBundleIds: z.array(z.string()).default([]),
    /**
     * Window titles, matched by containment, of the apps lane F reads. A saved list over the limits is kept as it
     * is: the sensor then reads nothing until it fits, rather than apply part of it.
     */
    blockedWindowPatterns: z.array(z.string()).default([]),
  })
  .strict();
export type ProactivitySettings = z.output<typeof proactivitySettingsSchema>;
export const defaultProactivitySettings: ProactivitySettings =
  proactivitySettingsSchema.parse({});
// A patch names only the fields it changes; no default fills the rest, so merging a patch never resets a field it
// does not name (`mergeProactivitySettings`).
export const proactivitySettingsPatchSchema = z
  .object({
    sensorEnabled: z.boolean().optional(),
    fileLocalMatchEnabled: z.boolean().optional(),
    fileCloudRankEnabled: z.boolean().optional(),
    authorizedDocRoots: docRoots.optional(),
    blockedAppBundleIds: z
      .array(z.string().max(255))
      .max(PROACTIVITY_MAX_BLOCKED_APPS)
      .optional(),
    blockedWindowPatterns: z
      .array(z.string().max(255))
      .max(PROACTIVITY_MAX_BLOCKED_WINDOW_PATTERNS)
      .optional(),
  })
  .strict();
export type ProactivitySettingsPatch = z.output<typeof proactivitySettingsPatchSchema>;
/** `current` with the fields `patch` names replaced. */
export function mergeProactivitySettings(
  current: ProactivitySettings | undefined,
  patch: ProactivitySettingsPatch | undefined
): ProactivitySettings {
  const base = current ?? defaultProactivitySettings;
  if (!patch) return base;
  return proactivitySettingsSchema.parse({ ...base, ...patch });
}

/** What drives Quick Control Computer: Comma's Live Control (macOS), or Skydive to ChatGPT (macOS and Windows). */
export const quickControlComputerEngineSchema = z.enum(["live_control", "skydive"]);
export type QuickControlComputerEngine = z.output<
  typeof quickControlComputerEngineSchema
>;

export const commaClientSettingsSchema = z
  .object({
    appShortcutOverrides: commaClientAppShortcutOverridesSchema,
    appearance: commaClientAppearancePreferencesSchema,
    localePreference: commaClientLocalePreferenceSchema,
    defaultHomeView: commaDefaultHomeViewSchema.default("home"),
    sessionHistoryEnabled: z.boolean().default(false),
    // Shows the screen an Agent drives through computer use, live.
    computerUseScreenEnabled: z.boolean().default(false),
    // Debug: shows the Condensed Workspace settings category.
    condensedWorkspaceSettingsVisible: z.boolean().default(false),
    // Debug: shows Settings › Voice › Calls (call voice, custom voice, Router calls).
    voiceLabsEnabled: z.boolean().default(false),
    // Debug: shows People in primary navigation and collaborative Task controls.
    peopleEnabled: z.boolean().default(false),
    // Debug: shows Open in Whiteboard on generated images and the Task whiteboard panel.
    whiteboardEnabled: z.boolean().default(false),
    // Debug: shows personal cloud meeting bot settings, invite actions, and active bot bar.
    personalMeetingBotEnabled: z.boolean().default(false),
    // Debug: Quick Control Computer's shortcut, menu-bar item and overlay (macOS; Windows with Skydive).
    quickControlComputerEnabled: z.boolean().default(false),
    // Debug: what drives Quick Control Computer: Comma's Live Control, or Skydive straight to the person's ChatGPT.
    quickControlComputerEngine: quickControlComputerEngineSchema.default("skydive"),
    // Debug: Skydive only watches and says what it would do; it never clicks or types.
    quickControlComputerReasoning: z.enum(["low", "medium", "high"]).default("medium"),
    quickControlComputerDryRun: z.boolean().default(false),
    // Debug: Skydive may use password managers and secure fields, and Comma continues every confirmation it asks for.
    // Settings asks the person first. An agent cannot change it (client-control).
    quickControlComputerUnrestricted: z.boolean().default(false),
    // Reaches this person's own computers over the mesh, which their screens' cards and views need: on by default, off
    // or through Salix alone (`salix`, to test that path) in Settings › Debug. Read when the app starts.
    computerMesh: z.enum(["off", "on", "salix"]).default("on"),
    meetingStartRecording: z.enum(["reminder", "auto"]).default("reminder"),
    meetingHideRecorder: z.boolean().default(false),
    meetingSmartSummary: z.boolean().default(true),
    // Plays a sound when a request from another person arrives.
    requestSound: z.boolean().default(true),
    // `/new-task` makes the Task with the choices remembered on this device (`comma.newTaskChoice`) instead of asking
    // on its card each time; the card asks again when a remembered choice is gone.
    slashNewTaskRemember: z.boolean().default(false),
    // Draws Home's Space icons filled, not in outline.
    spaceIconsFilled: z.boolean().default(false),
    openCommaShortcut: globalShortcutBindingSchema.default(defaultOpenCommaShortcut),
    pointToAskShortcut: globalShortcutBindingSchema.default(defaultPointToAskShortcut),
    quickControlComputerShortcut: globalShortcutBindingSchema.default(
      defaultQuickControlComputerShortcut
    ),
    // Null: the platform's own, a double tap of ⌘ (Ctrl on Windows).
    quickChatShortcut: quickChatShortcutSchema.nullable().default(null),
    // Icon-rail item ids in the reader's order. Stored loosely: an id the
    // running build no longer knows is dropped on read and one it newly ships
    // is appended, so a rail change never invalidates the whole settings file.
    sidebarNavOrder: z.array(z.string()).default([]),
    // Signed-in user ids that finished or closed first-launch onboarding on
    // this device. Per device like every client setting, so each account sees
    // the introduction once per installation.
    onboardingCompletedUserIds: z.array(z.string()).default([]),
    // The reader continued past the warning that the Router may use a profile
    // they turn on; later profiles turn on without it.
    routerProfileNoticeSeen: z.boolean().default(false),
    // Debug: enables Router Chat threads (folding, thread notifications, and thread UI).
    routerThreadsEnabled: z.boolean().default(false),
    // Shows Router Chat thread replies inline in the main timeline instead of folded behind thread bars.
    showThreadRepliesInMain: z.boolean().default(false),
    // Sends this device's product analytics and error reports (PostHog). Read
    // before analytics starts, so a switched-off app sends nothing at launch.
    usageAnalyticsEnabled: z.boolean().default(true),
    proactivity: proactivitySettingsSchema.default(defaultProactivitySettings),
  })
  .strict();
export const commaClientSettingsPatchSchema = z
  .object({
    appShortcutOverrides: commaClientAppShortcutOverridesSchema.optional(),
    // Zod applies a default inside partial(), which would reset the saved
    // family and window ground on every patch that changes another
    // appearance field.
    appearance: commaClientAppearancePreferencesSchema
      .extend({
        fontFamily: commaClientFontFamilyPreferenceSchema,
        windowTranslucency: commaClientWindowTranslucencyPreferenceSchema,
        windowTransparency: commaClientWindowTransparencyPreferenceSchema,
      })
      .partial()
      .strict()
      .optional(),
    localePreference: commaClientLocalePreferenceSchema.optional(),
    defaultHomeView: commaDefaultHomeViewSchema.optional(),
    sessionHistoryEnabled: z.boolean().optional(),
    computerUseScreenEnabled: z.boolean().optional(),
    condensedWorkspaceSettingsVisible: z.boolean().optional(),
    voiceLabsEnabled: z.boolean().optional(),
    peopleEnabled: z.boolean().optional(),
    whiteboardEnabled: z.boolean().optional(),
    personalMeetingBotEnabled: z.boolean().optional(),
    quickControlComputerEnabled: z.boolean().optional(),
    quickControlComputerEngine: quickControlComputerEngineSchema.optional(),
    quickControlComputerReasoning: z.enum(["low", "medium", "high"]).optional(),
    quickControlComputerDryRun: z.boolean().optional(),
    quickControlComputerUnrestricted: z.boolean().optional(),
    computerMesh: z.enum(["off", "on", "salix"]).optional(),
    meetingStartRecording: z.enum(["reminder", "auto"]).optional(),
    meetingHideRecorder: z.boolean().optional(),
    meetingSmartSummary: z.boolean().optional(),
    requestSound: z.boolean().optional(),
    slashNewTaskRemember: z.boolean().optional(),
    spaceIconsFilled: z.boolean().optional(),
    openCommaShortcut: globalShortcutBindingSchema.optional(),
    pointToAskShortcut: globalShortcutBindingSchema.optional(),
    quickControlComputerShortcut: globalShortcutBindingSchema.optional(),
    quickChatShortcut: quickChatShortcutSchema.nullable().optional(),
    sidebarNavOrder: z.array(z.string()).optional(),
    onboardingCompletedUserIds: z.array(z.string()).optional(),
    routerProfileNoticeSeen: z.boolean().optional(),
    routerThreadsEnabled: z.boolean().optional(),
    showThreadRepliesInMain: z.boolean().optional(),
    usageAnalyticsEnabled: z.boolean().optional(),
    proactivity: proactivitySettingsPatchSchema.optional(),
  })
  .strict()
  .refine((patch) => Object.keys(patch).length > 0, {
    message: "At least one client setting must be provided.",
  });
export type CommaClientSettings = z.output<typeof commaClientSettingsSchema>;
export type CommaClientSettingsPatch = z.output<typeof commaClientSettingsPatchSchema>;

export const defaultCommaClientSettings = commaClientSettingsSchema.parse({
  appShortcutOverrides: {},
  appearance: defaultCommaClientAppearancePreferences,
  localePreference: "system",
});

// Main publishes a monotonic per-process revision and renderers reject older state deliveries.
const mutableAppPreferencesSchema = z
  .object({
    /** macOS: the name nearby devices see; null means `defaultAirDropName`. */
    airDropName: airDropNameSchema.nullable(),
    clientSettings: commaClientSettingsSchema.optional(),
    /** macOS: whether the sleep guard daemon keeps the Mac awake with the lid closed. */
    keepAwakeWhenLidClosed: z.boolean(),
    launchAtLogin: z.boolean(),
    /** macOS: how far the compact Notch reaches past each side of the notch. */
    notchSideWidth: notchSideWidthSchema,
    notificationSound: z.boolean(),
    notifyRouterMessages: z.boolean(),
    /** macOS: whether nearby devices can see Comma as an AirDrop receiver. */
    showInAirDrop: z.boolean(),
    showInDock: z.boolean(),
    showInMenuBar: z.boolean(),
    /** macOS: whether Comma shows running Tasks and AirDrop around the notch. */
    showInNotch: z.boolean(),
    /** Whether Quick Chat's shortcut (`clientSettings.quickChatShortcut`) or the menu-bar item opens it. */
    quickChatEnabled: z.boolean(),
    systemNotifications: z.boolean(),
  })
  .strict();
export const appPreferencesSchema = mutableAppPreferencesSchema.extend({
  openCommaShortcutStatus: z.enum(["registered", "unset", "unavailable"]).optional(),
  quickControlComputerShortcutStatus: z
    .enum(["registered", "unset", "unavailable"])
    .optional(),
  pointToAskShortcutStatus: z.enum(["registered", "unset", "unavailable"]).optional(),
  /** A global-shortcut Quick Chat shortcut that the OS refused; a double tap needs no registration. */
  quickChatShortcutStatus: z.enum(["registered", "unset", "unavailable"]).optional(),
  /** This machine can run Quick Chat, which Settings offers. Never saved. */
  quickChatSupported: z.boolean().optional(),
  /**
   * `clientSettings.computerMesh` as this process started with it, which the core and station keep until a restart.
   * Absent: it started without client settings, so with the default (`defaultCommaClientSettings`). Never saved.
   */
  computerMeshAtLaunch: z.enum(["off", "on", "salix"]).optional(),
  launchAtLoginStatus: appLaunchAtLoginStatusSchema.optional(),
  // Defaults keep preference files written before notifications, AirDrop,
  // and the Notch settings shipped parseable; patches derive from the default-free
  // mutable schema below.
  airDropName: airDropNameSchema.nullable().default(null),
  keepAwakeWhenLidClosed: z.boolean().default(false),
  keepAwakeWhenLidClosedStatus: keepAwakeWhenLidClosedStatusSchema.optional(),
  notchSideWidth: notchSideWidthSchema.default(notchSideWidthRange.default),
  notificationSound: z.boolean().default(true),
  notifyRouterMessages: z.boolean().default(true),
  quickChatEnabled: z.boolean().default(true),
  revision: z.number().int().nonnegative().default(0),
  showInAirDrop: z.boolean().default(true),
  showInNotch: z.boolean().default(true),
  systemNotifications: z.boolean().default(true),
  systemNotificationsStatus: systemNotificationsStatusSchema.optional(),
  systemLocationStatus: systemPermissionStatusSchema.optional(),
  systemMicrophoneStatus: systemPermissionStatusSchema.optional(),
});
export const appPreferencesPatchSchema = mutableAppPreferencesSchema
  .partial()
  .extend({ clientSettings: commaClientSettingsPatchSchema.optional() })
  .strict()
  .refine((patch) => Object.keys(patch).length > 0, {
    message: "At least one application preference must be provided.",
  });
export type AppPreferences = z.output<typeof appPreferencesSchema>;
export type AppPreferencesPatch = z.output<typeof appPreferencesPatchSchema>;

export const connectorScopeSchema = z.union([
  z.literal(""),
  z.literal("local_file_read"),
]);
export const connectorScopeTargetSchema = z
  .object({ workspaceId: z.string().trim().min(1).max(256) })
  .strict();
export const connectorScopeStateSchema = connectorScopeTargetSchema.extend({
  available: z.boolean(),
  scope: connectorScopeSchema,
  deviceId: z.string().min(1).optional(),
});
export const connectorRuntimeScopeSnapshotSchema = z
  .object({
    revision: z.number().int().nonnegative(),
    scopes: z.array(connectorScopeStateSchema).max(3),
  })
  .strict();
export const connectorSetScopeInputSchema = connectorScopeTargetSchema.extend({
  scope: connectorScopeSchema,
});
export type ConnectorScope = z.output<typeof connectorScopeSchema>;
export type ConnectorRuntimeScopeSnapshot = z.output<
  typeof connectorRuntimeScopeSnapshotSchema
>;
export type ConnectorScopeState = z.output<typeof connectorScopeStateSchema>;
export type ConnectorScopeTarget = z.output<typeof connectorScopeTargetSchema>;
export type ConnectorSetScopeInput = z.output<typeof connectorSetScopeInputSchema>;

export const defaultAppPreferences = appPreferencesSchema.parse({
  airDropName: null,
  keepAwakeWhenLidClosed: false,
  launchAtLogin: false,
  notchSideWidth: notchSideWidthRange.default,
  notificationSound: true,
  notifyRouterMessages: true,
  quickChatEnabled: true,
  revision: 0,
  showInAirDrop: true,
  showInDock: true,
  showInMenuBar: true,
  showInNotch: true,
  systemNotifications: true,
});

export const commaResolvedThemeSchema = z.enum(["light", "dark"]);
export type CommaResolvedTheme = z.output<typeof commaResolvedThemeSchema>;

export const notchStatusSchema = z.object({
  available: z.boolean(),
  reason: z.string().optional(),
  running: z.boolean().optional(),
  hasActivity: z.boolean().optional(),
});

export const surfaceBoundsSchema = z.object({
  x: z.number(),
  y: z.number(),
  width: z.number(),
  height: z.number(),
});

export const surfaceLifecycleSchema = z.enum([
  "creating",
  "ready",
  "destroying",
  "destroyed",
]);

export const surfaceOwnerSchema = z.object({
  id: z.string(),
  kind: z.enum(["app", "window", "surface"]),
}) satisfies z.ZodType<SurfaceOwner>;

export const windowSurfaceSchema = z.object({
  id: z.string(),
  surfaceId: z.string(),
  owner: surfaceOwnerSchema,
  role: z.string(),
  lifecycle: surfaceLifecycleSchema,
  route: z.string(),
  bounds: surfaceBoundsSchema,
  displayId: z.string().optional(),
  focused: z.boolean(),
  visible: z.boolean(),
  state: z.enum(["normal", "minimized", "maximized", "fullscreen"]),
});

export const panelSurfaceSchema = z.object({
  id: z.string(),
  surfaceId: z.string(),
  owner: surfaceOwnerSchema,
  ownerWindowId: z.string(),
  role: z.string(),
  lifecycle: surfaceLifecycleSchema,
  anchor: z.string().optional(),
  bounds: surfaceBoundsSchema,
  visible: z.boolean(),
  zOrder: z.number().optional(),
});

export const viewSurfaceSchema = z.object({
  id: z.string(),
  surfaceId: z.string(),
  owner: surfaceOwnerSchema,
  windowId: z.string(),
  role: z.string(),
  bounds: surfaceBoundsSchema,
  partition: z.string().optional(),
  lifecycle: surfaceLifecycleSchema,
});

const browserSidebarUrlSchema = z
  .string()
  .min(1)
  .max(8_192)
  .url()
  .refine(
    (value) => /^https?:\/\//i.test(value),
    "Browser sidebar URLs must use http or https."
  );

const browserSidebarSessionIdSchema = z.string().min(1).max(512);
export const browserSidebarTabIdSchema = z.string().min(1).max(256);

const browserSidebarCloseBeforeOpenSessionIdsSchema = z
  .array(browserSidebarSessionIdSchema)
  .max(maxBrowserSidebarSessionsPerOwner)
  .refine((sessionIds) => new Set(sessionIds).size === sessionIds.length, {
    message: "Close-before-open browser sidebar session ids must be unique.",
  });

export const browserSidebarBoundsSchema = z
  .object({
    x: z.number().int().min(0).max(16_384),
    y: z.number().int().min(0).max(16_384),
    width: z.number().int().min(1).max(16_384),
    height: z.number().int().min(1).max(16_384),
  })
  .strict() satisfies z.ZodType<SurfaceBounds>;

const browserSidebarCornerRadiusSchema = z.number().int().min(0).max(16_384);

export const browserSidebarCornerRadiiSchema = z
  .object({
    topLeft: browserSidebarCornerRadiusSchema,
    topRight: browserSidebarCornerRadiusSchema,
    bottomRight: browserSidebarCornerRadiusSchema,
    bottomLeft: browserSidebarCornerRadiusSchema,
  })
  .strict() satisfies z.ZodType<BrowserSidebarCornerRadii>;

export const browserSidebarOpenInputSchema = z
  .object({
    sessionId: browserSidebarSessionIdSchema,
    tabId: browserSidebarTabIdSchema.optional(),
    url: browserSidebarUrlSchema,
    bounds: browserSidebarBoundsSchema,
    cornerRadii: browserSidebarCornerRadiiSchema.optional(),
    closeBeforeOpenSessionIds: browserSidebarCloseBeforeOpenSessionIdsSchema.optional(),
    navigationRevision: z.number().int().nonnegative().optional(),
    visible: z.boolean().optional(),
  })
  .strict()
  .refine((input) => !input.closeBeforeOpenSessionIds?.includes(input.sessionId), {
    message: "A browser sidebar session cannot close itself before opening.",
    path: ["closeBeforeOpenSessionIds"],
  }) satisfies z.ZodType<BrowserSidebarOpenInput>;

export const browserSidebarOpenTabRequestSchema = z
  .object({
    tabId: browserSidebarTabIdSchema,
    url: browserSidebarUrlSchema,
  })
  .strict() satisfies z.ZodType<BrowserSidebarOpenTabRequest>;

export const browserSidebarCloseTabRequestSchema = z
  .object({
    tabId: browserSidebarTabIdSchema,
  })
  .strict() satisfies z.ZodType<BrowserSidebarCloseTabRequest>;

export const browserSidebarUpdateInputSchema = z
  .object({
    sessionId: browserSidebarSessionIdSchema,
    url: browserSidebarUrlSchema.optional(),
    bounds: browserSidebarBoundsSchema.optional(),
    cornerRadii: browserSidebarCornerRadiiSchema.optional(),
    visible: z.boolean().optional(),
  })
  .strict()
  .refine(
    (input) =>
      input.url !== undefined ||
      input.bounds !== undefined ||
      input.visible !== undefined,
    "At least one browser sidebar update must be provided."
  )
  .refine((input) => input.cornerRadii === undefined || input.bounds !== undefined, {
    message: "Browser sidebar corner radii are sent with the bounds they shape.",
    path: ["cornerRadii"],
  }) satisfies z.ZodType<BrowserSidebarUpdateInput>;

export const browserSidebarCaptureInputSchema = z
  .object({
    sessionId: browserSidebarSessionIdSchema,
  })
  .strict() satisfies z.ZodType<BrowserSidebarCaptureInput>;

// One viewport-sized PNG. The cap is generous next to a sidebar-width frame
// and still bounds what a compromised main process could hand the renderer.
const browserSidebarCapturePngSchema = z.custom<Uint8Array>(
  (value) =>
    value instanceof Uint8Array &&
    value.byteLength > 0 &&
    value.byteLength <= 16 * 1024 * 1024,
  "Expected a PNG byte array no larger than 16 MiB."
);

export const browserSidebarCaptureResultSchema = z.discriminatedUnion("status", [
  z
    .object({
      pngImage: browserSidebarCapturePngSchema,
      status: z.literal("ready"),
    })
    .strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]) satisfies z.ZodType<BrowserSidebarCaptureResult>;

export const browserSidebarNavigateInputSchema = z
  .object({
    action: z.enum(["back", "forward", "reload", "stop"]),
    sessionId: browserSidebarSessionIdSchema,
  })
  .strict() satisfies z.ZodType<BrowserSidebarNavigateInput>;

export const browserSidebarCloseInputSchema = z
  .object({
    sessionId: browserSidebarSessionIdSchema,
  })
  .strict() satisfies z.ZodType<BrowserSidebarCloseInput>;

export const browserSidebarInspectInputSchema = z
  .object({
    action: z.enum(["cancel", "start"]),
    sessionId: browserSidebarSessionIdSchema,
  })
  .strict() satisfies z.ZodType<BrowserSidebarInspectInput>;

const browserSidebarInspectedElementSchema = z
  .object({
    attributes: z.record(z.string().max(128), z.string().max(500)),
    outerHTML: z.string().max(6_100).optional(),
    rect: z
      .object({
        x: z.number().finite().min(-16_384).max(16_384),
        y: z.number().finite().min(-16_384).max(16_384),
        width: z.number().finite().nonnegative().max(16_384),
        height: z.number().finite().nonnegative().max(16_384),
      })
      .strict(),
    selector: z.string().min(1).max(2_000),
    tagName: z.string().min(1).max(128),
    text: z.string().max(3_100).optional(),
  })
  .strict() satisfies z.ZodType<BrowserSidebarInspectedElement>;

export const browserSidebarInspectResultSchema = z.discriminatedUnion("status", [
  z.object({ status: z.literal("cancelled") }).strict(),
  z
    .object({
      reason: z.string().min(1).max(1_000),
      status: z.literal("unavailable"),
    })
    .strict(),
  z
    .object({
      element: browserSidebarInspectedElementSchema,
      inspectionId: z.string().min(1).max(128),
      page: z
        .object({
          title: z.string().max(4_096).optional(),
          url: browserSidebarUrlSchema,
        })
        .strict(),
      screenshot: browserSidebarCapturePngSchema.optional(),
      status: z.literal("selected"),
      userMessage: z.string().min(1).max(4_000),
    })
    .strict(),
]) satisfies z.ZodType<BrowserSidebarInspectResult>;

export const browserSidebarAgentControlSchema = z.enum(["agent", "human"]);

export const browserSidebarSetAgentControlInputSchema = z
  .object({
    action: z.enum(["take", "return"]),
    sessionId: browserSidebarSessionIdSchema,
  })
  .strict() satisfies z.ZodType<BrowserSidebarSetAgentControlInput>;

export const browserSidebarStateSchema = z
  .object({
    available: z.boolean(),
    active: z.boolean(),
    sessionId: browserSidebarSessionIdSchema.optional(),
    canGoBack: z.boolean().optional(),
    canGoForward: z.boolean().optional(),
    loading: z.boolean().optional(),
    title: z.string().max(4_096).optional(),
    favicon: z
      .string()
      .startsWith("data:image/")
      .max(maxBrowserSidebarFaviconDataUrlLength)
      .optional(),
    visible: z.boolean().optional(),
    url: browserSidebarUrlSchema.optional(),
    surface: viewSurfaceSchema.optional(),
    reason: z.string().optional(),
    reasonCode: z.literal("capacity").optional(),
    passkey: z
      .object({
        site: z.string().min(1).max(253),
        kind: z.enum(["create", "get"]),
        phase: z.enum(["scan", "connecting", "phone", "failed"]),
        qr: z
          .string()
          .regex(/^FIDO:\/\d+$/u)
          .max(1024)
          .optional(),
        bluetooth: z.enum(["on", "off", "denied", "unsupported", "pending"]).optional(),
        securityKey: z.boolean(),
      })
      .strict()
      .optional(),
    agentControl: browserSidebarAgentControlSchema.optional(),
    agentControlReturnRevision: z.number().int().positive().optional(),
    agentControlOverlayActive: z.boolean().optional(),
    agentControlOverlayUnavailable: z.boolean().optional(),
  })
  .strict() satisfies z.ZodType<BrowserSidebarState>;

export const surfaceListSchema = z.object({
  platform: nativeInfoSchema,
  windows: z.array(windowSurfaceSchema),
  panels: z.array(panelSurfaceSchema),
  views: z.array(viewSurfaceSchema),
  notch: notchStatusSchema,
});

export const windowCreateInputSchema = z.object({
  route: z.string().min(1),
  bounds: z
    .object({
      x: z.number().int().min(-32_768).max(32_768),
      y: z.number().int().min(-32_768).max(32_768),
      width: z.number().int().min(1).max(16_384),
      height: z.number().int().min(1).max(16_384),
    })
    .optional(),
}) satisfies z.ZodType<WindowCreateInput>;

export const windowTargetInputSchema = z.object({
  windowId: z.string().min(1),
}) satisfies z.ZodType<WindowTargetInput>;

/**
 * Content size in DIP at the moment a window's live resize operation ended.
 * Main owns the "the drag is over" fact: a renderer watching `resize` only sees
 * a stream that stops, and cannot tell a released window edge from a pause with
 * the button still down.
 */
export const windowResizeSettledSchema = z
  .object({
    height: z.number().int().nonnegative(),
    width: z.number().int().nonnegative(),
  })
  .strict() satisfies z.ZodType<WindowResizeSettled>;

export const nativeRendererIdentitySchema = z.object({
  role: z.enum([
    "point-to-ask",
    "site-permission-menu",
    "meeting-recorder-window",
    "main-window",
    "onboarding-window",
    "unknown",
  ]),
  windowId: z.string().min(1),
}) satisfies z.ZodType<NativeRendererIdentity>;

export const nativePeerConnectInputSchema = z.object({
  target: z.union([
    z.object({
      role: z.enum(["main-window"]),
    }),
    z.object({
      windowId: z.string().min(1),
    }),
  ]),
}) satisfies z.ZodType<NativePeerConnectInput>;

export const nativePeerConnectResultSchema = z.object({
  channelId: z.string().min(1),
}) satisfies z.ZodType<NativePeerConnectResult>;

export const nativePeerPortMessageSchema = z.discriminatedUnion("kind", [
  z.object({
    channelId: z.string().min(1),
    kind: z.literal("connected"),
    peer: nativeRendererIdentitySchema,
    side: z.enum(["initiator", "target"]),
  }),
  z.object({
    channelId: z.string().min(1),
    kind: z.literal("closed"),
    reason: z.enum(["local-close", "window-closed"]),
  }),
]) satisfies z.ZodType<NativePeerPortMessage>;

export const nativeInfoCapability = defineNativeCapability({
  bridge: {
    method: "info",
    namespace: "native",
  },
  channel: "comma:native:info",
  handler: {
    exportName: "NativeInfoProvider",
    member: "info",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "nativeInfo",
  },
  id: "native.info",
  input: z.void(),
  mock: {
    appVersion: "0.0.0-test",
    os: "macos",
    platform: "electron",
  },
  output: nativeInfoSchema,
  permission: "native.info.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads application and operating-system metadata without Session state or authenticated transport.",
  webFallback: {
    appVersion: "web",
    os: "unknown",
    platform: "web",
  },
});

export const computerUsePermissionResultSchema = z.object({
  ok: z.boolean(),
  text: z.string().optional(),
  error: z.string().optional(),
  permissions: z
    .object({
      accessibility: z.boolean(),
      screenRecording: z.boolean(),
    })
    .optional(),
});
export type ComputerUsePermissionFlowResult = z.output<
  typeof computerUsePermissionResultSchema
>;
const unavailableComputerUseResult = {
  ok: false,
  error: "ComputerUse is unavailable in this runtime.",
};

export const computerUsePermissionsCapability = defineNativeCapability({
  bridge: { namespace: "computerUse", method: "getPermissions" },
  channel: "comma:computer-use:permissions",
  handler: {
    module: "../../../apps/electron/src/main/connector",
    exportName: "ComputerUsePermissionProvider",
    provider: "computerUse",
    member: "getPermissions",
  },
  id: "computerUse.getPermissions",
  input: z.void(),
  output: computerUsePermissionResultSchema,
  permission: "computer-use.permissions.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads this Mac's helper permissions without credentials or authenticated transport.",
  mock: unavailableComputerUseResult,
  webFallback: unavailableComputerUseResult,
});

export const computerUsePermissionFlowCapability = defineNativeCapability({
  bridge: { namespace: "computerUse", method: "openPermissionFlow" },
  channel: "comma:computer-use:open-permission-flow",
  handler: {
    module: "../../../apps/electron/src/main/connector",
    exportName: "ComputerUsePermissionProvider",
    provider: "computerUse",
    member: "openComputerUsePermissionFlow",
  },
  id: "computerUse.openPermissionFlow",
  input: z.void(),
  output: computerUsePermissionResultSchema,
  permission: "computer-use.permissions.open",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the local helper's permission UI; macOS remains the permission authority.",
  mock: unavailableComputerUseResult,
  webFallback: unavailableComputerUseResult,
});

export const appPreferencesCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "appPreferences" },
  channel: "comma:app-preferences:state",
  handler: {
    exportName: "AppPreferencesProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "appPreferences",
  },
  id: "appPreferences.state",
  input: z.void(),
  mock: defaultAppPreferences,
  output: appPreferencesSchema,
  permission: "app-preferences.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads local desktop application preferences without Session state or authenticated transport.",
  webFallback: defaultAppPreferences,
});

export const appPreferencesChangedEvent = defineNativeEvent({
  channel: "comma:app-preferences:changed",
  id: "appPreferences.state.changed",
  mock: defaultAppPreferences,
  payload: appPreferencesSchema,
  permission: appPreferencesCapability.permission,
  target: { type: "all" },
});

export const appPreferencesStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "appPreferences" },
  get: appPreferencesCapability,
  id: "appPreferences.state",
  subscribe: appPreferencesChangedEvent,
});

export const appPreferencesUpdateCapability = defineNativeCapability({
  bridge: { method: "update", namespace: "appPreferences" },
  channel: "comma:app-preferences:update",
  handler: {
    exportName: "AppPreferencesProvider",
    member: "update",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "appPreferences",
  },
  id: "appPreferences.update",
  input: appPreferencesPatchSchema,
  mock: defaultAppPreferences,
  output: appPreferencesSchema,
  permission: "app-preferences.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Updates local desktop application behavior without Session state or authenticated transport.",
  webFallback: defaultAppPreferences,
});

export const appPreferencesInitializeClientSettingsCapability = defineNativeCapability({
  bridge: { method: "initializeClientSettings", namespace: "appPreferences" },
  channel: "comma:app-preferences:initialize-client-settings",
  handler: {
    exportName: "AppPreferencesProvider",
    member: "initializeClientSettings",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "appPreferences",
  },
  id: "appPreferences.initializeClientSettings",
  input: commaClientSettingsSchema,
  mock: defaultAppPreferences,
  output: appPreferencesSchema,
  permission: "app-preferences.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Atomically adopts legacy renderer settings only when Main has no client settings yet.",
  webFallback: defaultAppPreferences,
});

const appPreferencesOpenSettingsResultSchema = z
  .object({ opened: z.boolean() })
  .strict();

export const appPreferencesOpenNotificationSettingsCapability = defineNativeCapability({
  bridge: { method: "openNotificationSettings", namespace: "appPreferences" },
  channel: "comma:app-preferences:open-notification-settings",
  handler: {
    exportName: "AppPreferencesProvider",
    member: "openNotificationSettings",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "appPreferences",
  },
  id: "appPreferences.openNotificationSettings",
  input: z.void(),
  mock: { opened: false },
  output: appPreferencesOpenSettingsResultSchema,
  permission: "app-preferences.settings",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the operating-system Notifications pane. No Session state is involved.",
  webFallback: { opened: false },
});

// Quits the desktop app through its ordinary shutdown and starts it again, so a
// setting read when the app starts (`computerMeshAtLaunch`) takes effect.
export const appPreferencesRelaunchCapability = defineNativeCapability({
  bridge: { method: "relaunch", namespace: "appPreferences" },
  channel: "comma:app-preferences:relaunch",
  handler: {
    exportName: "AppPreferencesProvider",
    member: "relaunch",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "appPreferences",
  },
  id: "appPreferences.relaunch",
  input: z.void(),
  mock: { relaunching: false },
  output: z.object({ relaunching: z.boolean() }).strict(),
  permission: "app-preferences.relaunch",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Restarts the local desktop application. No Session state is involved.",
  webFallback: { relaunching: false },
});

// macOS: opens Login Items, where the user allows Comma's sleep guard daemon
// once. Main then reads the approval back through the preferences state.
export const appPreferencesOpenLoginItemsSettingsCapability = defineNativeCapability({
  bridge: { method: "openLoginItemsSettings", namespace: "appPreferences" },
  channel: "comma:app-preferences:open-login-items-settings",
  handler: {
    exportName: "AppPreferencesProvider",
    member: "openLoginItemsSettings",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "appPreferences",
  },
  id: "appPreferences.openLoginItemsSettings",
  input: z.void(),
  mock: { opened: false },
  output: appPreferencesOpenSettingsResultSchema,
  permission: "app-preferences.settings",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the operating-system Login Items pane. No Session state is involved.",
  webFallback: { opened: false },
});

// Reads the login item from the OS now. Main reuses a login-item readback up
// to 30 s old for ordinary state reads, because the read blocks its thread;
// Settings shows the login item, so it asks for a fresh read when it opens.
// Main publishes a change through the preferences state.
export const appPreferencesRefreshLaunchAtLoginCapability = defineNativeCapability({
  bridge: { method: "refreshLaunchAtLogin", namespace: "appPreferences" },
  channel: "comma:app-preferences:refresh-launch-at-login",
  handler: {
    exportName: "AppPreferencesProvider",
    member: "refreshLaunchAtLogin",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "appPreferences",
  },
  id: "appPreferences.refreshLaunchAtLogin",
  input: z.void(),
  mock: defaultAppPreferences,
  output: appPreferencesSchema,
  permission: "app-preferences.settings",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the operating-system login item for Settings. No Session state is involved.",
  webFallback: defaultAppPreferences,
});

// Asks the OS to let Comma notify: macOS shows its prompt while it has not asked
// the user about Comma yet, and answers a decided status from its record. Main
// then reads the status back, publishes it through the preferences state, and
// resolves with it. The same authority as opening the Notifications pane: the
// OS owns the decision either way.
export const appPreferencesRequestNotificationAuthorizationCapability =
  defineNativeCapability({
    bridge: { method: "requestNotificationAuthorization", namespace: "appPreferences" },
    channel: "comma:app-preferences:request-notification-authorization",
    handler: {
      exportName: "AppPreferencesProvider",
      member: "requestNotificationAuthorization",
      module: "../../../apps/electron/src/main/modules/native/index",
      provider: "appPreferences",
    },
    id: "appPreferences.requestNotificationAuthorization",
    input: z.void(),
    mock: "unsupported",
    output: systemNotificationsStatusSchema,
    permission: "app-preferences.settings",
    sessionAdmission: "local_only",
    sessionAdmissionRationale:
      "Asks the operating system to let Comma post notifications. No Session state is involved.",
    webFallback: "unsupported",
  });

/**
 * The answer to a location or microphone request. `denied`: it is off for
 * Comma (or, for location, the whole Mac), and System Settings is open on it.
 * `unknown`: nothing to ask through; the read itself decides, as before.
 */
export const systemLocationAuthorizationSchema = z.enum([
  "authorized",
  "denied",
  "unknown",
]);
export type SystemLocationAuthorization = z.output<
  typeof systemLocationAuthorizationSchema
>;

// macOS prompts while it has not asked about Comma, and resolves with the
// answer. Comma or Location Services already off: macOS never asks again, so
// Main opens Location Services in System Settings and answers `denied`. Asked
// before Settings › Share location turns on and before a location request card
// shares, since Chromium neither prompts nor refuses without the grant.
export const appPreferencesRequestLocationAuthorizationCapability =
  defineNativeCapability({
    bridge: { method: "requestLocationAuthorization", namespace: "appPreferences" },
    channel: "comma:app-preferences:request-location-authorization",
    handler: {
      exportName: "AppPreferencesProvider",
      member: "requestLocationAuthorization",
      module: "../../../apps/electron/src/main/modules/native/index",
      provider: "appPreferences",
    },
    id: "appPreferences.requestLocationAuthorization",
    input: z.void(),
    mock: "unknown",
    output: systemLocationAuthorizationSchema,
    permission: "app-preferences.settings",
    sessionAdmission: "local_only",
    sessionAdmissionRationale:
      "Asks the operating system to let Comma read the device's position. No Session state is involved.",
    webFallback: "unknown",
  });

// Like location: macOS prompts while it has not asked about Comma, and
// resolves with the answer. Already off: macOS never asks again, so Main opens
// Microphone in System Settings and answers `denied`.
export const appPreferencesRequestMicrophoneAuthorizationCapability =
  defineNativeCapability({
    bridge: { method: "requestMicrophoneAuthorization", namespace: "appPreferences" },
    channel: "comma:app-preferences:request-microphone-authorization",
    handler: {
      exportName: "AppPreferencesProvider",
      member: "requestMicrophoneAuthorization",
      module: "../../../apps/electron/src/main/modules/native/index",
      provider: "appPreferences",
    },
    id: "appPreferences.requestMicrophoneAuthorization",
    input: z.void(),
    mock: "unknown",
    output: systemLocationAuthorizationSchema,
    permission: "app-preferences.settings",
    sessionAdmission: "local_only",
    sessionAdmissionRationale:
      "Asks the operating system to let Comma use the microphone. No Session state is involved.",
    webFallback: "unknown",
  });

const unavailableConnectorScope = connectorScopeStateSchema.parse({
  available: false,
  scope: "local_file_read",
  workspaceId: "unavailable",
});

const unavailableConnectorRuntimeScopeSnapshot =
  connectorRuntimeScopeSnapshotSchema.parse({
    revision: 0,
    scopes: [],
  });

export const connectorRuntimeStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "connectorRuntime" },
  channel: "comma:connector-runtime:state",
  handler: {
    exportName: "ConnectorRuntimeProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "connectorRuntime",
  },
  id: "connectorRuntime.state",
  input: z.void(),
  mock: unavailableConnectorRuntimeScopeSnapshot,
  output: connectorRuntimeScopeSnapshotSchema,
  permission: "connector-runtime.scope.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads Main's bounded replay-last projection of locally supervised workspace Connector scopes.",
  webFallback: unavailableConnectorRuntimeScopeSnapshot,
});

export const connectorRuntimeStateChangedEvent = defineNativeEvent({
  channel: "comma:connector-runtime:state-changed",
  id: "connectorRuntime.state.changed",
  mock: unavailableConnectorRuntimeScopeSnapshot,
  payload: connectorRuntimeScopeSnapshotSchema,
  permission: connectorRuntimeStateCapability.permission,
  target: { type: "all" },
});

export const connectorRuntimeStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "connectorRuntime" },
  get: connectorRuntimeStateCapability,
  id: "connectorRuntime.state",
  subscribe: connectorRuntimeStateChangedEvent,
});

export const connectorRuntimeScopeCapability = defineNativeCapability({
  bridge: { method: "scope", namespace: "connectorRuntime" },
  channel: "comma:connector-runtime:scope",
  handler: {
    exportName: "ConnectorRuntimeProvider",
    member: "scope",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "connectorRuntime",
  },
  id: "connectorRuntime.scope",
  input: connectorScopeTargetSchema,
  mock: unavailableConnectorScope,
  output: connectorScopeStateSchema,
  permission: "connector-runtime.scope.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the acknowledged scope of one locally supervised workspace Connector.",
  webFallback: unavailableConnectorScope,
});

/** The Mac apps plugins (MacAppsHost); a tool's name starts with its app's id. */
export const macAppIds = [
  "calendar",
  "reminders",
  "contacts",
  "messages",
  "mail",
  "notes",
  "music",
  "maps",
  "system",
  "vision",
] as const;
export const macAppIdSchema = z.enum(macAppIds);
export type MacAppId = z.output<typeof macAppIdSchema>;

export const macAppPermissionStateSchema = z.enum([
  "granted",
  "not_determined",
  "denied",
  "restricted",
  "not_granted",
  "unknown",
  "unavailable",
]);
export type MacAppPermissionState = z.output<typeof macAppPermissionStateSchema>;

export const macAppStateSchema = z
  .object({
    id: macAppIdSchema,
    /** The user's switch on this Mac. */
    enabled: z.boolean(),
    tools: z.array(
      z
        .object({
          name: z.string().min(1).max(128),
          title: z.string().max(256),
          readOnly: z.boolean(),
          destructive: z.boolean(),
        })
        .strict()
    ),
    requirements: z.array(
      z
        .object({
          /** "calendars", "contacts", "automation:<bundle id>", "screen_recording", ... */
          requirement: z.string().min(1).max(256),
          state: macAppPermissionStateSchema,
          /** Asked for when the app is turned on; the others only macOS settings grant. */
          onEnable: z.boolean(),
          /** The tools that need it; empty when every tool does. */
          tools: z.array(z.string().min(1).max(128)),
        })
        .strict()
    ),
  })
  .strict();
export type MacAppState = z.output<typeof macAppStateSchema>;

export const macAppActivitySchema = z
  .object({
    at: z.string(),
    app: macAppIdSchema,
    tool: z.string().min(1).max(128),
    /** "ok", or the tool's error code. */
    outcome: z.string().min(1).max(128),
  })
  .strict();
export type MacAppActivity = z.output<typeof macAppActivitySchema>;

export const macAppsSnapshotSchema = z
  .object({
    revision: z.number().int().nonnegative(),
    /** unavailable: not macOS, or no MacAppsHost in this build. */
    status: z.enum(["unavailable", "error", "ready"]),
    message: z.string().optional(),
    apps: z.array(macAppStateSchema),
    /** This Mac's recent tool calls, newest first; kept in memory only. */
    activity: z.array(macAppActivitySchema),
  })
  .strict();
export type MacAppsSnapshot = z.output<typeof macAppsSnapshotSchema>;

const unavailableMacApps = macAppsSnapshotSchema.parse({
  revision: 0,
  status: "unavailable",
  apps: [],
  activity: [],
});

export const macAppsStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "macApps" },
  channel: "comma:mac-apps:state",
  handler: {
    exportName: "MacAppsProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/mac-apps/index",
    provider: "macApps",
  },
  id: "macApps.state",
  input: z.void(),
  mock: unavailableMacApps,
  output: macAppsSnapshotSchema,
  permission: "mac-apps.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads this Mac's app switches and macOS permission states without credentials or authenticated transport.",
  webFallback: unavailableMacApps,
});

export const macAppsStateChangedEvent = defineNativeEvent({
  channel: "comma:mac-apps:state-changed",
  id: "macApps.state.changed",
  mock: unavailableMacApps,
  payload: macAppsSnapshotSchema,
  permission: macAppsStateCapability.permission,
  target: { type: "all" },
});

export const macAppsStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "macApps" },
  get: macAppsStateCapability,
  id: "macApps.state",
  subscribe: macAppsStateChangedEvent,
});

export const macAppsSetEnabledInputSchema = z
  .object({ app: macAppIdSchema, enabled: z.boolean() })
  .strict();
export const macAppsSetEnabledResultSchema = z
  .object({ enabled: z.boolean(), snapshot: macAppsSnapshotSchema })
  .strict();

export const macAppsSetEnabledCapability = defineNativeCapability({
  bridge: { method: "setEnabled", namespace: "macApps" },
  channel: "comma:mac-apps:set-enabled",
  handler: {
    exportName: "MacAppsProvider",
    member: "setEnabled",
    module: "../../../apps/electron/src/main/modules/mac-apps/index",
    provider: "macApps",
  },
  id: "macApps.setEnabled",
  input: macAppsSetEnabledInputSchema,
  mock: { enabled: false, snapshot: unavailableMacApps },
  output: macAppsSetEnabledResultSchema,
  permission: "mac-apps.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Turns one Mac app on or off on this Mac; turning it on is when macOS asks for its permission.",
  webFallback: { enabled: false, snapshot: unavailableMacApps },
});

export const macAppsOpenPrivacySettingsCapability = defineNativeCapability({
  bridge: { method: "openPrivacySettings", namespace: "macApps" },
  channel: "comma:mac-apps:open-privacy-settings",
  handler: {
    exportName: "MacAppsProvider",
    member: "openPrivacySettings",
    module: "../../../apps/electron/src/main/modules/mac-apps/index",
    provider: "macApps",
  },
  id: "macApps.openPrivacySettings",
  input: z.object({ requirement: z.string().min(1).max(256) }).strict(),
  mock: { opened: false },
  output: z.object({ opened: z.boolean() }).strict(),
  permission: "mac-apps.settings.open",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the System Settings privacy pane for one permission; macOS remains the permission authority.",
  webFallback: { opened: false },
});

/** A chat card's item to open in its Mac app (`mac_app_item` block). */
export const macAppItemTargetSchema = z
  .object({
    app: z.enum(["calendar", "reminders", "notes", "contacts", "maps"]),
    itemId: z.string().min(1).max(512).optional(),
    title: z.string().max(500).optional(),
    latitude: z.number().min(-90).max(90).optional(),
    longitude: z.number().min(-180).max(180).optional(),
  })
  .strict();
export type MacAppItemTarget = z.output<typeof macAppItemTargetSchema>;

export const macAppsOpenItemCapability = defineNativeCapability({
  bridge: { method: "openItem", namespace: "macApps" },
  channel: "comma:mac-apps:open-item",
  handler: {
    exportName: "MacAppsProvider",
    member: "openItem",
    module: "../../../apps/electron/src/main/modules/mac-apps/index",
    provider: "macApps",
  },
  id: "macApps.openItem",
  input: macAppItemTargetSchema,
  mock: { opened: false },
  output: z.object({ opened: z.boolean() }).strict(),
  permission: "mac-apps.item.open",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens one item of a chat card in its Mac app on this Mac, by a fixed link per app; reads and sends nothing.",
  webFallback: { opened: false },
});

export const macAppsCalendarEventsInputSchema = z
  .object({
    /** ISO 8601 start and end of the range, at most 366 days apart. */
    from: z.string().min(1).max(64),
    to: z.string().min(1).max(64),
  })
  .strict();
export type MacAppsCalendarEventsInput = z.output<
  typeof macAppsCalendarEventsInputSchema
>;

export const macAppsCalendarEventSchema = z
  .object({
    title: z.string().max(1_000),
    start: z.string().max(64),
    end: z.string().max(64),
    allDay: z.boolean(),
    location: z.string().max(1_000).optional(),
  })
  .strict();
export type MacAppsCalendarEvent = z.output<typeof macAppsCalendarEventSchema>;

/**
 * This Mac's calendar events in a range, for a Mini App the viewer granted `calendar.read`: `off` while Calendar is
 * off in Comma > Plugins > Mac apps, `denied` without macOS calendar permission, `unavailable` where there is no
 * Mac apps host (the web too).
 */
export const macAppsCalendarEventsResultSchema = z.discriminatedUnion("status", [
  z
    .object({
      status: z.literal("ok"),
      events: z.array(macAppsCalendarEventSchema).max(500),
    })
    .strict(),
  z.object({ status: z.enum(["off", "denied", "unavailable"]) }).strict(),
]);
export type MacAppsCalendarEventsResult = z.output<
  typeof macAppsCalendarEventsResultSchema
>;

export const macAppsCalendarEventsCapability = defineNativeCapability({
  bridge: { method: "calendarEvents", namespace: "macApps" },
  channel: "comma:mac-apps:calendar-events",
  handler: {
    exportName: "MacAppsProvider",
    member: "calendarEvents",
    module: "../../../apps/electron/src/main/modules/mac-apps/index",
    provider: "macApps",
  },
  id: "macApps.calendarEvents",
  input: macAppsCalendarEventsInputSchema,
  mock: { status: "unavailable" },
  output: macAppsCalendarEventsResultSchema,
  permission: "mac-apps.calendar.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads this Mac's calendar through the local Mac apps host, only while Calendar is on in Comma and macOS allows it; no credentials or authenticated transport.",
  webFallback: { status: "unavailable" },
});

/** The apps' macOS icons as PNG data URLs by app id; `mac` is the plugin's own. */
export const macAppIconsSchema = z.record(
  z.string().min(1).max(64),
  z.string().startsWith("data:image/png;base64,").max(120_000)
);
export type MacAppIcons = z.output<typeof macAppIconsSchema>;

export const macAppsIconsCapability = defineNativeCapability({
  bridge: { method: "icons", namespace: "macApps" },
  channel: "comma:mac-apps:icons",
  handler: {
    exportName: "MacAppsProvider",
    member: "icons",
    module: "../../../apps/electron/src/main/modules/mac-apps/index",
    provider: "macApps",
  },
  id: "macApps.icons",
  input: z.void(),
  mock: {},
  output: macAppIconsSchema,
  payloadClass: "binary",
  permission: "mac-apps.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the public macOS icons of the Mac apps; no Session data or credentials.",
  webFallback: {},
});

/** Blender on this computer: Comma's bridge in it and the Blender windows connected to it. */
export const blenderSnapshotSchema = z
  .object({
    revision: z.number().int().nonnegative(),
    /** Comma's bridge script is in Blender and this app listens for it. */
    enabled: z.boolean(),
    /** The Blenders installed in the usual places. */
    installs: z.array(
      z
        .object({ path: z.string().max(4096), version: z.string().max(16).optional() })
        .strict()
    ),
    /** The Blender versions whose startup folder holds the bridge. */
    versions: z.array(z.string().max(16)),
    /** The Blender windows connected now. */
    instances: z.array(
      z
        .object({
          id: z.string().max(64),
          version: z.string().max(64),
          file: z.string().max(4096).optional(),
          dirty: z.boolean().optional(),
        })
        .strict()
    ),
    /** Blenders running without the bridge: they started before it was there. */
    waiting: z.number().int().nonnegative(),
  })
  .strict();
export type BlenderSnapshot = z.output<typeof blenderSnapshotSchema>;

const unavailableBlender = blenderSnapshotSchema.parse({
  revision: 0,
  enabled: false,
  installs: [],
  versions: [],
  instances: [],
  waiting: 0,
});

export const blenderStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "blender" },
  channel: "comma:blender:state",
  handler: {
    exportName: "BlenderProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/blender/index",
    provider: "blender",
  },
  id: "blender.state",
  input: z.void(),
  mock: unavailableBlender,
  output: blenderSnapshotSchema,
  permission: "blender.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads where Blender is installed on this computer and which Blender windows are connected; no credentials or authenticated transport.",
  webFallback: unavailableBlender,
});

export const blenderStateChangedEvent = defineNativeEvent({
  channel: "comma:blender:state-changed",
  id: "blender.state.changed",
  mock: unavailableBlender,
  payload: blenderSnapshotSchema,
  permission: blenderStateCapability.permission,
  target: { type: "all" },
});

export const blenderStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "blender" },
  get: blenderStateCapability,
  id: "blender.state",
  subscribe: blenderStateChangedEvent,
});

export const blenderSetEnabledCapability = defineNativeCapability({
  bridge: { method: "setEnabled", namespace: "blender" },
  channel: "comma:blender:set-enabled",
  handler: {
    exportName: "BlenderProvider",
    member: "setEnabled",
    module: "../../../apps/electron/src/main/modules/blender/index",
    provider: "blender",
  },
  id: "blender.setEnabled",
  input: z.object({ enabled: z.boolean() }).strict(),
  mock: unavailableBlender,
  output: blenderSnapshotSchema,
  permission: "blender.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Puts Comma's bridge script into this computer's Blender startup folders, or removes it; no credentials or authenticated transport.",
  webFallback: unavailableBlender,
});

/** What starting Blender did; a failure is an answer the page words itself. */
export const blenderOpenedSchema = z.union([
  z.object({ opened: z.literal(true) }).strict(),
  z
    .object({ opened: z.literal(false), reason: z.enum(["no_blender", "not_blend"]) })
    .strict(),
  z
    .object({
      opened: z.literal(false),
      reason: z.literal("start_failed"),
      path: z.string().max(4096),
      detail: z.string().max(2000),
    })
    .strict(),
]);
export type BlenderOpened = z.output<typeof blenderOpenedSchema>;

export const blenderOpenCapability = defineNativeCapability({
  bridge: { method: "open", namespace: "blender" },
  channel: "comma:blender:open",
  handler: {
    exportName: "BlenderProvider",
    member: "open",
    module: "../../../apps/electron/src/main/modules/blender/index",
    provider: "blender",
  },
  id: "blender.open",
  input: z.object({ file: z.string().min(1).max(4096).optional() }).strict(),
  mock: { opened: false, reason: "no_blender" },
  output: blenderOpenedSchema,
  permission: "blender.open",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Starts Blender on this computer, with a .blend file or a new scene; no credentials or authenticated transport.",
  webFallback: { opened: false, reason: "no_blender" },
});

export const blenderChooseAppCapability = defineNativeCapability({
  bridge: { method: "chooseApp", namespace: "blender" },
  channel: "comma:blender:choose-app",
  handler: {
    exportName: "BlenderProvider",
    member: "chooseApp",
    module: "../../../apps/electron/src/main/modules/blender/index",
    provider: "blender",
  },
  id: "blender.chooseApp",
  input: z.void(),
  mock: unavailableBlender,
  output: blenderSnapshotSchema,
  permission: "blender.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Asks the user, in the system's file picker, for a Blender this computer has outside the usual places; no credentials or authenticated transport.",
  webFallback: unavailableBlender,
});

/**
 * Skydive's ChatGPT sign-in on this computer, which Quick Control Computer's Skydive engine uses: Main keeps the
 * tokens (encrypted, never in a renderer); this says only whether it is signed in, as whom, or why not.
 * `unavailable`: this build or computer has no SkydiveHost.
 */
export const skydiveAuthStateSchema = z
  .object({
    revision: z.number().int().nonnegative(),
    status: z.enum(["unavailable", "signed_out", "pending", "signed_in", "error"]),
    email: z.string().max(320).optional(),
    error: z.string().max(2000).optional(),
  })
  .strict();
export type SkydiveAuthState = z.output<typeof skydiveAuthStateSchema>;

const unavailableSkydiveAuth = skydiveAuthStateSchema.parse({
  revision: 0,
  status: "unavailable",
});

export const skydiveAuthStateCapability = defineNativeCapability({
  bridge: { method: "authState", namespace: "skydive" },
  channel: "comma:skydive:auth-state",
  handler: {
    exportName: "SkydiveAuthProvider",
    member: "authState",
    module: "../../../apps/electron/src/main/skydive-host",
    provider: "skydive",
  },
  id: "skydive.authState",
  input: z.void(),
  mock: unavailableSkydiveAuth,
  output: skydiveAuthStateSchema,
  permission: "skydive.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads whether this computer's Skydive helper is signed in to ChatGPT and as which email; no tokens.",
  webFallback: unavailableSkydiveAuth,
});

export const skydiveAuthStateChangedEvent = defineNativeEvent({
  channel: "comma:skydive:auth-state-changed",
  id: "skydive.authState.changed",
  mock: unavailableSkydiveAuth,
  payload: skydiveAuthStateSchema,
  permission: skydiveAuthStateCapability.permission,
  target: { type: "all" },
});

export const skydiveAuthStateLeaf = defineNativeState({
  bridge: { method: "authState", namespace: "skydive" },
  get: skydiveAuthStateCapability,
  id: "skydive.authState",
  subscribe: skydiveAuthStateChangedEvent,
});

export const skydiveLoginCapability = defineNativeCapability({
  bridge: { method: "login", namespace: "skydive" },
  channel: "comma:skydive:login",
  handler: {
    exportName: "SkydiveAuthProvider",
    member: "login",
    module: "../../../apps/electron/src/main/skydive-host",
    provider: "skydive",
  },
  id: "skydive.login",
  input: z.void(),
  mock: unavailableSkydiveAuth,
  output: skydiveAuthStateSchema,
  permission: "skydive.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Signs this computer's Skydive helper in to the person's own ChatGPT account; the tokens stay in Main's encrypted store and never reach a renderer or a Comma Session.",
  webFallback: unavailableSkydiveAuth,
});

export const skydiveCancelLoginCapability = defineNativeCapability({
  bridge: { method: "cancelLogin", namespace: "skydive" },
  channel: "comma:skydive:cancel-login",
  handler: {
    exportName: "SkydiveAuthProvider",
    member: "cancelLogin",
    module: "../../../apps/electron/src/main/skydive-host",
    provider: "skydive",
  },
  id: "skydive.cancelLogin",
  input: z.void(),
  mock: unavailableSkydiveAuth,
  output: skydiveAuthStateSchema,
  permission: "skydive.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Signs this computer's Skydive helper in to the person's own ChatGPT account; the tokens stay in Main's encrypted store and never reach a renderer or a Comma Session.",
  webFallback: unavailableSkydiveAuth,
});

export const skydiveImportAuthFileCapability = defineNativeCapability({
  bridge: { method: "importAuthFile", namespace: "skydive" },
  channel: "comma:skydive:import-auth-file",
  handler: {
    exportName: "SkydiveAuthProvider",
    member: "importAuthFile",
    module: "../../../apps/electron/src/main/skydive-host",
    provider: "skydive",
  },
  id: "skydive.importAuthFile",
  input: z.void(),
  mock: unavailableSkydiveAuth,
  output: skydiveAuthStateSchema,
  permission: "skydive.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Asks the person, in the system's file picker, for a Codex auth.json whose ChatGPT sign-in the Skydive helper reads; the tokens stay in Main.",
  webFallback: unavailableSkydiveAuth,
});

export const skydiveLogoutCapability = defineNativeCapability({
  bridge: { method: "logout", namespace: "skydive" },
  channel: "comma:skydive:logout",
  handler: {
    exportName: "SkydiveAuthProvider",
    member: "logout",
    module: "../../../apps/electron/src/main/skydive-host",
    provider: "skydive",
  },
  id: "skydive.logout",
  input: z.void(),
  mock: unavailableSkydiveAuth,
  output: skydiveAuthStateSchema,
  permission: "skydive.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Signs this computer's Skydive helper in to the person's own ChatGPT account; the tokens stay in Main's encrypted store and never reach a renderer or a Comma Session.",
  webFallback: unavailableSkydiveAuth,
});

export const connectorRuntimeSetScopeCapability = defineNativeCapability({
  bridge: { method: "setScope", namespace: "connectorRuntime" },
  channel: "comma:connector-runtime:set-scope",
  handler: {
    exportName: "ConnectorRuntimeProvider",
    member: "setScope",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "connectorRuntime",
  },
  id: "connectorRuntime.setScope",
  input: connectorSetScopeInputSchema,
  mock: unavailableConnectorScope,
  output: connectorScopeStateSchema,
  permission: "connector-runtime.scope.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Changes only the explicitly named locally supervised workspace Connector scope.",
  webFallback: unavailableConnectorScope,
});

export const connectorRuntimeCopyConnectCommandCapability = defineNativeCapability({
  bridge: { method: "copyConnectCommand", namespace: "connectorRuntime" },
  channel: "comma:connector-runtime:copy-connect-command",
  handler: {
    exportName: "ConnectorRuntimeProvider",
    member: "copyConnectCommand",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "connectorRuntime",
  },
  id: "connectorRuntime.copyConnectCommand",
  input: connectorScopeTargetSchema,
  output: z.object({ copied: z.boolean() }),
  mock: { copied: false },
  permission: "connector-runtime.scope.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Main acquires the current signed-in credential, authorizes a new device in the named workspace and copies its command without exposing credentials to the renderer.",
  webFallback: { copied: false },
});

// -- localStation -----------------------------------------------------------
// This Mac's own station, read and changed through its local admin interface
// (a Unix socket in the station's data directory, RFC43 §3.3). Main holds the
// interface's token; the renderer sees only the view below. Remote devices'
// accounts are not here: they stay on the mesh.

export const localStationRuntimeSchema = z.enum([
  "codex",
  "claude",
  "agy",
  "grok",
  "devin",
  "hermes",
  "kiro",
  "dsh",
  "pi",
  "cursor",
  "copilot",
]);
export const localStationAccountSourceSchema = z.enum([
  "none",
  "local",
  "endpoint",
  "workspace",
]);
const localStationText = z.string().max(1_024);
export const localStationSignInSchema = z.object({
  state: z.enum(["running", "done", "failed"]),
  url: z.string().max(4_096).nullable(),
  error: localStationText.nullable(),
});
/** This Mac's own login of one agent: only while its source is `local`. */
export const localStationLocalLoginSchema = z.object({
  installed: z.boolean(),
  loggedIn: z.boolean(),
  email: z.string().max(320).nullable(),
  usable: z.boolean(),
  signIn: localStationSignInSchema.nullable(),
});
/**
 * The model server this Mac runs one agent on under `endpoint` (Ollama, LM Studio): its address, how the station's
 * last check of it went, and the models it serves. Kept on the station only: the workspace never has the address.
 */
export const localStationEndpointSchema = z.object({
  address: z.string().max(2_048),
  /** It has a key (a proxy that asks for one); the key itself stays on the station. */
  keyed: z.boolean().optional().default(false),
  state: z.string().max(32),
  detail: localStationText,
  models: z.array(z.string().max(256)).max(200),
});
export const localStationRuntimeAccountsSchema = z.object({
  source: localStationAccountSourceSchema,
  /**
   * A person chose the source (an explicit `none` too). False: never chosen, and `none` is only the default. A
   * station from before sends none of it: never chosen.
   */
  chosen: z.boolean().optional().default(false),
  workspaceAvailable: z.boolean(),
  workspaceAccounts: z.array(z.object({ name: localStationText })).max(200),
  local: localStationLocalLoginSchema.nullable(),
  /** None until an address is given; a station from before sends none of it. */
  endpoint: localStationEndpointSchema.nullable().optional().default(null),
});
export const localStationAccountsSchema = z.object({
  workspaces: z
    .array(
      z.object({
        workspaceId: z.string().min(1).max(256),
        name: localStationText,
        runtimes: z.object({
          codex: localStationRuntimeAccountsSchema,
          claude: localStationRuntimeAccountsSchema,
          /** Local-only CLIs on this computer's own sign-in; older stations omit them. */
          agy: localStationRuntimeAccountsSchema.optional(),
          grok: localStationRuntimeAccountsSchema.optional(),
          devin: localStationRuntimeAccountsSchema.optional(),
          hermes: localStationRuntimeAccountsSchema.optional(),
          kiro: localStationRuntimeAccountsSchema.optional(),
          dsh: localStationRuntimeAccountsSchema.optional(),
          pi: localStationRuntimeAccountsSchema.optional(),
          cursor: localStationRuntimeAccountsSchema.optional(),
          copilot: localStationRuntimeAccountsSchema.optional(),
        }),
      })
    )
    .max(64),
});
export const localStationAccountTargetSchema = z
  .object({
    workspaceId: z.string().trim().min(1).max(256),
    runtime: localStationRuntimeSchema,
  })
  .strict();
/**
 * `endpoint` with the model server's address and, for one that asks for it, its key; without an address, the one the
 * station has is kept.
 */
export const localStationSetAccountSourceInputSchema = localStationAccountTargetSchema
  .extend({
    source: localStationAccountSourceSchema,
    endpoint: z.string().trim().min(1).max(2_048).optional(),
    key: z.string().trim().min(1).max(16_384).optional(),
  })
  .strict();
export type LocalStationRuntime = z.output<typeof localStationRuntimeSchema>;
export type LocalStationAccountSource = z.output<
  typeof localStationAccountSourceSchema
>;
export type LocalStationEndpoint = z.output<typeof localStationEndpointSchema>;
export type LocalStationRuntimeAccounts = z.output<
  typeof localStationRuntimeAccountsSchema
>;
export type LocalStationAccounts = z.output<typeof localStationAccountsSchema>;
export type LocalStationAccountTarget = z.output<
  typeof localStationAccountTargetSchema
>;
export type LocalStationSetAccountSourceInput = z.output<
  typeof localStationSetAccountSourceInputSchema
>;

/** No local station: the web has none, and a mock lists no workspace. */
const noLocalStationAccounts: LocalStationAccounts = { workspaces: [] };

export const localStationAccountsCapability = defineNativeCapability({
  bridge: { method: "accounts", namespace: "localStation" },
  channel: "comma:local-station:accounts",
  handler: {
    exportName: "LocalStationProvider",
    member: "accounts",
    module: "../../../apps/electron/src/main/modules/local-station/index",
    provider: "localStation",
  },
  id: "localStation.accounts",
  input: z.void(),
  mock: noLocalStationAccounts,
  output: localStationAccountsSchema,
  permission: "local-station.accounts.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads each workspace's agent account source from this Mac's station over its local admin socket; Main keeps the socket token.",
  webFallback: noLocalStationAccounts,
});

export const localStationSetAccountSourceCapability = defineNativeCapability({
  bridge: { method: "setAccountSource", namespace: "localStation" },
  channel: "comma:local-station:set-account-source",
  handler: {
    exportName: "LocalStationProvider",
    member: "setAccountSource",
    module: "../../../apps/electron/src/main/modules/local-station/index",
    provider: "localStation",
  },
  id: "localStation.setAccountSource",
  input: localStationSetAccountSourceInputSchema,
  mock: noLocalStationAccounts,
  output: localStationAccountsSchema,
  permission: "local-station.accounts.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Sets the account source the person chose for one agent in one workspace on this Mac's station.",
  webFallback: noLocalStationAccounts,
});

export const localStationSignInCapability = defineNativeCapability({
  bridge: { method: "signIn", namespace: "localStation" },
  channel: "comma:local-station:sign-in",
  handler: {
    exportName: "LocalStationProvider",
    member: "signIn",
    module: "../../../apps/electron/src/main/modules/local-station/index",
    provider: "localStation",
  },
  id: "localStation.signIn",
  input: localStationAccountTargetSchema,
  mock: noLocalStationAccounts,
  output: localStationAccountsSchema,
  permission: "local-station.accounts.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Starts the agent CLI's own login on this Mac's station; the CLI opens its page in the browser.",
  webFallback: noLocalStationAccounts,
});

export const localStationStopSignInCapability = defineNativeCapability({
  bridge: { method: "stopSignIn", namespace: "localStation" },
  channel: "comma:local-station:stop-sign-in",
  handler: {
    exportName: "LocalStationProvider",
    member: "stopSignIn",
    module: "../../../apps/electron/src/main/modules/local-station/index",
    provider: "localStation",
  },
  id: "localStation.stopSignIn",
  input: localStationAccountTargetSchema,
  mock: noLocalStationAccounts,
  output: localStationAccountsSchema,
  permission: "local-station.accounts.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Stops a login that this Mac's station started for one agent.",
  webFallback: noLocalStationAccounts,
});

export const appearanceSetResolvedThemeCapability = defineNativeCapability({
  bridge: {
    method: "setResolvedTheme",
    namespace: "appearance",
  },
  channel: "comma:appearance:set-resolved-theme",
  handler: {
    exportName: "WindowAppearanceProvider",
    member: "setResolvedTheme",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "windowAppearance",
  },
  id: "appearance.setResolvedTheme",
  input: commaResolvedThemeSchema,
  mock: "light",
  output: commaResolvedThemeSchema,
  permission: "appearance.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Synchronizes the renderer-resolved local appearance with native window backing surfaces without Session state or authenticated transport.",
  webFallback: "light",
});

// Installed family names as CSS matches them. Null where the runtime has no
// such list: a browser asks Local Font Access itself.
export const appearanceFontFamiliesSchema = z.object({
  families: z.array(z.string()).nullable(),
});
export type AppearanceFontFamilies = z.output<typeof appearanceFontFamiliesSchema>;

export const appearanceFontFamiliesCapability = defineNativeCapability({
  bridge: {
    method: "fontFamilies",
    namespace: "appearance",
  },
  channel: "comma:appearance:font-families",
  handler: {
    exportName: "NativeInfoProvider",
    member: "fontFamilies",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "nativeInfo",
  },
  id: "appearance.fontFamilies",
  input: z.void(),
  mock: { families: [] },
  output: appearanceFontFamiliesSchema,
  permission: "appearance.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Lists the font families installed on this computer for Appearance without Session state or authenticated transport.",
  webFallback: { families: null },
});

const unavailableNotchEvent = {
  error: "Notch is unavailable in this runtime.",
  type: "error",
} satisfies NotchHostEvent;

export const notchStatusCapability = defineNativeCapability({
  bridge: {
    method: "status",
    namespace: "notch",
  },
  channel: "comma:notch:status",
  handler: {
    exportName: "NotchProvider",
    member: "status",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.status",
  input: z.void(),
  mock: {
    available: true,
    hasActivity: false,
    running: true,
  },
  output: notchStatusSchema,
  permission: "notch.status.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads local Notch helper status without Session state or authenticated transport.",
  webFallback: {
    available: false,
    reason: "Notch is unavailable in this runtime.",
  },
});

export const notchShowCapability = defineNativeCapability({
  bridge: {
    method: "show",
    namespace: "notch",
  },
  channel: "comma:notch:show",
  handler: {
    exportName: "NotchProvider",
    member: "show",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.show",
  input: notchScenePayloadSchema.optional(),
  mock: {
    payload: { method: "show" },
    type: "ack",
  },
  output: notchHostEventSchema,
  permission: "notch.show",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls local Notch presentation without Session state or authenticated transport.",
  webFallback: unavailableNotchEvent,
});

export const notchUpdateCapability = defineNativeCapability({
  bridge: {
    method: "update",
    namespace: "notch",
  },
  channel: "comma:notch:update",
  handler: {
    exportName: "NotchProvider",
    member: "update",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.update",
  input: notchScenePayloadSchema,
  mock: {
    payload: { method: "update" },
    type: "ack",
  },
  output: notchHostEventSchema,
  permission: "notch.update",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls local Notch presentation without Session state or authenticated transport.",
  webFallback: unavailableNotchEvent,
});

export const notchHideCapability = defineNativeCapability({
  bridge: {
    method: "hide",
    namespace: "notch",
  },
  channel: "comma:notch:hide",
  handler: {
    exportName: "NotchProvider",
    member: "hide",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.hide",
  input: z.void(),
  mock: {
    payload: { method: "hide" },
    type: "ack",
  },
  output: notchHostEventSchema,
  permission: "notch.hide",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls local Notch presentation without Session state or authenticated transport.",
  webFallback: unavailableNotchEvent,
});

export const notchOpenCapability = defineNativeCapability({
  bridge: {
    method: "open",
    namespace: "notch",
  },
  channel: "comma:notch:open",
  handler: {
    exportName: "NotchProvider",
    member: "open",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.open",
  input: z.void(),
  mock: {
    payload: { method: "open" },
    type: "ack",
  },
  output: notchHostEventSchema,
  permission: "notch.open",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls local Notch presentation without Session state or authenticated transport.",
  webFallback: unavailableNotchEvent,
});

export const notchCloseCapability = defineNativeCapability({
  bridge: {
    method: "close",
    namespace: "notch",
  },
  channel: "comma:notch:close",
  handler: {
    exportName: "NotchProvider",
    member: "close",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.close",
  input: z.void(),
  mock: {
    payload: { method: "close" },
    type: "ack",
  },
  output: notchHostEventSchema,
  permission: "notch.close",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls local Notch presentation without Session state or authenticated transport.",
  webFallback: unavailableNotchEvent,
});

export const notchToggleCapability = defineNativeCapability({
  bridge: {
    method: "toggle",
    namespace: "notch",
  },
  channel: "comma:notch:toggle",
  handler: {
    exportName: "NotchProvider",
    member: "toggle",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.toggle",
  input: z.void(),
  mock: {
    payload: { method: "toggle" },
    type: "ack",
  },
  output: notchHostEventSchema,
  permission: "notch.toggle",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls local Notch presentation without Session state or authenticated transport.",
  webFallback: unavailableNotchEvent,
});

export const notchPulseCapability = defineNativeCapability({
  bridge: {
    method: "pulse",
    namespace: "notch",
  },
  channel: "comma:notch:pulse",
  handler: {
    exportName: "NotchProvider",
    member: "pulse",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.pulse",
  input: z.void(),
  mock: {
    payload: { method: "pulse" },
    type: "ack",
  },
  output: notchHostEventSchema,
  permission: "notch.pulse",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls local Notch presentation without Session state or authenticated transport.",
  webFallback: unavailableNotchEvent,
});

export const notchPreviewCapability = defineNativeCapability({
  bridge: {
    method: "preview",
    namespace: "notch",
  },
  channel: "comma:notch:preview",
  handler: {
    exportName: "NotchProvider",
    member: "preview",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.preview",
  input: notchPreviewInputSchema,
  mock: {
    payload: { method: "preview" },
    type: "ack",
  },
  output: notchHostEventSchema,
  permission: "notch.preview",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls local Notch presentation without Session state or authenticated transport.",
  webFallback: unavailableNotchEvent,
});

export const notchStopCapability = defineNativeCapability({
  bridge: {
    method: "stop",
    namespace: "notch",
  },
  channel: "comma:notch:stop",
  handler: {
    exportName: "NotchProvider",
    member: "stop",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "notch",
  },
  id: "notch.stop",
  input: z.void(),
  mock: {
    payload: { method: "stop" },
    type: "ack",
  },
  output: notchHostEventSchema,
  permission: "notch.stop",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls local Notch presentation without Session state or authenticated transport.",
  webFallback: unavailableNotchEvent,
});

const surfaceListMock = {
  notch: notchStatusCapability.mock,
  panels: [],
  platform: nativeInfoCapability.mock,
  views: [],
  windows: [],
};

const surfaceListWebFallback = {
  notch: notchStatusCapability.webFallback,
  panels: [],
  platform: nativeInfoCapability.webFallback,
  views: [],
  windows: [],
};

export const surfacesStateCapability = defineNativeCapability({
  bridge: {
    method: "state",
    namespace: "surfaces",
  },
  channel: "comma:surfaces:state",
  handler: {
    exportName: "SurfaceListProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "surfaces",
  },
  id: "surfaces.state",
  input: z.void(),
  mock: surfaceListMock,
  output: surfaceListSchema,
  permission: "surfaces.state.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads local window, view, panel, and Notch topology without Session state.",
  webFallback: surfaceListWebFallback,
});

export const windowsCreateCapability = defineNativeCapability({
  bridge: {
    method: "create",
    namespace: "windows",
  },
  channel: "comma:windows:create",
  handler: {
    exportName: "WindowsProvider",
    member: "create",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "windows",
  },
  id: "windows.create",
  input: windowCreateInputSchema,
  mock: surfaceListMock,
  output: surfaceListSchema,
  permission: "windows.create",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Creates a local BrowserWindow surface without Session state or authenticated transport.",
  webFallback: surfaceListWebFallback,
});

export const windowsFocusCapability = defineNativeCapability({
  bridge: {
    method: "focus",
    namespace: "windows",
  },
  channel: "comma:windows:focus",
  handler: {
    exportName: "WindowsProvider",
    member: "focus",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "windows",
  },
  id: "windows.focus",
  input: windowTargetInputSchema,
  mock: surfaceListMock,
  output: surfaceListSchema,
  permission: "windows.focus",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Focuses a local BrowserWindow surface without Session state or authenticated transport.",
  webFallback: surfaceListWebFallback,
});

/**
 * Brings forward a screen window of the app's page: a computer's screen it opened with `window.open` under a
 * `comma-screen:` name (packages/app remote-screen/screenWindows.ts). Electron does not raise a window for the page's
 * own `focus()` of it.
 */
export const windowsFocusScreenCapability = defineNativeCapability({
  bridge: {
    method: "focusScreen",
    namespace: "windows",
  },
  channel: "comma:windows:focus-screen",
  handler: {
    exportName: "WindowsProvider",
    member: "focusScreen",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "windows",
  },
  id: "windows.focusScreen",
  input: z.object({ name: z.string().startsWith("comma-screen:").max(128) }).strict(),
  mock: { focused: false },
  output: z.object({ focused: z.boolean() }),
  permission: "windows.focus",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Brings a local screen window forward without Session state or authenticated transport.",
  webFallback: { focused: false },
});

export const windowsCloseCapability = defineNativeCapability({
  bridge: {
    method: "close",
    namespace: "windows",
  },
  channel: "comma:windows:close",
  handler: {
    exportName: "WindowsProvider",
    member: "close",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "windows",
  },
  id: "windows.close",
  input: windowTargetInputSchema,
  mock: surfaceListMock,
  output: surfaceListSchema,
  permission: "windows.close",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Closes a local BrowserWindow surface without Session state or authenticated transport.",
  webFallback: surfaceListWebFallback,
});

/**
 * One window finished a live resize. Emitted per window so the shell can settle
 * a layout the drag left mid-transition. macOS and Windows report the end of a
 * user resize; elsewhere (and on the web build) no event arrives and the shell
 * falls back to its own quiet-period timer.
 */
export const surfacesWindowResizeSettledEvent = defineNativeEvent({
  bridge: { method: "onWindowResizeSettled", namespace: "surfaces" },
  channel: "comma:surfaces:window-resize-settled",
  id: "surfaces.windowResizeSettled",
  mock: { height: 900, width: 1440 },
  payload: windowResizeSettledSchema,
  permission: surfacesStateCapability.permission,
  target: { type: "all" },
});

export interface WindowFullScreen {
  fullScreen: boolean;
}

export const windowFullScreenSchema = z
  .object({ fullScreen: z.boolean() })
  .strict() satisfies z.ZodType<WindowFullScreen>;

const windowNotFullScreen: WindowFullScreen = { fullScreen: false };

/**
 * Whether the caller's own window is full screen. macOS hides the traffic
 * lights there, so the window bar gives their slot back; the web build has no
 * window of its own and is never full screen here.
 */
export const surfacesWindowFullScreenCapability = defineNativeCapability({
  bridge: { method: "windowFullScreen", namespace: "surfaces" },
  channel: "comma:surfaces:window-full-screen",
  handler: {
    exportName: "SurfaceListProvider",
    member: "windowFullScreen",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "surfaces",
  },
  id: "surfaces.windowFullScreen",
  input: z.void(),
  mock: windowNotFullScreen,
  output: windowFullScreenSchema,
  permission: "surfaces.state.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the calling local window's full-screen state without Session state.",
  webFallback: windowNotFullScreen,
});

/** Emitted to one window as it enters or leaves full screen. */
export const surfacesWindowFullScreenChangedEvent = defineNativeEvent({
  channel: "comma:surfaces:window-full-screen-changed",
  id: "surfaces.windowFullScreen.changed",
  mock: windowNotFullScreen,
  payload: windowFullScreenSchema,
  permission: surfacesStateCapability.permission,
  target: { type: "all" },
});

export const surfacesWindowFullScreenStateLeaf = defineNativeState({
  bridge: { method: "windowFullScreen", namespace: "surfaces" },
  get: surfacesWindowFullScreenCapability,
  id: "surfaces.windowFullScreen",
  subscribe: surfacesWindowFullScreenChangedEvent,
});

export interface WindowMaximized {
  maximized: boolean;
}

export const windowMaximizedSchema = z
  .object({ maximized: z.boolean() })
  .strict() satisfies z.ZodType<WindowMaximized>;

const windowNotMaximized: WindowMaximized = { maximized: false };

/**
 * Whether the caller's own window is maximized. On Windows the window bar
 * draws the window buttons itself, and its maximize button shows restore while
 * the window fills the screen; the web build has no window of its own.
 */
export const surfacesWindowMaximizedCapability = defineNativeCapability({
  bridge: { method: "windowMaximized", namespace: "surfaces" },
  channel: "comma:surfaces:window-maximized",
  handler: {
    exportName: "SurfaceListProvider",
    member: "windowMaximized",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "surfaces",
  },
  id: "surfaces.windowMaximized",
  input: z.void(),
  mock: windowNotMaximized,
  output: windowMaximizedSchema,
  permission: "surfaces.state.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the calling local window's maximized state without Session state.",
  webFallback: windowNotMaximized,
});

/** Emitted to one window as it is maximized or restored. */
export const surfacesWindowMaximizedChangedEvent = defineNativeEvent({
  channel: "comma:surfaces:window-maximized-changed",
  id: "surfaces.windowMaximized.changed",
  mock: windowNotMaximized,
  payload: windowMaximizedSchema,
  permission: surfacesStateCapability.permission,
  target: { type: "all" },
});

export const surfacesWindowMaximizedStateLeaf = defineNativeState({
  bridge: { method: "windowMaximized", namespace: "surfaces" },
  get: surfacesWindowMaximizedCapability,
  id: "surfaces.windowMaximized",
  subscribe: surfacesWindowMaximizedChangedEvent,
});

export const windowControlActionSchema = z.enum([
  "minimize",
  "toggleMaximize",
  "close",
]);
export type WindowControlAction = z.output<typeof windowControlActionSchema>;

export const windowControlInputSchema = z
  .object({ action: windowControlActionSchema })
  .strict();
export type WindowControlInput = z.output<typeof windowControlInputSchema>;

/**
 * The window buttons the Windows window bar draws in place of the system's:
 * each acts on the caller's own window.
 */
export const surfacesWindowControlCapability = defineNativeCapability({
  bridge: { method: "windowControl", namespace: "surfaces" },
  channel: "comma:surfaces:window-control",
  handler: {
    exportName: "SurfaceListProvider",
    member: "windowControl",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "surfaces",
  },
  id: "surfaces.windowControl",
  input: windowControlInputSchema,
  mock: undefined,
  output: z.void(),
  permission: "surfaces.window.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Minimizes, maximizes or closes the calling local window without Session state.",
  webFallback: undefined,
});

export const onboardingPresentWindowInputSchema = z
  .object({ session: sessionProductLeaseSchema })
  .strict();
export type OnboardingPresentWindowInput = z.output<
  typeof onboardingPresentWindowInputSchema
>;

export const onboardingPresentWindowResultSchema = z
  .object({ presented: z.boolean() })
  .strict();
export type OnboardingPresentWindowResult = z.output<
  typeof onboardingPresentWindowResultSchema
>;

// A browser cannot draw over the desktop: the web keeps the onboarding as an
// overlay inside its own window.
const onboardingWindowNotPresented: OnboardingPresentWindowResult = {
  presented: false,
};

/**
 * Shows the first-launch onboarding in its own transparent window over the
 * whole display that holds the main window. Main binds it to the user of the
 * admitted session, closes it when that user signs out or another signs in, and
 * keeps one at a time: presenting again brings the open one to the front.
 * Closing it by hand (⌘W) records the onboarding as completed.
 */
export const onboardingPresentWindowCapability = defineNativeCapability({
  bridge: { method: "presentWindow", namespace: "onboarding" },
  channel: "comma:onboarding:present-window",
  handler: {
    exportName: "OnboardingWindowProvider",
    member: "presentWindow",
    module: "../../../apps/electron/src/main/onboarding-window",
    provider: "onboardingWindow",
  },
  id: "onboarding.presentWindow",
  input: onboardingPresentWindowInputSchema,
  mock: onboardingWindowNotPresented,
  output: onboardingPresentWindowResultSchema,
  permission: "onboarding.window.present",
  sessionAdmission: "required",
  webFallback: onboardingWindowNotPresented,
});

export const onboardingCloseWindowInputSchema = z.object({}).strict();
export type OnboardingCloseWindowInput = z.output<
  typeof onboardingCloseWindowInputSchema
>;

/**
 * The onboarding window ended with "Start chatting" and finished its exit
 * reveal. Main records the completion for the user it presented the window
 * to, closes it, and hands focus back to the main window, then tells the main
 * window of the hand-off (`onboarding.handoff`). A plugin authorization still
 * open goes on in the client core, which no window owns.
 */
export const onboardingCloseWindowCapability = defineNativeCapability({
  bridge: { method: "closeWindow", namespace: "onboarding" },
  channel: "comma:onboarding:close-window",
  handler: {
    exportName: "OnboardingWindowProvider",
    member: "closeWindow",
    module: "../../../apps/electron/src/main/onboarding-window",
    provider: "onboardingWindow",
  },
  id: "onboarding.closeWindow",
  input: onboardingCloseWindowInputSchema,
  mock: undefined,
  output: z.void(),
  permission: "onboarding.window.close",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Closes the local onboarding window after its exit; Main records completion for the user it bound at presentation.",
  webFallback: undefined,
});

export const onboardingWindowStateSchema = z.object({ open: z.boolean() }).strict();
export type OnboardingWindowState = z.output<typeof onboardingWindowStateSchema>;

const onboardingWindowClosed: OnboardingWindowState = { open: false };

/**
 * Whether the onboarding window is open over the main window, from the moment
 * Main creates it until its presentation ends. The main window's product
 * stands down for exactly that long, as it does under the in-window overlay:
 * its shortcuts and menu commands would act on surfaces the user cannot see.
 */
export const onboardingWindowCapability = defineNativeCapability({
  bridge: { method: "window", namespace: "onboarding" },
  channel: "comma:onboarding:window",
  handler: {
    exportName: "OnboardingWindowProvider",
    member: "window",
    module: "../../../apps/electron/src/main/onboarding-window",
    provider: "onboardingWindow",
  },
  id: "onboarding.window",
  input: z.void(),
  mock: onboardingWindowClosed,
  output: onboardingWindowStateSchema,
  permission: "onboarding.window.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads whether the local onboarding window is open, without Session state or authenticated transport.",
  webFallback: onboardingWindowClosed,
});

export const onboardingOutputVolumeSchema = z
  .object({ volume: z.number().min(0).max(1).nullable() })
  .strict();
export type OnboardingOutputVolume = z.output<typeof onboardingOutputVolumeSchema>;

// A browser cannot read the system's volume.
const onboardingOutputVolumeUnknown: OnboardingOutputVolume = { volume: null };

/**
 * The Mac's output volume, from 0 to 1, as the onboarding opens: its sound
 * plays quieter on a loud Mac. Null where it cannot be read (another
 * platform, an output that has no volume, or a read that failed).
 */
export const onboardingOutputVolumeCapability = defineNativeCapability({
  bridge: { method: "outputVolume", namespace: "onboarding" },
  channel: "comma:onboarding:output-volume",
  handler: {
    exportName: "OnboardingWindowProvider",
    member: "outputVolume",
    module: "../../../apps/electron/src/main/onboarding-window",
    provider: "onboardingWindow",
  },
  id: "onboarding.outputVolume",
  input: z.void(),
  mock: onboardingOutputVolumeUnknown,
  output: onboardingOutputVolumeSchema,
  permission: "onboarding.sound.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the local Mac's output volume for the onboarding's sound, without Session state or authenticated transport.",
  webFallback: onboardingOutputVolumeUnknown,
});

// Every window whose role may read it: the Router name shown there may have
// been changed by the onboarding, and is read again once it closes.
export const onboardingWindowChangedEvent = defineNativeEvent({
  channel: "comma:onboarding:window-changed",
  id: "onboarding.window.changed",
  mock: onboardingWindowClosed,
  payload: onboardingWindowStateSchema,
  permission: onboardingWindowCapability.permission,
  target: { type: "all" },
});

export const onboardingWindowStateLeaf = defineNativeState({
  bridge: { method: "window", namespace: "onboarding" },
  get: onboardingWindowCapability,
  id: "onboarding.window",
  subscribe: onboardingWindowChangedEvent,
});

/**
 * The onboarding window ended with "Start chatting" and has closed, after Main
 * gave the main window the focus back: Home focuses its composer.
 */
export const onboardingHandoffSchema = z.object({}).strict();
export type OnboardingHandoff = z.output<typeof onboardingHandoffSchema>;

export const onboardingHandoffEvent = defineNativeEvent({
  bridge: { method: "onHandoff", namespace: "onboarding" },
  channel: "comma:onboarding:handoff",
  id: "onboarding.handoff",
  mock: {},
  payload: onboardingHandoffSchema,
  permission: onboardingWindowCapability.permission,
  target: { type: "window", windowId: "win_main" },
});

export const clipboardReadTextResultSchema = z
  .object({
    text: z.string(),
  })
  .strict();

export type ClipboardReadTextResult = z.infer<typeof clipboardReadTextResultSchema>;

export const clipboardWriteTextInputSchema = z
  .object({
    text: z.string(),
    /** The same content as HTML, for an editor that pastes rich text; an editor that does not takes `text`. */
    html: z.string().max(4_000_000).optional(),
  })
  .strict();

export type ClipboardWriteTextInput = z.infer<typeof clipboardWriteTextInputSchema>;

export const clipboardWriteTextResultSchema = z
  .object({
    ok: z.literal(true),
  })
  .strict();

export type ClipboardWriteTextResult = z.infer<typeof clipboardWriteTextResultSchema>;

export const clipboardReadTextCapability = defineNativeCapability({
  bridge: {
    method: "readText",
    namespace: "clipboard",
  },
  channel: "comma:clipboard:read-text",
  handler: {
    exportName: "ClipboardProvider",
    member: "readText",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "clipboard",
  },
  id: "clipboard.readText",
  input: z.void(),
  mock: { text: "" },
  output: clipboardReadTextResultSchema,
  permission: "clipboard.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads plain text from the local operating-system clipboard without Session state or authenticated transport.",
  webFallback: { text: "" },
});

export const clipboardWriteTextCapability = defineNativeCapability({
  bridge: {
    method: "writeText",
    namespace: "clipboard",
  },
  channel: "comma:clipboard:write-text",
  handler: {
    exportName: "ClipboardProvider",
    member: "writeText",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "clipboard",
  },
  id: "clipboard.writeText",
  input: clipboardWriteTextInputSchema,
  mock: { ok: true },
  output: clipboardWriteTextResultSchema,
  permission: "clipboard.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Writes plain text, and the same content as HTML when given, to the local operating-system clipboard without Session state or authenticated transport.",
  webFallback: { ok: true },
});

/** The clipboard takes PNG; the renderer redraws anything else before this. */
const clipboardImagePngSchema = z.custom<Uint8Array>(
  (value) =>
    value instanceof Uint8Array &&
    value.byteLength > 0 &&
    value.byteLength <= chatImagePreviewMaxBytes,
  "Expected a PNG byte array no larger than 8 MiB."
);

export const clipboardReadImageResultSchema = z
  .object({
    pngImage: z
      .custom<Uint8Array>(
        (value) =>
          value instanceof Uint8Array &&
          value.byteLength > 0 &&
          value.byteLength <= chatAttachmentUploadMaxBytes,
        "Expected PNG bytes within the attachment upload limit."
      )
      .nullable(),
  })
  .strict();

export type ClipboardReadImageResult = z.infer<typeof clipboardReadImageResultSchema>;

export const clipboardReadImageCapability = defineNativeCapability({
  bridge: { method: "readImage", namespace: "clipboard" },
  channel: "comma:clipboard:read-image",
  handler: {
    exportName: "ClipboardProvider",
    member: "readImage",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "clipboard",
  },
  id: "clipboard.readImage",
  input: z.void(),
  mock: { pngImage: null },
  output: clipboardReadImageResultSchema,
  payloadClass: "binary",
  permission: "clipboard.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads an image from the local operating-system clipboard without Session state or authenticated transport.",
  webFallback: { pngImage: null },
});

export const clipboardWriteImageInputSchema = z
  .object({
    pngImage: clipboardImagePngSchema,
  })
  .strict();

export type ClipboardWriteImageInput = z.infer<typeof clipboardWriteImageInputSchema>;

export const clipboardWriteImageResultSchema = z.discriminatedUnion("status", [
  z.object({ status: z.literal("copied") }).strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);

export type ClipboardWriteImageResult = z.infer<typeof clipboardWriteImageResultSchema>;

const unavailableClipboardWriteImageResult: ClipboardWriteImageResult = {
  status: "unavailable",
};

export const clipboardWriteImageCapability = defineNativeCapability({
  bridge: {
    method: "writeImage",
    namespace: "clipboard",
  },
  channel: "comma:clipboard:write-image",
  handler: {
    exportName: "ClipboardProvider",
    member: "writeImage",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "clipboard",
  },
  id: "clipboard.writeImage",
  input: clipboardWriteImageInputSchema,
  mock: unavailableClipboardWriteImageResult,
  output: clipboardWriteImageResultSchema,
  payloadClass: "binary",
  permission: "clipboard.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Writes renderer-resolved image bytes to the local operating-system clipboard without Session state or authenticated transport.",
  webFallback: unavailableClipboardWriteImageResult,
});

export const shellOpenExternalInputSchema = z
  .object({
    url: z
      .string()
      .min(1)
      .max(8_192)
      .url()
      .refine(
        (value) =>
          /^https?:\/\//i.test(value) ||
          /^sms:(?:[a-z0-9+_.@-]|%40|%2b)+&body=(?:[a-z0-9_.~-]|%[0-9a-f]{2})*$/i.test(
            value
          ) ||
          /^mailto:[a-z0-9+_.-]+@[a-z0-9.-]+(?:\?subject=(?:[a-z0-9_.~!'()*-]|%[0-9a-f]{2})*(?:&body=(?:[a-z0-9_.~!'()*-]|%[0-9a-f]{2})*)?)?$/i.test(
            value
          ),
        "External URLs must use http, https, or a single-recipient SMS or mail compose link."
      ),
  })
  .strict();

export type ShellOpenExternalInput = z.infer<typeof shellOpenExternalInputSchema>;

export const shellOpenExternalResultSchema = z
  .object({
    ok: z.literal(true),
  })
  .strict();

export type ShellOpenExternalResult = z.infer<typeof shellOpenExternalResultSchema>;

export const shellOpenExternalCapability = defineNativeCapability({
  bridge: {
    method: "openExternal",
    namespace: "shell",
  },
  channel: "comma:shell:open-external",
  handler: {
    exportName: "ShellProvider",
    member: "openExternal",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "shell",
  },
  id: "shell.openExternal",
  input: shellOpenExternalInputSchema,
  mock: { ok: true },
  output: shellOpenExternalResultSchema,
  permission: "shell.open-external",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens an http(s) URL or SMS or mail compose link in its operating-system application without Session state or authenticated transport.",
  webFallback: { ok: true },
});

/**
 * A saved download crosses the bridge once, as one bounded payload. The
 * renderer already holds the file because it resolved the source through its
 * own authenticated transport; Main owns the Downloads directory and every
 * host path derived from it. Anything larger than this bound needs a streaming
 * leaf rather than a wider control payload.
 */
export const fileDownloadMaxBytes = chatAttachmentDownloadMaxBytes;
/**
 * Keeps the sender-owned display name inside a safe response-header and IPC
 * envelope. Electron Main still owns path sanitation and the shorter on-disk
 * name; this bound only rejects payloads outside the server's public contract.
 */
export const fileDownloadMaxFileNameBytes = chatAttachmentDownloadMaxFileNameBytes;

const utf8ByteLength = (value: string) => {
  let size = 0;
  for (const character of value) {
    const codePoint = character.codePointAt(0) ?? 0;
    size +=
      codePoint <= 0x7f ? 1 : codePoint <= 0x7ff ? 2 : codePoint <= 0xffff ? 3 : 4;
  }
  return size;
};

export const fileDownloadRefPattern = /^dnl1_[A-Za-z0-9_-]{43}$/;

const fileDownloadContentSchema = z.custom<Uint8Array>(
  (value) => value instanceof Uint8Array && value.byteLength <= fileDownloadMaxBytes,
  `Expected a saved-download byte array no larger than ${fileDownloadMaxBytes} bytes.`
);

const fileDownloadFileNameSchema = z
  .string()
  .trim()
  .min(1)
  .max(fileDownloadMaxFileNameBytes)
  .refine(
    (value) => utf8ByteLength(value) <= fileDownloadMaxFileNameBytes,
    `Expected a saved-download name no larger than ${fileDownloadMaxFileNameBytes} UTF-8 bytes.`
  );

const fileDownloadRelativeDirSchema = z.string().trim().min(1).max(2048);

export const filesSaveDownloadInputSchema = z
  .object({
    content: fileDownloadContentSchema,
    fileName: fileDownloadFileNameSchema,
    relativeDir: fileDownloadRelativeDirSchema.optional(),
  })
  .strict();

export type FilesSaveDownloadInput = z.infer<typeof filesSaveDownloadInputSchema>;

export const filesSaveDownloadResultSchema = z.discriminatedUnion("status", [
  z
    .object({
      /** The name the file actually landed under, after collision suffixing. */
      fileName: z.string().min(1).max(255),
      downloadRef: z.string().regex(fileDownloadRefPattern),
      status: z.literal("saved"),
    })
    .strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);

export type FilesSaveDownloadResult = z.infer<typeof filesSaveDownloadResultSchema>;

const unavailableFilesSaveDownloadResult: FilesSaveDownloadResult = {
  status: "unavailable",
};

export const filesSaveDownloadCapability = defineNativeCapability({
  bridge: { method: "saveDownload", namespace: "files" },
  channel: "comma:files:save-download",
  handler: {
    exportName: "FilesProvider",
    member: "saveDownload",
    module: "../../../apps/electron/src/main/modules/files/downloads",
    provider: "files",
  },
  id: "files.saveDownload",
  input: filesSaveDownloadInputSchema,
  mock: unavailableFilesSaveDownloadResult,
  output: filesSaveDownloadResultSchema,
  payloadClass: "binary",
  permission: "files.download",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Writes renderer-resolved file content to the operating-system Downloads directory without Session state or authenticated transport.",
  webFallback: unavailableFilesSaveDownloadResult,
});

export const filesDownloadRefInputSchema = z
  .object({
    downloadRef: z.string().regex(fileDownloadRefPattern),
  })
  .strict();

export type FilesDownloadRefInput = z.infer<typeof filesDownloadRefInputSchema>;

export const fileOpenApplicationMaxCount = 32;
export const fileOpenApplicationIdPattern = /^fap1_[A-Za-z0-9_-]{43}$/;

export const filesOpenApplicationSchema = z
  .object({
    id: z.string().regex(fileOpenApplicationIdPattern),
    name: z.string().min(1).max(256),
    iconDataUrl: z
      .string()
      .max(16_384)
      .regex(/^data:image\/png;base64,[A-Za-z0-9+/]+=*$/)
      .optional(),
    isDefault: z.boolean(),
  })
  .strict();

export type FilesOpenApplication = z.infer<typeof filesOpenApplicationSchema>;

export const filesListOpenApplicationsInputSchema = z
  .object({ fileName: fileDownloadFileNameSchema })
  .strict();

export type FilesListOpenApplicationsInput = z.infer<
  typeof filesListOpenApplicationsInputSchema
>;

export const filesListOpenApplicationsResultSchema = z.discriminatedUnion("status", [
  z
    .object({
      applications: z
        .array(filesOpenApplicationSchema)
        .max(fileOpenApplicationMaxCount),
      status: z.literal("available"),
    })
    .strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);

export type FilesListOpenApplicationsResult = z.infer<
  typeof filesListOpenApplicationsResultSchema
>;

const unavailableFilesListOpenApplicationsResult: FilesListOpenApplicationsResult = {
  status: "unavailable",
};

export const filesListOpenApplicationsCapability = defineNativeCapability({
  bridge: { method: "listOpenApplications", namespace: "files" },
  channel: "comma:files:list-open-applications",
  handler: {
    exportName: "FilesProvider",
    member: "listOpenApplications",
    module: "../../../apps/electron/src/main/modules/files/downloads",
    provider: "files",
  },
  id: "files.listOpenApplications",
  input: filesListOpenApplicationsInputSchema,
  mock: unavailableFilesListOpenApplicationsResult,
  output: filesListOpenApplicationsResultSchema,
  payloadClass: "binary",
  permission: "files.open",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Lists operating-system applications associated with a file type without reading file content, Session state, or authenticated transport.",
  webFallback: unavailableFilesListOpenApplicationsResult,
});

export const filesCopyDownloadResultSchema = z.discriminatedUnion("status", [
  z.object({ status: z.literal("copied") }).strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);
export type FilesCopyDownloadResult = z.infer<typeof filesCopyDownloadResultSchema>;
const unavailableFilesCopyDownloadResult: FilesCopyDownloadResult = {
  status: "unavailable",
};
export const filesCopyDownloadCapability = defineNativeCapability({
  bridge: { method: "copyDownload", namespace: "files" },
  channel: "comma:files:copy-download",
  handler: {
    exportName: "FilesProvider",
    member: "copyDownload",
    module: "../../../apps/electron/src/main/modules/files/downloads",
    provider: "files",
  },
  id: "files.copyDownload",
  input: filesDownloadRefInputSchema,
  mock: unavailableFilesCopyDownloadResult,
  output: filesCopyDownloadResultSchema,
  permission: "clipboard.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Copies a file this process already saved to the operating-system clipboard without Session state or authenticated transport.",
  webFallback: unavailableFilesCopyDownloadResult,
});

export const filesOpenDownloadInputSchema = filesDownloadRefInputSchema.extend({
  applicationId: z.string().regex(fileOpenApplicationIdPattern).optional(),
});

export type FilesOpenDownloadInput = z.infer<typeof filesOpenDownloadInputSchema>;

export const filesRevealDownloadResultSchema = z.discriminatedUnion("status", [
  z.object({ status: z.literal("revealed") }).strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);

export type FilesRevealDownloadResult = z.infer<typeof filesRevealDownloadResultSchema>;

const unavailableFilesRevealDownloadResult: FilesRevealDownloadResult = {
  status: "unavailable",
};

export const filesRevealDownloadCapability = defineNativeCapability({
  bridge: { method: "revealDownload", namespace: "files" },
  channel: "comma:files:reveal-download",
  handler: {
    exportName: "FilesProvider",
    member: "revealDownload",
    module: "../../../apps/electron/src/main/modules/files/downloads",
    provider: "files",
  },
  id: "files.revealDownload",
  input: filesDownloadRefInputSchema,
  mock: unavailableFilesRevealDownloadResult,
  output: filesRevealDownloadResultSchema,
  permission: "files.reveal",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Selects a file this process already saved in the operating-system file manager without Session state or authenticated transport.",
  webFallback: unavailableFilesRevealDownloadResult,
});

export const filesOpenDownloadResultSchema = z.discriminatedUnion("status", [
  z.object({ status: z.literal("opened") }).strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);

export type FilesOpenDownloadResult = z.infer<typeof filesOpenDownloadResultSchema>;

const unavailableFilesOpenDownloadResult: FilesOpenDownloadResult = {
  status: "unavailable",
};

export const filesOpenDownloadCapability = defineNativeCapability({
  bridge: { method: "openDownload", namespace: "files" },
  channel: "comma:files:open-download",
  handler: {
    exportName: "FilesProvider",
    member: "openDownload",
    module: "../../../apps/electron/src/main/modules/files/downloads",
    provider: "files",
  },
  id: "files.openDownload",
  input: filesOpenDownloadInputSchema,
  mock: unavailableFilesOpenDownloadResult,
  output: filesOpenDownloadResultSchema,
  permission: "files.open",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Hands a file this process already saved to its default application or an explicitly selected operating-system-associated application without Session state or authenticated transport.",
  webFallback: unavailableFilesOpenDownloadResult,
});

export const unavailableBrowserSidebarState = browserSidebarStateSchema.parse({
  active: false,
  available: false,
  reason: "Browser sidebar is unavailable in this runtime.",
});

export const browserSidebarOpenCapability = defineNativeCapability({
  bridge: {
    method: "open",
    namespace: "browserSidebar",
  },
  channel: "comma:browser-sidebar:open",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "open",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.open",
  input: browserSidebarOpenInputSchema,
  mock: unavailableBrowserSidebarState,
  output: browserSidebarStateSchema,
  permission: "browser-sidebar.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Controls a sandboxed local WebContentsView owned by the current caller window without reading Session state or authenticated transport.",
  webFallback: unavailableBrowserSidebarState,
});

export const browserSidebarUpdateCapability = defineNativeCapability({
  bridge: {
    method: "update",
    namespace: "browserSidebar",
  },
  channel: "comma:browser-sidebar:update",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "update",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.update",
  input: browserSidebarUpdateInputSchema,
  mock: unavailableBrowserSidebarState,
  output: browserSidebarStateSchema,
  permission: "browser-sidebar.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Updates a sandboxed local WebContentsView owned by the current caller window without reading Session state or authenticated transport.",
  webFallback: unavailableBrowserSidebarState,
});

const unavailableBrowserSidebarCapture: BrowserSidebarCaptureResult = {
  status: "unavailable",
};

export const browserSidebarCaptureCapability = defineNativeCapability({
  bridge: {
    method: "capture",
    namespace: "browserSidebar",
  },
  channel: "comma:browser-sidebar:capture",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "capture",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.capture",
  input: browserSidebarCaptureInputSchema,
  mock: unavailableBrowserSidebarCapture,
  output: browserSidebarCaptureResultSchema,
  payloadClass: "binary",
  permission: "browser-sidebar.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Captures one frame of a sandboxed local WebContentsView owned by the current caller window without reading Session state or authenticated transport.",
  webFallback: unavailableBrowserSidebarCapture,
});

export const browserSidebarNavigateCapability = defineNativeCapability({
  bridge: {
    method: "navigate",
    namespace: "browserSidebar",
  },
  channel: "comma:browser-sidebar:navigate",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "navigate",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.navigate",
  input: browserSidebarNavigateInputSchema,
  mock: unavailableBrowserSidebarState,
  output: browserSidebarStateSchema,
  permission: "browser-sidebar.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Navigates a sandboxed local WebContentsView owned by the current caller window without reading Session state or authenticated transport.",
  webFallback: unavailableBrowserSidebarState,
});

export const browserSidebarCloseCapability = defineNativeCapability({
  bridge: {
    method: "close",
    namespace: "browserSidebar",
  },
  channel: "comma:browser-sidebar:close",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "close",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.close",
  input: browserSidebarCloseInputSchema,
  mock: unavailableBrowserSidebarState,
  output: browserSidebarStateSchema,
  permission: "browser-sidebar.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Closes a sandboxed local WebContentsView owned by the current caller window without reading Session state or authenticated transport.",
  webFallback: unavailableBrowserSidebarState,
});

export const browserSidebarDismissPasskeyCapability = defineNativeCapability({
  bridge: {
    method: "dismissPasskey",
    namespace: "browserSidebar",
  },
  channel: "comma:browser-sidebar:dismiss-passkey",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "dismissPasskey",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.dismissPasskey",
  input: browserSidebarCloseInputSchema,
  mock: unavailableBrowserSidebarState,
  output: browserSidebarStateSchema,
  permission: "browser-sidebar.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Cancels the phone passkey request of a sandboxed browser tab owned by the caller window. The page receives the error a browser gives when the user dismisses its passkey dialog.",
  webFallback: unavailableBrowserSidebarState,
});

export const browserSidebarSetAgentControlCapability = defineNativeCapability({
  bridge: {
    method: "setAgentControl",
    namespace: "browserSidebar",
  },
  channel: "comma:browser-sidebar:set-agent-control",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "setAgentControl",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.setAgentControl",
  input: browserSidebarSetAgentControlInputSchema,
  mock: unavailableBrowserSidebarState,
  output: browserSidebarStateSchema,
  permission: "browser-sidebar.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Lets the person take or return manual control of a sandboxed local browser tab owned by the caller window while an agent is operating on it.",
  webFallback: unavailableBrowserSidebarState,
});

export const browserSidebarInspectCapability = defineNativeCapability({
  bridge: {
    method: "inspect",
    namespace: "browserSidebar",
  },
  channel: "comma:browser-sidebar:inspect",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "inspect",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.inspect",
  input: browserSidebarInspectInputSchema,
  mock: { status: "cancelled" },
  output: browserSidebarInspectResultSchema,
  // The selection carries the element's screenshot.
  payloadClass: "binary",
  permission: "browser-sidebar.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Selects bounded public DOM context from a sandboxed local WebContentsView owned by the current caller window without reading Session state or authenticated transport.",
  webFallback: {
    reason: "Browser element inspection is unavailable in this runtime.",
    status: "unavailable",
  },
});

export const browserSitePermissionsInputSchema = browserSidebarCloseInputSchema.extend({
  anchor: browserSidebarBoundsSchema.optional(),
});
export type BrowserSitePermissionsInput = z.infer<
  typeof browserSitePermissionsInputSchema
>;
/** Page actions in the browser page menu that the caller window performs. */
export const browserPageMenuItemSchema = z.enum(["import-sign-ins", "open-external"]);
export type BrowserPageMenuItem = z.infer<typeof browserPageMenuItemSchema>;
/** How long a closed panel takes to go back to its label. Main keeps the window up for it. */
export const pointToAskCloseMs = 240;
// The window gets only what it draws. Main keeps the selection, file and Home identities.
const pointToAskView = z.object({
  selection: z.number(),
  mode: z.enum(["picking", "panel"]),
  bridgeOwned: z.boolean().optional(),
  originX: z.number(),
  originY: z.number(),
  /** The panel's near corner, whether it grows up from there, and the limits it stays in. */
  anchor: z
    .object({
      x: z.number(),
      y: z.number(),
      up: z.boolean(),
      top: z.number(),
      bottom: z.number(),
    })
    .optional(),
  bounds: z
    .object({ x: z.number(), y: z.number(), w: z.number(), h: z.number() })
    .optional(),
  bundleId: z.string().optional(),
  appIcon: z.string().startsWith("data:image/png;base64,").optional(),
  appName: z.string(),
  summary: z.string(),
  protectedTarget: z.boolean(),
  editableTarget: z
    .object({
      mode: z.enum(["replace", "insert"]),
    })
    .optional(),
  fillBack: z
    .object({
      messageId: z.string().min(1),
      status: z.enum(["filling", "filled", "failed"]),
      error: z
        .enum([
          "locked",
          "no_accessibility",
          "protected_target",
          "app_not_found",
          "app_not_frontmost",
          "window_changed",
          "target_not_editable",
          "clipboard_sensitive",
          "clipboard_too_large",
          "clipboard_changed",
          "write_failed",
          "paste_failed",
        ])
        .optional(),
    })
    .optional(),
  regionNotice: z
    .enum(["no_screen_recording", "occluded", "protected", "capture_failed"])
    .optional(),
  status: z.enum([
    "ready",
    "sending",
    "streaming",
    "answered",
    "mixed_pending",
    "mixed_done",
    "missing_source",
    "error",
  ]),
  draftText: z.string(),
  activitySummary: z.string().optional(),
  messages: z.array(
    z.object({ role: z.enum(["assistant", "user"]), text: z.string(), id: z.string() })
  ),
});
export type PointToAskView = z.infer<typeof pointToAskView>;
const pointToAskAction = z.union([
  z.object({ action: z.literal("interactive"), value: z.boolean() }).strict(),
  z
    .object({ action: z.enum(["ready", "paint", "cancel", "retry", "openMain"]) })
    .strict(),
  z
    .object({ action: z.enum(["hover", "select"]), x: z.number(), y: z.number() })
    .strict(),
  z
    .object({
      action: z.literal("selectRegion"),
      x: z.number(),
      y: z.number(),
      w: z.number().min(12),
      h: z.number().min(12),
    })
    .strict(),
  z.object({ action: z.literal("submit"), text: z.string().min(1) }).strict(),
  z.object({ action: z.literal("fillBack"), messageId: z.string().min(1) }).strict(),
]);
export type PointToAskAction = z.infer<typeof pointToAskAction>;
export const pointToAskActCapability = defineNativeCapability({
  id: "pointToAsk.act",
  bridge: { namespace: "pointToAsk", method: "act" },
  channel: "comma:point-to-ask:act",
  permission: "point-to-ask.control",
  handler: {
    exportName: "PointToAskProvider",
    member: "act",
    provider: "pointToAsk",
    module: "../../../apps/electron/src/main/point-to-ask",
  },
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Only the selection window can act. Main checks the active workspace and admits Home calls under the current session.",
  input: z.object({ selection: z.number(), command: pointToAskAction }).strict(),
  output: z.void(),
  mock: undefined,
  webFallback: undefined,
});
export const pointToAskAppIconCapability = defineNativeCapability({
  id: "pointToAsk.appIcon",
  bridge: { namespace: "pointToAsk", method: "appIcon" },
  channel: "comma:point-to-ask:app-icon",
  permission: "point-to-ask.read",
  handler: {
    exportName: "PointToAskProvider",
    member: "appIcon",
    provider: "pointToAsk",
    module: "../../../apps/electron/src/main/point-to-ask",
  },
  payloadClass: "binary",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the public OS icon of a local desktop app bundle on demand; no Session data.",
  input: z
    .object({ bundleId: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/) })
    .strict(),
  output: z.string().startsWith("data:image/png;base64,").max(90_000).nullable(),
  mock: null,
  webFallback: null,
});
const pointToAskDictationAudioSchema = z.custom<Uint8Array>(
  (v) =>
    v instanceof Uint8Array && v.byteLength > 0 && v.byteLength <= 16 * 1024 * 1024,
  "Dictation audio payload up to 16 MiB"
);
export const pointToAskDictationTicketCapability = defineNativeCapability({
  id: "pointToAsk.dictationTicket",
  bridge: { namespace: "pointToAsk", method: "dictationTicket" },
  channel: "comma:point-to-ask:dictation-ticket",
  permission: "point-to-ask.control",
  handler: {
    exportName: "PointToAskProvider",
    member: "dictationTicket",
    provider: "pointToAsk",
    module: "../../../apps/electron/src/main/point-to-ask",
  },
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Point-to-Ask gates dictation on active selection and scope.",
  input: z.void(),
  output: z.object({ ticket: z.string(), url: z.string() }).nullable(),
  mock: null,
  webFallback: null,
});
export const pointToAskTranscribeDictationCapability = defineNativeCapability({
  id: "pointToAsk.transcribeDictation",
  bridge: { namespace: "pointToAsk", method: "transcribeDictation" },
  channel: "comma:point-to-ask:transcribe-dictation",
  permission: "point-to-ask.control",
  handler: {
    exportName: "PointToAskProvider",
    member: "transcribeDictation",
    provider: "pointToAsk",
    module: "../../../apps/electron/src/main/point-to-ask",
  },
  payloadClass: "binary",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Point-to-Ask gates dictation on active selection and scope.",
  input: z.object({ audio: pointToAskDictationAudioSchema }).strict(),
  output: z.object({ transcript: z.string() }),
  mock: { transcript: "" },
  webFallback: { transcript: "" },
});
export const pointToAskChangedEvent = defineNativeEvent({
  id: "pointToAsk.changed",
  bridge: { namespace: "pointToAsk", method: "onChanged" },
  channel: "comma:point-to-ask:changed",
  permission: "point-to-ask.control",
  target: { type: "window", windowId: "point-to-ask" },
  payload: pointToAskView.nullable(),
  mock: {
    selection: 0,
    mode: "picking",
    originX: 0,
    originY: 0,
    appName: "",
    summary: "",
    protectedTarget: false,
    status: "ready",
    draftText: "",
    messages: [],
  },
});

export const sitePermissionMenuSnapshotSchema = z
  .object({
    /** The website's permissions; null when the page is not an HTTPS site. */
    site: z
      .object({
        origin: z.string(),
        choices: z
          .object({
            microphone: z.enum(["ask", "allow", "block"]),
            camera: z.enum(["ask", "allow", "block"]),
          })
          .strict(),
      })
      .strict()
      .nullable(),
    systemSettings: z.boolean(),
  })
  .strict();
export type SitePermissionMenuSnapshot = z.infer<
  typeof sitePermissionMenuSnapshotSchema
>;
export const sitePermissionMenuStateSchema = z
  .object({
    generation: z.number().int().nonnegative(),
    revision: z.number().int().nonnegative(),
    menu: sitePermissionMenuSnapshotSchema.nullable(),
  })
  .strict();
export type SitePermissionMenuState = z.infer<typeof sitePermissionMenuStateSchema>;
export const emptySitePermissionMenuState: SitePermissionMenuState = {
  generation: 0,
  revision: 0,
  menu: null,
};
export const sitePermissionMenuActionSchema = z.discriminatedUnion("action", [
  z
    .object({
      action: z.literal("change"),
      generation: z.number().int().positive(),
      media: z.enum(["microphone", "camera"]),
      value: z.enum(["ask", "allow", "block"]),
    })
    .strict(),
  z
    .object({
      action: z.literal("system-settings"),
      generation: z.number().int().positive(),
      media: z.enum(["microphone", "camera"]),
    })
    .strict(),
  z
    .object({
      action: z.literal("pick"),
      generation: z.number().int().positive(),
      item: browserPageMenuItemSchema,
    })
    .strict(),
  z
    .object({
      action: z.literal("present"),
      generation: z.number().int().positive(),
      /** The rendered menu's full height in CSS pixels; the window takes it. */
      height: z.number().nonnegative().finite(),
    })
    .strict(),
  z
    .object({
      action: z.enum(["reset", "reload", "close"]),
      generation: z.number().int().positive(),
    })
    .strict(),
]);
export type SitePermissionMenuAction = z.infer<typeof sitePermissionMenuActionSchema>;
export const sitePermissionMenuStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "sitePermissionMenu" },
  channel: "comma:site-permission-menu:state",
  handler: {
    exportName: "SitePermissionMenuProvider",
    member: "read",
    module: "../../../apps/electron/src/main/site-permission-menu-window",
    provider: "sitePermissionMenu",
  },
  id: "sitePermissionMenu.state",
  input: z.void(),
  output: sitePermissionMenuStateSchema,
  permission: "site-permission-menu.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the Main-owned website menu only from its current dedicated renderer.",
  mock: emptySitePermissionMenuState,
  webFallback: emptySitePermissionMenuState,
});
export const sitePermissionMenuChangedEvent = defineNativeEvent({
  bridge: { method: "onChanged", namespace: "sitePermissionMenu" },
  channel: "comma:site-permission-menu:changed",
  id: "sitePermissionMenu.changed",
  payload: sitePermissionMenuStateSchema,
  mock: emptySitePermissionMenuState,
  permission: "site-permission-menu.control",
  target: { type: "all" },
});
export const sitePermissionMenuStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "sitePermissionMenu" },
  get: sitePermissionMenuStateCapability,
  subscribe: sitePermissionMenuChangedEvent,
  id: "sitePermissionMenu.state",
});
export const sitePermissionMenuActCapability = defineNativeCapability({
  bridge: { method: "act", namespace: "sitePermissionMenu" },
  channel: "comma:site-permission-menu:act",
  handler: {
    exportName: "SitePermissionMenuProvider",
    member: "act",
    module: "../../../apps/electron/src/main/site-permission-menu-window",
    provider: "sitePermissionMenu",
  },
  id: "sitePermissionMenu.act",
  input: sitePermissionMenuActionSchema,
  output: z.void(),
  permission: "site-permission-menu.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Applies a user choice from the active trusted menu; Main binds the website and callbacks to its live document.",
  mock: undefined,
  webFallback: undefined,
});

export const browserSidebarShowPermissionsCapability = defineNativeCapability({
  bridge: { method: "showPermissions", namespace: "browserSidebar" },
  channel: "comma:browser-sidebar:show-permissions",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "showPermissions",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.showPermissions",
  input: browserSitePermissionsInputSchema,
  output: z
    .object({
      status: z.enum(["opened", "unavailable"]),
      reason: z.string().optional(),
      /** The page action chosen in the menu, for the caller window to perform. */
      picked: browserPageMenuItemSchema.optional(),
    })
    .strict(),
  permission: "browser-sidebar.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Shows Main-owned website permissions for a sandboxed browser tab owned by the caller window. The renderer cannot choose an origin or grant access.",
  mock: { status: "unavailable" },
  webFallback: {
    status: "unavailable",
    reason: "Website permissions require the desktop app.",
  },
});

// Chromium browsers on this Mac whose cookies the browser sidebar can import.
export const browserImportSourceIds = [
  "chrome",
  "arc",
  "brave",
  "edge",
  "dia",
  "comet",
] as const;
export const browserImportSourceSchema = z.enum(browserImportSourceIds);
export type BrowserImportSource = z.infer<typeof browserImportSourceSchema>;

export const browserImportProfileSchema = z
  .object({
    source: browserImportSourceSchema,
    appName: z.string().max(64),
    profileDirectory: z.string().min(1).max(128),
    profileName: z.string().max(256),
    userName: z.string().max(256).optional(),
    // The browser's app icon as a PNG data URL, when the app is installed.
    icon: z
      .string()
      .max(64 * 1024)
      .regex(/^data:image\/png;base64,[A-Za-z0-9+/]+=*$/u)
      .optional(),
    // `permission-required`: macOS refused to let Comma read the profile.
    status: z.enum(["ready", "permission-required"]),
  })
  .strict();
export type BrowserImportProfile = z.infer<typeof browserImportProfileSchema>;

export const browserImportProfilesSchema = z
  .object({ profiles: z.array(browserImportProfileSchema).max(64) })
  .strict();
export type BrowserImportProfiles = z.infer<typeof browserImportProfilesSchema>;

// One profile of one browser. The folder is one directory name in the browser
// data folder, such as `Default`.
export const browserImportProfileRefSchema = z
  .object({
    source: browserImportSourceSchema,
    profileDirectory: z
      .string()
      .min(1)
      .max(128)
      .regex(/^(?!\.\.?$)[^/\\]+$/u),
  })
  .strict();
export type BrowserImportProfileRef = z.infer<typeof browserImportProfileRefSchema>;

// The profiles to import. For each site, the profile that used it most
// recently provides all of its cookies.
export const browserCookieImportInputSchema = z
  .object({ profiles: z.array(browserImportProfileRefSchema).min(1).max(64) })
  .strict();
export type BrowserCookieImportInput = z.infer<typeof browserCookieImportInputSchema>;

const browserCookieImportCount = z.number().int().nonnegative();
// Why a profile was not imported.
const browserCookieImportFailureSchema = z.enum([
  "failed",
  "keychain-denied",
  "not-found",
  "permission-required",
]);
export const browserCookieImportResultSchema = z.discriminatedUnion("status", [
  z
    .object({
      status: z.literal("imported"),
      imported: browserCookieImportCount,
      // Sites that got at least one cookie, and sites where the sidebar kept
      // its own different cookies and got none.
      importedSites: browserCookieImportCount,
      keptSites: browserCookieImportCount,
      // Sites whose cookies the sidebar already has with the same values, and
      // the number of those cookies.
      unchangedSites: browserCookieImportCount,
      unchanged: browserCookieImportCount,
      skippedExisting: browserCookieImportCount,
      skippedExpired: browserCookieImportCount,
      skippedUnsupported: browserCookieImportCount,
      failed: browserCookieImportCount,
      // The same site counts for each profile that was read, in the order
      // selected. Each site counts under the profile that provided it.
      profiles: z
        .array(
          z
            .object({
              source: browserImportSourceSchema,
              profileDirectory: browserImportProfileRefSchema.shape.profileDirectory,
              importedSites: browserCookieImportCount,
              keptSites: browserCookieImportCount,
              unchangedSites: browserCookieImportCount,
            })
            .strict()
        )
        .max(64),
      // Selected profiles that could not be read.
      unread: z
        .array(
          z
            .object({
              source: browserImportSourceSchema,
              profileDirectory: browserImportProfileRefSchema.shape.profileDirectory,
              status: browserCookieImportFailureSchema,
            })
            .strict()
        )
        .max(64),
    })
    .strict(),
  z
    .object({
      status: z.union([
        browserCookieImportFailureSchema,
        z.enum(["busy", "unavailable"]),
      ]),
    })
    .strict(),
]);
export type BrowserCookieImportResult = z.infer<typeof browserCookieImportResultSchema>;

export const browserSidebarListImportProfilesCapability = defineNativeCapability({
  bridge: { method: "listImportProfiles", namespace: "browserSidebar" },
  channel: "comma:browser-sidebar:list-import-profiles",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "listImportProfiles",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.listImportProfiles",
  input: z.void(),
  output: browserImportProfilesSchema,
  permission: "browser-sidebar.import",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Lists browser profile names on this Mac. It reads no cookies and no keychain item.",
  mock: { profiles: [] },
  webFallback: { profiles: [] },
});

export const browserSidebarImportCookiesCapability = defineNativeCapability({
  bridge: { method: "importCookies", namespace: "browserSidebar" },
  channel: "comma:browser-sidebar:import-cookies",
  handler: {
    exportName: "BrowserSidebarProvider",
    member: "importCookies",
    module: "../../../apps/electron/src/main/modules/browser-sidebar/index",
    provider: "browserSidebar",
  },
  id: "browserSidebar.importCookies",
  input: browserCookieImportInputSchema,
  output: browserCookieImportResultSchema,
  permission: "browser-sidebar.import",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Copies the cookies of browser profiles on this Mac into the browser sidebar, after macOS asks the user to allow each browser's keychain read. Main decrypts and stores them. The renderer receives only counts.",
  mock: { status: "unavailable" },
  webFallback: { status: "unavailable" },
});

export const browserSidebarChangedEvent = defineNativeEvent({
  bridge: { method: "onChanged", namespace: "browserSidebar" },
  channel: "comma:browser-sidebar:changed",
  id: "browserSidebar.changed",
  mock: unavailableBrowserSidebarState,
  payload: browserSidebarStateSchema,
  permission: browserSidebarOpenCapability.permission,
  target: { type: "all" },
});

export const browserSidebarOpenTabRequestedEvent = defineNativeEvent({
  bridge: { method: "onOpenTabRequested", namespace: "browserSidebar" },
  channel: "comma:browser-sidebar:open-tab-requested",
  id: "browserSidebar.openTabRequested",
  mock: {
    tabId: "tab_mock",
    url: "https://example.com/",
  },
  payload: browserSidebarOpenTabRequestSchema,
  permission: browserSidebarOpenCapability.permission,
  target: { role: "main-window", type: "role" },
});

export const browserSidebarCloseTabRequestedEvent = defineNativeEvent({
  bridge: { method: "onCloseTabRequested", namespace: "browserSidebar" },
  channel: "comma:browser-sidebar:close-tab-requested",
  id: "browserSidebar.closeTabRequested",
  mock: { tabId: "tab_mock" },
  payload: browserSidebarCloseTabRequestSchema,
  permission: browserSidebarOpenCapability.permission,
  target: { role: "main-window", type: "role" },
});

export const peersConnectCapability = defineNativeCapability({
  bridge: {
    method: "connect",
    namespace: "peers",
  },
  channel: "comma:peers:connect",
  handler: {
    exportName: "PeersProvider",
    member: "connect",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "peers",
  },
  id: "peers.connect",
  input: nativePeerConnectInputSchema,
  mock: {
    channelId: "peer_mock",
  },
  output: nativePeerConnectResultSchema,
  permission: "peers.connect",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Creates an in-process renderer MessagePort without Session state or authenticated transport.",
  transport: "message-port",
  webFallback: {
    channelId: "peer_unavailable",
  },
});

/**
 * A channel from this window to the Comma client core in its utility process: Main hands the window one end of a
 * MessagePort on `nativeCorePortChannel` and the core the other. The core holds no credential; its requests go
 * through Main's `/v1` proxy.
 */
export const coreOpenCapability = defineNativeCapability({
  bridge: {
    method: "open",
    namespace: "core",
  },
  channel: "comma:core:open",
  handler: {
    exportName: "CoreProvider",
    member: "open",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "core",
  },
  id: "core.open",
  input: z.void(),
  mock: {
    channelId: "core_mock",
  },
  output: nativePeerConnectResultSchema,
  permission: "core.open",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Connects a window to the client core, which holds no credential: its API requests go through Main's /v1 proxy under Main's session admission.",
  transport: "message-port",
  webFallback: {
    channelId: "core_unavailable",
  },
});

export const notchHostEvent = defineNativeEvent({
  bridge: { method: "onEvent", namespace: "notch" },
  channel: "comma:notch:event",
  id: "notch.event",
  mock: {
    payload: { method: "status" },
    type: "ack",
  },
  payload: notchHostEventSchema,
  permission: notchStatusCapability.permission,
  target: { type: "all" },
});

export const surfacesChangedEvent = defineNativeEvent({
  bridge: { method: "onChanged", namespace: "surfaces" },
  channel: "comma:surfaces:changed",
  id: "surfaces.changed",
  mock: surfacesStateCapability.mock,
  payload: surfaceListSchema,
  permission: surfacesStateCapability.permission,
  target: { type: "all" },
});

export const surfacesStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "surfaces" },
  get: surfacesStateCapability,
  id: "surfaces.state",
  subscribe: surfacesChangedEvent,
});

export const messageNotificationTargetSchema = z
  .object({
    conversationId: z.string().min(1),
    groupId: z.string().min(1),
    messageId: z.string().min(1).optional(),
    threadRootMessageId: z.string().min(1).optional(),
    workspaceId: z.string().min(1),
  })
  .strict();
export type MessageNotificationTarget = z.output<
  typeof messageNotificationTargetSchema
>;

export const messageNotificationEventSchema = z.discriminatedUnion("type", [
  z
    .object({
      target: messageNotificationTargetSchema,
      type: z.literal("clicked"),
    })
    .strict(),
  z
    .object({
      requestId: z.string().min(1),
      type: z.literal("task-request-clicked"),
    })
    .strict(),
]);
export type MessageNotificationEvent = z.output<typeof messageNotificationEventSchema>;

const mockMessageNotificationEvent = messageNotificationEventSchema.parse({
  target: {
    conversationId: "conv_mock",
    groupId: "grp_mock",
    workspaceId: "ws_mock",
  },
  type: "clicked",
});

export const messageNotificationsEvent = defineNativeEvent({
  bridge: { method: "onEvent", namespace: "messageNotifications" },
  channel: "comma:message-notifications:event",
  id: "messageNotifications.event",
  mock: mockMessageNotificationEvent,
  payload: messageNotificationEventSchema,
  permission: "chat.state.read",
  target: { type: "window", windowId: "win_main" },
});

export const chatPickAttachmentsRendererInputSchema =
  chatLeasedPickAttachmentsInputSchema
    .omit({ sources: true })
    .extend({
      session: sessionProductLeaseSchema,
      files: z
        .array(
          z.custom<
            NativeRendererSelectedFile & { arrayBuffer(): Promise<ArrayBuffer> }
          >((value) => typeof value === "object" && value !== null)
        )
        .min(1)
        .max(58)
        .optional(),
    })
    .strict();

export const chatPickAttachmentsCapability = defineNativeCapability({
  bridge: { method: "pickAttachments", namespace: "chat" },
  channel: "comma:chat:pick-attachments",
  handler: {
    exportName: "NativeChatProvider",
    member: "pickAttachments",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "chat",
  },
  id: "chat.pickAttachments",
  payloadClass: "binary",
  preloadInput: chatPickAttachmentsRendererInputSchema,
  preloadTransform: "chat-attachment-files",
  input: chatLeasedPickAttachmentsInputSchema.extend({
    session: sessionProductLeaseSchema,
  }),
  mock: { cancelled: true, errors: [], intakeId: "mock-intake", revision: 0 },
  output: chatPickAttachmentsResultSchema,
  permission: "chat.write",
  sessionAdmission: "required",
  webFallback: {
    cancelled: true,
    errors: [],
    intakeId: "web-fallback-intake",
    revision: 0,
  },
});

const mockSessionAuthority = {
  authorityInstanceId: "mock-electron-main",
  kind: "electron_main",
} as const;

const mockSignedOutSessionSnapshot = signedOutSessionSnapshotSchema.parse({
  authority: mockSessionAuthority,
  cleanup: { revocation: "idle" },
  contractVersion: 1,
  generation: 0,
  phase: "signed_out",
  principal: null,
  reason: "no_session",
  revision: 1,
  session: null,
});

const unsupportedNativeSessionSnapshot = indeterminateSessionSnapshotSchema.parse({
  authority: {
    authorityInstanceId: "web-native-fallback",
    kind: "web_cookie",
  },
  cleanup: { revocation: "unknown" },
  contractVersion: 1,
  generation: 0,
  phase: "indeterminate",
  principal: null,
  problem: {
    code: "protocol_mismatch",
    operation: "initialize",
    recovery: "after_host_change",
    retryable: false,
  },
  revision: 0,
  session: null,
});

export const sessionStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "session" },
  channel: "comma:session:state",
  handler: {
    exportName: "SessionProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "session",
  },
  id: "session.state",
  input: z.void(),
  mock: mockSignedOutSessionSnapshot,
  output: sessionLifecycleSnapshotSchema,
  permission: "session.state.read",
  sessionAdmission: "lifecycle",
  webFallback: unsupportedNativeSessionSnapshot,
});

export const sessionStateChangedEvent = defineNativeEvent({
  channel: "comma:session:state-changed",
  id: "session.state.changed",
  mock: mockSignedOutSessionSnapshot,
  payload: sessionLifecycleSnapshotSchema,
  permission: sessionStateCapability.permission,
  target: { type: "all" },
});

export const sessionStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "session" },
  get: sessionStateCapability,
  id: "session.state",
  subscribe: sessionStateChangedEvent,
});

export const localFileSnapshotSchema = z
  .object({
    localFileRef: z.string().regex(/^lfi1_[A-Za-z0-9_-]{43}$/),
    mediaType: z.string().trim().min(1).max(255),
    name: z.string().trim().min(1).max(255),
    size: z
      .number()
      .int()
      .nonnegative()
      .max(512 * 1024 * 1024),
  })
  .strict();

export type LocalFileSnapshot = z.infer<typeof localFileSnapshotSchema>;

export const localFilesPickInputSchema = z
  .object({
    maxFiles: z.number().int().min(0).max(50),
    maxTotalSize: z
      .number()
      .int()
      .min(0)
      .max(1024 * 1024 * 1024),
    session: sessionProductLeaseSchema,
    workspaceId: z.string().trim().min(1).max(160),
  })
  .strict();

export type LocalFilesPickInput = z.infer<typeof localFilesPickInputSchema>;

export const localFilesPickResultSchema = z
  .object({
    cancelled: z.boolean(),
    errors: z
      .array(
        z
          .object({
            errorClass: z.enum([
              "connector_reconfiguration_required",
              "local_file_corrupt",
              "local_file_too_large",
              "local_file_unavailable",
              "local_file_unsupported",
              "too_many_local_files",
            ]),
            message: z.string().trim().min(1).max(160),
            retryable: z.boolean(),
          })
          .strict()
      )
      .max(50),
    files: z.array(localFileSnapshotSchema).max(50),
  })
  .strict();

export type LocalFilesPickResult = z.infer<typeof localFilesPickResultSchema>;

const unavailableLocalFilesPickResult: LocalFilesPickResult = {
  cancelled: true,
  errors: [],
  files: [],
};

export const localFilesPickCapability = defineNativeCapability({
  bridge: { method: "pick", namespace: "localFiles" },
  channel: "comma:local-files:pick",
  handler: {
    exportName: "LocalFilePickerProvider",
    member: "pick",
    module: "../../../apps/electron/src/main/modules/local-files/picker",
    provider: "localFiles",
  },
  id: "localFiles.pick",
  input: localFilesPickInputSchema,
  mock: unavailableLocalFilesPickResult,
  output: localFilesPickResultSchema,
  permission: "local-files.pick",
  sessionAdmission: "required",
  webFallback: unavailableLocalFilesPickResult,
});

export const localFilesPreviewInputSchema = z
  .object({
    localFileRef: z.string().regex(/^lfi1_[A-Za-z0-9_-]{43}$/),
    session: sessionProductLeaseSchema,
  })
  .strict();

export type LocalFilesPreviewInput = z.infer<typeof localFilesPreviewInputSchema>;

const localFilePreviewPngSchema = z.custom<Uint8Array>(
  (value) =>
    value instanceof Uint8Array &&
    value.byteLength > 0 &&
    value.byteLength <= chatImagePreviewMaxBytes,
  "Expected a PNG byte array no larger than 8 MiB."
);

export const localFilesPreviewResultSchema = z.discriminatedUnion("status", [
  z
    .object({
      pngImage: localFilePreviewPngSchema,
      status: z.literal("ready"),
    })
    .strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);

export type LocalFilesPreviewResult = z.infer<typeof localFilesPreviewResultSchema>;

const unavailableLocalFilesPreviewResult: LocalFilesPreviewResult = {
  status: "unavailable",
};

export const localFilesPreviewCapability = defineNativeCapability({
  bridge: { method: "preview", namespace: "localFiles" },
  channel: "comma:local-files:preview",
  handler: {
    exportName: "LocalFilePickerProvider",
    member: "preview",
    module: "../../../apps/electron/src/main/modules/local-files/picker",
    provider: "localFiles",
  },
  id: "localFiles.preview",
  input: localFilesPreviewInputSchema,
  mock: unavailableLocalFilesPreviewResult,
  output: localFilesPreviewResultSchema,
  payloadClass: "binary",
  permission: "local-files.preview",
  sessionAdmission: "required",
  webFallback: unavailableLocalFilesPreviewResult,
});

export const transportStatusSchema = z.object({
  available: z.boolean(),
  capabilities: z.object({
    payloadClasses: z.array(
      z.object({
        count: z.number(),
        payloadClass: z.enum(["control", "binary", "blob-handle", "stream"]),
      })
    ),
    byTransport: z.object({
      "file-handle": z.number(),
      "ipc-rpc": z.number(),
      "ipc-send": z.number(),
      "message-port": z.number(),
      "native-stream": z.number(),
    }),
    total: z.number(),
  }),
  events: z.object({
    channels: z.array(z.string()),
    total: z.number(),
  }),
  messagePort: z.discriminatedUnion("active", [
    z.object({
      active: z.literal(true),
      runtime: z.literal("registered"),
    }),
    z.object({
      active: z.literal(false),
      reason: z.string(),
      runtime: z.enum(["not-started", "unavailable"]),
    }),
  ]),
  observability: z.object({
    jsonlEnabled: z.boolean(),
    location: z.string(),
    redacted: z.literal(true),
    status: z.enum(["ready", "disabled"]),
  }),
});

export type NativeTransportStatus = z.infer<typeof transportStatusSchema>;

export const computeNodeStatusSchema = z.enum([
  "not_set",
  "processing",
  "ready",
  "stopped",
  "action_required",
  "removed",
]);

export const computeNodeOperationSchema = z.strictObject({
  kind: z.enum(["configure", "repair", "drain", "remove", "rebuild", "recover"]),
  outcome: z.enum(["pending", "succeeded", "failed", "unknown"]),
  requestId: z.string().min(1).max(160),
  stage: z.string().max(160).optional(),
});

export type ComputeNodeOperation = z.infer<typeof computeNodeOperationSchema>;

/** Why the last operation needs attention. The renderer owns the localized text. */
export const computeNodeProblemSchema = z.enum([
  "setup_unknown",
  "setup_failed",
  "setup_handoff_expired",
  "setup_blocked",
  "components_failed",
  "connection_failed",
  "connection_retry_limit",
  "authorization_attention",
  "rebuild_failed",
  "repair_failed",
  "stop_failed",
  "removal_failed",
  "removal_unconfirmed",
  "remote_revocation_unconfirmed",
  "intent_unreadable",
  "operation_unknown",
  "request_blocked",
  "operation_failed",
  /** Automatic continuation reached its overall deadline. Retry continues the same request. */
  "continuation_paused",
  /** A workspace manager revoked this registration. Main does not reinstall it automatically. */
  "registration_revoked",
  /** The server revoked this registration without a known reason. Enable again retires it and installs a new one. */
  "registration_invalid",
  /** The Host rejected the server's trust material because this Mac's clock differs from the server. */
  "clock_skew",
  /** The Host rejected the server's trust material because its identity did not match. */
  "identity_mismatch",
  /** The Host preflight found too little free disk space. See `diskRequirement`. */
  "insufficient_disk",
  /** The Host must update first, and the update would interrupt running work. */
  "host_update_interrupts_work",
  /** The Host must update first, and the selected version cannot open this Mac's local data. */
  "target_older_than_data",
  /** The Host cannot start because its local data needs a migration that it cannot make. */
  "local_data_migration",
  /** The person uninstalled the Host. Setup waits for their reinstall (`update_host`). */
  "host_uninstalled",
  "comma_update_required",
  "service_update_required",
]);

export type ComputeNodeProblem = z.infer<typeof computeNodeProblemSchema>;

export const computeNodeStateSchema = z.strictObject({
  currentRequest: z
    .object({
      requestId: z.string(),
      kind: z.enum(["configure", "drain", "remove", "repair", "rebuild", "recover"]),
    })
    .optional(),
  primaryAction: z
    .enum(["continue", "recover", "remove", "update_host", "check_status"])
    .optional(),
  preparation: z
    .strictObject({
      source: z.enum(["download", "local"]),
      location: z.string(),
      instance: z.string(),
      phase: z.enum([
        "idle",
        "checking",
        "downloading",
        "extracting",
        "building",
        "installing",
        "ready",
        "failed",
      ]),
      /** The last failed attempt's error, kept until the next attempt starts. */
      error: z.string().min(1).max(4096).optional(),
    })
    .optional(),
  confirmationId: z.string().min(1).max(160).optional(),
  bindingWorkspaceId: z.string().min(1).max(160).optional(),
  bindingRegistrationId: z.string().min(1).max(160).optional(),
  bindingRevision: z.number().int().positive().max(Number.MAX_SAFE_INTEGER).optional(),
  observedAt: z.string().optional(),
  observationFresh: z.boolean().optional(),
  remoteRevocationConfirmed: z.boolean().optional(),
  canAbandonRequest: z.boolean().optional(),
  issue: z
    .enum([
      "unsupported",
      "preparation_failed",
      "connection",
      "authorization",
      "enable_incomplete",
      "operation_unknown",
      "needs_attention",
      "removal_incomplete",
      "shell_initialization_pending",
      "authorization_unavailable",
      "capability_missing",
      "comma_update_required",
      "service_update_required",
      "revoked",
      "insufficient_disk",
      "host_update_required",
      "local_data_migration",
      "local_record_unreadable",
      "retry_budget_exhausted",
    ])
    .optional(),
  /**
   * The actions for `issue`. `update_host` calls `maintainHost`
   * with update/preserve (reinstall/preserve when the Host is not installed). `reinstall_reset` calls `maintainHost` with reinstall/reset (Main confirms it natively).
   */
  recoveryActions: z
    .array(
      z.enum([
        "continue_enable",
        "check_status",
        "finish_remove",
        "reset_local_record",
        "update_host",
        "reinstall_reset",
      ])
    )
    .optional(),
  /** When automatic continuation of the current operation gives up (ISO time), while `status` is processing. */
  deadlineAt: z.string().max(64).optional(),
  /** The free disk space the Host preflight requires, with `problem: "insufficient_disk"`. */
  diskRequirement: z
    .strictObject({
      requiredBytes: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
      availableBytes: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
    })
    .optional(),
  desiredEnabled: z.boolean(),
  eligibility: z.strictObject({
    eligible: z.boolean(),
    reason: z.string().min(1).optional(),
  }),
  observed: z.strictObject({
    connector: z.enum(["absent", "stopped", "ready", "degraded"]),
    host: z.enum(["absent", "stopped", "ready", "degraded"]),
    readability: z.enum(["readable", "unreadable"]),
    salix: z.enum(["unregistered", "enrolling", "ready", "degraded", "revoked"]),
  }),
  operation: computeNodeOperationSchema.optional(),
  facets: z.strictObject({
    admission: z.enum(["accepting", "draining", "closed"]),
    connection: z.enum(["disconnected", "connecting", "connected", "degraded"]),
    installationHealth: z.enum(["absent", "installing", "healthy", "degraded"]),
    runtimeReadiness: z.enum(["unavailable", "starting", "ready", "degraded"]),
    workActivity: z.enum(["idle", "active", "unknown"]),
  }),
  problem: computeNodeProblemSchema.optional(),
  /** The raw error text behind `problem`, for diagnostics only. */
  problemDetail: z.string().min(1).max(4096).optional(),
  revision: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  status: computeNodeStatusSchema,
});

export type ComputeNodeState = z.infer<typeof computeNodeStateSchema>;

export const computeNodeConfigureInputSchema = z.strictObject({
  desiredEnabled: z.boolean(),
  workspaceId: z.string().min(1).max(160).optional(),
});

export type ComputeNodeConfigureInput = z.infer<typeof computeNodeConfigureInputSchema>;

const unavailableComputeNodeState: ComputeNodeState = {
  desiredEnabled: false,
  eligibility: {
    eligible: false,
    reason: "Compute node is unavailable in this runtime.",
  },
  observed: {
    connector: "absent",
    host: "absent",
    readability: "readable",
    salix: "unregistered",
  },
  facets: {
    admission: "closed",
    connection: "disconnected",
    installationHealth: "absent",
    runtimeReadiness: "unavailable",
    workActivity: "unknown",
  },
  revision: 1,
  status: "action_required",
};

const localComputeByteCount = z
  .string()
  .max(20)
  .regex(/^(0|[1-9][0-9]*)$/)
  .refine((value) => BigInt(value) <= 18446744073709551615n);

export const hostMaintenanceInputSchema = z
  .strictObject({
    action: z.enum(["update", "reinstall", "uninstall"]),
    dataPolicy: z.enum(["preserve", "reset"]),
    force: z.boolean().optional(),
  })
  .superRefine(({ action, dataPolicy, force }, context) => {
    if (action === "update" && dataPolicy !== "preserve")
      context.addIssue({
        code: "custom",
        path: ["dataPolicy"],
        message: "Update must preserve data.",
      });
    if (force !== undefined && (action !== "reinstall" || dataPolicy !== "reset"))
      context.addIssue({
        code: "custom",
        path: ["force"],
        message: "Force requires a reset reinstall.",
      });
  });
export type HostMaintenanceInput = z.infer<typeof hostMaintenanceInputSchema>;
/** The lifecycle owner also accepts IDs from other Host maintenance clients. */
export const hostMaintenanceRequestIdSchema = z
  .string()
  .regex(/^[A-Za-z0-9_-]{1,128}$/);

export const hostMaintenanceStateSchema = z.strictObject({
  preparationPhase: computeNodeStateSchema.shape.preparation
    .unwrap()
    .shape.phase.optional(),
  installation: z.enum(["installed", "not_installed", "unreadable"]),
  installedReleaseId: z.string().max(200).optional(),
  selectedReleaseId: z.string().max(200).optional(),
  updateAvailable: z.boolean(),
  operation: z
    .strictObject({
      requestId: hostMaintenanceRequestIdSchema,
      action: z.enum(["update", "reinstall", "uninstall"]),
      dataPolicy: z.enum(["preserve", "reset"]),
      phase: z.enum([
        "preparing",
        "stopping",
        "installing",
        "removing",
        "checking",
        "completed",
        "failed",
      ]),
      /** Only Main can continue an intent confirmed and saved by this client. */
      canResume: z.boolean().optional(),
      outcome: z.enum(["pending", "failed", "succeeded"]),
      /** The step at which a failed request stopped. The renderer shows it and its localized reason. */
      failedPhase: z
        .enum(["preparing", "stopping", "installing", "removing", "checking"])
        .optional(),
      problem: z.string().max(2000).optional(),
      /**
       * `host_start_failed`: the Host cannot start after this request, and Main's automatic recovery has no step
       * left. `target_older_than_data`: the Host's preflight refused this Mac's data, so the same request fails
       * again. The action for both is a confirmed reinstall/reset.
       */
      failureCode: z
        .enum([
          "host_start_failed",
          "target_older_than_data",
          "prepare_failed",
          "confirmation_required",
          "maintenance_rejected",
          "outcome_unknown",
        ])
        .optional(),
    })
    .optional(),
  /**
   * Main erased this Mac's local compute data and reinstalled the Host to recover stuck maintenance. The renderer
   * shows it as one information line.
   */
  automaticReset: z.literal(true).optional(),
  /** The installed Host cannot start on this Mac's local data. The action is a confirmed reinstall/reset. */
  hostStartFailure: z
    .enum(["STATE_SCHEMA_INCOMPATIBLE", "STATE_MIGRATION_FAILED"])
    .optional(),
  /** Main could not read its saved maintenance record. */
  recordUnreadable: z.boolean().optional(),
  /** A confirmed regular reset or uninstall could not proceed. */
  forceRecoveryRecommended: z.literal(true).optional(),
});
export type HostMaintenanceState = z.infer<typeof hostMaintenanceStateSchema>;
const hostMaintenanceFallback: HostMaintenanceState = {
  installation: "unreadable",
  selectedReleaseId: "unavailable",
  updateAvailable: false,
};
export const hostMaintenanceStateCapability = defineNativeCapability({
  bridge: { method: "hostMaintenanceState", namespace: "computeNode" },
  channel: "comma:compute-node:host-maintenance-state",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "hostMaintenanceState",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.hostMaintenanceState",
  input: z.void(),
  output: hostMaintenanceStateSchema,
  mock: hostMaintenanceFallback,
  webFallback: hostMaintenanceFallback,
  permission: "compute-node.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads local component version and the durable shared Host maintenance receipt without cloud credentials.",
});
export const maintainHostCapability = defineNativeCapability({
  bridge: { method: "maintainHost", namespace: "computeNode" },
  channel: "comma:compute-node:maintain-host",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "maintainHost",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.maintainHost",
  input: hostMaintenanceInputSchema,
  output: hostMaintenanceStateSchema,
  mock: hostMaintenanceFallback,
  webFallback: hostMaintenanceFallback,
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Main confirms the complete shared Host scope and data policy in a trusted native dialog; renderer input cannot authorize deletion.",
});
export const resumeHostMaintenanceCapability = defineNativeCapability({
  bridge: { method: "resumeHostMaintenance", namespace: "computeNode" },
  channel: "comma:compute-node:resume-host-maintenance",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "resumeHostMaintenance",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.resumeHostMaintenance",
  input: z.strictObject({ requestId: z.string().uuid() }),
  output: hostMaintenanceStateSchema,
  mock: hostMaintenanceFallback,
  webFallback: hostMaintenanceFallback,
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Continues only Main's original confirmed shared Host maintenance request and data policy, even without cloud login.",
});

export const localComputeEnvironmentSchema = z.strictObject({
  key: z.string().min(1).max(200),
  label: z.string().max(80),
  origin: z.enum(["local", "remote"]),
  state: z.enum(["unknown", "observed_active", "retired", "vm_stopped"]),
  privateDiskBytes: localComputeByteCount.optional(),
  sampledAt: z.string().optional(),
  canDisposeLocal: z.boolean(),
  disposalScope: z
    .strictObject({
      key: z.string().min(1).max(200),
      label: z.string().max(80),
    })
    .optional(),
  canReadWorkloads: z.boolean(),
  canOperate: z.boolean(),
});
export const localComputeOverviewSchema = z.strictObject({
  availability: z.enum(["available", "unavailable", "capability_missing"]),
  collectedAt: z.string().optional(),
  bootId: z.string().optional(),
  disk: z
    .strictObject({
      usedBytes: localComputeByteCount,
      capacityBytes: localComputeByteCount,
      importReservationBytes: localComputeByteCount,
      imageRuntimeBytes: localComputeByteCount.optional(),
      buildCacheBytes: localComputeByteCount.optional(),
      privateBytes: localComputeByteCount.optional(),
      otherBytes: localComputeByteCount.optional(),
      breakdownSampledAt: z.string().optional(),
    })
    .optional(),
  environments: z.array(localComputeEnvironmentSchema).max(32),
  nextCursor: z.string().optional(),
  disposal: z
    .strictObject({
      requestId: z.string().uuid(),
      operationId: z.string().optional(),
      outcome: z.enum(["pending", "completed", "unknown", "superseded"]),
      resetRequestId: z.string().uuid().optional(),
    })
    .optional(),
});
export type LocalComputeOverview = z.infer<typeof localComputeOverviewSchema>;
export const localComputeDisposalResultSchema = z.strictObject({
  outcome: z.enum(["cancelled", "pending", "completed", "unknown", "superseded"]),
  resetRequestId: z.string().uuid().optional(),
  requestId: z.string().optional(),
  operationId: z.string().optional(),
});
export type LocalComputeDisposalResult = z.infer<
  typeof localComputeDisposalResultSchema
>;
export const localComputeOverviewCapability = defineNativeCapability({
  bridge: { method: "localOverview", namespace: "computeNode" },
  channel: "comma:compute-node:local-overview",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "localOverview",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.localOverview",
  input: z.strictObject({
    cursor: z.string().max(200).optional(),
    workspaceId: z.string().min(1).max(160).optional(),
  }),
  output: localComputeOverviewSchema,
  mock: { availability: "unavailable", environments: [] },
  webFallback: { availability: "unavailable", environments: [] },
  permission: "compute-node.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads a bounded local disk and environment summary without cloud content or credentials.",
});
export const localComputeDisposeCapability = defineNativeCapability({
  bridge: { method: "disposeLocal", namespace: "computeNode" },
  channel: "comma:compute-node:dispose-local",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "disposeLocal",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.disposeLocal",
  input: z.strictObject({ key: z.string().min(1).max(200) }),
  output: localComputeDisposalResultSchema,
  mock: { outcome: "cancelled" },
  webFallback: { outcome: "cancelled" },
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Requests Main's exact local disposal preview and trusted native confirmation. Renderer input cannot confirm deletion.",
});

export const localComputeResumeCapability = defineNativeCapability({
  bridge: { method: "resumeLocalDisposal", namespace: "computeNode" },
  channel: "comma:compute-node:resume-local-disposal",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "resumeLocalDisposal",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.resumeLocalDisposal",
  input: z.strictObject({ requestId: z.string().uuid() }),
  output: localComputeDisposalResultSchema,
  mock: { outcome: "unknown" },
  webFallback: { outcome: "unknown" },
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Continues only Main's original persisted exact local disposal receipt. It cannot select another target.",
});

export const computeRecoveryCandidatesSchema = z.strictObject({
  confirmationId: z.string().min(1).max(160),
  candidates: z
    .array(
      z.strictObject({
        key: z.string().uuid(),
        label: z.string().max(80),
        workspaceId: z.string().max(160).optional(),
        endpoint: z.string().max(512).optional(),
        machine: z.string().max(80).optional(),
      })
    )
    .max(32),
  nextCursor: z.string().max(200).optional(),
});
export type ComputeRecoveryCandidates = z.infer<typeof computeRecoveryCandidatesSchema>;
export const computeRecoveryCandidatesCapability = defineNativeCapability({
  bridge: { method: "recoveryCandidates", namespace: "computeNode" },
  channel: "comma:compute-node:recovery-candidates",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "recoveryCandidates",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.recoveryCandidates",
  input: z.strictObject({
    workspaceId: z.string().min(1).max(160),
    cursor: z.string().max(200).optional(),
  }),
  output: computeRecoveryCandidatesSchema,
  mock: { confirmationId: "unavailable", candidates: [] },
  webFallback: { confirmationId: "unavailable", candidates: [] },
  permission: "compute-node.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Main rechecks the current product Session and verifies original subject and fixed-purpose Host proof before exposing each recovery candidate.",
});
export const computeRecoverCapability = defineNativeCapability({
  bridge: { method: "recover", namespace: "computeNode" },
  channel: "comma:compute-node:recover",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "recover",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.recover",
  input: z.strictObject({
    key: z.string().uuid(),
    confirmationId: z.string().min(1).max(160),
  }),
  output: computeNodeStateSchema,
  mock: unavailableComputeNodeState,
  webFallback: unavailableComputeNodeState,
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Consumes only Main's verified original installation challenge under the same frozen current Session. Local disposal authority is separate.",
});

export const localComputeWorkloadsSchema = z.strictObject({
  workloads: z
    .array(
      z.strictObject({
        label: z.string().max(300),
        state: z.string().max(80),
        /** The Comma Device that runs it. */
        deviceId: z.string().max(200).optional(),
        /** Why its current generation is not ready yet; `retryable: false` needs an action. */
        problem: z
          .strictObject({
            code: z.enum([
              "capacity_unavailable",
              "image_unavailable",
              "runtime_instance_changed",
              "host_unreachable",
              "other",
            ]),
            retryable: z.boolean(),
          })
          .optional(),
      })
    )
    .max(32),
  nextCursor: z.string().max(200).optional(),
});
export type LocalComputeWorkloads = z.infer<typeof localComputeWorkloadsSchema>;
export const localComputeWorkloadsCapability = defineNativeCapability({
  bridge: { method: "localWorkloads", namespace: "computeNode" },
  channel: "comma:compute-node:local-workloads",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "localWorkloads",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.localWorkloads",
  input: z.strictObject({
    key: z.string().min(1).max(200),
    cursor: z.string().max(200).optional(),
  }),
  output: localComputeWorkloadsSchema,
  mock: { workloads: [] },
  webFallback: { workloads: [] },
  permission: "compute-node.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Main rechecks current cloud read authority and exact native registration/allocation/generation mapping. Local disposal permission does not grant cloud content access.",
});

export const computeNodeStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "computeNode" },
  channel: "comma:compute-node:state",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.state",
  input: z.void(),
  mock: unavailableComputeNodeState,
  output: computeNodeStateSchema,
  permission: "compute-node.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads Main-owned local compute node lifecycle state without exposing its credential.",
  webFallback: unavailableComputeNodeState,
});

export const computeNodeStateChangedEvent = defineNativeEvent({
  channel: "comma:compute-node:state-changed",
  id: "computeNode.state.changed",
  mock: unavailableComputeNodeState,
  payload: computeNodeStateSchema,
  permission: computeNodeStateCapability.permission,
  target: { type: "all" },
});

export const computeNodeStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "computeNode" },
  get: computeNodeStateCapability,
  id: "computeNode.state",
  subscribe: computeNodeStateChangedEvent,
});

export const computeNodeConfigureCapability = defineNativeCapability({
  bridge: { method: "configure", namespace: "computeNode" },
  channel: "comma:compute-node:configure",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "configure",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.configure",
  input: computeNodeConfigureInputSchema,
  mock: unavailableComputeNodeState,
  output: computeNodeStateSchema,
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Configures the Main-owned local compute node lifecycle without exposing its credential to renderer code.",
  webFallback: unavailableComputeNodeState,
});

export const computeNodeRefreshCapability = defineNativeCapability({
  bridge: { method: "refresh", namespace: "computeNode" },
  channel: "comma:compute-node:refresh",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "refresh",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.refresh",
  input: z.void(),
  mock: unavailableComputeNodeState,
  output: computeNodeStateSchema,
  permission: "compute-node.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads current local and product compute node facts without lifecycle side effects.",
  webFallback: unavailableComputeNodeState,
});

export const computeNodeContinueCapability = defineNativeCapability({
  bridge: { method: "continue", namespace: "computeNode" },
  channel: "comma:compute-node:continue",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "continue",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.continue",
  input: z.void(),
  mock: unavailableComputeNodeState,
  output: computeNodeStateSchema,
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Continues the confirmed Main-owned registration request through native execution.",
  webFallback: unavailableComputeNodeState,
});

export const computeNodeReauthorizeCapability = defineNativeCapability({
  bridge: { method: "reauthorize", namespace: "computeNode" },
  channel: "comma:compute-node:reauthorize",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "reauthorize",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.reauthorize",
  input: z.strictObject({
    workspaceId: z.string().min(1).max(160),
    registrationId: z.string().min(1).max(160).nullable(),
    bindingRevision: z.number().int().positive(),
    confirmationId: z.string().min(1).max(160).optional(),
  }),
  mock: unavailableComputeNodeState,
  output: computeNodeStateSchema,
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Continues the confirmed Main-owned registration request through native execution.",
  webFallback: unavailableComputeNodeState,
});

export const computeNodeExpectedBindingSchema = z.strictObject({
  confirmationId: z.string().min(1).max(160).optional(),
  workspaceId: z.string().min(1).max(160),
  registrationId: z.string().min(1).max(160).nullable(),
  bindingRevision: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
});
export type ComputeNodeExpectedBinding = z.infer<
  typeof computeNodeExpectedBindingSchema
>;

export const computeNodeDrainCapability = defineNativeCapability({
  bridge: { method: "drain", namespace: "computeNode" },
  channel: "comma:compute-node:drain",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "drain",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.drain",
  input: computeNodeExpectedBindingSchema.optional(),
  mock: unavailableComputeNodeState,
  output: computeNodeStateSchema,
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale: "Drains the Main-owned local compute node runtime.",
  webFallback: unavailableComputeNodeState,
});

export const computeNodeRemoveCapability = defineNativeCapability({
  bridge: { method: "remove", namespace: "computeNode" },
  channel: "comma:compute-node:remove",
  handler: {
    exportName: "ComputeNodeProvider",
    member: "remove",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "computeNode",
  },
  id: "computeNode.remove",
  input: computeNodeExpectedBindingSchema.optional(),
  mock: unavailableComputeNodeState,
  output: computeNodeStateSchema,
  permission: "compute-node.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale: "Removes the Main-owned local compute node lifecycle.",
  webFallback: unavailableComputeNodeState,
});

const unavailableTransportStatus: NativeTransportStatus = {
  available: false,
  capabilities: {
    payloadClasses: [],
    byTransport: {
      "file-handle": 0,
      "ipc-rpc": 0,
      "ipc-send": 0,
      "message-port": 0,
      "native-stream": 0,
    },
    total: 0,
  },
  events: {
    channels: [],
    total: 0,
  },
  messagePort: {
    active: false,
    reason: "Transport diagnostics are unavailable in this runtime.",
    runtime: "unavailable",
  },
  observability: {
    jsonlEnabled: false,
    location: "unavailable",
    redacted: true,
    status: "disabled",
  },
};

export const transportStatusCapability = defineNativeCapability({
  bridge: { method: "status", namespace: "transport" },
  channel: "comma:transport:status",
  handler: {
    exportName: "TransportStatusProvider",
    member: "status",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "transport",
  },
  id: "transport.status",
  input: z.void(),
  mock: unavailableTransportStatus,
  output: transportStatusSchema,
  permission: "transport.status.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads local transport and observability diagnostics without Session state or authenticated transport.",
  webFallback: unavailableTransportStatus,
});

export const audioCaptureSourceSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("system") }).strict(),
  z
    .object({
      kind: z.literal("application"),
      processId: z.number().int().positive().max(4_194_304),
    })
    .strict(),
]);

export type AudioCaptureSource = z.infer<typeof audioCaptureSourceSchema>;

export const audioCaptureStatusSchema = z.enum([
  "unavailable",
  "idle",
  "recording",
  "paused",
  "finalizing",
]);

export type AudioCaptureStatus = z.infer<typeof audioCaptureStatusSchema>;

export const audioCaptureStateSchema = z
  .object({
    available: z.boolean(),
    /** The tap stopped itself at the duration or size ceiling. */
    capped: z.boolean(),
    channels: z.number().int().nonnegative().max(8),
    durationMs: z
      .number()
      .int()
      .nonnegative()
      .max(24 * 60 * 60 * 1_000),
    /** Smoothed RMS of the most recent chunk, for the composer waveform. */
    level: z.number().min(0).max(1),
    /** `unavailable` when the microphone was requested but could not start. */
    microphone: z.enum(["off", "on", "unavailable"]),
    microphoneDeviceId: z.string().min(1).max(512).optional(),
    microphoneChanging: z.boolean().optional(),
    /**
     * `suspected_denied` is a heuristic: sustained all-zero PCM right after
     * start with no Screen Recording grant visible to Electron. macOS 14.4+
     * has an audio-only TCC grant Electron cannot read, so it is never `denied`.
     */
    permission: z.enum(["unknown", "granted", "suspected_denied"]),
    reason: z.string().trim().min(1).max(200).optional(),
    revision: z.number().int().positive(),
    sampleRate: z.number().int().nonnegative().max(192_000),
    source: audioCaptureSourceSchema.optional(),
    status: audioCaptureStatusSchema,
  })
  .strict();

export type AudioCaptureState = z.infer<typeof audioCaptureStateSchema>;

export const audioCaptureMicrophonesSchema = z
  .object({
    devices: z
      .array(
        z
          .object({
            id: z.string().min(1).max(512),
            label: z.string().min(1).max(512),
            isDefault: z.boolean(),
          })
          .strict()
      )
      .max(128),
  })
  .strict();
export type AudioCaptureMicrophones = z.infer<typeof audioCaptureMicrophonesSchema>;
export const audioCaptureSelectMicrophoneInputSchema = z
  .object({
    session: sessionProductLeaseSchema,
    deviceId: z.string().min(1).max(512).nullable(),
  })
  .strict();
export type AudioCaptureSelectMicrophoneInput = z.infer<
  typeof audioCaptureSelectMicrophoneInputSchema
>;

export const audioCaptureStartInputSchema = z
  .object({
    session: sessionProductLeaseSchema,
    maxDurationMs: z
      .number()
      .int()
      .min(1_000)
      .max(4 * 60 * 60 * 1_000)
      .optional(),
    /** Also record the local microphone and mix it into the same track. */
    microphone: z.boolean().optional(),
    source: audioCaptureSourceSchema,
  })
  .strict();

export type AudioCaptureStartInput = z.infer<typeof audioCaptureStartInputSchema>;

export const audioCaptureStopInputSchema = z
  .object({ session: sessionProductLeaseSchema })
  .strict();

export type AudioCaptureStopInput = z.infer<typeof audioCaptureStopInputSchema>;

export const audioCaptureDriveFileSchema = z
  .object({
    space: z.string().min(1).max(255),
    // WAV remains valid for recordings saved before AAC storage was introduced.
    // A meeting's M4A is named by its platform and times (`Zoom 2026-10-09 14.30-15.15 (2).m4a`).
    path: z
      .string()
      .regex(
        /^recording\/(?:[a-zA-Z0-9][a-zA-Z0-9._-]{0,200}\.wav|\d{4}-\d{2}-\d{2}\/[a-zA-Z0-9][a-zA-Z0-9 ()._-]{0,200}\.m4a)$/
      ),
  })
  .strict();
export type AudioCaptureDriveFile = z.infer<typeof audioCaptureDriveFileSchema>;

export const audioCaptureRecordingSchema = z
  .object({
    channels: z.number().int().positive().max(8),
    durationMs: z
      .number()
      .int()
      .nonnegative()
      .max(24 * 60 * 60 * 1_000),
    driveFile: audioCaptureDriveFileSchema,
    file: z
      .object({
        mediaType: z.enum(["audio/wav", "audio/mp4"]),
        name: z.string().min(1).max(255),
        size: z.number().int().nonnegative(),
      })
      .strict(),
    sampleRate: z.number().int().positive().max(192_000),
  })
  .strict();

export type AudioCaptureRecording = z.infer<typeof audioCaptureRecordingSchema>;

export const audioCaptureStopResultSchema = z.discriminatedUnion("status", [
  z
    .object({ recording: audioCaptureRecordingSchema, status: z.literal("ready") })
    .strict(),
  z
    .object({
      reason: z.string().max(500).optional(),
      status: z.literal("unavailable"),
    })
    .strict(),
]);

export type AudioCaptureStopResult = z.infer<typeof audioCaptureStopResultSchema>;

export const audioCaptureOpenSavedInputSchema = z
  .object({
    driveFile: audioCaptureDriveFileSchema,
    session: sessionProductLeaseSchema,
  })
  .strict();
export type AudioCaptureOpenSavedInput = z.infer<
  typeof audioCaptureOpenSavedInputSchema
>;
export const audioCaptureOpenSavedResultSchema = z.discriminatedUnion("status", [
  z.object({ status: z.literal("opened") }).strict(),
  z
    .object({
      reason: z.string().max(500).optional(),
      status: z.literal("unavailable"),
    })
    .strict(),
]);
export type AudioCaptureOpenSavedResult = z.infer<
  typeof audioCaptureOpenSavedResultSchema
>;

export const audioCaptureApplicationSchema = z
  .object({
    bundleIdentifier: z.string().max(255),
    name: z.string().max(255),
    processId: z.number().int().positive().max(4_194_304),
  })
  .strict();

export type AudioCaptureApplication = z.infer<typeof audioCaptureApplicationSchema>;

export const audioCaptureSourcesResultSchema = z
  .object({ applications: z.array(audioCaptureApplicationSchema).max(256) })
  .strict();

export type AudioCaptureSourcesResult = z.infer<typeof audioCaptureSourcesResultSchema>;

export const unavailableAudioCaptureState: AudioCaptureState = {
  available: false,
  capped: false,
  channels: 0,
  durationMs: 0,
  level: 0,
  microphone: "off",
  permission: "unknown",
  reason: "Audio capture is unavailable in this runtime.",
  revision: 1,
  sampleRate: 0,
  status: "unavailable",
};

const unavailableAudioCaptureStopResult: AudioCaptureStopResult = {
  status: "unavailable",
};

const unavailableAudioCaptureSources: AudioCaptureSourcesResult = { applications: [] };

export const audioCaptureStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "audioCapture" },
  channel: "comma:audio-capture:state",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.state",
  input: z.void(),
  mock: unavailableAudioCaptureState,
  output: audioCaptureStateSchema,
  permission: "audio-capture.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads Main-owned local capture lifecycle state; no captured audio crosses the bridge.",
  webFallback: unavailableAudioCaptureState,
});

export const audioCaptureStateChangedEvent = defineNativeEvent({
  channel: "comma:audio-capture:state-changed",
  id: "audioCapture.state.changed",
  mock: unavailableAudioCaptureState,
  payload: audioCaptureStateSchema,
  permission: audioCaptureStateCapability.permission,
  target: { type: "all" },
});

export const audioCaptureStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "audioCapture" },
  get: audioCaptureStateCapability,
  id: "audioCapture.state",
  subscribe: audioCaptureStateChangedEvent,
});

/**
 * A saved recording's transcription failed (Main wrote the error beside the audio): the kind of failure for the main
 * window's product analytics, never its text or the recording.
 */
export const audioCaptureTranscriptionFailedSchema = z
  .object({
    reason: z.enum([
      "too_large",
      "busy",
      "timeout",
      "unavailable",
      "unexpected",
      "interrupted",
      "server",
      "local",
    ]),
  })
  .strict();
export type AudioCaptureTranscriptionFailed = z.output<
  typeof audioCaptureTranscriptionFailedSchema
>;

export const audioCaptureTranscriptionFailedEvent = defineNativeEvent({
  bridge: { method: "onTranscriptionFailed", namespace: "audioCapture" },
  channel: "comma:audio-capture:transcription-failed",
  id: "audioCapture.transcriptionFailed",
  mock: { reason: "server" },
  payload: audioCaptureTranscriptionFailedSchema,
  permission: audioCaptureStateCapability.permission,
  target: { type: "window", windowId: "win_main" },
});

export const audioCaptureSourcesCapability = defineNativeCapability({
  bridge: { method: "sources", namespace: "audioCapture" },
  channel: "comma:audio-capture:sources",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "sources",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.sources",
  input: z.void(),
  mock: unavailableAudioCaptureSources,
  output: audioCaptureSourcesResultSchema,
  permission: "audio-capture.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Lists locally tappable applications so a recording can be scoped to one process.",
  webFallback: unavailableAudioCaptureSources,
});

export const audioCaptureMicrophonesCapability = defineNativeCapability({
  bridge: { method: "microphones", namespace: "audioCapture" },
  channel: "comma:audio-capture:microphones",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "microphones",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.microphones",
  input: z.void(),
  output: audioCaptureMicrophonesSchema,
  mock: { devices: [] },
  webFallback: { devices: [] },
  permission: "audio-capture.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Lists at most 128 local audio inputs on explicit menu open; no audio is captured.",
});

export const audioCaptureSelectMicrophoneCapability = defineNativeCapability({
  bridge: { method: "selectMicrophone", namespace: "audioCapture" },
  channel: "comma:audio-capture:select-microphone",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "selectMicrophone",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.selectMicrophone",
  input: audioCaptureSelectMicrophoneInputSchema,
  output: audioCaptureStateSchema,
  mock: unavailableAudioCaptureState,
  webFallback: unavailableAudioCaptureState,
  permission: "audio-capture.record",
  sessionAdmission: "required",
});

export const audioCaptureStartCapability = defineNativeCapability({
  bridge: { method: "start", namespace: "audioCapture" },
  channel: "comma:audio-capture:start",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "start",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.start",
  input: audioCaptureStartInputSchema,
  mock: unavailableAudioCaptureState,
  output: audioCaptureStateSchema,
  permission: "audio-capture.record",
  sessionAdmission: "required",
  webFallback: unavailableAudioCaptureState,
});

export const audioCaptureCancelCapability = defineNativeCapability({
  bridge: { method: "cancel", namespace: "audioCapture" },
  channel: "comma:audio-capture:cancel",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "cancel",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.cancel",
  input: z.void(),
  mock: unavailableAudioCaptureState,
  output: audioCaptureStateSchema,
  permission: "audio-capture.record",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Discards the in-flight local recording; refusing this while signed out would strand the tap.",
  webFallback: unavailableAudioCaptureState,
});

export const audioCapturePauseCapability = defineNativeCapability({
  bridge: { method: "pause", namespace: "audioCapture" },
  channel: "comma:audio-capture:pause",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "pause",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.pause",
  input: z.void(),
  mock: unavailableAudioCaptureState,
  output: audioCaptureStateSchema,
  permission: "audio-capture.record",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Holds the in-flight local recording; the tap stays open and nothing leaves the machine.",
  webFallback: unavailableAudioCaptureState,
});

export const audioCaptureResumeCapability = defineNativeCapability({
  bridge: { method: "resume", namespace: "audioCapture" },
  channel: "comma:audio-capture:resume",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "resume",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.resume",
  input: z.void(),
  mock: unavailableAudioCaptureState,
  output: audioCaptureStateSchema,
  permission: "audio-capture.record",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Continues a paused local recording on the tap this machine already holds.",
  webFallback: unavailableAudioCaptureState,
});

const audioCaptureOpenSettingsResultSchema = z.object({ opened: z.boolean() }).strict();
const audioCaptureOpenRecordingsFolderResultSchema = z
  .object({
    opened: z.boolean(),
    repairedCount: z.number().int().nonnegative(),
  })
  .strict();

export type AudioCaptureOpenRecordingsFolderResult = z.infer<
  typeof audioCaptureOpenRecordingsFolderResultSchema
>;

export const audioCaptureOpenPermissionSettingsCapability = defineNativeCapability({
  bridge: { method: "openPermissionSettings", namespace: "audioCapture" },
  channel: "comma:audio-capture:open-permission-settings",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "openPermissionSettings",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.openPermissionSettings",
  input: z.void(),
  mock: { opened: false },
  output: audioCaptureOpenSettingsResultSchema,
  permission: "audio-capture.settings",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the macOS Privacy pane for system audio recording; no Session state involved.",
  webFallback: { opened: false },
});

export const audioCaptureOpenRecordingsFolderCapability = defineNativeCapability({
  bridge: { method: "openRecordingsFolder", namespace: "audioCapture" },
  channel: "comma:audio-capture:open-recordings-folder",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "openRecordingsFolder",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.openRecordingsFolder",
  input: z.void(),
  mock: { opened: false, repairedCount: 0 },
  output: audioCaptureOpenRecordingsFolderResultSchema,
  permission: "audio-capture.settings",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the app's local recordings directory so the user can recover retained audio files; no Session state involved.",
  webFallback: { opened: false, repairedCount: 0 },
});

export const audioCaptureStopCapability = defineNativeCapability({
  bridge: { method: "stop", namespace: "audioCapture" },
  channel: "comma:audio-capture:stop",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "stop",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.stop",
  input: audioCaptureStopInputSchema,
  mock: unavailableAudioCaptureStopResult,
  output: audioCaptureStopResultSchema,
  // Saving writes into this installation's shared Drive under Session admission.
  permission: "audio-capture.record",
  sessionAdmission: "required",
  webFallback: unavailableAudioCaptureStopResult,
});

export const audioCaptureOpenSavedCapability = defineNativeCapability({
  bridge: { method: "openSaved", namespace: "audioCapture" },
  channel: "comma:audio-capture:open-saved",
  handler: {
    exportName: "AudioCaptureProvider",
    member: "openSaved",
    module: "../../../apps/electron/src/main/modules/audio-capture/index",
    provider: "audioCapture",
  },
  id: "audioCapture.openSaved",
  input: audioCaptureOpenSavedInputSchema,
  mock: { status: "unavailable" } as AudioCaptureOpenSavedResult,
  output: audioCaptureOpenSavedResultSchema,
  permission: "audio-capture.record",
  sessionAdmission: "required",
  webFallback: { status: "unavailable" } as AudioCaptureOpenSavedResult,
});

// ---------------------------------------------------------------------------
// Meeting presence — Main-owned "is the user in a call?" detector.
//
// Reports meeting apps that currently hold the microphone. Observation only:
// starting a recording is always a renderer decision so the prompt stays
// visible to the user.

export const meetingPresenceMeetingSchema = z
  .object({
    browserTabId: z.string().min(1).max(128).optional(),
    bundleIdentifier: z.string().min(1).max(255),
    /** Stable for the lifetime of one call; dismissing a prompt keys on it. */
    key: z.string().min(1).max(320),
    kind: z.enum(["native", "browser"]),
    name: z.string().min(1).max(255),
    processId: z.number().int().positive().max(4_194_304),
    since: z.number().int().nonnegative(),
    /** `ending` while the app has dropped the mic but the grace period runs. */
    status: z.enum(["active", "ending"]),
  })
  .strict();

export type MeetingPresenceMeeting = z.infer<typeof meetingPresenceMeetingSchema>;

export const meetingPresenceStateSchema = z
  .object({
    available: z.boolean(),
    meetings: z.array(meetingPresenceMeetingSchema).max(64),
    revision: z.number().int().positive(),
  })
  .strict();

export type MeetingPresenceState = z.infer<typeof meetingPresenceStateSchema>;

export const unavailableMeetingPresenceState: MeetingPresenceState = {
  available: false,
  meetings: [],
  revision: 1,
};

export const meetingPresenceIconCapability = defineNativeCapability({
  bridge: { method: "icon", namespace: "meetingPresence" },
  channel: "comma:meeting-presence:icon",
  handler: {
    exportName: "MeetingPresenceProvider",
    member: "icon",
    module: "../../../apps/electron/src/main/modules/meeting-presence/index",
    provider: "meetingPresence",
  },
  id: "meetingPresence.icon",
  input: z.object({ bundleIdentifier: z.string().min(1).max(255) }).strict(),
  output: z.string().startsWith("data:image/png;base64,").max(90_000).nullable(),
  payloadClass: "binary",
  permission: "meeting-presence.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the public OS icon of a catalogued meeting product on demand; no Session data or recording.",
  mock: null,
  webFallback: null,
});

export const meetingPresenceStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "meetingPresence" },
  channel: "comma:meeting-presence:state",
  handler: {
    exportName: "MeetingPresenceProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/meeting-presence/index",
    provider: "meetingPresence",
  },
  id: "meetingPresence.state",
  input: z.void(),
  mock: unavailableMeetingPresenceState,
  output: meetingPresenceStateSchema,
  permission: "meeting-presence.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads which local apps currently hold the microphone; no Session state or captured audio involved.",
  webFallback: unavailableMeetingPresenceState,
});

export const meetingPresenceStateChangedEvent = defineNativeEvent({
  channel: "comma:meeting-presence:state-changed",
  id: "meetingPresence.state.changed",
  mock: unavailableMeetingPresenceState,
  payload: meetingPresenceStateSchema,
  permission: meetingPresenceStateCapability.permission,
  target: { type: "all" },
});

export const meetingPresenceStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "meetingPresence" },
  get: meetingPresenceStateCapability,
  id: "meetingPresence.state",
  subscribe: meetingPresenceStateChangedEvent,
});

// -- proactivity ----------------------------------------------------------------
//
// Cross-space proactivity, lane F (a file card beside the focused input box). Main owns the engine, the sensor
// process (`CommaComputerUseDaemon --proactivity-sensor`, started as the Computer Use helper so it uses that app's
// Accessibility grant) and the card host; Settings reads this state and calls these commands. Nothing here is a
// Session read: the engine's one cloud call (`/v1/comma/proactive/file-decide`) goes through Main's credential.
export const proactivityStateSchema = z
  .object({
    sensorStatus: z.enum([
      "off",
      "starting",
      "running",
      "permission_required",
      "paused_screen_share",
      "error",
    ]),
    accessibilityGranted: z.boolean(),
    /** Only Main reads the file system (Files & Folders); the sensor never does. */
    filesAndFoldersScope: z.literal("electron_main"),
    /** Proactivity never asks for Screen Recording. */
    screenRecordingRequested: z.literal(false),
    allowlistedPasteApps: z
      .array(
        z
          .object({
            bundleId: z.string().max(255),
            appName: z.string().max(160),
            verified: z.boolean(),
          })
          .strict()
      )
      .max(64),
    todayStats: z
      .object({
        shownCount: z.number().int().nonnegative(),
        dailyShowLimit: z.number().int().nonnegative(),
        t1Calls: z.number().int().nonnegative(),
        dailyT1Limit: z.number().int().nonnegative(),
      })
      .strict(),
    authEpoch: z.number().int().nonnegative(),
    /** The person paused suggestions from Settings: no sampling and no card until they resume. */
    pausedByUser: z.boolean().default(false),
    /** Privacy-safe live trigger diagnostics (never contains user text, paths, titles, or URLs). */
    diagnostics: z
      .object({
        lastFocusBundleId: z.string().max(255).nullable(),
        lastFocusRole: z.string().max(64).nullable(),
        lastFocusVeto: z.string().max(64).nullable(),
        lastFocusEligible: z.boolean(),
        poolT0Count: z.number().int().nonnegative(),
        poolTotalCount: z.number().int().nonnegative(),
        lastEvalDecision: z.enum(["show", "abstain"]).nullable(),
        lastEvalReason: z.string().max(64).nullable(),
        lastEvalAtMs: z.number().int().nonnegative().nullable(),
      })
      .strict()
      .optional(),
  })
  .strict();
export type ProactivityState = z.infer<typeof proactivityStateSchema>;
export const offProactivityState: ProactivityState = {
  sensorStatus: "off",
  accessibilityGranted: false,
  filesAndFoldersScope: "electron_main",
  screenRecordingRequested: false,
  allowlistedPasteApps: [],
  todayStats: { shownCount: 0, dailyShowLimit: 8, t1Calls: 0, dailyT1Limit: 120 },
  authEpoch: 0,
  pausedByUser: false,
};
export const proactivityStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "proactivity" },
  channel: "comma:proactivity:state",
  handler: {
    exportName: "ProactivityProvider",
    member: "state",
    module: "../../../apps/electron/src/main/proactivity/proactivity-service",
    provider: "proactivity",
  },
  id: "proactivity.state",
  input: z.void(),
  mock: offProactivityState,
  output: proactivityStateSchema,
  permission: "proactivity.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads this device's sensor status and daily counters; no Session state or screen text.",
  webFallback: offProactivityState,
});
export const proactivityStateChangedEvent = defineNativeEvent({
  channel: "comma:proactivity:state-changed",
  id: "proactivity.state.changed",
  mock: offProactivityState,
  payload: proactivityStateSchema,
  permission: proactivityStateCapability.permission,
  target: { type: "all" },
});
export const proactivityStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "proactivity" },
  get: proactivityStateCapability,
  id: "proactivity.state",
  subscribe: proactivityStateChangedEvent,
});
const proactivityOkSchema = z.object({ ok: z.boolean() }).strict();
export const proactivityOpenAccessibilityPermissionCapability = defineNativeCapability({
  bridge: { method: "openAccessibilityPermission", namespace: "proactivity" },
  channel: "comma:proactivity:open-accessibility-permission",
  handler: {
    exportName: "ProactivityProvider",
    member: "openAccessibilityPermission",
    module: "../../../apps/electron/src/main/proactivity/proactivity-service",
    provider: "proactivity",
  },
  id: "proactivity.openAccessibilityPermission",
  input: z.object({}).strict(),
  mock: { opened: false },
  output: z.object({ opened: z.boolean() }).strict(),
  permission: "proactivity.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the Computer Use helper's Accessibility permission flow; no Session state.",
  webFallback: { opened: false },
});
export const proactivityPreviewFileCardCapability = defineNativeCapability({
  bridge: { method: "previewFileCard", namespace: "proactivity" },
  channel: "comma:proactivity:preview-file-card",
  handler: {
    exportName: "ProactivityProvider",
    member: "previewFileCard",
    module: "../../../apps/electron/src/main/proactivity/proactivity-service",
    provider: "proactivity",
  },
  id: "proactivity.previewFileCard",
  input: z
    .object({
      variant: z.enum(["image", "file"]),
      allowAutoPaste: z.boolean(),
      /** The preview box's frame in screen points (top-left origin); absent: inside the focused Comma window. */
      anchorRect: z
        .object({
          x: z.number().finite(),
          y: z.number().finite(),
          width: z.number().finite().nonnegative(),
          height: z.number().finite().nonnegative(),
        })
        .strict()
        .optional(),
    })
    .strict(),
  mock: { shown: false },
  output: z.object({ shown: z.boolean() }).strict(),
  permission: "proactivity.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Shows a sample file card from Settings with built-in sample data; reads no file and no Session state.",
  webFallback: { shown: false },
});
export const proactivityPickExcludedAppCapability = defineNativeCapability({
  bridge: { method: "pickExcludedApp", namespace: "proactivity" },
  channel: "comma:proactivity:pick-excluded-app",
  handler: {
    exportName: "ProactivityProvider",
    member: "pickExcludedApp",
    module: "../../../apps/electron/src/main/proactivity/proactivity-service",
    provider: "proactivity",
  },
  id: "proactivity.pickExcludedApp",
  input: z.object({}).strict(),
  mock: null,
  output: z
    .object({ bundleId: z.string().min(1).max(255), appName: z.string().max(160) })
    .strict()
    .nullable(),
  permission: "proactivity.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the macOS app chooser and reads the chosen app's bundle id and name from its Info.plist; no Session state.",
  webFallback: null,
});
export const proactivityPickAuthorizedDocFolderCapability = defineNativeCapability({
  bridge: { method: "pickAuthorizedDocFolder", namespace: "proactivity" },
  channel: "comma:proactivity:pick-authorized-doc-folder",
  handler: {
    exportName: "ProactivityProvider",
    member: "pickAuthorizedDocFolder",
    module: "../../../apps/electron/src/main/proactivity/proactivity-service",
    provider: "proactivity",
  },
  id: "proactivity.pickAuthorizedDocFolder",
  input: z.object({}).strict(),
  mock: null,
  output: z
    .object({ path: z.string().min(1).max(1024) })
    .strict()
    .nullable(),
  permission: "proactivity.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "The macOS folder picker returns a local path without using Session state.",
  webFallback: null,
});
export const proactivitySetPausedCapability = defineNativeCapability({
  bridge: { method: "setPaused", namespace: "proactivity" },
  channel: "comma:proactivity:set-paused",
  handler: {
    exportName: "ProactivityProvider",
    member: "setPaused",
    module: "../../../apps/electron/src/main/proactivity/proactivity-service",
    provider: "proactivity",
  },
  id: "proactivity.setPaused",
  input: z.object({ paused: z.boolean() }).strict(),
  mock: { ok: false, pausedByUser: false },
  output: z.object({ ok: z.boolean(), pausedByUser: z.boolean() }).strict(),
  permission: "proactivity.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Pauses or resumes this device's sensor until changed again or Comma restarts; no Session state.",
  webFallback: { ok: false, pausedByUser: false },
});
// -- proactive proposals (lanes T and R) ------------------------------------------
//
// Lanes T (ask to open a Task) and R (a silent PRD draft) in Main (REQ-TR-01..06, REQ-R-02..04, REQ-GOV-05). Main
// owns the anchor triggers, the Notch proposal slot, the memory-only draft preview and its lease, and every call to
// `/v1/comma/proactive/...`, made with Main's own credential and fenced by its authorization epoch. A draft's text
// lives only in Main's memory and the preview window's renderer: no command here writes it anywhere but the file the
// person picks in `saveDraftLocal`.
export const proactiveLaneSchema = z.enum(["R", "T"]);
export type ProactiveLane = z.infer<typeof proactiveLaneSchema>;
/**
 * A CLI a proactive Task may run on this computer, by the name this computer's station gives it (`claude`, `agy`):
 * the station is the one list of them, and what it names is shown and passed on as it is.
 */
export const localCliRuntimeSchema = z
  .string()
  .min(1)
  .max(64)
  .regex(/^[a-z0-9_-]+$/);
export type LocalCliRuntime = string;
export const PROACTIVE_CLIENT_CAPABILITIES = [
  "proactive-image",
  "proactive-demo",
] as const;
export const PROACTIVE_DRAFT_MAX_BYTES = 65_536;
export const PROACTIVE_IMAGE_CAPTION_MAX_BYTES = 4_096;
export const PROACTIVE_IMAGE_MAX_BYTES = 2_097_152;
export const PROACTIVE_IMAGE_BASE64_MAX_CHARS = 2_796_204;
export const PROACTIVE_DEMO_HTML_MAX_BYTES = 131_072;
const LONE_SURROGATE_RE =
  /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/;
const TextEncoderCtor = (
  globalThis as { TextEncoder?: new () => { encode(v: string): Uint8Array } }
).TextEncoder;
const DEMO_HTML_ENCODER = TextEncoderCtor ? new TextEncoderCtor() : undefined;
export function isValidDemoHtml(value: string): boolean {
  if (!value || value.length > PROACTIVE_DEMO_HTML_MAX_BYTES) return false;
  const wellFormed =
    typeof (value as { isWellFormed?: () => boolean }).isWellFormed === "function"
      ? (value as { isWellFormed: () => boolean }).isWellFormed()
      : !LONE_SURROGATE_RE.test(value);
  if (!wellFormed) return false;
  const bytes = DEMO_HTML_ENCODER
    ? DEMO_HTML_ENCODER.encode(value).byteLength
    : value.length * 3;
  return bytes >= 1 && bytes <= PROACTIVE_DEMO_HTML_MAX_BYTES;
}
export const proactiveImageMimeSchema = z.enum([
  "image/png",
  "image/jpeg",
  "image/webp",
]);
export type ProactiveImageMime = z.infer<typeof proactiveImageMimeSchema>;
export const PROACTIVE_IMAGE_EXTENSIONS: Record<ProactiveImageMime, string> = {
  "image/png": ".png",
  "image/jpeg": ".jpg",
  "image/webp": ".webp",
};
const CANONICAL_BASE64_RE =
  /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/][AQgw]==|[A-Za-z0-9+/]{2}[AEIMQUYcgkosw048]=)?$/;
export function decodeValidatedImage(
  b64: string,
  mime: ProactiveImageMime
): Uint8Array | null {
  const decode = (globalThis as { atob?: (data: string) => string }).atob;
  if (!decode || !b64 || b64.length > PROACTIVE_IMAGE_BASE64_MAX_CHARS) return null;
  if (!CANONICAL_BASE64_RE.test(b64)) return null;
  const bin = decode(b64);
  if (bin.length < 1 || bin.length > PROACTIVE_IMAGE_MAX_BYTES) return null;
  const ok =
    mime === "image/png"
      ? bin.startsWith("\x89PNG\r\n\x1a\n")
      : mime === "image/jpeg"
        ? bin.startsWith("\xff\xd8\xff")
        : bin.length >= 12 && bin.startsWith("RIFF") && bin.slice(8, 12) === "WEBP";
  return ok ? Uint8Array.from(bin, (c) => c.charCodeAt(0)) : null;
}
const proactiveIdSchema = z.string().min(1).max(256);
const proactiveErrorCodeSchema = z.string().min(1).max(64);
const proactiveWorkspaceIdSchema = z.string().min(1).max(256);
export const proactiveContributingSourceSchema = z
  .object({
    sourceId: z.string().max(256),
    toolkit: z.string().max(128),
    label: z.string().max(256),
    url: z.string().max(2_048),
    readStatus: z.enum(["verified", "unread"]),
  })
  .strict();
const proactiveDraftPreviewCommonFields = {
  draftId: proactiveIdSchema,
  draftRev: z.number().int().positive(),
  rowGeneration: z.number().int().positive(),
  rootKey: z.string().min(1).max(160),
  mailKey: proactiveIdSchema,
  intentEpoch: z.string().min(1).max(128),
  title: z.string().max(160),
  evidenceRev: z.string().max(128),
  validUntilMs: z.number().int().nonnegative(),
  expiresAtMs: z.number().int().nonnegative(),
  snapshotAtMs: z.number().int().nonnegative(),
  staleUnverified: z.boolean(),
  discussionUpdated: z.boolean(),
  contributingSources: z.array(proactiveContributingSourceSchema).max(16),
};
export const proactiveDraftPreviewSchema = z.discriminatedUnion("artifactKind", [
  z
    .object({
      ...proactiveDraftPreviewCommonFields,
      artifactKind: z.literal("prd"),
      bodyMarkdown: z.string().max(PROACTIVE_DRAFT_MAX_BYTES),
    })
    .strict(),
  z
    .object({
      ...proactiveDraftPreviewCommonFields,
      artifactKind: z.literal("image"),
      bodyMarkdown: z.string().max(PROACTIVE_IMAGE_CAPTION_MAX_BYTES),
      artifactMime: proactiveImageMimeSchema,
      imageBase64: z.string().min(1).max(PROACTIVE_IMAGE_BASE64_MAX_CHARS),
    })
    .strict(),
  z
    .object({
      ...proactiveDraftPreviewCommonFields,
      artifactKind: z.literal("demo"),
      bodyMarkdown: z.string().max(PROACTIVE_IMAGE_CAPTION_MAX_BYTES),
      artifactMime: z.literal("text/html"),
      demoHtml: z.string().refine(isValidDemoHtml),
    })
    .strict(),
]);
export type ProactiveDraftPreview = z.infer<typeof proactiveDraftPreviewSchema>;
/**
 * Where an Apply from a row or the preview window makes its Task: the cloud sandbox. A Task on this computer is
 * Main's own step after a local run confirmation (`runOnThisMac`): its one-time action
 * generation never passes the renderer.
 */
export const proactiveApplyTargetSchema = z
  .object({ kind: z.literal("sandbox") })
  .strict();
export type ProactiveApplyTarget = z.infer<typeof proactiveApplyTargetSchema>;
/**
 * Whose account a local launch of a runtime runs on, as this computer's station sees it: a profile the workspace lent
 * it (`workspace`, the workspace's quota), this computer's own sign-in of the CLI (`local_cli`, the person's), a model
 * server set up on this computer (`local_model`), or one of several (`mixed`).
 */
export const localCliAccountSourceSchema = z.enum([
  "workspace",
  "local_cli",
  "local_model",
  "mixed",
]);
export type LocalCliAccountSource = z.infer<typeof localCliAccountSourceSchema>;
/**
 * A runtime's switch on this computer, whether a launch of it could run here now (`available`: false greys it out;
 * the CLI is not installed, or no account here runs it), and on whose account (absent when it could not, or when the
 * station does not say).
 */
export const localCliPreferenceSchema = z
  .object({
    runtime: localCliRuntimeSchema,
    enabled: z.boolean(),
    available: z.boolean(),
    accountSource: localCliAccountSourceSchema.optional(),
    updatedAtMs: z.number().int().nonnegative(),
  })
  .strict();
export type LocalCliPreference = z.infer<typeof localCliPreferenceSchema>;

/**
 * What the memory-only preview window shows: the one draft it opened, as last verified (never swapped while it is
 * read: a newer discussion only sets `discussionUpdated`), and its lease. The draft's identity (`workspaceId`,
 * `draftId`, `draftRev` when known) names everything the window shows, loading and errors too: another draft is
 * another window's content. A discard's undo is not here: it stays in the proposal rows.
 */
export const proactiveDraftPreviewStateSchema = z
  .object({
    status: z.enum(["none", "loading", "open", "error"]),
    workspaceId: proactiveWorkspaceIdSchema.optional(),
    draftId: proactiveIdSchema.optional(),
    draftRev: z.number().int().positive().optional(),
    preview: proactiveDraftPreviewSchema.optional(),
    lease: z
      .object({
        validUntilMs: z.number().int().nonnegative(),
        renewing: z.boolean(),
      })
      .strict()
      .optional(),
    errorCode: proactiveErrorCodeSchema.optional(),
    retryable: z.boolean().optional(),
  })
  .strict();
export type ProactiveDraftPreviewState = z.infer<
  typeof proactiveDraftPreviewStateSchema
>;
export const noProactiveDraftPreviewState: ProactiveDraftPreviewState = {
  status: "none",
};

export const proactivityPreviewDraftCapability = defineNativeCapability({
  bridge: { method: "previewDraft", namespace: "proactivity" },
  channel: "comma:proactivity:preview-draft",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "previewDraft",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.previewDraft",
  input: z
    .object({
      workspaceId: proactiveWorkspaceIdSchema,
      draftId: proactiveIdSchema,
      draftRev: z.number().int().positive().optional(),
    })
    .strict(),
  mock: { ok: false, errorCode: "unavailable" },
  output: z
    .object({
      ok: z.boolean(),
      preview: proactiveDraftPreviewSchema.optional(),
      errorCode: proactiveErrorCodeSchema.optional(),
      retryable: z.boolean().optional(),
    })
    .strict(),
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Main calls /v1/comma/proactive with its own current-session credential under its authorization epoch; the renderer sends no credential and Main checks the workspace and device are its current ones.",
  webFallback: { ok: false, errorCode: "unavailable" },
});
export const proactivitySaveDraftLocalCapability = defineNativeCapability({
  bridge: { method: "saveDraftLocal", namespace: "proactivity" },
  channel: "comma:proactivity:save-draft-local",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "saveDraftLocal",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.saveDraftLocal",
  input: z
    .object({
      workspaceId: proactiveWorkspaceIdSchema,
      draftId: proactiveIdSchema,
      draftRev: z.number().int().positive(),
      suggestedFileName: z.string().min(1).max(255),
      burnAfterSave: z.boolean(),
    })
    .strict(),
  mock: { ok: false, errorCode: "unavailable" },
  output: z
    .object({
      ok: z.boolean(),
      savedPath: z.string().max(4_096).optional(),
      canceled: z.boolean().optional(),
      errorCode: proactiveErrorCodeSchema.optional(),
    })
    .strict(),
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Writes the draft revision Main holds in memory to the file the person picks in the native save dialog (temporary file, fsync, atomic rename); Main then acknowledges with its own credential.",
  webFallback: { ok: false, errorCode: "unavailable" },
});
export const proactivityDiscardDraftCapability = defineNativeCapability({
  bridge: { method: "discardDraft", namespace: "proactivity" },
  channel: "comma:proactivity:discard-draft",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "discardDraft",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.discardDraft",
  input: z
    .object({
      workspaceId: proactiveWorkspaceIdSchema,
      draftId: proactiveIdSchema,
      draftRev: z.number().int().positive(),
    })
    .strict(),
  mock: { ok: false },
  output: z
    .object({
      ok: z.boolean(),
      rowGeneration: z.number().int().positive().optional(),
      burnAtMs: z.number().int().nonnegative().optional(),
      undoWindowMs: z.number().int().nonnegative().optional(),
    })
    .strict(),
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Main calls /v1/comma/proactive with its own current-session credential under its authorization epoch; the renderer sends no credential and Main checks the workspace and device are its current ones.",
  webFallback: { ok: false },
});
export const proactivityApplyProposalCapability = defineNativeCapability({
  bridge: { method: "applyProposal", namespace: "proactivity" },
  channel: "comma:proactivity:apply-proposal",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "applyProposal",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.applyProposal",
  input: z
    .object({
      workspaceId: proactiveWorkspaceIdSchema,
      mailKey: proactiveIdSchema,
      lane: proactiveLaneSchema,
      draftId: proactiveIdSchema.optional(),
      draftRev: z.number().int().positive().optional(),
      intentEpoch: z.string().min(1).max(128),
      target: proactiveApplyTargetSchema,
    })
    .strict(),
  mock: { ok: false, errorCode: "unavailable" },
  output: z
    .object({
      ok: z.boolean(),
      taskId: z.string().max(256).optional(),
      conversationId: z.string().max(256).optional(),
      recovered: z.boolean().optional(),
      errorCode: proactiveErrorCodeSchema.optional(),
    })
    .strict(),
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Main calls /v1/comma/proactive with its own current-session credential under its authorization epoch; the renderer sends no credential and Main checks the workspace and device are its current ones.",
  webFallback: { ok: false, errorCode: "unavailable" },
});
export const proactivityOpenExternalSourceCapability = defineNativeCapability({
  bridge: { method: "openExternalSource", namespace: "proactivity" },
  channel: "comma:proactivity:open-external-source",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "openExternalSource",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.openExternalSource",
  input: z.object({ url: z.string().min(1).max(2_048) }).strict(),
  mock: { ok: false },
  output: proactivityOkSchema,
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens one https:// source link of the open preview in the default browser on an explicit click; nothing is fetched by Comma.",
  webFallback: { ok: false },
});
/** The owner's active drafts, as handles without their text: to open one after its proposal left. */
export const proactivityListDraftsCapability = defineNativeCapability({
  bridge: { method: "listDrafts", namespace: "proactivity" },
  channel: "comma:proactivity:list-drafts",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "listDrafts",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.listDrafts",
  input: z.object({ workspaceId: proactiveWorkspaceIdSchema }).strict(),
  mock: { ok: false, drafts: [], errorCode: "unavailable" },
  output: z
    .object({
      ok: z.boolean(),
      drafts: z
        .array(
          z
            .object({
              draftId: proactiveIdSchema,
              draftRev: z.number().int().positive(),
              rootKey: z.string().min(1).max(160),
              mailKey: proactiveIdSchema,
              title: z.string().max(160),
              expiresAtMs: z.number().int().nonnegative(),
            })
            .strict()
        )
        .max(64),
      errorCode: proactiveErrorCodeSchema.optional(),
    })
    .strict(),
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Main calls /v1/comma/proactive with its own current-session credential under its authorization epoch; the renderer sends no credential and Main checks the workspace and device are its current ones.",
  webFallback: { ok: false, drafts: [], errorCode: "unavailable" },
});
/**
 * The local run domain's current scope (REQ-GOV-05): the signed-in account, the workspace the app is in and this
 * computer's device in it, as Main alone knows them. `localRun` is Main's snapshot of it; every local run command
 * names the scope (and the draft) it was drawn from (`origin`), and Main refuses one that is not the current one,
 * before and after each step. An answer carries `ok` and why not, nothing else: what came of a command shows in the
 * snapshot alone, so an answer that comes late can rebuild nothing. A dialog and its form are the window's own.
 */
const localRunOriginShape = {
  workspaceId: proactiveWorkspaceIdSchema,
  deviceId: proactiveIdSchema,
  /** The account the window drew the scope for. */
  userId: z.string().min(1).max(256),
  /** The scope's entry it was drawn from (`scope.scopeEpoch`): leaving and coming back is another one. */
  scopeEpoch: z.number().int().nonnegative(),
};
const localRunTargetDirSchema = z.string().min(1).max(4_096);
/** The station's revision a grant was drawn against (`localRun.revision`). */
const localRunRevisionSchema = z.number().int().nonnegative();
export const localCliChoiceSchema = z
  .object({ runtime: localCliRuntimeSchema, targetDir: localRunTargetDirSchema })
  .strict();
export type LocalCliChoice = z.infer<typeof localCliChoiceSchema>;
export const proactiveLocalRunStateSchema = z
  .object({
    /** Null: no local run here (signed out, no device of this computer in the workspace, or Proactivity off). */
    scope: z
      .object({
        workspaceId: proactiveWorkspaceIdSchema,
        deviceId: proactiveIdSchema,
        userId: z.string().max(256),
        /** Moves each time the scope is entered, also when the same one is entered again: every command names it. */
        scopeEpoch: z.number().int().nonnegative(),
        userDisplay: z.string().max(512),
        workspaceName: z.string().max(256),
        deviceName: z.string().max(256),
      })
      .strict()
      .nullable(),
    /** The station's switches and remembered choice: being read, read (`ready`), or not readable now. */
    status: z.enum(["reading", "ready", "failed"]).optional(),
    /** The station's switches, while `ready`: every runtime it knows, in its order. */
    preferences: z.array(localCliPreferenceSchema).max(16).optional(),
    /** The remembered choice while it holds, while `ready`; null: none (the first run asks). */
    choice: localCliChoiceSchema.nullable().optional(),
    /**
     * The station's revision of the scope, while `ready`, from the same answer as `preferences` and `choice`: a grant
     * drawn from this snapshot names it.
     */
    revision: localRunRevisionSchema.optional(),
  })
  .strict();
export type ProactiveLocalRunState = z.infer<typeof proactiveLocalRunStateSchema>;
export const noProactiveLocalRunState: ProactiveLocalRunState = { scope: null };
const localRunAnswerSchema = z
  .object({ ok: z.boolean(), errorCode: proactiveErrorCodeSchema.optional() })
  .strict();
export const proactivityRefreshLocalRunCapability = defineNativeCapability({
  bridge: { method: "refreshLocalRun", namespace: "proactivity" },
  channel: "comma:proactivity:refresh-local-run",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "refreshLocalRun",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.refreshLocalRun",
  input: z.object(localRunOriginShape).strict(),
  mock: { ok: false, errorCode: "unavailable" },
  output: localRunAnswerSchema,
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "A local run command (REQ-GOV-05): Main checks the workspace, device and draft it names are its current ones before and after every step with this computer's station, and answers only whether it went through.",
  webFallback: { ok: false, errorCode: "unavailable" },
});
export const proactivitySetLocalCliPreferenceCapability = defineNativeCapability({
  bridge: { method: "setLocalCliPreference", namespace: "proactivity" },
  channel: "comma:proactivity:set-local-cli-preference",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "setLocalCliPreference",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.setLocalCliPreference",
  /** Turning on is a grant: it names the `revision` of the snapshot that drew the switch. Turning off names none. */
  input: z
    .object({
      ...localRunOriginShape,
      runtime: localCliRuntimeSchema,
      enabled: z.boolean(),
      revision: localRunRevisionSchema.optional(),
    })
    .strict()
    .refine((input) => input.enabled === (input.revision !== undefined), {
      message: "turning on names the drawn revision; turning off names none",
      path: ["revision"],
    }),
  mock: { ok: false, errorCode: "unavailable" },
  output: localRunAnswerSchema,
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Sets the person's per-(device, runtime) local CLI switch on this computer's station for Main's current scope; turning it on starts nothing.",
  webFallback: { ok: false, errorCode: "unavailable" },
});
export const proactivityPickTargetDirectoryCapability = defineNativeCapability({
  bridge: { method: "pickTargetDirectory", namespace: "proactivity" },
  channel: "comma:proactivity:pick-target-directory",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "pickTargetDirectory",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.pickTargetDirectory",
  /** The folder chooser: the chosen folder goes back to the window's own form, and nothing is kept or sent. */
  input: z.object(localRunOriginShape).strict(),
  mock: { ok: false, errorCode: "unavailable" },
  output: z.union([
    z.object({ ok: z.literal(true), targetDir: localRunTargetDirSchema }).strict(),
    z.object({ ok: z.literal(false), errorCode: proactiveErrorCodeSchema }).strict(),
  ]),
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the macOS folder chooser for Main's current scope and answers the chosen folder to the window that asked; it starts and grants nothing.",
  webFallback: { ok: false, errorCode: "unavailable" },
});
export const proactivitySaveLocalCliChoiceCapability = defineNativeCapability({
  bridge: { method: "saveLocalCliChoice", namespace: "proactivity" },
  channel: "comma:proactivity:save-local-cli-choice",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "saveLocalCliChoice",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.saveLocalCliChoice",
  /** Settings' Save: a grant, naming the `revision` of the snapshot that drew the form. */
  input: z
    .object({
      ...localRunOriginShape,
      runtime: localCliRuntimeSchema,
      targetDir: localRunTargetDirSchema,
      revision: localRunRevisionSchema,
    })
    .strict(),
  mock: { ok: false, errorCode: "unavailable" },
  output: localRunAnswerSchema,
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Remembers the person's runtime and folder on this computer's station for Main's current scope, refused there if a grant or revoke came after the revision it names; it starts nothing.",
  webFallback: { ok: false, errorCode: "unavailable" },
});
export const proactivityClearLocalCliChoiceCapability = defineNativeCapability({
  bridge: { method: "clearLocalCliChoice", namespace: "proactivity" },
  channel: "comma:proactivity:clear-local-cli-choice",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "clearLocalCliChoice",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.clearLocalCliChoice",
  /** Settings' Forget: every later run asks again. */
  input: z.object(localRunOriginShape).strict(),
  mock: { ok: false, errorCode: "unavailable" },
  output: localRunAnswerSchema,
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "A local run command (REQ-GOV-05): Main checks the workspace, device and draft it names are its current ones before and after every step with this computer's station, and answers only whether it went through.",
  webFallback: { ok: false, errorCode: "unavailable" },
});
export const proactivityRunOnThisMacCapability = defineNativeCapability({
  bridge: { method: "runOnThisMac", namespace: "proactivity" },
  channel: "comma:proactivity:run-on-this-mac",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "runOnThisMac",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.runOnThisMac",
  /**
   * Runs the shown draft's Task on this computer. `remembered`: with the remembered choice the window showed, which
   * this computer's station must hold now (else `confirmation_required`: the window asks with its dialog).
   * `confirmed`: the dialog's Run, a grant naming `revision`; Main remembers the choice, then confirms the run.
   */
  input: z
    .object({
      ...localRunOriginShape,
      draftId: proactiveIdSchema,
      draftRev: z.number().int().positive(),
      runtime: localCliRuntimeSchema,
      targetDir: localRunTargetDirSchema,
      mode: z.enum(["remembered", "confirmed"]),
      revision: localRunRevisionSchema.optional(),
    })
    .strict()
    .refine(
      (input) => (input.mode === "confirmed") === (input.revision !== undefined),
      {
        message:
          "the dialog's Run names the drawn revision; a run with the remembered choice names none",
        path: ["revision"],
      }
    ),
  mock: { ok: false, errorCode: "unavailable" },
  output: localRunAnswerSchema,
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Runs the shown draft's Task on this computer: Main records a one-time action generation, which never leaves Main, bound to its current account, workspace, device, runtime and folder with this computer's station (with the remembered choice only when the station holds that same one), and never starts anything itself.",
  webFallback: { ok: false, errorCode: "unavailable" },
});
export const proactivityLocalRunCapability = defineNativeCapability({
  bridge: { method: "localRun", namespace: "proactivity" },
  channel: "comma:proactivity:local-run",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "localRun",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.localRun",
  input: z.void(),
  mock: noProactiveLocalRunState,
  output: proactiveLocalRunStateSchema,
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads Main's in-memory snapshot of the current local run scope (switches, remembered choice); nothing is read from disk or the session store.",
  webFallback: noProactiveLocalRunState,
});
export const proactivityLocalRunChangedEvent = defineNativeEvent({
  channel: "comma:proactivity:local-run-changed",
  id: "proactivity.localRun.changed",
  mock: noProactiveLocalRunState,
  payload: proactiveLocalRunStateSchema,
  permission: proactivityLocalRunCapability.permission,
  target: { type: "all" },
});
export const proactivityLocalRunLeaf = defineNativeState({
  bridge: { method: "localRun", namespace: "proactivity" },
  get: proactivityLocalRunCapability,
  id: "proactivity.localRun",
  subscribe: proactivityLocalRunChangedEvent,
});
export const proactivityActivePreviewCapability = defineNativeCapability({
  bridge: { method: "activePreview", namespace: "proactivity" },
  channel: "comma:proactivity:active-preview",
  handler: {
    exportName: "ProactiveProposalsProvider",
    member: "activePreview",
    module: "../../../apps/electron/src/main/proactivity/tr-orchestrator",
    provider: "proactiveProposals",
  },
  id: "proactivity.activePreview",
  input: z.void(),
  mock: noProactiveDraftPreviewState,
  output: proactiveDraftPreviewStateSchema,
  permission: "proactivity.proposals",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the draft preview Main holds in memory for the preview window; nothing is read from disk or the session store.",
  webFallback: noProactiveDraftPreviewState,
});
export const proactivityActivePreviewChangedEvent = defineNativeEvent({
  channel: "comma:proactivity:active-preview-changed",
  id: "proactivity.activePreview.changed",
  mock: noProactiveDraftPreviewState,
  payload: proactiveDraftPreviewStateSchema,
  permission: proactivityActivePreviewCapability.permission,
  target: { type: "all" },
});
export const proactivityActivePreviewLeaf = defineNativeState({
  bridge: { method: "activePreview", namespace: "proactivity" },
  get: proactivityActivePreviewCapability,
  id: "proactivity.activePreview",
  subscribe: proactivityActivePreviewChangedEvent,
});
// The recorder window's geometry and pointer handling: Main owns the accessory window. What the recorder shows and
// does is the client core's (its `meetingRecorder` topic and calls).
export const meetingRecorderSetInteractiveCapability = defineNativeCapability({
  bridge: { method: "setInteractive", namespace: "meetingRecorder" },
  channel: "comma:meeting-recorder:setInteractive",
  handler: {
    exportName: "MeetingRecorderWindowProvider",
    member: "setInteractive",
    module: "../../../apps/electron/src/main/modules/meeting-recorder/index",
    provider: "meetingRecorder",
  },
  id: "meetingRecorder.setInteractive",
  input: z.object({ interactive: z.boolean() }).strict(),
  output: z.void(),
  mock: undefined,
  webFallback: undefined,
  permission: "meeting-recorder.window",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Changes only whether the recorder accessory window takes the pointer; Main owns the window.",
});
export const meetingRecorderWindowLayoutSchema = z
  .object({
    anchorY: z.number().finite().min(0).max(640).optional(),
    width: z.number().finite().min(1).max(720),
    height: z.number().finite().min(1).max(640),
  })
  .strict();
export type MeetingRecorderWindowLayout = z.infer<
  typeof meetingRecorderWindowLayoutSchema
>;
export const meetingRecorderWindowDragSchema = z
  .object({
    phase: z.enum(["start", "move", "end"]),
    screenX: z.number().finite(),
    screenY: z.number().finite(),
    reducedMotion: z.boolean().optional(),
  })
  .strict();
export type MeetingRecorderWindowDrag = z.infer<typeof meetingRecorderWindowDragSchema>;
export const meetingRecorderLayoutWindowCapability = defineNativeCapability({
  bridge: { method: "layoutWindow", namespace: "meetingRecorder" },
  channel: "comma:meeting-recorder:layoutWindow",
  handler: {
    exportName: "MeetingRecorderWindowProvider",
    member: "layoutWindow",
    module: "../../../apps/electron/src/main/modules/meeting-recorder/index",
    provider: "meetingRecorder",
  },
  id: "meetingRecorder.layoutWindow",
  input: meetingRecorderWindowLayoutSchema,
  output: z.void(),
  mock: undefined,
  webFallback: undefined,
  permission: "meeting-recorder.window",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Changes only the bounded recorder accessory geometry; Main owns its screen placement.",
});
export const meetingRecorderDragWindowCapability = defineNativeCapability({
  bridge: { method: "dragWindow", namespace: "meetingRecorder" },
  channel: "comma:meeting-recorder:dragWindow",
  handler: {
    exportName: "MeetingRecorderWindowProvider",
    member: "dragWindow",
    module: "../../../apps/electron/src/main/modules/meeting-recorder/index",
    provider: "meetingRecorder",
  },
  id: "meetingRecorder.dragWindow",
  input: meetingRecorderWindowDragSchema,
  output: z.void(),
  mock: undefined,
  webFallback: undefined,
  permission: "meeting-recorder.window",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Changes only the bounded recorder accessory geometry; Main owns its screen placement.",
});
// -- airDrop ----------------------------------------------------------------
//
// Main owns AirDrop consent and reception. The toast of the window that owns
// the destination chat and the Notch both project this state, and a decision
// from either answers the same pending offer. Received paths stay in Main.

/** A rendered preview's layout; its bytes come from `airDrop.preview`. */
export const airDropPreviewSchema = z
  .object({
    height: z.number().int().positive().max(4_096),
    mediaType: z.enum(["image/jpeg", "image/png"]),
    width: z.number().int().positive().max(4_096),
  })
  .strict();
export type AirDropPreview = z.infer<typeof airDropPreviewSchema>;
export const airDropTransferSchema = z
  .object({
    /** Received files remain on this Mac and are not all in the chat draft. */
    canReveal: z.boolean(),
    chatTitle: z.string().max(512).optional(),
    /** `workspace`: the chat's workspace went away, or the app switched from it, while the person decided. */
    failure: z
      .enum(["no_chat", "directory", "transfer", "attach", "workspace"])
      .optional(),
    files: z
      .array(
        z
          .object({
            kind: airDropFileKindSchema,
            name: z.string().min(1).max(512),
            /** Main renders a preview for each received file it can thumbnail. */
            preview: airDropPreviewSchema.optional(),
            size: z.number().int().nonnegative().optional(),
          })
          .strict()
      )
      .max(50),
    linkCount: z.number().int().min(0).max(50),
    phase: airDropTransferPhaseSchema,
    /**
     * Received fraction about once per second while receiving; absent when no
     * size is known. Estimates stop at 0.99 until the files are saved.
     */
    progress: z.number().min(0).max(1).optional(),
    requestId: z.string().uuid(),
    senderName: z.string().max(160).optional(),
    /** The window whose chat receives the files; only it raises the toast. */
    surfaceId: z.string().min(1).max(256).optional(),
    unattachedCount: z.number().int().min(0).max(50),
    /** The name of the chat's workspace, while the account has several. */
    workspaceLabel: z.string().max(256).optional(),
    workspaceKind: z.enum(["standard", "guest", "team"]).optional(),
  })
  .strict();
export type AirDropTransfer = z.infer<typeof airDropTransferSchema>;
export const airDropStateSchema = z
  .object({
    revision: z.number().int().nonnegative(),
    transfers: z.array(airDropTransferSchema).max(4),
  })
  .strict();
export type AirDropState = z.infer<typeof airDropStateSchema>;
export const emptyAirDropState: AirDropState = { revision: 0, transfers: [] };
export const airDropStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "airDrop" },
  channel: "comma:airdrop:state",
  handler: {
    exportName: "AirDropReceptionProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/airdrop/reception",
    provider: "airDrop",
  },
  id: "airDrop.state",
  input: z.void(),
  output: airDropStateSchema,
  mock: emptyAirDropState,
  webFallback: emptyAirDropState,
  permission: "airdrop.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads only Main's local AirDrop consent presentation; Main admits chat attachment intake against its current Session authority.",
});
export const airDropActCapability = defineNativeCapability({
  bridge: { method: "act", namespace: "airDrop" },
  channel: "comma:airdrop:act",
  handler: {
    exportName: "AirDropReceptionProvider",
    member: "act",
    module: "../../../apps/electron/src/main/modules/airdrop/reception",
    provider: "airDrop",
  },
  id: "airDrop.act",
  input: z
    .object({
      /** `hold` keeps a result on screen while the user looks at it; `release` lets it go. */
      action: z.enum(["accept", "decline", "dismiss", "hold", "release", "reveal"]),
      requestId: z.string().uuid(),
    })
    .strict(),
  output: airDropStateSchema,
  mock: emptyAirDropState,
  webFallback: emptyAirDropState,
  permission: "airdrop.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Answers only Main's pending local AirDrop consent or reveals files Main received; Main admits chat attachment intake against its current Session authority.",
});
const airDropPreviewImageSchema = z.custom<Uint8Array>(
  (value) =>
    value instanceof Uint8Array &&
    value.byteLength > 0 &&
    value.byteLength <= chatImagePreviewMaxBytes,
  "Expected preview image bytes no larger than 8 MiB."
);
export const airDropPreviewResultSchema = z.discriminatedUnion("status", [
  z
    .object({
      image: airDropPreviewImageSchema,
      mediaType: z.enum(["image/jpeg", "image/png"]),
      status: z.literal("ready"),
    })
    .strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);
export type AirDropPreviewResult = z.infer<typeof airDropPreviewResultSchema>;
const unavailableAirDropPreview: AirDropPreviewResult = { status: "unavailable" };
export const airDropPreviewCapability = defineNativeCapability({
  bridge: { method: "preview", namespace: "airDrop" },
  channel: "comma:airdrop:preview",
  handler: {
    exportName: "AirDropReceptionProvider",
    member: "preview",
    module: "../../../apps/electron/src/main/modules/airdrop/reception",
    provider: "airDrop",
  },
  id: "airDrop.preview",
  input: z
    .object({
      index: z.number().int().min(0).max(49),
      requestId: z.string().uuid(),
    })
    .strict(),
  mock: unavailableAirDropPreview,
  output: airDropPreviewResultSchema,
  payloadClass: "binary",
  permission: "airdrop.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads only a preview Main rendered for a file it received on this Mac; received paths never leave Main.",
  webFallback: unavailableAirDropPreview,
});
export const airDropStateChangedEvent = defineNativeEvent({
  channel: "comma:airdrop:state-changed",
  id: "airDrop.state.changed",
  mock: emptyAirDropState,
  payload: airDropStateSchema,
  permission: airDropStateCapability.permission,
  target: { type: "all" },
});
export const airDropStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "airDrop" },
  get: airDropStateCapability,
  id: "airDrop.state",
  subscribe: airDropStateChangedEvent,
});
// -- nearby -----------------------------------------------------------------
//
// Settings › Task requests › Add someone nearby. Main finds the Comma
// receivers around this computer, over AirDrop on a Mac and on the same local
// network on any desktop, and sends a picked one an invite link
// (`taskRequests.createInvite`) the way it was found; a receiver the local
// network cannot reach gets it over AirDrop when that reaches it, and is
// otherwise reported `unreachable`. On the other computer the link is held, not
// saved: Main brings the main window forward and it shows the connect card,
// which accepts the invite in the core and then answers, so the sender learns
// the answer.
// Nothing here is a Session read; the core reads and accepts the invite.

/** The token of a Comma invite link (`…invite=<token>`), as the core reads it (`taskRequestInviteToken`). */
export function nearbyInviteToken(url: string): string | null {
  return /[?&]invite=([A-Za-z0-9_-]{43})(?:[&#]|$)/.exec(url)?.[1] ?? null;
}
export const nearbyStateSchema = z
  .object({
    revision: z.number().int().nonnegative(),
    /** This computer can look for and ask people nearby: the AirDrop helper or a local network receiver. */
    available: z.boolean(),
    scan: z.enum(["idle", "scanning", "done", "failed"]),
    /** Comma receivers the last scan found, as they are found. */
    peers: z
      .array(
        z
          .object({
            id: z.string().min(1).max(256),
            /** The name the receiver shows in AirDrop, such as “Ada’s Comma”. */
            name: z.string().max(160),
            /** Found over AirDrop (right beside this Mac) or on the same local network. */
            via: z.enum(["airdrop", "wifi"]),
          })
          .strict()
      )
      .max(64),
    /**
     * Invites sent to peers: `asking` until the other person answers, `accepted`
     * or `unanswered` (declined, or no answer in time) after; `unreachable` when
     * the invite could not be delivered to their computer at all.
     */
    asks: z
      .array(
        z
          .object({
            peerId: z.string().min(1).max(256),
            status: z.enum(["asking", "accepted", "unanswered", "unreachable"]),
          })
          .strict()
      )
      .max(64),
    /** Invites someone nearby sent this Mac, held until this person answers or the sender gives up. */
    offers: z
      .array(
        z
          .object({
            invite: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
            requestId: z.string().uuid(),
            senderName: z.string().max(160).optional(),
            /** The window that shows the card (the main window); absent, any window does. */
            surfaceId: z.string().min(1).max(256).optional(),
          })
          .strict()
      )
      .max(4),
  })
  .strict();
export type NearbyState = z.infer<typeof nearbyStateSchema>;
export const emptyNearbyState: NearbyState = {
  revision: 0,
  available: false,
  scan: "idle",
  peers: [],
  asks: [],
  offers: [],
};
export const nearbyStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "nearby" },
  channel: "comma:nearby:state",
  handler: {
    exportName: "NearbyProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/airdrop/nearby",
    provider: "nearby",
  },
  id: "nearby.state",
  input: z.void(),
  output: nearbyStateSchema,
  mock: emptyNearbyState,
  webFallback: emptyNearbyState,
  permission: "airdrop.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads only Main's local AirDrop scan and held offers; the core reads whose invite an offer carries.",
});
export const nearbyFindCapability = defineNativeCapability({
  bridge: { method: "find", namespace: "nearby" },
  channel: "comma:nearby:find",
  handler: {
    exportName: "NearbyProvider",
    member: "find",
    module: "../../../apps/electron/src/main/modules/airdrop/nearby",
    provider: "nearby",
  },
  id: "nearby.find",
  input: z.void(),
  output: nearbyStateSchema,
  mock: emptyNearbyState,
  webFallback: emptyNearbyState,
  permission: "airdrop.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Scans for nearby Comma receivers over AirDrop (anonymous identity) and mDNS; no account data leaves this computer.",
});
export const nearbyAskCapability = defineNativeCapability({
  bridge: { method: "ask", namespace: "nearby" },
  channel: "comma:nearby:ask",
  handler: {
    exportName: "NearbyProvider",
    member: "ask",
    module: "../../../apps/electron/src/main/modules/airdrop/nearby",
    provider: "nearby",
  },
  id: "nearby.ask",
  input: z
    .object({
      /** An invite link the core made for this person (`taskRequests.createInvite`). */
      inviteUrl: z
        .string()
        .url()
        .max(2_048)
        .refine((url) => /^https?:/.test(url) && nearbyInviteToken(url) !== null, {
          message: "Expected a Comma invite link.",
        }),
      peerId: z.string().min(1).max(256),
    })
    .strict(),
  output: nearbyStateSchema,
  mock: emptyNearbyState,
  webFallback: emptyNearbyState,
  permission: "airdrop.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Sends only an invite link the core already made to a receiver the last scan found; the link itself grants nothing until the other person accepts it in their core.",
});
export const nearbyAnswerCapability = defineNativeCapability({
  bridge: { method: "answer", namespace: "nearby" },
  channel: "comma:nearby:answer",
  handler: {
    exportName: "NearbyProvider",
    member: "answer",
    module: "../../../apps/electron/src/main/modules/airdrop/nearby",
    provider: "nearby",
  },
  id: "nearby.answer",
  input: z
    .object({
      /** True once the core accepted the invite; false declines the offer. */
      accept: z.boolean(),
      requestId: z.string().uuid(),
    })
    .strict(),
  output: nearbyStateSchema,
  mock: emptyNearbyState,
  webFallback: emptyNearbyState,
  permission: "airdrop.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Answers only Main's held local AirDrop offer; the core accepted the invite against its own Session authority.",
});
export const nearbyStateChangedEvent = defineNativeEvent({
  channel: "comma:nearby:state-changed",
  id: "nearby.state.changed",
  mock: emptyNearbyState,
  payload: nearbyStateSchema,
  permission: nearbyStateCapability.permission,
  target: { type: "all" },
});
export const nearbyStateLeaf = defineNativeState({
  bridge: { method: "state", namespace: "nearby" },
  get: nearbyStateCapability,
  id: "nearby.state",
  subscribe: nearbyStateChangedEvent,
});
// -- synchronicity ----------------------------------------------------------
//
// The bundled synchronicity node: Main owns one daemon per install, in a data
// directory of its own, and the renderer reads the unified tree through it.
// Every leaf is local-only: the node is this machine's, and nothing here
// touches Session state or authenticated transport.

export const synchronicitySpaceSchema = z
  .object({
    /**
     * Whether the cluster's files for a space this node publishes are written
     * into its folder as they appear.
     */
    autoAdopt: z.boolean(),
    /** Where a replica materializes the space; empty when this node keeps no local copy of it. */
    checkoutPath: z.string(),
    /** Bytes the replica holds; 0 without one. */
    heldSize: z.number(),
    id: z.string().min(1),
    /** This install's own name for the space; empty when it goes by its id. */
    label: z.string(),
    /** Whether this node keeps a durable copy (a replica) of the space. */
    replica: z.boolean(),
    /** The local directory this node publishes the space from; empty for a replica. */
    sourcePath: z.string(),
    sourcePaused: z.boolean().optional(),
    /** Whether this node owns a filesystem or API source that accepts mutations. */
    writable: z.boolean(),
  })
  .strict();

export type SynchronicitySpace = z.infer<typeof synchronicitySpaceSchema>;

export const synchronicityStateSchema = z
  .object({
    dataDir: z.string(),
    /** The space this install publishes from `localRoot`, present from first start. */
    defaultSpace: z.string(),
    /** What this machine calls itself; the label the cluster sees for it. */
    deviceName: z.string(),
    /** The membership zone naming this node; empty while it is key-named. */
    domain: z.string(),
    localRoot: z.string(),
    /** Bytes free to this account on the disk holding `localRoot`, as the system reads them; absent where unread. */
    localFreeBytes: z.number().int().nonnegative().optional(),
    /** `key:…` until the node is named by a zone. */
    origin: z.string(),
    /** Trusted origins known from this node and its live peers, local origin first. */
    origins: z.array(z.string()),
    /** Paths pinned on this device, as `<space>/<path>`: kept regardless of retention. */
    pins: z.array(z.string()),
    reason: z.string().optional(),
    spaces: z.array(synchronicitySpaceSchema),
    status: z.enum(["unavailable", "starting", "ready", "error"]),
  })
  .strict();

export type SynchronicityState = z.infer<typeof synchronicityStateSchema>;

const unavailableSynchronicityState: SynchronicityState = {
  dataDir: "",
  defaultSpace: "",
  deviceName: "",
  domain: "",
  localRoot: "",
  origin: "",
  origins: [],
  pins: [],
  spaces: [],
  status: "unavailable",
};

export const synchronicityStateCapability = defineNativeCapability({
  bridge: { method: "state", namespace: "synchronicity" },
  channel: "comma:synchronicity:state",
  handler: {
    exportName: "SynchronicityProvider",
    member: "state",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.state",
  input: z.void(),
  mock: unavailableSynchronicityState,
  output: synchronicityStateSchema,
  permission: "synchronicity.state.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads the bundled synchronicity node's local state without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityState,
});

export const synchronicityEntrySchema = z
  .object({
    /** BLAKE3 object root, hex; empty for content-less kinds. */
    contentRoot: z.string(),
    kind: z.enum(["file", "dir", "symlink", "tombstone", "socket"]),
    mtimeMs: z.number(),
    /** The origin whose version the policy selected. */
    origin: z.string(),
    path: z.string(),
    size: z.number(),
    /** More than one means origins disagree and the policy chose a side. */
    versions: z.number().int().nonnegative(),
  })
  .strict();

export type SynchronicityEntry = z.infer<typeof synchronicityEntrySchema>;

export const synchronicityListInputSchema = z
  .object({
    cursor: z.string().optional(),
    limit: z.number().int().min(1).max(1000).optional(),
    /** `newest` (default), `strict`, or `origin=<id>`: which version a divergent path shows. */
    policy: z.string().optional(),
    prefix: z.string().optional(),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityListInput = z.infer<typeof synchronicityListInputSchema>;

export const synchronicityListResultSchema = z
  .object({
    entries: z.array(synchronicityEntrySchema),
    /** Empty at the end of the listing. */
    nextCursor: z.string(),
  })
  .strict();

export type SynchronicityListResult = z.infer<typeof synchronicityListResultSchema>;

const emptySynchronicityListResult: SynchronicityListResult = {
  entries: [],
  nextCursor: "",
};

export const synchronicityListCapability = defineNativeCapability({
  bridge: { method: "list", namespace: "synchronicity" },
  channel: "comma:synchronicity:list",
  handler: {
    exportName: "SynchronicityProvider",
    member: "list",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.list",
  input: synchronicityListInputSchema,
  mock: emptySynchronicityListResult,
  output: synchronicityListResultSchema,
  permission: "synchronicity.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Lists the local synchronicity node's unified tree without Session state or authenticated transport.",
  webFallback: emptySynchronicityListResult,
});

/** Renderer preview ceiling; downloads use the separate Main-owned stream. */
export const synchronicityReadMaxBytes = fileDownloadMaxBytes;

export const synchronicityReadInputSchema = z
  .object({
    length: z.number().int().min(1).max(synchronicityReadMaxBytes),
    offset: z.number().int().nonnegative(),
    path: z.string().min(1),
    /** `newest` (default), `strict`, or `origin=<id>`. */
    policy: z.string().optional(),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityReadInput = z.infer<typeof synchronicityReadInputSchema>;

export const synchronicityReadResultSchema = z
  .object({
    /** This bounded preview range's bytes, base64. */
    content: z.string(),
    /** The immutable object selected for this range. */
    contentRoot: z.string().min(1),
    eof: z.boolean(),
    length: z.number().int().nonnegative().max(synchronicityReadMaxBytes),
    offset: z.number().int().nonnegative(),
    /** The complete object size. */
    size: z.number(),
  })
  .strict();

export type SynchronicityReadResult = z.infer<typeof synchronicityReadResultSchema>;

const emptySynchronicityReadResult: SynchronicityReadResult = {
  content: "",
  contentRoot: "unavailable",
  eof: true,
  length: 0,
  offset: 0,
  size: 0,
};

export const synchronicityReadCapability = defineNativeCapability({
  bridge: { method: "read", namespace: "synchronicity" },
  channel: "comma:synchronicity:read",
  handler: {
    exportName: "SynchronicityProvider",
    member: "read",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.read",
  input: synchronicityReadInputSchema,
  mock: emptySynchronicityReadResult,
  output: synchronicityReadResultSchema,
  payloadClass: "binary",
  permission: "synchronicity.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads a file's verified content from the local synchronicity node without Session state or authenticated transport.",
  webFallback: emptySynchronicityReadResult,
});

export const synchronicitySaveDownloadInputSchema = z
  .object({
    fileName: fileDownloadFileNameSchema,
    path: z.string().min(1),
    /** `newest` (default), `strict`, or `origin=<id>`. */
    policy: z.string().optional(),
    relativeDir: fileDownloadRelativeDirSchema.optional(),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicitySaveDownloadInput = z.infer<
  typeof synchronicitySaveDownloadInputSchema
>;

export const synchronicitySaveDownloadCapability = defineNativeCapability({
  bridge: { method: "saveDownload", namespace: "synchronicity" },
  channel: "comma:synchronicity:save-download",
  handler: {
    exportName: "SynchronicityProvider",
    member: "saveDownload",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.saveDownload",
  input: synchronicitySaveDownloadInputSchema,
  mock: unavailableFilesSaveDownloadResult,
  output: filesSaveDownloadResultSchema,
  permission: "synchronicity.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Streams verified node content into the operating-system Downloads directory without Session state or authenticated transport.",
  webFallback: unavailableFilesSaveDownloadResult,
});

export const synchronicityOpenStreamInputSchema = z
  .object({
    /** The media type the stream is served as; only playable media streams. */
    contentType: z.string().regex(/^(?:audio|video)\/[a-z0-9][a-z0-9.+-]{0,126}$/),
    path: z.string().min(1),
    /** `newest` (default), `strict`, or `origin=<id>`. */
    policy: z.string().optional(),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityOpenStreamInput = z.infer<
  typeof synchronicityOpenStreamInputSchema
>;

export const synchronicityOpenStreamResultSchema = z.discriminatedUnion("status", [
  z
    .object({
      status: z.literal("opened"),
      /** An unguessable `comma-drive:` URL serving the selected object with HTTP ranges. */
      url: z.string().regex(/^comma-drive:\/\/stream\/[0-9a-f-]{36}$/),
    })
    .strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);

export type SynchronicityOpenStreamResult = z.infer<
  typeof synchronicityOpenStreamResultSchema
>;

const unavailableSynchronicityOpenStreamResult: SynchronicityOpenStreamResult = {
  status: "unavailable",
};

export const synchronicityOpenStreamCapability = defineNativeCapability({
  bridge: { method: "openStream", namespace: "synchronicity" },
  channel: "comma:synchronicity:open-stream",
  handler: {
    exportName: "SynchronicityProvider",
    member: "openStream",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.openStream",
  input: synchronicityOpenStreamInputSchema,
  mock: unavailableSynchronicityOpenStreamResult,
  output: synchronicityOpenStreamResultSchema,
  permission: "synchronicity.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Pins one verified node object behind a Main-served range URL without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityOpenStreamResult,
});

export type SynchronicityOpenLocalRootResult = FilesOpenDownloadResult;

export const synchronicityOpenLocalRootCapability = defineNativeCapability({
  bridge: { method: "openLocalRoot", namespace: "synchronicity" },
  channel: "comma:synchronicity:open-local-root",
  handler: {
    exportName: "SynchronicityProvider",
    member: "openLocalRoot",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.openLocalRoot",
  input: z.void(),
  mock: unavailableFilesOpenDownloadResult,
  output: filesOpenDownloadResultSchema,
  permission: "synchronicity.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the Main-owned local Drive root without accepting a renderer-supplied filesystem path.",
  webFallback: unavailableFilesOpenDownloadResult,
});

export const synchronicityVersionSchema = z
  .object({
    /** Origins asserting this version. */
    attestors: z.array(z.string()),
    kind: z.string(),
    /** Content root, hex; empty for a tombstone. */
    root: z.string(),
    seq: z.number(),
    size: z.number(),
  })
  .strict();

export type SynchronicityVersion = z.infer<typeof synchronicityVersionSchema>;

export const synchronicityVersionsInputSchema = z
  .object({
    path: z.string().min(1),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityVersionsInput = z.infer<
  typeof synchronicityVersionsInputSchema
>;

export const synchronicityVersionsResultSchema = z
  .object({ versions: z.array(synchronicityVersionSchema) })
  .strict();

export type SynchronicityVersionsResult = z.infer<
  typeof synchronicityVersionsResultSchema
>;

const emptySynchronicityVersionsResult: SynchronicityVersionsResult = { versions: [] };

export const synchronicityVersionsCapability = defineNativeCapability({
  bridge: { method: "versions", namespace: "synchronicity" },
  channel: "comma:synchronicity:versions",
  handler: {
    exportName: "SynchronicityProvider",
    member: "versions",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.versions",
  input: synchronicityVersionsInputSchema,
  mock: emptySynchronicityVersionsResult,
  output: synchronicityVersionsResultSchema,
  permission: "synchronicity.read",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reads every version of one path from the local synchronicity node without Session state or authenticated transport.",
  webFallback: emptySynchronicityVersionsResult,
});

export const synchronicityMutationResultSchema = z.discriminatedUnion("status", [
  z.object({ status: z.literal("done"), skipped: z.boolean().optional() }).strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);

export type SynchronicityMutationResult = z.infer<
  typeof synchronicityMutationResultSchema
>;

const unavailableSynchronicityMutation: SynchronicityMutationResult = {
  status: "unavailable",
};

/** Base64 expansion of the renderer upload ceiling; Main streams decoded bytes onward. */
export const synchronicityWriteMaxBase64Characters =
  4 * Math.ceil(fileDownloadMaxBytes / 3);

export const synchronicityWriteInputSchema = z
  .object({
    /** The file, base64. */
    content: z.string().max(synchronicityWriteMaxBase64Characters),
    path: z.string().min(1),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityWriteInput = z.infer<typeof synchronicityWriteInputSchema>;

export const synchronicityImportFileInputSchema = z
  .object({
    /** Main-local filesystem path derived from a user-picked File in preload. */
    sourcePath: z.string().min(1),
    path: z.string().min(1),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityImportFileInput = z.infer<
  typeof synchronicityImportFileInputSchema
>;

export interface NativeRendererSelectedFile {
  readonly lastModified: number;
  readonly name: string;
  readonly size: number;
  readonly type: string;
}

const rendererSelectedFileSchema = z.custom<NativeRendererSelectedFile>(
  (value) => typeof value === "object" && value !== null,
  "user-selected File"
);

export const synchronicityStageImportInputSchema = z
  .object({
    /** Main-local filesystem path derived from a user-picked File in preload. */
    sourcePath: z.string().min(1),
  })
  .strict();

export type SynchronicityStageImportInput = z.infer<
  typeof synchronicityStageImportInputSchema
>;

export const synchronicityStageImportRendererInputSchema = z
  .object({ source: rendererSelectedFileSchema })
  .strict();

export type SynchronicityStageImportRendererInput = z.infer<
  typeof synchronicityStageImportRendererInputSchema
>;

/** A picked file Main keeps for the client core to import (`ref`, opaque), or why it could not. */
export const synchronicityStageImportResultSchema = z.discriminatedUnion("status", [
  z
    .object({
      status: z.literal("staged"),
      ref: z.string().min(1),
      name: z.string().min(1),
      size: z.number().int().nonnegative(),
    })
    .strict(),
  z.object({ status: z.literal("unavailable") }).strict(),
]);

export type SynchronicityStageImportResult = z.infer<
  typeof synchronicityStageImportResultSchema
>;

const unavailableStagedImport: SynchronicityStageImportResult = {
  status: "unavailable",
};

export const synchronicityWriteCapability = defineNativeCapability({
  bridge: { method: "write", namespace: "synchronicity" },
  channel: "comma:synchronicity:write",
  handler: {
    exportName: "SynchronicityProvider",
    member: "write",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.write",
  input: synchronicityWriteInputSchema,
  mock: unavailableSynchronicityMutation,
  output: synchronicityMutationResultSchema,
  payloadClass: "binary",
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Writes a small renderer-originated file into the local synchronicity node without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityMutation,
});

export const synchronicityStageImportCapability = defineNativeCapability({
  bridge: { method: "stageImport", namespace: "synchronicity" },
  channel: "comma:synchronicity:stage-import",
  handler: {
    exportName: "SynchronicityProvider",
    member: "stageImport",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.stageImport",
  input: synchronicityStageImportInputSchema,
  mock: unavailableStagedImport,
  output: synchronicityStageImportResultSchema,
  permission: "synchronicity.write",
  preloadInput: synchronicityStageImportRendererInputSchema,
  preloadTransform: "file-path-from-file",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Keeps a preload-vetted local file in Main under an opaque reference the client core imports into the local synchronicity node; no path or bytes reach Session state.",
  webFallback: unavailableStagedImport,
});

export const synchronicityDeleteInputSchema = z
  .object({
    path: z.string().min(1),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityDeleteInput = z.infer<typeof synchronicityDeleteInputSchema>;

export const synchronicityDeleteCapability = defineNativeCapability({
  bridge: { method: "delete", namespace: "synchronicity" },
  channel: "comma:synchronicity:delete",
  handler: {
    exportName: "SynchronicityProvider",
    member: "delete",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.delete",
  input: synchronicityDeleteInputSchema,
  mock: unavailableSynchronicityMutation,
  output: synchronicityMutationResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Removes this node's copy of a path and publishes a tombstone without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityMutation,
});

export const synchronicityAdoptInputSchema = z
  .object({
    automatic: z.boolean().optional(),
    path: z.string().min(1),
    /** `newest`, `strict`, or `origin=<id>`. */
    select: z.string().min(1),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityAdoptInput = z.infer<typeof synchronicityAdoptInputSchema>;

export const synchronicityAdoptCapability = defineNativeCapability({
  bridge: { method: "adopt", namespace: "synchronicity" },
  channel: "comma:synchronicity:adopt",
  handler: {
    exportName: "SynchronicityProvider",
    member: "adopt",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.adopt",
  input: synchronicityAdoptInputSchema,
  mock: unavailableSynchronicityMutation,
  output: synchronicityMutationResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Adopts another origin's version of a path as this node's own without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityMutation,
});

export const synchronicityScanCapability = defineNativeCapability({
  bridge: { method: "scan", namespace: "synchronicity" },
  channel: "comma:synchronicity:scan",
  handler: {
    exportName: "SynchronicityProvider",
    member: "scan",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.scan",
  input: z.void(),
  mock: unavailableSynchronicityMutation,
  output: synchronicityMutationResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Rescans and publishes the local synchronicity node's sources without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityMutation,
});

export const synchronicitySetDomainInputSchema = z
  .object({
    /** The membership zone that names this node, as device enrollment answers it. */
    domain: z.string().min(1),
  })
  .strict();

export type SynchronicitySetDomainInput = z.infer<
  typeof synchronicitySetDomainInputSchema
>;

export const synchronicitySetDomainCapability = defineNativeCapability({
  bridge: { method: "setDomain", namespace: "synchronicity" },
  channel: "comma:synchronicity:set-domain",
  handler: {
    exportName: "SynchronicityProvider",
    member: "setDomain",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.setDomain",
  input: synchronicitySetDomainInputSchema,
  mock: unavailableSynchronicityState,
  output: synchronicityStateSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Binds the local synchronicity node to its membership zone and restarts it without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityState,
});

export const synchronicitySourceAddInputSchema = z
  .object({
    /** The local directory to publish. */
    path: z.string().min(1),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicitySourceAddInput = z.infer<
  typeof synchronicitySourceAddInputSchema
>;

export const synchronicitySourceAddCapability = defineNativeCapability({
  bridge: { method: "sourceAdd", namespace: "synchronicity" },
  channel: "comma:synchronicity:source-add",
  handler: {
    exportName: "SynchronicityProvider",
    member: "sourceAdd",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.sourceAdd",
  input: synchronicitySourceAddInputSchema,
  mock: unavailableSynchronicityMutation,
  output: synchronicityMutationResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Publishes a local folder as a space through the local synchronicity node without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityMutation,
});

export const synchronicitySourceRemoveInputSchema = z
  .object({
    space: z.string().min(1),
  })
  .strict();

export type SynchronicitySourceRemoveInput = z.infer<
  typeof synchronicitySourceRemoveInputSchema
>;

export const synchronicitySourceRemoveCapability = defineNativeCapability({
  bridge: { method: "sourceRemove", namespace: "synchronicity" },
  channel: "comma:synchronicity:source-remove",
  handler: {
    exportName: "SynchronicityProvider",
    member: "sourceRemove",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.sourceRemove",
  input: synchronicitySourceRemoveInputSchema,
  mock: unavailableSynchronicityMutation,
  output: synchronicityMutationResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Stops publishing a space from the local synchronicity node without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityMutation,
});

export const synchronicityReplicaSetInputSchema = z
  .object({
    /** Where the space is materialized on this device; empty removes the replica. */
    checkoutPath: z.string(),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityReplicaSetInput = z.infer<
  typeof synchronicityReplicaSetInputSchema
>;

export const synchronicityReplicaSetCapability = defineNativeCapability({
  bridge: { method: "replicaSet", namespace: "synchronicity" },
  channel: "comma:synchronicity:replica-set",
  handler: {
    exportName: "SynchronicityProvider",
    member: "replicaSet",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.replicaSet",
  input: synchronicityReplicaSetInputSchema,
  mock: unavailableSynchronicityMutation,
  output: synchronicityMutationResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Keeps or drops a local copy of a space through the local synchronicity node without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityMutation,
});

export const synchronicityReplicaSyncInputSchema = z
  .object({
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityReplicaSyncInput = z.infer<
  typeof synchronicityReplicaSyncInputSchema
>;

/** What one reconcile of a replica's checkout did to the files on disk. */
export const synchronicityReplicaSyncResultSchema = z
  .object({
    /** Paths the checkout could not write (a local edit in the way, say). */
    blocked: z.number().int().nonnegative(),
    current: z.number().int().nonnegative(),
    removed: z.number().int().nonnegative(),
    status: z.enum(["done", "unavailable"]),
    written: z.number().int().nonnegative(),
  })
  .strict();

export type SynchronicityReplicaSyncResult = z.infer<
  typeof synchronicityReplicaSyncResultSchema
>;

const unavailableSynchronicityReplicaSync: SynchronicityReplicaSyncResult = {
  blocked: 0,
  current: 0,
  removed: 0,
  status: "unavailable",
  written: 0,
};

export const synchronicityReplicaSyncCapability = defineNativeCapability({
  bridge: { method: "replicaSync", namespace: "synchronicity" },
  channel: "comma:synchronicity:replica-sync",
  handler: {
    exportName: "SynchronicityProvider",
    member: "replicaSync",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.replicaSync",
  input: synchronicityReplicaSyncInputSchema,
  mock: unavailableSynchronicityReplicaSync,
  output: synchronicityReplicaSyncResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Reconciles one replica's local copy through the local synchronicity node without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityReplicaSync,
});

export const synchronicityPinInputSchema = z
  .object({
    action: z.enum(["add", "rm"]),
    path: z.string().min(1),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityPinInput = z.infer<typeof synchronicityPinInputSchema>;

export const synchronicityPinCapability = defineNativeCapability({
  bridge: { method: "pin", namespace: "synchronicity" },
  channel: "comma:synchronicity:pin",
  handler: {
    exportName: "SynchronicityProvider",
    member: "pin",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.pin",
  input: synchronicityPinInputSchema,
  mock: unavailableSynchronicityMutation,
  output: synchronicityMutationResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Pins or unpins a path's bytes on the local synchronicity node without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityMutation,
});

export const synchronicityAdoptTreeInputSchema = z
  .object({
    /** Decide everything and write nothing. */
    dryRun: z.boolean(),
    /** Overwrite local files whose content differs from the selected version. */
    replace: z.boolean(),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicityAdoptTreeInput = z.infer<
  typeof synchronicityAdoptTreeInputSchema
>;

/** The node's verdict per path, as counts: written (or would be), already current, differing (left unless replaced), unwritable. */
export const synchronicityAdoptTreeResultSchema = z
  .object({
    adopt: z.number().int().nonnegative(),
    current: z.number().int().nonnegative(),
    differing: z.number().int().nonnegative(),
    skipped: z.number().int().nonnegative(),
    status: z.enum(["done", "unavailable"]),
  })
  .strict();

export type SynchronicityAdoptTreeResult = z.infer<
  typeof synchronicityAdoptTreeResultSchema
>;

const unavailableSynchronicityAdoptTree: SynchronicityAdoptTreeResult = {
  adopt: 0,
  current: 0,
  differing: 0,
  skipped: 0,
  status: "unavailable",
};

export const synchronicityAdoptTreeCapability = defineNativeCapability({
  bridge: { method: "adoptTree", namespace: "synchronicity" },
  channel: "comma:synchronicity:adopt-tree",
  handler: {
    exportName: "SynchronicityProvider",
    member: "adoptTree",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.adoptTree",
  input: synchronicityAdoptTreeInputSchema,
  mock: unavailableSynchronicityAdoptTree,
  output: synchronicityAdoptTreeResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Writes the cluster's files for a space into its local folder through the local synchronicity node without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityAdoptTree,
});

export const synchronicityRestartCapability = defineNativeCapability({
  bridge: { method: "restart", namespace: "synchronicity" },
  channel: "comma:synchronicity:restart",
  handler: {
    exportName: "SynchronicityProvider",
    member: "restart",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.restart",
  input: z.void(),
  mock: unavailableSynchronicityState,
  output: synchronicityStateSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Restarts the local synchronicity node without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityState,
});

export const synchronicityPickFolderResultSchema = z
  .object({
    /** The chosen directory; empty when the dialog was dismissed. */
    path: z.string(),
  })
  .strict();

export type SynchronicityPickFolderResult = z.infer<
  typeof synchronicityPickFolderResultSchema
>;

const dismissedSynchronicityPickFolder: SynchronicityPickFolderResult = { path: "" };

export const synchronicityPickFolderCapability = defineNativeCapability({
  bridge: { method: "pickFolder", namespace: "synchronicity" },
  channel: "comma:synchronicity:pick-folder",
  handler: {
    exportName: "SynchronicityProvider",
    member: "pickFolder",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.pickFolder",
  input: z.void(),
  mock: dismissedSynchronicityPickFolder,
  output: synchronicityPickFolderResultSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Opens the native folder dialog for a folder to publish, without Session state or authenticated transport.",
  webFallback: dismissedSynchronicityPickFolder,
});

export const synchronicitySpaceSettingsInputSchema = z
  .object({
    syncEnabled: z.boolean().optional(),
    label: z.string().optional(),
    space: z.string().min(1),
  })
  .strict();

export type SynchronicitySpaceSettingsInput = z.infer<
  typeof synchronicitySpaceSettingsInputSchema
>;

export const synchronicitySetSpaceSettingsCapability = defineNativeCapability({
  bridge: { method: "setSpaceSettings", namespace: "synchronicity" },
  channel: "comma:synchronicity:space-settings",
  handler: {
    exportName: "SynchronicityProvider",
    member: "setSpaceSettings",
    module: "../../../apps/electron/src/main/modules/synchronicity/index",
    provider: "synchronicity",
  },
  id: "synchronicity.setSpaceSettings",
  input: synchronicitySpaceSettingsInputSchema,
  mock: unavailableSynchronicityState,
  output: synchronicityStateSchema,
  permission: "synchronicity.write",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Changes this install's space label or local sync setting through the local synchronicity node, without Session state or authenticated transport.",
  webFallback: unavailableSynchronicityState,
});

// Application commands are invitations to the mounted product surface. They do
// not grant file, recording, or session authority; those handlers retain admission.
export const applicationMenuCommandSchema = z.enum([
  "go-settings",
  "go-comma-assistant",
  "go-search",
  "go-inbox",
  "go-drive",
  "go-tasks",
  "go-plugins",
  "go-routines",
  "go-shortcuts",
  "go-recording-settings",
  "new-task",
  "history-back",
  "history-forward",
  "toggle-page-sidebar",
  "toggle-right-sidebar",
  "toggle-comma-chat",
  "record-start",
  "record-pause",
  "record-resume",
  "record-stop",
  "drive-upload",
  "drive-upload-folder",
  "drive-add-folder",
  "drive-download",
  "browser-new-tab",
  "browser-close-tab",
  "browser-next-tab",
  "browser-previous-tab",
  "check-updates",
]);
export type ApplicationMenuCommand = z.infer<typeof applicationMenuCommandSchema>;
export const applicationMenuItemsSchema = z
  .array(
    z.object({
      id: applicationMenuCommandSchema,
      enabled: z.boolean(),
      checked: z.boolean().optional(),
      accelerator: z.string().max(80).optional(),
      shortcutLabel: z.string().max(80).optional(),
    })
  )
  .max(32);
export type ApplicationMenuItems = z.infer<typeof applicationMenuItemsSchema>;
export const applicationMenuUpdateCapability = defineNativeCapability({
  bridge: { method: "update", namespace: "applicationMenu" },
  channel: "comma:application-menu:update",
  handler: {
    exportName: "ApplicationMenuProvider",
    member: "update",
    module: "../../../apps/electron/src/main/application-menu-provider",
    provider: "applicationMenu",
  },
  id: "applicationMenu.update",
  input: z.object({
    items: applicationMenuItemsSchema,
    locale: z.enum(["en", "zh-CN"]),
  }),
  output: z.void(),
  mock: undefined,
  webFallback: undefined,
  permission: "application-menu.control",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Updates local menu presentation only; each selected operation retains its own admission.",
});
export const applicationMenuCommandEvent = defineNativeEvent({
  bridge: { method: "onCommand", namespace: "applicationMenu" },
  channel: "comma:application-menu:command",
  id: "applicationMenu.command",
  payload: applicationMenuCommandSchema,
  mock: "go-search",
  permission: "application-menu.control",
  target: { role: "main-window", type: "role" },
});

// The desktop's voice call audio (the core's voice-call.ts runs the call). Main's `comma.voice.v1` socket hands the
// main window what the Router says, in the order it came: the call's start, 24 kHz PCM16 frames, the marks Salix asks
// to hear back once played, a clear when the caller interrupts, and the end. The window answers each mark when its
// audio has played and hands Main its microphone, in frames of the same format, one way (50 a second: no answer is
// awaited for each). No key or transcript crosses.
const voiceCallPcmSchema = z.custom<Uint8Array>(
  (value) =>
    value instanceof Uint8Array &&
    value.byteLength <= 16 * 1024 &&
    value.byteLength % 2 === 0,
  "PCM16 frame of at most 16 KiB"
);

export const voiceCallAudioSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("start") }).strict(),
  z.object({ kind: z.literal("audio"), pcm: voiceCallPcmSchema }).strict(),
  z.object({ kind: z.literal("mark"), name: z.string().min(1).max(256) }).strict(),
  z.object({ kind: z.literal("clear") }).strict(),
  z.object({ kind: z.literal("stop") }).strict(),
]);

export type VoiceCallAudio = z.infer<typeof voiceCallAudioSchema>;

export const voiceCallMicrophoneCapability = defineNativeCapability({
  bridge: { method: "microphone", namespace: "voiceCall" },
  channel: "comma:voice-call:microphone",
  handler: {
    exportName: "VoiceCallProvider",
    member: "microphone",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "voiceCall",
  },
  id: "voiceCall.microphone",
  input: voiceCallPcmSchema,
  mock: undefined,
  output: z.void(),
  payloadClass: "binary",
  permission: "voice-call.audio",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Hands Main's open voice call socket one microphone frame; Main holds the call's key.",
  transport: "ipc-send",
  webFallback: undefined,
});

export const voiceCallPlayedCapability = defineNativeCapability({
  bridge: { method: "played", namespace: "voiceCall" },
  channel: "comma:voice-call:played",
  handler: {
    exportName: "VoiceCallProvider",
    member: "played",
    module: "../../../apps/electron/src/main/modules/native/index",
    provider: "voiceCall",
  },
  id: "voiceCall.played",
  input: z.object({ name: z.string().min(1).max(256) }).strict(),
  mock: undefined,
  output: z.void(),
  permission: "voice-call.audio",
  sessionAdmission: "local_only",
  sessionAdmissionRationale:
    "Tells Main's open voice call socket that the audio before a mark has played.",
  webFallback: undefined,
});

export const voiceCallAudioEvent = defineNativeEvent({
  bridge: { method: "onAudio", namespace: "voiceCall" },
  channel: "comma:voice-call:audio",
  id: "voiceCall.audio",
  mock: { kind: "stop" },
  payload: voiceCallAudioSchema,
  permission: "voice-call.audio",
  target: { role: "main-window", type: "role" },
});

export const nativeCapabilityRegistry = [
  computerUsePermissionsCapability,
  computerUsePermissionFlowCapability,
  applicationMenuUpdateCapability,
  nativeInfoCapability,
  appPreferencesCapability,
  appPreferencesInitializeClientSettingsCapability,
  appPreferencesOpenLoginItemsSettingsCapability,
  appPreferencesRelaunchCapability,
  appPreferencesOpenNotificationSettingsCapability,
  appPreferencesRefreshLaunchAtLoginCapability,
  appPreferencesRequestNotificationAuthorizationCapability,
  appPreferencesRequestLocationAuthorizationCapability,
  appPreferencesRequestMicrophoneAuthorizationCapability,
  appPreferencesUpdateCapability,
  connectorRuntimeStateCapability,
  connectorRuntimeScopeCapability,
  connectorRuntimeSetScopeCapability,
  connectorRuntimeCopyConnectCommandCapability,
  localStationAccountsCapability,
  localStationSetAccountSourceCapability,
  localStationSignInCapability,
  localStationStopSignInCapability,
  macAppsStateCapability,
  macAppsSetEnabledCapability,
  macAppsOpenPrivacySettingsCapability,
  macAppsOpenItemCapability,
  macAppsIconsCapability,
  macAppsCalendarEventsCapability,
  blenderStateCapability,
  blenderSetEnabledCapability,
  blenderOpenCapability,
  blenderChooseAppCapability,
  skydiveAuthStateCapability,
  skydiveLoginCapability,
  skydiveCancelLoginCapability,
  skydiveImportAuthFileCapability,
  skydiveLogoutCapability,
  appearanceSetResolvedThemeCapability,
  appearanceFontFamiliesCapability,
  notchStatusCapability,
  notchShowCapability,
  notchUpdateCapability,
  notchHideCapability,
  notchOpenCapability,
  notchCloseCapability,
  notchToggleCapability,
  notchPulseCapability,
  notchPreviewCapability,
  notchStopCapability,
  surfacesStateCapability,
  surfacesWindowFullScreenCapability,
  surfacesWindowMaximizedCapability,
  surfacesWindowControlCapability,
  windowsCreateCapability,
  windowsFocusCapability,
  windowsFocusScreenCapability,
  windowsCloseCapability,
  onboardingPresentWindowCapability,
  onboardingCloseWindowCapability,
  onboardingOutputVolumeCapability,
  onboardingWindowCapability,
  clipboardReadTextCapability,
  clipboardReadImageCapability,
  clipboardWriteTextCapability,
  clipboardWriteImageCapability,
  shellOpenExternalCapability,
  filesSaveDownloadCapability,
  filesCopyDownloadCapability,
  filesListOpenApplicationsCapability,
  filesRevealDownloadCapability,
  filesOpenDownloadCapability,
  browserSidebarOpenCapability,
  browserSidebarUpdateCapability,
  browserSidebarCaptureCapability,
  browserSidebarNavigateCapability,
  browserSidebarCloseCapability,
  browserSidebarInspectCapability,
  browserSidebarDismissPasskeyCapability,
  browserSidebarSetAgentControlCapability,
  browserSidebarShowPermissionsCapability,
  browserSidebarListImportProfilesCapability,
  browserSidebarImportCookiesCapability,
  pointToAskActCapability,
  pointToAskAppIconCapability,
  pointToAskDictationTicketCapability,
  pointToAskTranscribeDictationCapability,
  sitePermissionMenuStateCapability,
  sitePermissionMenuActCapability,
  peersConnectCapability,
  coreOpenCapability,
  sessionStateCapability,
  localFilesPickCapability,
  localFilesPreviewCapability,
  transportStatusCapability,
  computeNodeStateCapability,
  computeNodeConfigureCapability,
  computeNodeRefreshCapability,
  computeNodeContinueCapability,
  computeNodeReauthorizeCapability,
  localComputeOverviewCapability,
  localComputeDisposeCapability,
  localComputeResumeCapability,
  hostMaintenanceStateCapability,
  maintainHostCapability,
  resumeHostMaintenanceCapability,
  computeRecoveryCandidatesCapability,
  computeRecoverCapability,
  localComputeWorkloadsCapability,
  computeNodeDrainCapability,
  computeNodeRemoveCapability,
  chatPickAttachmentsCapability,
  audioCaptureStateCapability,
  voiceCallMicrophoneCapability,
  voiceCallPlayedCapability,
  audioCaptureSourcesCapability,
  audioCaptureMicrophonesCapability,
  audioCaptureSelectMicrophoneCapability,
  audioCaptureStartCapability,
  audioCaptureStopCapability,
  audioCaptureOpenSavedCapability,
  audioCaptureCancelCapability,
  audioCapturePauseCapability,
  audioCaptureResumeCapability,
  audioCaptureOpenPermissionSettingsCapability,
  audioCaptureOpenRecordingsFolderCapability,
  meetingPresenceStateCapability,
  meetingPresenceIconCapability,
  proactivityStateCapability,
  proactivityOpenAccessibilityPermissionCapability,
  proactivityPreviewFileCardCapability,
  proactivityPickExcludedAppCapability,
  proactivityPickAuthorizedDocFolderCapability,
  proactivitySetPausedCapability,
  proactivityPreviewDraftCapability,
  proactivitySaveDraftLocalCapability,
  proactivityDiscardDraftCapability,
  proactivityApplyProposalCapability,
  proactivityOpenExternalSourceCapability,
  proactivityListDraftsCapability,
  proactivityRefreshLocalRunCapability,
  proactivitySetLocalCliPreferenceCapability,
  proactivityPickTargetDirectoryCapability,
  proactivitySaveLocalCliChoiceCapability,
  proactivityClearLocalCliChoiceCapability,
  proactivityRunOnThisMacCapability,
  proactivityLocalRunCapability,
  proactivityActivePreviewCapability,
  meetingRecorderSetInteractiveCapability,
  meetingRecorderLayoutWindowCapability,
  meetingRecorderDragWindowCapability,
  airDropStateCapability,
  airDropActCapability,
  airDropPreviewCapability,
  nearbyStateCapability,
  nearbyFindCapability,
  nearbyAskCapability,
  nearbyAnswerCapability,
  synchronicityStateCapability,
  synchronicityListCapability,
  synchronicityReadCapability,
  synchronicitySaveDownloadCapability,
  synchronicityOpenStreamCapability,
  synchronicityOpenLocalRootCapability,
  synchronicityVersionsCapability,
  synchronicityWriteCapability,
  synchronicityStageImportCapability,
  synchronicityDeleteCapability,
  synchronicityAdoptCapability,
  synchronicityScanCapability,
  synchronicitySetDomainCapability,
  synchronicitySourceAddCapability,
  synchronicitySourceRemoveCapability,
  synchronicityReplicaSetCapability,
  synchronicityReplicaSyncCapability,
  synchronicityPinCapability,
  synchronicityAdoptTreeCapability,
  synchronicityRestartCapability,
  synchronicityPickFolderCapability,
  synchronicitySetSpaceSettingsCapability,
] as const;

export const nativeEventRegistry = [
  applicationMenuCommandEvent,
  pointToAskChangedEvent,
  sitePermissionMenuChangedEvent,
  appPreferencesChangedEvent,
  connectorRuntimeStateChangedEvent,
  macAppsStateChangedEvent,
  blenderStateChangedEvent,
  skydiveAuthStateChangedEvent,
  browserSidebarChangedEvent,
  browserSidebarOpenTabRequestedEvent,
  browserSidebarCloseTabRequestedEvent,
  surfacesChangedEvent,
  surfacesWindowFullScreenChangedEvent,
  surfacesWindowMaximizedChangedEvent,
  onboardingWindowChangedEvent,
  onboardingHandoffEvent,
  notchHostEvent,
  sessionStateChangedEvent,
  messageNotificationsEvent,
  computeNodeStateChangedEvent,
  audioCaptureStateChangedEvent,
  audioCaptureTranscriptionFailedEvent,
  voiceCallAudioEvent,
  meetingPresenceStateChangedEvent,
  proactivityStateChangedEvent,
  proactivityActivePreviewChangedEvent,
  proactivityLocalRunChangedEvent,
  surfacesWindowResizeSettledEvent,
  airDropStateChangedEvent,
  nearbyStateChangedEvent,
] as const;

export const nativeStateRegistry = [
  sitePermissionMenuStateLeaf,
  appPreferencesStateLeaf,
  connectorRuntimeStateLeaf,
  macAppsStateLeaf,
  blenderStateLeaf,
  skydiveAuthStateLeaf,
  surfacesStateLeaf,
  surfacesWindowFullScreenStateLeaf,
  surfacesWindowMaximizedStateLeaf,
  onboardingWindowStateLeaf,
  sessionStateLeaf,
  computeNodeStateLeaf,
  audioCaptureStateLeaf,
  meetingPresenceStateLeaf,
  proactivityStateLeaf,
  proactivityActivePreviewLeaf,
  proactivityLocalRunLeaf,
  airDropStateLeaf,
  nearbyStateLeaf,
] as const;

function parseLeafFixture({
  capabilityId,
  fixture,
  schema,
  value,
}: {
  capabilityId: string;
  fixture: string;
  schema: z.ZodType<unknown>;
  value: unknown;
}) {
  const result = schema.safeParse(value);

  if (!result.success) {
    throw new Error(
      `${fixture} for ${capabilityId} does not satisfy its schema: ${result.error.message}`
    );
  }

  return result.data;
}
