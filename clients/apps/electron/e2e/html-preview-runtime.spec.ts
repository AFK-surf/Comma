/* eslint-disable unicorn/require-post-message-target-origin -- Messages target a MessagePort, not a Window. */
/* eslint-disable no-underscore-dangle -- Checks the actual private preload sentinel. */
import { closeElectronTestApp } from "./close-electron-test-app";
import { waitForElectronPointerRouting } from "./electron-operations";
import { type ElectronApplication, type Page } from "@playwright/test";
import { test, expect, electron, electronTestDirectory } from "./electron-test";
import {
  startElectronTestServer,
  startElectronTlsTestServer,
  type ElectronTestServer,
} from "./electron-test-server";
import { writeFile } from "node:fs/promises";
import { join, resolve } from "node:path";
import { build } from "esbuild";
import { MAIN_SHUTDOWN_COMPLETE_LINE } from "../src/main/e2e-shutdown-report";
import { sharedBuildDir } from "../../../e2e/helpers/shared-build";

// Real Electron verification of the offline HTML preview runtime (`comma-preview://runtime/`):
// Main serves the runtime with its offline CSP, `installWindowSecurity` + `installDynamicUiNetworkSecurity`
// enforce zero egress and navigation isolation, and a >256 KB interactive HTML renders inside the nested blob frame.

let app: ElectronApplication;
let page: Page;
let directory: string;
let requests: string[];
let server: ElectronTestServer;
let tls: ElectronTestServer;
let built: string;

test.beforeAll(async () => {
  built = await sharedBuildDir("html-preview-runtime", async (output) => {
    await Promise.all([
      build({
        entryPoints: [resolve("packages/chat-contract/src/html-preview/runtime.ts")],
        outfile: join(output, "runtime.cjs"),
        bundle: true,
        minify: true,
        platform: "node",
        format: "cjs",
      }),
      build({
        entryPoints: [resolve("apps/electron/src/main/security.ts")],
        outfile: join(output, "security.cjs"),
        bundle: true,
        platform: "node",
        format: "cjs",
        external: ["electron"],
      }),
      build({
        entryPoints: [resolve("apps/electron/src/preload/index.ts")],
        outfile: join(output, "preload.cjs"),
        bundle: true,
        platform: "node",
        format: "cjs",
        external: ["electron"],
      }),
    ]);
    await writeFile(
      join(output, "main.cjs"),
      `
      const {app,BrowserWindow,protocol,session}=require('electron');
      const {installWindowSecurity,installSessionSecurity,installDynamicUiNetworkSecurity}=require('./security.cjs');
      const runtime=require('./runtime.cjs');
      const fs=require('node:fs');
      process.on('exit',()=>fs.writeSync(1,${JSON.stringify(`${MAIN_SHUTDOWN_COMPLETE_LINE}\n`)}));
      protocol.registerSchemesAsPrivileged([
        {scheme:'comma-preview',privileges:{standard:true,secure:true}},
        {scheme:'assets',privileges:{standard:true,secure:true}},
      ]);
      app.whenReady().then(async()=>{
        protocol.handle('comma-preview',request=>
          request.url!==runtime.htmlPreviewRuntimeUrl||request.method!=='GET'
            ? new Response('Not found',{status:404})
            : new Response(runtime.htmlPreviewRuntimeDocument(),{headers:{
                'content-type':'text/html; charset=utf-8',
                'content-security-policy':runtime.htmlPreviewRuntimeCsp,
                'cache-control':'no-store',
                'x-content-type-options':'nosniff',
              }})
        );
        protocol.handle('assets',()=>new Response(
          '<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src \\'self\\'; frame-src \\'self\\' comma-preview:; script-src \\'self\\' \\'unsafe-inline\\'; style-src \\'self\\' \\'unsafe-inline\\'"></head><body style="margin:0;height:100vh"></body></html>',
          {headers:{'content-type':'text/html; charset=utf-8'}}
        ));
        installSessionSecurity(session.defaultSession,{appOrigins:['assets://.']});
        installDynamicUiNetworkSecurity(session.defaultSession);
        const win=new BrowserWindow({
          show:true,
          webPreferences:{
            backgroundThrottling:false,
            sandbox:true,
            contextIsolation:true,
            nodeIntegration:false,
            preload:${JSON.stringify(join(output, "preload.cjs"))},
          },
        });
        installWindowSecurity({webContents:win.webContents});
        if(process.platform==='linux')win.showInactive();
        await win.loadURL('assets://./index.html');
      });`
    );
  });
});

test.beforeEach(async () => {
  directory = await electronTestDirectory("comma-preview-test-");
  requests = [];
  server = await startElectronTestServer((request, response) => {
    requests.push(`http ${request.url ?? ""}`);
    response.end("unexpected");
  });
  server.server.on("connection", () => requests.push("http connection"));
  server.server.on("upgrade", (request) => requests.push(`ws ${request.url ?? ""}`));
  tls = await startElectronTlsTestServer((request, response) => {
    requests.push(`https ${request.url ?? ""}`);
    response.setHeader("access-control-allow-origin", "*");
    response.end("unexpected");
  });
  app = await electron.launch({
    args: [join(built, "main.cjs"), `--user-data-dir=${directory}`],
    env: { ...process.env, ELECTRON_ENABLE_LOGGING: "0" },
  });
  page = await app.firstWindow();
  await page.waitForURL((url) => url.protocol === "assets:");
});

