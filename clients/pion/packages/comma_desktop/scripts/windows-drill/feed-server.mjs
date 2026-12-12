// The two-hop drill's stand-in for the release host (twohop.ps1): HTTPS on loopback port 443 under a throwaway
// certificate, serving a folder laid out as the real release paths, and plain HTTP on port 18080 for the same folder (the
// throwaway CA's revocation list, which Windows fetches before it trusts the certificate); every request and every
// TLS handshake that failed is logged.
//
//   node feed-server.mjs <root> <cert.pem> <key.pem> <log>
//
// GET and HEAD only; a path outside <root> or not there is 404. Each request is one line in <log>:
// `<ISO time> <scheme> <method> <path> <status> <bytes>`; each connection to 443 `<ISO time> tcp <peer> -> 443`, a
// failed handshake `<ISO time> tls-error <message>`. Prints
// "listening" once both loopback addresses are bound on both ports.
//
// twohoplent also has it stand in for the Comma API: with DRILL_API_HOST set, an https request whose Host is that name is
// answered as the API answers the drill's made-up account (`api()` below), every other one as above. The bearer it
// accepts and the connector token it mints come from DRILL_API_BEARER and DRILL_API_CTOKEN; neither, nor any header or
// body, is ever logged: a request is `<ISO time> api <method> <path> <status>`, its query left out.
import { appendFileSync, createReadStream, readFileSync, statSync } from "node:fs";
import { createServer as createHttp } from "node:http";
import { createServer } from "node:https";
import { resolve, sep } from "node:path";

const [root, certFile, keyFile, logFile] = process.argv.slice(2);
if (!root || !certFile || !keyFile || !logFile) {
  console.error("feed-server: <root> <cert.pem> <key.pem> <log>");
  process.exit(2);
}
const base = resolve(root);
const log = (line) => appendFileSync(logFile, `${new Date().toISOString()} ${line}\n`);

// The made-up account's session, workspace and connection, as the API gives them (stub_api.py's shapes); a product
// path without that bearer is 401, any other path 404, so the app goes on as it does against a server that lacks it.
const API_HOST = process.env.DRILL_API_HOST ?? "";
const API_BEARER = process.env.DRILL_API_BEARER ?? "";
const API_CTOKEN = process.env.DRILL_API_CTOKEN ?? "";
const WS = { group_id: "g_drill", id: "ws-drill", name: "Drill" };
const api = (req, res, path) => {
  const send = (status, obj) => {
    log(`api ${req.method} ${path} ${status}`);
    const body = JSON.stringify(obj);
    res.writeHead(status, { "content-type": "application/json", "content-length": Buffer.byteLength(body) });
    res.end(body);
  };
  if (path === "/__drill/ping") return send(200, { api: true });
  if (!path.startsWith("/v1/comma/")) return send(404, { error: "not_found" });
  if (!API_BEARER || req.headers.authorization !== `Bearer ${API_BEARER}`) return send(401, { error: "unauthorized" });
  const expires_at = Math.floor(Date.now() / 1000) + 30 * 24 * 3600;
  if (req.method === "GET" && path === "/v1/comma/auth/session")
    return send(200, { expires_at, session_id: "sess-drill-1", user: { id: "user-drill-1", email: "lin@example.com" } });
  if (req.method === "GET" && path === "/v1/comma/me/profile") return send(200, { id: "user-drill-1", email: "lin@example.com", name: "Lin" });
  if (req.method === "GET" && path === "/v1/comma/workspaces") return send(200, { data: [WS] });
  if (req.method === "GET" && path === "/v1/comma/me/bootstrap") return send(200, { status: "ready", workspace: WS });
  if (path === `/v1/comma/workspaces/${WS.id}/connector-token`) {
    if (req.method === "POST")
      return send(200, { token: API_CTOKEN, server: `wss://${API_HOST}/v1/comma/connector`, device_id: "dev-drill", name: "This computer", expires_at: Math.floor(Date.now() / 1000) + 7200 });
    if (req.method === "DELETE") return send(200, { revoked: true });
  }
  return send(404, { error: "not_found" });
};

const handler = (scheme) => (req, res) => {
  if (API_HOST && scheme === "https" && (req.headers.host ?? "").replace(/:\d+$/, "").toLowerCase() === API_HOST) {
    const path = new URL(req.url, "https://drill.invalid").pathname;
    req.resume();
    req.on("end", () => api(req, res, path));
    return;
  }
  const path = decodeURIComponent(new URL(req.url, "https://drill.invalid").pathname);
  const file = resolve(base, `.${path}`);
  let size = -1;
  if (file.startsWith(base + sep)) {
    try {
      const st = statSync(file);
      if (st.isFile()) size = st.size;
    } catch {}
  }
  if (!["GET", "HEAD"].includes(req.method) || size < 0) {
    log(`${scheme} ${req.method} ${path} 404 0`);
    res.writeHead(404, { "content-length": 0 });
    res.end();
    return;
  }
  log(`${scheme} ${req.method} ${path} 200 ${size}`);
  res.writeHead(200, { "content-length": size, "content-type": "application/octet-stream" });
  if (req.method === "HEAD") res.end();
  else createReadStream(file).pipe(res);
};

const opts = { cert: readFileSync(certFile), key: readFileSync(keyFile) };
let bound = 0;
const up = (host, port) => () => {
  if (++bound === 4) console.log("listening");
};
const fail = (host) => (e) => {
  console.error(`feed-server: ${host}: ${e.message}`);
  process.exit(1);
};
for (const host of ["127.0.0.1", "::1"]) {
  createServer(opts, handler("https"))
    .on("connection", (c) => log(`tcp ${c.remoteAddress}:${c.remotePort} -> 443`))
    .on("tlsClientError", (e) => log(`tls-error ${e.code ?? ""} ${e.message}`))
    .on("error", fail(host))
    .listen(443, host, up(host, 443));
  createHttp(handler("http")).on("error", fail(host)).listen(18080, host, up(host, 18080));
}
