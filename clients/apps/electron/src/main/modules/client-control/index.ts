import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { randomBytes, timingSafeEqual } from "node:crypto";
import { mkdir, readdir, rename, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import {
  airDropNameMaxLength,
  airDropNameSchema,
  appPreferencesPatchSchema,
  commaClientSettingsPatchSchema,
  defaultCommaClientSettings,
  notchSideWidthRange,
  type AppPreferences,
} from "@comma/native-bridge";
import { z } from "zod";
import { realMainClock } from "../../clock";
import type { AirDropService } from "../airdrop";
import { airDropSendInputSchema, type AirDropSendInput } from "../airdrop/sender";
import {
  BrowserAgentError,
  browserAgentInputSchemas,
  type BrowserAgentInput,
  type BrowserAgentOperation,
} from "../browser-sidebar/agent";

const MAX_REQUEST_BYTES = 64 * 1024;
const MAX_RESPONSE_BYTES = 1024 * 1024;
const MAX_SCREENSHOT_BYTES = 5 * 1024 * 1024;
const SCREENSHOT_RING_SIZE = 8;
const CLIENT_CONTROL_CLOSE_TIMEOUT_MS = 1_000;

export interface ClientControlBrowserTarget {
  tabId: string;
  title: string;
  url: string;
  visible: boolean;
}

export interface ClientControlBrowser {
  listClientTargets(): ClientControlBrowserTarget[];
  openClientTab(input: { url: string }): Promise<ClientControlBrowserTarget>;
  closeClientTab(input: { tabId: string }): Promise<void>;
  sendClientCdpCommand(input: {
    method: string;
    params: Record<string, unknown>;
    tabId: string;
  }): Promise<unknown>;
  runClientAgentCommand<Op extends BrowserAgentOperation>(
    op: Op,
    input: BrowserAgentInput[Op]
  ): Promise<Record<string, unknown>>;
  captureClientScreenshot(input: { tabId: string }): Promise<{
    pngImage: Uint8Array;
    target: ClientControlBrowserTarget;
  }>;
}

interface ClientControlPreferences {
  state(): AppPreferences | Promise<AppPreferences>;
  update(
    patch: z.output<typeof appPreferencesPatchSchema>
  ): AppPreferences | Promise<AppPreferences>;
}

interface ApiDeclaration {
  description: string;
  handler(input: unknown): Promise<unknown> | unknown;
  id: string;
  input: z.ZodType;
  /** Answers invalid input with its issues instead of HTTP 400, which the comma CLI shows without a body. */
  invalidInputResult?: boolean;
  usage: string;
}

interface ModuleDeclaration {
  apis: ApiDeclaration[];
  description: string;
  id: string;
}

export class CommaClientControlRegistry {
  readonly #modules: Map<string, ModuleDeclaration>;

  constructor(modules: ModuleDeclaration[]) {
    this.#modules = new Map(modules.map((module) => [module.id, module]));
  }

  list() {
    return {
      modules: [...this.#modules.values()].map(({ description, id }) => ({
        description,
        id,
      })),
    };
  }

  describe(moduleId: string) {
    const module = this.#modules.get(moduleId);
    if (!module) throw new ClientControlError(404, `Unknown module: ${moduleId}`);
    return {
      apis: module.apis.map(({ description, id, input, usage }) => ({
        description,
        id,
        inputSchema: z.toJSONSchema(input),
        usage,
      })),
      description: module.description,
      id: module.id,
    };
  }

  async invoke(request: unknown) {
    const parsed = invokeSchema.safeParse(request);
    if (!parsed.success)
      throw new ClientControlError(400, "Invalid invocation envelope.");
    const module = this.#modules.get(parsed.data.module);
    if (!module) {
      throw new ClientControlError(404, `Unknown module: ${parsed.data.module}`);
    }
    const api = module.apis.find((candidate) => candidate.id === parsed.data.api);
    if (!api) {
      throw new ClientControlError(
        404,
        `Unknown API: ${parsed.data.module}.${parsed.data.api}`
      );
    }
    const input = api.input.safeParse(parsed.data.input);
    if (!input.success) {
      if (api.invalidInputResult) {
        return {
          error: "invalid_input",
          issues: input.error.issues.slice(0, 10).map((issue) => ({
            message: issue.message,
            path: issue.path.join("."),
          })),
        };
      }
      throw new ClientControlError(400, "Invalid API input.");
    }
    return api.handler(input.data);
  }
}

