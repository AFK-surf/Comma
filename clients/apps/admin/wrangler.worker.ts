interface Env {
  ASSETS: {
    fetch(request: Request): Promise<Response>;
  };
}

const commaApiPrefix = "/v1";
const productionApi = "https://salix.comma.surf";
const stagingApi = "https://salix-staging.comma.surf";

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const { hostname, pathname } = new URL(request.url);
    const apiPath =
      pathname === commaApiPrefix || pathname.startsWith(`${commaApiPrefix}/`);

    const response = apiPath
      ? Response.json(
          { error: "direct_api_origin_required" },
          { headers: { "cache-control": "no-store" }, status: 404 }
        )
      : await env.ASSETS.fetch(request);

    const secured = new Response(response.body, response);
    secured.headers.set("x-frame-options", "DENY");
    secured.headers.set("x-content-type-options", "nosniff");
    secured.headers.set("referrer-policy", "no-referrer");
    secured.headers.set(
      "permissions-policy",
      "camera=(), microphone=(), geolocation=(), payment=(), usb=()"
    );
    secured.headers.set("content-security-policy", contentSecurityPolicy(hostname));
    return secured;
  },
};

function contentSecurityPolicy(hostname: string): string {
  let apiOrigins = `${stagingApi} ${productionApi}`;
  if (hostname === "admin.comma.surf") apiOrigins = productionApi;
  if (hostname === "admin-staging.comma.surf") apiOrigins = stagingApi;

  return [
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
  ].join("; ");
}
