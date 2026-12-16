import { describe, expect, it, vi } from "vitest";
import worker from "../wrangler.worker";

function expectSecurityHeaders(headers: Headers, apiOrigins: string) {
  expect(headers.get("x-frame-options")).toBe("DENY");
  expect(headers.get("x-content-type-options")).toBe("nosniff");
  expect(headers.get("referrer-policy")).toBe("no-referrer");
  expect(headers.get("permissions-policy")).toBe(
    "camera=(), microphone=(), geolocation=(), payment=(), usb=()"
  );
  expect(headers.get("content-security-policy")?.split("; ")).toEqual([
    "default-src 'self'",
    "script-src 'self' https://accounts.google.com/gsi/client",
    "style-src 'self' 'unsafe-inline' https://accounts.google.com/gsi/style",
    "img-src 'self' data: https:",
    "font-src 'self' data:",
    `connect-src 'self' ${apiOrigins} https://accounts.google.com`,
    "frame-src https://accounts.google.com",
    "object-src 'none'",
    "base-uri 'none'",
    "frame-ancestors 'none'",
  ]);
}

describe("Comma Admin worker security headers", () => {
  it.each([
    ["admin.comma.surf", "https://salix.comma.surf"],
    ["admin-staging.comma.surf", "https://salix-staging.comma.surf"],
    [
      "preview.workers.dev",
      "https://salix-staging.comma.surf https://salix.comma.surf",
    ],
  ])("uses the API origins for %s", async (hostname, apiOrigins) => {
    const assetsFetch = vi.fn(async () => new Response("Admin"));
    const response = await worker.fetch(new Request(`https://${hostname}/`), {
      ASSETS: { fetch: assetsFetch },
    });

    expect(response.status).toBe(200);
    expect(await response.text()).toBe("Admin");
    expectSecurityHeaders(response.headers, apiOrigins);
  });

  it("adds security headers to API paths rejected by the worker", async () => {
    const assetsFetch = vi.fn();
    const response = await worker.fetch(
      new Request("https://admin.comma.surf/v1/comma/auth/session"),
      { ASSETS: { fetch: assetsFetch } }
    );

    expect(response.status).toBe(404);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expectSecurityHeaders(response.headers, "https://salix.comma.surf");
    await expect(response.json()).resolves.toEqual({
      error: "direct_api_origin_required",
    });
    expect(assetsFetch).not.toHaveBeenCalled();
  });
});
