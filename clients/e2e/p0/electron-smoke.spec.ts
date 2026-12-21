import { electron, expect, test } from "../../apps/electron/e2e/electron-test";
import {
  encodeSessionPresenceExpectation,
  sessionExpectation,
  sessionPresenceExpectationHeader,
  type SessionLifecycleSnapshot,
} from "@comma/session-contract";
import type { TestInfo } from "@playwright/test";
import { existsSync } from "node:fs";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { findElectronWindowByNativeRole } from "../../apps/electron/src/test-support/electron-native-window";
import { recordElectronOnboardingCompleted } from "../helpers/electron-profile";
import { electronVideoOptions } from "../helpers/electron-video";
import {
  chatSmokeWorkspaceChat,
  chatSmokeAssistantReply,
  chatSmokeWorkspace,
  startChatSmokeStub,
} from "./chat-stub";

import { computerUseAppName } from "../../apps/electron/scripts/native-paths";
import { closeElectronTestApp } from "../../apps/electron/e2e/close-electron-test-app";

const electronAppDir = resolve(process.cwd(), "apps/electron");
const electronMain = resolve(electronAppDir, ".vite/build/main.js");
const computerUseHelperExecutable = resolve(
  electronAppDir,
  "dist/native",
  process.platform,
  process.arch,
  `native/macos/${computerUseAppName}.app/Contents/MacOS/CommaComputerUseDaemon`
);
const computerUseResourceBundles = ["ComputerUseHost_CUShared.bundle"].map((bundle) =>
  resolve(
    electronAppDir,
    "dist/native",
    process.platform,
    process.arch,
    `native/macos/${computerUseAppName}.app/Contents/Resources`,
    bundle
  )
);

function electronTestEnv() {
  const { ELECTRON_RUN_AS_NODE: _electronRunAsNode, ...env } = process.env;
  return {
    ...env,
    NODE_ENV: "test",
  };
}

function electronChatEnv(baseUrl: string) {
  return {
    ...electronTestEnv(),
    COMMA_API_BASE_URL: baseUrl,
    COMMA_ELECTRON_STARTUP_SESSION_EMAIL: "smoke@comma.local",
    COMMA_ELECTRON_STARTUP_SESSION_TOKEN: "p0-smoke-session-token",
  };
}

test("electron app boots with an isolated native bridge", async ({
  browserName: _browserName,
}, testInfo) => {
  const app = await electron.launch({
    args: [electronMain, "--lang=en-US"],
    cwd: electronAppDir,
    env: electronTestEnv(),
    ...electronVideoOptions(testInfo),
  });
  let failed = false;
  let video: { path(): Promise<string> } | null = null;

  try {
    const appWindow = await findElectronWindowByNativeRole(app, "main-window");
    video = appWindow.video();

    await appWindow.waitForLoadState("load");
    // The renderer reads app preferences from Main before its first render,
    // so the root fills an IPC round trip after the document loads.
    await expect(appWindow.locator("#root > *").first()).toBeAttached();
    await expect(
      appWindow.evaluate(() => {
        const rendererWindow = window as Window & {
          commaNative?: unknown;
          require?: unknown;
          process?: unknown;
        };

        return {
          hasRenderedRoot:
            (document.getElementById("root")?.childElementCount ?? 0) > 0,
          hasCommaNative: typeof rendererWindow.commaNative === "object",
          connectorStatusType:
            typeof rendererWindow.commaNative === "object" &&
            rendererWindow.commaNative !== null &&
            "connector" in rendererWindow.commaNative
              ? typeof (
                  rendererWindow.commaNative as {
                    connector?: { status?: unknown };
                  }
                ).connector?.status
              : "missing",
          requireType: typeof rendererWindow.require,
          processType: typeof rendererWindow.process,
        };
      })
    ).resolves.toEqual({
      hasRenderedRoot: true,
      hasCommaNative: true,
      connectorStatusType: "function",
      requireType: "undefined",
      processType: "undefined",
    });

    await test.step("native ComputerUse helper package is complete when built", () => {
      if (process.platform !== "darwin" || !existsSync(computerUseHelperExecutable)) {
        return;
      }

      for (const resourceBundle of computerUseResourceBundles) {
        expect(existsSync(resourceBundle)).toBe(true);
      }
    });
  } catch (error) {
    failed = true;
    throw error;
  } finally {
    await closeElectronTestApp(app);
    const videoPath = await video?.path();
    if (videoPath && failed) {
      await testInfo.attach("electron-video", {
        path: videoPath,
        contentType: "video/webm",
      });
    } else if (videoPath) {
      await rm(videoPath, { force: true });
    }
  }
});