test.afterEach(async () => {
  if (app) await closeElectronTestApp(app);
  await server.close();
  await tls.close();
});

test("comma-preview://runtime/ renders >256 KB interactive HTML in Electron with zero network or navigation escape", async () => {
  const padding = "<!-- " + "x".repeat(270 * 1024) + " -->\n";
  const httpOrigin = server.origin;
  const httpsOrigin = tls.origin;
  const html = `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<style>
  html, body { margin: 0; background: #191919; color: #f4f4f5; font-family: sans-serif; }
</style>
${padding}
</head>
<body>
  <h1>Electron 300 KB Report</h1>
  <svg id="chart" width="100" height="32" xmlns="http://www.w3.org/2000/svg">
    <rect width="100" height="32" fill="#3b82f6"/>
  </svg>
  <img src="${httpOrigin}/img.png">
  <img src="${httpsOrigin}/tls-img.png">
  <script src="${httpsOrigin}/external.js"></script>
  <button id="toggle" type="button">Switch</button>
  <p id="status">waiting</p>
  <script>
    document.addEventListener("DOMContentLoaded", () => {
      const status = document.getElementById("status");
      status.textContent = "electron-script-ready";
      document.getElementById("toggle").addEventListener("click", () => {
        status.textContent = "electron-toggled";
      });
      fetch("${httpOrigin}/fetch").catch(() => {});
      fetch("${httpsOrigin}/tls-fetch").catch(() => {});
      try { new WebSocket("${httpOrigin.replace("http://", "ws://")}/ws"); } catch {}
    });
  </script>
</body>
</html>`;

  await page.evaluate((payload) => {
    const iframe = document.createElement("iframe");
    iframe.setAttribute("data-testid", "file-preview-html");
    iframe.setAttribute("sandbox", "allow-scripts");
    iframe.setAttribute("referrerpolicy", "no-referrer");
    iframe.style.cssText = "width:640px;height:480px;border:0;";
    window.addEventListener("message", (event) => {
      if (
        event.source !== iframe.contentWindow ||
        (event.data as { type?: unknown } | null)?.type !== "comma-preview:ready"
      )
        return;
      const channel = new MessageChannel();
      channel.port1.start();
      iframe.contentWindow!.postMessage({ type: "comma-preview:init" }, "*", [
        channel.port2,
      ]);
      const bytes = new TextEncoder().encode(payload).buffer;
      channel.port1.postMessage({ type: "render", bytes }, [bytes]);
    });
    iframe.src = "comma-preview://runtime/";
    document.body.append(iframe);
  }, html);

  const frame = page
    .frameLocator('[data-testid="file-preview-html"]')
    .frameLocator('[data-testid="file-preview-html-document"]');

  await expect(
    frame.getByRole("heading", { name: "Electron 300 KB Report" })
  ).toBeVisible();
  await expect(frame.locator("#chart rect")).toBeVisible();
  await expect(frame.locator("#status")).toHaveText("electron-script-ready");
  const switchButton = frame.getByRole("button", { name: "Switch" });
  await waitForElectronPointerRouting(switchButton);
  await switchButton.click();
  await expect(frame.locator("#status")).toHaveText("electron-toggled");

  const blockedNavigation = page.waitForEvent("framenavigated", (candidate) =>
    candidate.url().startsWith("chrome-error://")
  );
  const isolation = await frame.locator("body").evaluate(
    (_el, { httpUrl, httpsUrl }) => {
      let parentBlocked = false;
      try {
        void parent.document.body;
      } catch {
        parentBlocked = true;
      }
      let topBlocked = false;
      try {
        void top!.document.body;
      } catch {
        topBlocked = true;
      }
      let localStorageBlocked = false;
      try {
        void window.localStorage.length;
      } catch {
        localStorageBlocked = true;
      }
      try {
        window.location.href = `${httpUrl}/nav-escape`;
      } catch {
        // Blocked.
      }
      try {
        window.location.replace(`${httpsUrl}/tls-nav-escape`);
      } catch {
        // Blocked.
      }
      return {
        origin: window.origin,
        parentBlocked,
        topBlocked,
        localStorageBlocked,
        hasPreload: "__commaNativeBridge" in window,
      };
    },
    { httpUrl: httpOrigin, httpsUrl: httpsOrigin }
  );

  expect(isolation).toEqual({
    origin: "null",
    parentBlocked: true,
    topBlocked: true,
    localStorageBlocked: true,
    hasPreload: false,
  });
  await blockedNavigation;
  expect(
    page
      .frames()
      .map((candidate) => candidate.url())
      .filter((url) => url.startsWith(httpOrigin) || url.startsWith(httpsOrigin))
  ).toEqual([]);
  expect(requests).toEqual([]);
});