const invokeSchema = z
  .object({
    api: z.string().trim().min(1).max(128),
    input: z.unknown(),
    module: z.string().trim().min(1).max(128),
  })
  .strict();

const emptyInputSchema = z.object({}).strict();
// The global settings an agent may change. systemNotifications stays the
// user's: it needs a macOS grant only they can give. The comma-settings
// product skill names who changes each setting; update it with this list,
// the client settings list below and the devices module.
const globalSettingsPatchSchema = z
  .object({
    airDropName: airDropNameSchema.nullable().optional(),
    keepAwakeWhenLidClosed: z.boolean().optional(),
    launchAtLogin: z.boolean().optional(),
    notchSideWidth: z
      .number()
      .int()
      .min(notchSideWidthRange.min)
      .max(notchSideWidthRange.max)
      .optional(),
    notificationSound: z.boolean().optional(),
    notifyRouterMessages: z.boolean().optional(),
    quickChatEnabled: z.boolean().optional(),
    showInAirDrop: z.boolean().optional(),
    showInDock: z.boolean().optional(),
    showInMenuBar: z.boolean().optional(),
    showInNotch: z.boolean().optional(),
  })
  .strict()
  .refine((patch) => Object.keys(patch).length > 0, {
    message: "At least one global setting must be provided.",
  });
// The client settings an agent may change: what the user could ask for in
// words. onboardingCompletedUserIds and routerProfileNoticeSeen record what
// the user has already seen; nothing an agent should rewrite.
// usageAnalyticsEnabled is the user's own consent to analytics.
// quickControlComputerUnrestricted lifts the limits on an agent, so only the
// user turns it on, past the warning in Settings.
const {
  onboardingCompletedUserIds: _onboardingCompletedUserIds,
  routerProfileNoticeSeen: _routerProfileNoticeSeen,
  usageAnalyticsEnabled: _usageAnalyticsEnabled,
  quickControlComputerUnrestricted: _quickControlComputerUnrestricted,
  ...agentClientSettingsShape
} = commaClientSettingsPatchSchema.shape;
const clientSettingsPatchSchema = z
  .object(agentClientSettingsShape)
  .strict()
  .refine((patch) => Object.keys(patch).length > 0, {
    message: "At least one client setting must be provided.",
  });
const browserTabInputSchema = z
  .object({
    tabId: z.string().trim().min(1).max(256),
  })
  .strict();
const browserOpenTabInputSchema = z
  .object({
    url: z
      .string()
      .trim()
      .min(1)
      .max(8_192)
      .url()
      .refine((value) => /^https?:\/\//i.test(value), {
        message: "In-app browser URLs must use http or https.",
      }),
  })
  .strict();
const cdpInputSchema = browserTabInputSchema
  .extend({
    method: z.string().trim().min(1).max(128),
    params: z.record(z.string(), z.unknown()).default({}),
  })
  .strict();