// The two proxy checks use the same signed-in session. Only Chat changes
// conversation state. The stream probe has its own endpoint and request log.
async function startProxyApp(testInfo: TestInfo) {
  const probeAuthorizations: (string | undefined)[] = [];
  const stub = await startChatSmokeStub({
    additionalInboxConversations: [chatSmokeWorkspaceChat],
    extraRoutes(req, url, res) {
      if (req.method !== "GET" || url.pathname !== "/v1/streaming-flush-probe")
        return false;
      probeAuthorizations.push(req.headers.authorization);
      res.writeHead(200, {
        "cache-control": "no-cache",
        connection: "keep-alive",
        "content-type": "text/event-stream",
      });
      res.flushHeaders();
      writeProbeChunk(res, 1);
      setTimeout(() => {
        writeProbeChunk(res, 2);
        setTimeout(() => {
          writeProbeChunk(res, 3);
          res.end();
        }, 700);
      }, 700);
      return true;
    },
  });
  const userDataDir = await mkdtemp(join(tmpdir(), "comma-proxy-smoke-"));
  const video = electronVideoOptions(testInfo);
  try {
    recordElectronOnboardingCompleted(userDataDir, [stub.userId]);
    const app = await electron.launch(
      {
        args: [electronMain, "--lang=en-US", `--user-data-dir=${userDataDir}`],
        cwd: electronAppDir,
        env: electronChatEnv(stub.baseUrl),
        ...video,
      },
      { shared: !video.recordVideo }
    );
    return {
      app,
      stub,
      probeAuthorizations,
      recording: !!video.recordVideo,
      async close() {
        try {
          await closeElectronTestApp(app);
        } finally {
          await stub.close();
          await rm(userDataDir, { force: true, recursive: true });
        }
      },
    };
  } catch (error) {
    await stub.close();
    await rm(userDataDir, { force: true, recursive: true });
    throw error;
  }
}

let proxy: Awaited<ReturnType<typeof startProxyApp>> | undefined;
async function closeProxy() {
  const current = proxy;
  proxy = undefined;
  await current?.close();
}
test.afterAll(closeProxy);

// A recording belongs to one test. End its app before reading the video.
async function finishProxy(
  testInfo: TestInfo,
  failed: boolean,
  video: { path(): Promise<string> } | null
) {
  if (!proxy?.recording && !failed) return;
  await closeProxy();
  const videoPath = await video?.path();
  if (videoPath && failed) {
    await testInfo.attach("electron-video", {
      path: videoPath,
      contentType: "video/webm",
    });
  } else if (videoPath) {
    await rm(videoPath, { force: true });
  }
}

test("electron routes one Chat send through the Main-owned /v1 proxy", async ({
  browserName: _browserName,
}, testInfo) => {
  const { app, stub } = (proxy ??= await startProxyApp(testInfo));
  await app.context().addInitScript(installAssetsFetchRecorder);
  let failed = false;
  let video: { path(): Promise<string> } | null = null;

  try {
    const appWindow = await findElectronWindowByNativeRole(app, "main-window");
    video = appWindow.video();
    await appWindow.evaluate(installAssetsFetchRecorder);
    await appWindow.waitForLoadState("domcontentloaded");

    // The Inbox page stays at its address; the rail's bell now opens a popover.
    await appWindow.evaluate(() => {
      window.location.hash = "#/inbox";
    });
    const content = appWindow.getByRole("region", { name: "Content" });

    // The host list supplies the notification used to open this Chat.
    const workspaceChatItem = content.getByTestId("inbox-item");
    await expect(workspaceChatItem).toHaveCount(1);
    const workspaceChatUpdatedAt = chatSmokeWorkspaceChat.updated_at * 1_000;
    const expectedWorkspaceChatDate = new Intl.DateTimeFormat("en-US", {
      day: "numeric",
      month: "short",
    }).format(new Date(workspaceChatUpdatedAt));
    await expect(
      content.getByRole("heading", {
        name: expectedWorkspaceChatDate,
        exact: true,
      })
    ).toBeVisible();
    // Match InboxView's compact-time unit conversion. Each displayed unit is
    // rounded before the next conversion, which can differ by one day from a
    // single millisecond-to-day division at a rounding boundary.
    const ageSeconds = Math.max(
      0,
      Math.round((Date.now() - workspaceChatUpdatedAt) / 1_000)
    );
    const expectedWorkspaceChatAgeDays = Math.round(
      Math.round(Math.round(ageSeconds / 60) / 60) / 24
    );
    await expect(workspaceChatItem).toContainText(`${expectedWorkspaceChatAgeDays}d`);
    await workspaceChatItem.click();
    await expect(appWindow).toHaveURL(
      new RegExp(
        `#/inbox/${chatSmokeWorkspace.id}/${chatSmokeWorkspace.group_id}/${chatSmokeWorkspaceChat.id}$`
      )
    );

    const conversation = content.getByRole("region", { name: "Conversation" });
    const textbox = conversation.getByRole("textbox", { name: "AI prompt" });
    await textbox.fill("Electron bridge smoke");
    await conversation
      .getByRole("button", { name: "Send message", exact: true })
      .click();
    await expect(textbox).toHaveAttribute("contenteditable", "true");
    await expect(textbox).toHaveText("");
    await expect(conversation.getByText("Electron bridge smoke")).toBeVisible();
    await expect(conversation.getByText(chatSmokeAssistantReply)).toBeVisible();
    expect(stub.messageBodies).toEqual([
      expect.objectContaining({
        message: { text: "Electron bridge smoke", type: "text" },
      }),
    ]);
    expect(
      stub.authHeaders.some((header) => header === "Bearer p0-smoke-session-token")
    ).toBe(true);
    const rendererAssetsFetches = await appWindow.evaluate(() => {
      const windowWithRecorder = window as Window & {
        commaSmokeAssetsFetches?: AssetsFetchRecord[];
      };
      return windowWithRecorder.commaSmokeAssetsFetches ?? [];
    });
    // The core sends this Chat's requests through Main; the window sends none itself.
    expect(rendererAssetsFetches).toEqual([]);
  } catch (error) {
    failed = true;
    throw error;
  } finally {
    await finishProxy(testInfo, failed, video);
  }
});

