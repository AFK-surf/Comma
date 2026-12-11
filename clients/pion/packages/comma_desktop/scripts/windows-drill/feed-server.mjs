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

const handler = (scheme) => (req, res) => {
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