export function createCommaClientControlRegistry({
  airdrop,
  airdropSender,
  appPreferences,
  artifactRoot,
  browser,
  deviceAccess,
  relaunch,
}: {
  airdrop?: Pick<AirDropService, "status" | "files">;
  airdropSender?: {
    status(): unknown;
    find(): unknown;
    send(input: AirDropSendInput): unknown;
    operation(id: string): unknown;
    cancel(id: string): unknown;
  };
  appPreferences: ClientControlPreferences;
  artifactRoot: string;
  browser: ClientControlBrowser;
  deviceAccess?: (
    workspaceId: string,
    allow: boolean
  ) => Promise<{ allows_operations: boolean }>;
  /** Main's existing relaunch: it answers first and quits on a later turn. */
  relaunch: () => Promise<{ relaunching: boolean }>;
}) {
  let screenshotSequence = 0;
  let screenshotWriteTail = Promise.resolve();
  let initializedArtifacts = false;
  const retainedScreenshotPaths: string[] = [];
  const writeScreenshot = (capture: {
    pngImage: Uint8Array;
    target: ClientControlBrowserTarget;
  }) => {
    const task = screenshotWriteTail.then(async () => {
      const raw = capture.pngImage;
      if (raw.byteLength > MAX_SCREENSHOT_BYTES) {
        throw new ClientControlError(413, "Screenshot exceeds artifact limit.");
      }
      await mkdir(artifactRoot, { mode: 0o700, recursive: true });
      if (!initializedArtifacts) {
        initializedArtifacts = true;
        const stale = (await readdir(artifactRoot))
          .filter((name) => /^browser-.*\.png$/.test(name))
          .map((name) => join(artifactRoot, name));
        await Promise.all(stale.map((path) => rm(path, { force: true })));
      }

      const sequence = ++screenshotSequence;
      const nonce = randomBytes(8).toString("hex");
      const path = join(artifactRoot, `browser-${sequence}-${nonce}.png`);
      const temporary = `${path}.${process.pid}.tmp`;
      try {
        await writeFile(temporary, raw, { mode: 0o600 });
        await rename(temporary, path);
      } finally {
        await rm(temporary, { force: true }).catch(() => undefined);
      }
      retainedScreenshotPaths.push(path);
      while (retainedScreenshotPaths.length > SCREENSHOT_RING_SIZE) {
        const evicted = retainedScreenshotPaths.shift();
        if (evicted) await rm(evicted, { force: true });
      }
      return {
        mimeType: "image/png",
        path,
        size: raw.byteLength,
        target: capture.target,
      };
    });
    screenshotWriteTail = task.then(
      () => undefined,
      () => undefined
    );
    return task;
  };

  return new CommaClientControlRegistry([
    ...(airdrop
      ? [
          {
            id: "airdrop",
            description:
              "Receive files into the current chat draft after local consent. Find nearby devices and send local files when the user requests it.",
            apis: [
              {
                id: "status",
                description:
                  "Check helper availability and receiver state. Only receiving means users can send to Comma now.",
                input: emptyInputSchema,
                usage: "comma call airdrop status",
                handler: () => ({
                  ...airdrop.status(),
                  sender: airdropSender?.status(),
                }),
              },
              ...(airdropSender
                ? [
                    {
                      id: "find",
                      description:
                        "Start a bounded nearby-device scan. Returns an operationId immediately. Query operation until succeeded, then select the exact peer ID. Device names are not verified identities.",
                      input: emptyInputSchema,
                      usage: "comma call airdrop find",
                      handler: () => airDropResult(() => airdropSender.find()),
                    },
                    {
                      id: "send",
                      description:
                        "Send 1 to 50 distinct regular files, at most 1 GiB in total, to a peer from a successful scan within two minutes. The recipient gets them as one AirDrop request. Each path can be an absolute Mac file path or /drive/...; /drive uses Synch's existing local Drive mapping. Files must already be available locally. Copy Task VFS files into /drive with fs.copy_file first and allow Drive to sync. Requires the user's intended files and recipient. Use a UUID requestId and reuse it for the same API call. Returns immediately. Only a succeeded send operation confirms acknowledged delivery. No automatic retries.",
                      input: airDropSendInputSchema,
                      usage: `comma call airdrop send --json '{"requestId":"<UUID>","peerId":"<peer ID>","paths":["/drive/photo.png","/drive/report.pdf"]}'`,
                      handler: (input: unknown) =>
                        airDropResult(() =>
                          airdropSender.send(input as AirDropSendInput)
                        ),
                    },
                    {
                      id: "operation",
                      description:
                        "Query scan or send progress by operationId. Poll at most once every five seconds. Terminal states: succeeded, failed, cancelled, timed_out. Recent operations expire on sign-out or after 20 newer operations.",
                      input: z.object({ operationId: z.string().uuid() }).strict(),
                      usage: `comma call airdrop operation --json '{"operationId":"<operationId>"}'`,
                      handler: (input: unknown) =>
                        airDropResult(() =>
                          airdropSender.operation(
                            (input as { operationId: string }).operationId
                          )
                        ),
                    },
                    {
                      id: "cancel",
                      description:
                        "Cancel the active scan or send. This cannot recall files already delivered. Check the recipient before retrying an unconfirmed transfer.",
                      input: z.object({ operationId: z.string().uuid() }).strict(),
                      usage: `comma call airdrop cancel --json '{"operationId":"<operationId>"}'`,
                      handler: (input: unknown) =>
                        airDropResult(() =>
                          airdropSender.cancel(
                            (input as { operationId: string }).operationId
                          )
                        ),
                    },
                  ]
                : []),
              {
                id: "files",
                description:
                  "List completed local files for the returned receiverId. Use nextCursor as after. Recent metadata is bounded to 200 entries. truncated means older files must be listed from directory on this same device. Local save does not prove sender acknowledgement.",
                input: z
                  .object({
                    receiverId: z.string().uuid(),
                    after: z.number().int().min(0).default(0),
                    limit: z.number().int().min(1).max(100).default(50),
                  })
                  .strict(),
                usage: `comma call airdrop files --json '{"receiverId":"<receiverId>","after":0}'`,
                handler: (input: unknown) => {
                  const args = input as {
                    receiverId: string;
                    after: number;
                    limit: number;
                  };
                  return airdrop.files(args.receiverId, args.after, args.limit);
                },
              },
            ],
          },
        ]
      : []),
    ...(deviceAccess
      ? [
          {
            id: "devices",
            description: "Manage access through the local station.",
            apis: [
              {
                id: "set-access",
                description: "Set access for a locally supervised workspace station.",
                input: z
                  .object({
                    workspaceId: z.string().min(1).max(256),
                    allow_operations: z.boolean(),
                  })
                  .strict(),
                usage:
                  'comma call devices set-access --json \'{"workspaceId":"...","allow_operations":false}\'',
                handler: (input: unknown) => {
                  const value = input as {
                    workspaceId: string;
                    allow_operations: boolean;
                  };
                  return deviceAccess(value.workspaceId, value.allow_operations);
                },
              },
            ],
          },
        ]
      : []),
    {
      apis: [
        {
          description: "Read Main's current global application preferences.",
          handler: async () => {
            const { clientSettings: _clientSettings, ...globalSettings } =
              await appPreferences.state();
            return globalSettings;
          },
          id: "get",
          input: emptyInputSchema,
          usage: `comma call global-settings get`,
        },
        {
          description:
            "Update one or more Main-owned global application preferences. " +
            "keepAwakeWhenLidClosed keeps the user's Mac awake with the lid closed. " +
            "That drains the battery and can overheat a Mac in a bag, so turn it on " +
            "only when the user asks, and turn it off when that work ends. macOS runs " +
            "it only after the user allows Comma in System Settings › General › Login " +
            'Items. If the result has keepAwakeWhenLidClosedStatus "requires-approval", ' +
            "tell the user to allow Comma there. Only the user can give that approval. " +
            "showInNotch shows running Tasks and AirDrop around the Mac's notch; " +
            `notchSideWidth (${notchSideWidthRange.min} to ${notchSideWidthRange.max} points, ` +
            `default ${notchSideWidthRange.default}) is how far it reaches past each side. ` +
            "notifyRouterMessages and notificationSound control the notifications the " +
            "user's Router sends them; both apply only while systemNotifications is on, " +
            "which only the user changes. showInAirDrop lets nearby devices see Comma as " +
            "an AirDrop receiver, and airDropName is the name they see (at most " +
            `${airDropNameMaxLength} characters; null returns to the default, the user's ` +
            "name followed by ’s Comma). quickChatEnabled turns Quick Chat and its " +
            "shortcut on or off.",
          handler: (input) =>
            appPreferences.update(input as z.output<typeof appPreferencesPatchSchema>),
          id: "update",
          input: globalSettingsPatchSchema,
          usage: `comma call global-settings update --json '{"showInDock":false}'`,
        },
      ],
      description:
        "Read or update Comma's global desktop settings through Electron Main.",
      id: "global-settings",
    },
    {
      apis: [
        {
          description:
            "Read Main's current language, appearance, and shortcut settings.",
          handler: async () =>
            (await appPreferences.state()).clientSettings ??
            structuredClone(defaultCommaClientSettings),
          id: "get",
          input: emptyInputSchema,
          usage: `comma call client-settings get`,
        },
        {
          description:
            "Update language, appearance, the default home view, the Open Comma and Quick Chat shortcuts, the complete application shortcut override map, the sidebar order, meeting recording choices, or the session history, computer-use screen, Condensed Workspace and Voice Labs switches.",
          handler: async (input) =>
            (
              await appPreferences.update({
                clientSettings: input as z.output<typeof clientSettingsPatchSchema>,
              })
            ).clientSettings ?? structuredClone(defaultCommaClientSettings),
          id: "update",
          input: clientSettingsPatchSchema,
          usage: `comma call client-settings update --json '{"appearance":{"theme":"dark"}}'`,
        },
      ],
      description:
        "Read or update Comma's Main-owned language, appearance, and shortcuts.",
      id: "client-settings",
    },
    {
      apis: [
        {
          description:
            "Quit Comma through its ordinary shutdown and start it again. " +
            "Use it only when the user asks to restart Comma, or when a setting " +
            "applies only after a restart. relaunching false means this build " +
            "cannot restart itself: tell the user to restart Comma. The station " +
            "and every command that runs through it stop with Comma, so this " +
            "answer is the last thing you receive. To check, start a new command " +
            "after Comma is back: wait, then run comma modules. Never quit, kill " +
            "or start Comma in a different way (osascript, kill, open, launchctl, " +
            "a background script). Such a job can outlive the request and " +
            "restart Comma again and again.",
          // The provider answers before it quits: the server writes this answer
          // in the same turn, and the quit starts on a later one.
          handler: () => relaunch(),
          id: "restart",
          input: emptyInputSchema,
          usage: `comma call app restart`,
        },
      ],
      description: "Restart the Comma desktop app.",
      id: "app",
    },
    {
      apis: [
        {
          description:
            "Open a real Comma in-app browser tab and return its stable tab id once its native page is ready.",
          // A failure is a result, as for the agent commands below: the comma
          // CLI shows no HTTP error body.
          handler: async (input) => {
            try {
              return {
                target: await browser.openClientTab(
                  input as z.output<typeof browserOpenTabInputSchema>
                ),
              };
            } catch (error) {
              return {
                error: "browser_operation_failed",
                message: error instanceof Error ? error.message : String(error),
              };
            }
          },
          id: "open-tab",
          input: browserOpenTabInputSchema,
          usage: `comma call in-app-browser open-tab --json '{"url":"https://example.com/"}'`,
        },
        {
          description:
            "Close an in-app browser tab by its stable tab id. It answers once the tab is gone.",
          handler: async (input) => {
            const { tabId } = input as z.output<typeof browserTabInputSchema>;
            try {
              await browser.closeClientTab({ tabId });
              return { closed: { tabId } };
            } catch (error) {
              if (
                error instanceof BrowserAgentError &&
                error.reason === "user_took_control"
              ) {
                return {
                  error: error.reason,
                  message:
                    typeof error.details.message === "string"
                      ? error.details.message
                      : error.message,
                };
              }
              return {
                error: "browser_operation_failed",
                message: error instanceof Error ? error.message : String(error),
              };
            }
          },
          id: "close-tab",
          input: browserTabInputSchema,
          usage: `comma call in-app-browser close-tab --json '{"tabId":"..."}'`,
        },
        {
          description: "List live in-app browser tabs and their stable tab ids.",
          handler: () => ({ targets: browser.listClientTargets() }),
          id: "list-targets",
          input: emptyInputSchema,
          usage: `comma call in-app-browser list-targets`,
        },
        ...browserAgentApis(browser),
        {
          description:
            "Send one raw CDP command to the exact requested tab id. Prefer snapshot and the action APIs.",
          handler: async (input) => {
            try {
              return {
                result: await browser.sendClientCdpCommand(
                  input as z.output<typeof cdpInputSchema>
                ),
              };
            } catch (error) {
              if (
                error instanceof BrowserAgentError &&
                error.reason === "user_took_control"
              ) {
                return {
                  error: error.reason,
                  message:
                    typeof error.details.message === "string"
                      ? error.details.message
                      : error.message,
                };
              }
              throw error;
            }
          },
          id: "send-cdp-command",
          input: cdpInputSchema,
          usage: `comma call in-app-browser send-cdp-command --json '{"tabId":"...","method":"Runtime.evaluate","params":{"expression":"document.title"}}'`,
        },
        {
          description:
            "Capture the exact requested tab's WebContentsView into a unique bounded local PNG artifact.",
          handler: async (input) => {
            try {
              return writeScreenshot(
                await browser.captureClientScreenshot(
                  input as z.output<typeof browserTabInputSchema>
                )
              );
            } catch (error) {
              if (
                error instanceof BrowserAgentError &&
                error.reason === "user_took_control"
              ) {
                return {
                  error: error.reason,
                  message:
                    typeof error.details.message === "string"
                      ? error.details.message
                      : error.message,
                };
              }
              throw error;
            }
          },
          id: "capture-screenshot",
          input: browserTabInputSchema,
          usage: `comma call in-app-browser capture-screenshot --json '{"tabId":"..."}'`,
        },
      ],
      description:
        "Open, inspect, control, and close Comma's retained in-app browser tabs by stable tab id.",
      id: "in-app-browser",
    },
  ]);
}