test("electron assets proxy streams SSE chunks incrementally", async ({
  browserName: _browserName,
}, testInfo) => {
  const { app, probeAuthorizations } = (proxy ??= await startProxyApp(testInfo));
  let failed = false;
  let video: { path(): Promise<string> } | null = null;

  try {
    const appWindow = await findElectronWindowByNativeRole(app, "main-window");
    video = appWindow.video();
    await appWindow.waitForLoadState("domcontentloaded");

    const lifecycle = (await appWindow.evaluate(async () => {
      const scope = window as unknown as {
        commaNative?: {
          session?: {
            state?: { get?: () => Promise<unknown> };
          };
        };
      };
      return scope.commaNative?.session?.state?.get?.();
    })) as SessionLifecycleSnapshot | undefined;
    if (!lifecycle || lifecycle.phase !== "signed_in") {
      throw new Error("streaming flush probe requires a signed-in Main session");
    }
    const expectationHeaderValue = encodeSessionPresenceExpectation(
      sessionExpectation(lifecycle)
    );

    const result = await appWindow.evaluate(
      async ({ expectationHeaderName, expectationHeader }) => {
        const startedAt = performance.now();
        const response = await fetch("assets://./v1/streaming-flush-probe", {
          headers: {
            accept: "text/event-stream",
            // Main strips the window's own credential and adds the session's bearer.
            authorization: "Bearer renderer-forged-token",
            [expectationHeaderName]: expectationHeader,
          },
        });
        const reader = response.body?.getReader();
        if (!reader) {
          throw new Error("streaming flush probe did not expose a readable body");
        }

        const decoder = new TextDecoder();
        const chunks: { atMs: number; text: string }[] = [];
        for (;;) {
          const { done, value } = await reader.read();
          const atMs = performance.now() - startedAt;
          if (done) {
            return {
              chunks,
              contentType: response.headers.get("content-type"),
              durationMs: atMs,
              status: response.status,
            };
          }
          chunks.push({ atMs, text: decoder.decode(value, { stream: true }) });
        }
      },
      {
        expectationHeader: expectationHeaderValue,
        expectationHeaderName: sessionPresenceExpectationHeader,
      }
    );

    expect(result.status).toBe(200);
    expect(probeAuthorizations).toEqual(["Bearer p0-smoke-session-token"]);
    expect(result.contentType).toContain("text/event-stream");
    expect(result.chunks.map((chunk) => chunk.text).join("")).toContain('"step":3');
    expect(result.durationMs).toBeGreaterThanOrEqual(1_000);
    expect(result.chunks.length).toBeGreaterThanOrEqual(2);
    expect(result.durationMs - result.chunks[0]!.atMs).toBeGreaterThanOrEqual(600);
  } catch (error) {
    failed = true;
    throw error;
  } finally {
    await finishProxy(testInfo, failed, video);
  }
});

type AssetsFetchRecord = {
  headers: [string, string][];
  url: string;
};

function installAssetsFetchRecorder() {
  const windowWithRecorder = window as Window & {
    commaSmokeAssetsFetchRecorderInstalled?: boolean;
    commaSmokeAssetsFetches?: AssetsFetchRecord[];
  };
  if (windowWithRecorder.commaSmokeAssetsFetchRecorderInstalled) {
    return;
  }

  const fetches: AssetsFetchRecord[] = [];
  const originalFetch = window.fetch.bind(window);
  windowWithRecorder.commaSmokeAssetsFetchRecorderInstalled = true;
  windowWithRecorder.commaSmokeAssetsFetches = fetches;
  window.fetch = (input: RequestInfo | URL, init?: RequestInit) => {
    const requestUrl =
      typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    const headers = new Headers(input instanceof Request ? input.headers : undefined);
    if (init?.headers) {
      new Headers(init.headers).forEach((value, name) => headers.set(name, value));
    }

    if (requestUrl.startsWith("assets://")) {
      fetches.push({
        headers: Array.from(headers.entries()).map(([name, value]) => [
          name.toLowerCase(),
          value,
        ]),
        url: requestUrl,
      });
    }

    return originalFetch(input, init);
  };
}

function writeProbeChunk(res: { write: (chunk: string) => void }, step: number) {
  res.write(`event: probe\ndata: ${JSON.stringify({ step })}\n\n`);
}
