import { afterEach, describe, expect, it, vi } from "vitest";
import worker from "../wrangler.worker";

describe("Comma web static worker", () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it("associates only public Mini App links with the signed iOS app on both app domains", async () => {
    const assetsFetch = vi.fn();
    for (const host of ["app.comma.surf", "app-staging.comma.surf"]) {
      const response = await worker.fetch(
        new Request(`https://${host}/.well-known/apple-app-site-association`),
        { ASSETS: { fetch: assetsFetch } }
      );
      expect(response.status).toBe(200);
      expect(response.headers.get("content-type")).toBe("application/json");
      expect(response.headers.get("location")).toBeNull();
      expect(await response.json()).toEqual({
        applinks: {
          details: [
            { appIDs: ["D9AAN3VJK8.surf.comma.ios"], components: [{ "/": "/a/*" }] },
          ],
        },
      });
    }
    const head = await worker.fetch(
      new Request("https://app.comma.surf/.well-known/apple-app-site-association", {
        method: "HEAD",
      }),
      { ASSETS: { fetch: assetsFetch } }
    );
    expect(head.status).toBe(200);
    expect(await head.text()).toBe("");
    const preview = await worker.fetch(
      new Request("https://preview.workers.dev/.well-known/apple-app-site-association"),
      { ASSETS: { fetch: assetsFetch } }
    );
    expect(preview.status).toBe(404);
    expect(assetsFetch).not.toHaveBeenCalled();
  });

  it("serves the Android association only on the production domain", async () => {
    const assetsFetch = vi.fn();
    const get = (host: string) =>
      worker.fetch(new Request(`https://${host}/.well-known/assetlinks.json`), {
        ASSETS: { fetch: assetsFetch },
      });
    const prod = await get("app.comma.surf");
    expect(prod.status).toBe(200);
    expect(prod.headers.get("content-type")).toBe("application/json");
    expect((await prod.json())[0].target.package_name).toBe("surf.comma.android");
    expect((await get("app-staging.comma.surf")).status).toBe(404);
    expect((await get("preview.workers.dev")).status).toBe(404);
    expect(assetsFetch).not.toHaveBeenCalled();
  });

  it("does not expose a second same-origin Comma API ingress", async () => {
    const fetchMock = vi.fn();
    const assetsFetch = vi.fn(async (_request: Request) => {
      return new Response("static", { status: 200 });
    });
    vi.stubGlobal("fetch", fetchMock);

    const response = await worker.fetch(
      new Request("https://app.comma.surf/v1/comma/auth/email/login?next=1", {
        body: JSON.stringify({ email: "person@example.com" }),
        headers: {
          authorization: "Bearer comma_sess_test",
          host: "app.comma.surf",
          origin: "https://app.comma.surf",
        },
        method: "POST",
      }),
      {
        ASSETS: {
          fetch: assetsFetch,
        },
      }
    );

    expect(response.status).toBe(404);
    await expect(response.json()).resolves.toEqual({
      error: "direct_api_origin_required",
    });
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(assetsFetch).not.toHaveBeenCalled();
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("continues to serve non-API application assets", async () => {
    const assetsFetch = vi.fn(async () => new Response("app", { status: 200 }));
    const request = new Request("https://app.comma.surf/settings");

    const response = await worker.fetch(request, {
      ASSETS: { fetch: assetsFetch },
    });

    expect(response.status).toBe(200);
    expect(await response.text()).toBe("app");
    expect(assetsFetch).toHaveBeenCalledWith(request);
  });

  it("serves the share page on the public link path without leaking its token", async () => {
    // Asset HTML handling canonicalizes /share.html; the browser must not follow it.
    const assetsFetch = vi.fn(async (request: Request) =>
      new URL(request.url).pathname === "/share.html"
        ? new Response(null, { status: 307, headers: { location: "/share" } })
        : new Response("share page", {
            status: 200,
            headers: { "content-type": "text/html" },
          })
    );

    const response = await worker.fetch(
      new Request(`https://app.comma.surf/s/${"a".repeat(43)}`),
      { ASSETS: { fetch: assetsFetch } }
    );

    expect(response.status).toBe(200);
    expect(await response.text()).toBe("share page");
    expect(response.headers.get("referrer-policy")).toBe("no-referrer");
    expect(response.headers.get("x-robots-tag")).toBe("noindex");
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(
      assetsFetch.mock.calls.map(([request]) => new URL(request.url).pathname)
    ).toEqual(["/share.html", "/share"]);
  });

  it("serves the app runtime as a sandboxed document without app content", async () => {
    const assetsFetch = vi.fn();

    const response = await worker.fetch(
      new Request("https://app.comma.surf/app-runtime/"),
      {
        ASSETS: { fetch: assetsFetch },
      }
    );

    expect(response.status).toBe(200);
    const policy = response.headers.get("content-security-policy") ?? "";
    expect(policy.split("; ")).toEqual(
      expect.arrayContaining([
        "sandbox allow-scripts allow-forms",
        "connect-src 'none'",
        expect.stringMatching(/^script-src 'sha256-[A-Za-z0-9+/]+=*' blob:$/),
      ])
    );
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(await response.text()).toMatch(/^<!doctype html>/);
    expect(assetsFetch).not.toHaveBeenCalled();
  });

  it("serves the HTML preview runtime with an offline opaque sandbox CSP", async () => {
    const assetsFetch = vi.fn();

    const response = await worker.fetch(
      new Request("https://app.comma.surf/html-preview-runtime/"),
      {
        ASSETS: { fetch: assetsFetch },
      }
    );

    expect(response.status).toBe(200);
    const policy = response.headers.get("content-security-policy") ?? "";
    expect(policy.split("; ")).toEqual(
      expect.arrayContaining([
        "sandbox allow-scripts",
        "default-src 'none'",
        "connect-src 'none'",
        "frame-src blob:",
        "form-action 'none'",
        "script-src 'unsafe-inline' 'wasm-unsafe-eval' blob:",
      ])
    );
    expect(policy).not.toContain("allow-same-origin");
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(response.headers.get("x-content-type-options")).toBe("nosniff");
    expect(await response.text()).toMatch(/^<!doctype html>/);

    const post = await worker.fetch(
      new Request("https://app.comma.surf/html-preview-runtime/", { method: "POST" }),
      { ASSETS: { fetch: assetsFetch } }
    );
    expect(post.status).toBe(405);
    expect(assetsFetch).not.toHaveBeenCalled();
  });

  it("opens an app link in the main app without leaking its token", async () => {
    const assetsFetch = vi.fn(async (request: Request) =>
      new URL(request.url).pathname === "/"
        ? new Response("main app", { headers: { "content-type": "text/html" } })
        : new Response("other", { status: 404 })
    );

    const response = await worker.fetch(
      new Request(`https://app.comma.surf/a/${"b".repeat(32)}`),
      { ASSETS: { fetch: assetsFetch } }
    );

    expect(response.status).toBe(200);
    expect(await response.text()).toBe("main app");
    expect(response.headers.get("referrer-policy")).toBe("no-referrer");
    expect(response.headers.get("x-robots-tag")).toBe("noindex");
    expect(response.headers.get("cache-control")).toBe("no-store");
  });

  it("opens an IM guest claim link in the main app without leaking its token", async () => {
    const assetsFetch = vi.fn(async (request: Request) =>
      new URL(request.url).pathname === "/"
        ? new Response("main app", { headers: { "content-type": "text/html" } })
        : new Response("other", { status: 404 })
    );

    const response = await worker.fetch(
      new Request(`https://app.comma.surf/im-claim/cimc_${"c".repeat(32)}`),
      { ASSETS: { fetch: assetsFetch } }
    );

    expect(response.status).toBe(200);
    expect(await response.text()).toBe("main app");
    expect(response.headers.get("referrer-policy")).toBe("no-referrer");
    expect(response.headers.get("x-robots-tag")).toBe("noindex");
    expect(response.headers.get("cache-control")).toBe("no-store");
  });

  it("keeps staging out of search indexes and leaves production indexable", async () => {
    const assetsFetch = vi.fn(async () => new Response("app", { status: 200 }));
    const env = { ASSETS: { fetch: assetsFetch } };

    const staging = await worker.fetch(
      new Request("https://app-staging.comma.surf/"),
      env
    );
    const production = await worker.fetch(new Request("https://app.comma.surf/"), env);

    expect(staging.status).toBe(200);
    expect(await staging.text()).toBe("app");
    expect(staging.headers.get("x-robots-tag")).toBe("noindex");
    expect(production.headers.get("x-robots-tag")).toBeNull();
  });

  it("routes /s/, /c/, /a/, /im-claim/, /task-panel.html, runtimes, and AASA under PION_SPA=1", async () => {
    const requestedPaths: string[] = [];
    const assetsFetch = vi.fn(async (request: Request) => {
      const p = new URL(request.url).pathname;
      requestedPaths.push(p);
      if (p === "/") {
        return new Response("pion-spa-root", {
          headers: { "content-type": "text/html" },
        });
      }
      if (p === "/task-panel.html") {
        return new Response("pion-task-panel", {
          headers: { "content-type": "text/html" },
        });
      }
      return new Response("not-found", { status: 404 });
    });
    const env = { ASSETS: { fetch: assetsFetch }, PION_SPA: "1" };

    for (const tokenPath of [
      `/s/${"a".repeat(43)}`,
      `/c/${"g".repeat(24)}`,
      `/a/${"b".repeat(32)}`,
      `/im-claim/cimc_${"c".repeat(32)}`,
    ]) {
      const res = await worker.fetch(
        new Request(`https://app-staging.comma.surf${tokenPath}`),
        env
      );
      expect(res.status).toBe(200);
      expect(await res.text()).toBe("pion-spa-root");
      expect(res.headers.get("cache-control")).toBe("no-store");
      expect(res.headers.get("referrer-policy")).toBe("no-referrer");
      expect(res.headers.get("x-robots-tag")).toBe("noindex");
    }

    const tp = await worker.fetch(
      new Request("https://app-staging.comma.surf/task-panel.html?source=telegram"),
      env
    );
    expect(tp.status).toBe(200);
    expect(await tp.text()).toBe("pion-task-panel");
    expect(tp.headers.get("x-robots-tag")).toBe("noindex");

    const appRt = await worker.fetch(
      new Request("https://app-staging.comma.surf/app-runtime/"),
      env
    );
    expect(appRt.status).toBe(200);
    expect(appRt.headers.get("content-security-policy")).toBeTruthy();
    expect(appRt.headers.get("x-robots-tag")).toBe("noindex");

    const htmlRt = await worker.fetch(
      new Request("https://app-staging.comma.surf/html-preview-runtime/"),
      env
    );
    expect(htmlRt.status).toBe(200);
    expect(htmlRt.headers.get("content-security-policy")).toBeTruthy();
    expect(htmlRt.headers.get("x-robots-tag")).toBe("noindex");

    const aasa = await worker.fetch(
      new Request(
        "https://app-staging.comma.surf/.well-known/apple-app-site-association"
      ),
      env
    );
    expect(aasa.status).toBe(200);
    expect(aasa.headers.get("content-type")).toBe("application/json");
    expect(aasa.headers.get("x-robots-tag")).toBe("noindex");

    const api404 = await worker.fetch(
      new Request("https://app-staging.comma.surf/v1/comma/auth/session"),
      env
    );
    expect(api404.status).toBe(404);
    expect(await api404.json()).toEqual({ error: "direct_api_origin_required" });

    expect(requestedPaths).not.toContain("/share.html");
    expect(requestedPaths).not.toContain("/collab.html");
  });
});