const browserAgentApiDescriptions: Record<BrowserAgentOperation, string> = {
  snapshot:
    "Read the tab as an outline of roles, names, states and element refs ([e12]). " +
    'scope "viewport" (default), "full", or "subtree" with a ref; interactiveOnly drops text.',
  navigate: "Load an http(s) URL in the tab and return the receipt of the new page.",
  click:
    'Click an element by ref or target (text=Save, text="Save changes", ' +
    'role=button[name="Sign in"], or a CSS selector), or at x and y.',
  fill: "Replace the text of an input, textarea or editable element.",
  press:
    "Press a key or chord (Enter, Tab, ArrowDown, Shift+Tab, ControlOrMeta+a), on a target if given.",
  scroll: "Scroll the page by y (and x) pixels, or scroll a target into view.",
  select: "Choose an option of a <select> by value or visible label.",
  wait: "Wait up to timeoutMs (default 5000, at most 10000) for text, a CSS selector or urlContains.",
  actions:
    "Run up to ten steps ({op, ...} with op navigate, click, fill, press, scroll, select or wait) " +
    "in one call. It stops at the first step that cannot run and reports failedStep and stepsCompleted.",
  dialog:
    "Accept or dismiss the JavaScript dialog the receipt reported (promptText for a prompt).",
};

const browserAgentUsages: Record<BrowserAgentOperation, string> = {
  snapshot: `{"tabId":"...","scope":"full"}`,
  navigate: `{"tabId":"...","url":"https://example.com/"}`,
  click: `{"tabId":"...","ref":"e12"}`,
  fill: `{"tabId":"...","target":"role=textbox[name=Email]","text":"me@example.com"}`,
  press: `{"tabId":"...","key":"Enter"}`,
  scroll: `{"tabId":"...","y":600}`,
  select: `{"tabId":"...","ref":"e7","value":"Large"}`,
  wait: `{"tabId":"...","text":"Order placed"}`,
  actions: `{"tabId":"...","steps":[{"op":"fill","ref":"e3","text":"milk"},{"op":"press","key":"Enter"}]}`,
  dialog: `{"tabId":"...","action":"accept"}`,
};

// Every agent command answers with a result, failures included: the comma
// CLI hides HTTP error bodies, and the agent needs the reason to continue.
function browserAgentApis(browser: ClientControlBrowser): ApiDeclaration[] {
  return (Object.keys(browserAgentInputSchemas) as BrowserAgentOperation[]).map(
    (op) => ({
      description: browserAgentApiDescriptions[op],
      handler: async (input) => {
        try {
          return await browser.runClientAgentCommand(
            op,
            input as BrowserAgentInput[typeof op]
          );
        } catch (error) {
          return {
            error: "browser_operation_failed",
            message: error instanceof Error ? error.message : String(error),
          };
        }
      },
      id: op,
      input: browserAgentInputSchemas[op],
      invalidInputResult: true,
      usage: `comma call in-app-browser ${op} --json '${browserAgentUsages[op]}'`,
    })
  );
}

class ClientControlError extends Error {
  constructor(
    readonly status: number,
    message: string
  ) {
    super(message);
  }
}

// Preserve actionable local errors for the comma CLI, which hides HTTP error bodies.
async function airDropResult(operation: () => unknown) {
  try {
    return await operation();
  } catch (error) {
    return {
      status: "failed",
      error: error instanceof Error ? error.message : "AirDrop could not start.",
    };
  }
}

/**
 * An MCP server Main serves on this endpoint: one JSON-RPC message in, its reply
 * out, or null for a notification. The station forwards Salix's `client_mcp` here.
 */
export type ClientControlMcpServer = (
  message: unknown
) => Promise<Record<string, unknown> | null>;

export class ClientControlApiServer {
  readonly endpoint: string;
  readonly #server: ReturnType<typeof createServer>;
  #closePromise: Promise<void> | undefined;

  private constructor(server: ReturnType<typeof createServer>, endpoint: string) {
    this.#server = server;
    this.endpoint = endpoint;
  }

  static async open({
    registry,
    token,
    mcpServers = {},
  }: {
    registry: CommaClientControlRegistry;
    token: string;
    mcpServers?: Record<string, ClientControlMcpServer>;
  }) {
    if (!token) throw new Error("Client-control bearer is required.");
    const server = createServer((request, response) => {
      void handleRequest(request, response, registry, token, mcpServers);
    });
    server.headersTimeout = 5_000;
    server.keepAliveTimeout = 1_000;
    server.requestTimeout = 10_000;
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(0, "127.0.0.1", () => {
        server.off("error", reject);
        resolve();
      });
    });
    const address = server.address();
    if (!address || typeof address === "string") {
      server.close();
      throw new Error("Client-control server did not bind a TCP address.");
    }
    return new ClientControlApiServer(server, `http://127.0.0.1:${address.port}`);
  }

  async close() {
    this.#closePromise ??= new Promise<void>((resolve) => {
      let settled = false;
      const finish = () => {
        if (settled) return;
        settled = true;
        cancelForceClose();
        resolve();
      };
      // A client that keeps its connection open must not hold Main's close while a test clock stands still.
      const cancelForceClose = realMainClock.setTimer(
        CLIENT_CONTROL_CLOSE_TIMEOUT_MS,
        () => {
          this.#server.closeAllConnections();
          finish();
        }
      );
      this.#server.close(() => finish());
      this.#server.closeIdleConnections();
    });
    await this.#closePromise;
  }
}

async function handleRequest(
  request: IncomingMessage,
  response: ServerResponse,
  registry: CommaClientControlRegistry,
  token: string,
  mcpServers: Record<string, ClientControlMcpServer>
) {
  try {
    if (request.socket.remoteAddress !== "127.0.0.1") {
      throw new ClientControlError(403, "Loopback access required.");
    }
    if (!validBearer(request.headers.authorization, token)) {
      throw new ClientControlError(401, "Unauthorized.");
    }
    const url = new URL(request.url ?? "/", "http://127.0.0.1");
    let result: unknown;
    if (request.method === "GET" && url.pathname === "/v1/modules") {
      result = registry.list();
    } else if (request.method === "GET" && url.pathname.startsWith("/v1/modules/")) {
      result = registry.describe(
        decodeURIComponent(url.pathname.slice("/v1/modules/".length))
      );
    } else if (request.method === "POST" && url.pathname === "/v1/invoke") {
      result = await registry.invoke(
        JSON.parse((await readBody(request)).toString("utf8"))
      );
    } else if (request.method === "POST" && url.pathname.startsWith("/v1/mcp/")) {
      const mcp = mcpServers[decodeURIComponent(url.pathname.slice("/v1/mcp/".length))];
      if (!mcp) throw new ClientControlError(404, "Unknown MCP server.");
      const reply = await mcp(JSON.parse((await readBody(request)).toString("utf8")));
      if (reply === null) {
        response.statusCode = 202;
        response.end();
        return;
      }
      result = reply;
    } else {
      throw new ClientControlError(404, "Not found.");
    }
    writeJson(response, 200, result);
  } catch (error) {
    if (error instanceof ClientControlError) {
      writeJson(response, error.status, { error: error.message });
    } else if (error instanceof SyntaxError) {
      writeJson(response, 400, { error: "Invalid JSON body." });
    } else {
      writeJson(response, 500, { error: "Client-control request failed." });
    }
  }
}

function validBearer(header: string | undefined, token: string) {
  const presented = header?.startsWith("Bearer ") ? header.slice(7) : "";
  const left = Buffer.from(presented);
  const right = Buffer.from(token);
  return left.length === right.length && timingSafeEqual(left, right);
}

async function readBody(request: IncomingMessage) {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of request) {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    size += buffer.length;
    if (size > MAX_REQUEST_BYTES) {
      throw new ClientControlError(413, "Request body exceeds limit.");
    }
    chunks.push(buffer);
  }
  return Buffer.concat(chunks);
}

function writeJson(response: ServerResponse, status: number, value: unknown) {
  let body = Buffer.from(JSON.stringify(value));
  if (body.byteLength > MAX_RESPONSE_BYTES) {
    status = 413;
    body = Buffer.from(JSON.stringify({ error: "Response exceeds limit." }));
  }
  response.statusCode = status;
  response.setHeader("content-type", "application/json; charset=utf-8");
  response.setHeader("content-length", String(body.byteLength));
  response.setHeader("cache-control", "no-store");
  response.end(body);
}
