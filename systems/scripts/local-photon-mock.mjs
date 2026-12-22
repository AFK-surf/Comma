import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";

const maxBodyBytes = 1024 * 1024;

function json(response, status, body) {
  response.writeHead(status, { "content-type": "application/json" });
  response.end(JSON.stringify(body));
}

function readJson(request) {
  return new Promise((resolve, reject) => {
    let raw = "";
    let size = 0;
    let rejected = false;

    request.setEncoding("utf8");
    request.on("data", (chunk) => {
      if (rejected) return;
      size += Buffer.byteLength(chunk);
      if (size > maxBodyBytes) {
        rejected = true;
        reject(new Error("request body is too large"));
        return;
      }
      raw += chunk;
    });
    request.on("end", () => {
      if (rejected) return;
      try {
        resolve(raw === "" ? {} : JSON.parse(raw));
      } catch {
        reject(new Error("request body is not valid JSON"));
      }
    });
    request.on("error", reject);
  });
}

export function signStandardWebhook(secret, id, timestamp, rawBody) {
  const encoded = secret.startsWith("whsec_") ? secret.slice(6) : secret;
  const key = Buffer.from(encoded, "base64");
  const digest = crypto
    .createHmac("sha256", key)
    .update(`${id}.${timestamp}.${rawBody}`)
    .digest("base64");
  return `v1,${digest}`;
}

export function createPhotonMockServer({
  projectId = process.env.PHOTON_MOCK_PROJECT_ID || "pho_prj_local_dev_000000000001",
  apiKey = process.env.PHOTON_MOCK_API_KEY || "pho_sk_local_dev_secret",
  mode = process.env.PHOTON_MOCK_MODE || "dedicated",
  linePhone = process.env.PHOTON_MOCK_LINE_PHONE || "+15559990000",
  agentUserId = process.env.PHOTON_MOCK_AGENT_USER_ID || "pho_usr_local_comma_agent",
  webhookUrl = process.env.PHOTON_MOCK_WEBHOOK_URL || "",
  webhookSecret = process.env.PHOTON_MOCK_WEBHOOK_SECRET ||
    `whsec_${Buffer.from("comma-local-photon-webhook-secret").toString("base64")}`,
  logPath = process.env.LOG_PATH,
} = {}) {
  let seq = 0;
  let requestId = 0;
  let requests = [];
  let messages = [];
  const spacesByHandle = new Map();
  const handlesBySpace = new Map();

  const record = (method, urlPath, body) => {
    const entry = {
      id: ++requestId,
      at: new Date().toISOString(),
      method,
      path: urlPath,
      body,
    };
    requests.push(entry);
    if (logPath) fs.appendFileSync(logPath, `${JSON.stringify(entry)}\n`);
    return entry;
  };

  const spaceForHandle = (handle) => {
    let spaceId = spacesByHandle.get(handle);
    if (!spaceId) {
      const slug = crypto.createHash("sha256").update(handle).digest("hex").slice(0, 16);
      spaceId = `pho_spc_${slug}`;
      spacesByHandle.set(handle, spaceId);
      handlesBySpace.set(spaceId, handle);
    }
    return spaceId;
  };

  const userIdForHandle = (handle) => {
    const slug = crypto.createHash("sha256").update(handle).digest("hex").slice(0, 16);
    return `pho_usr_${slug}`;
  };

  const pushWebhook = async (messageObject) => {
    if (!webhookUrl) return { delivered: false, reason: "no_webhook_url" };
    const id = `evt_${++seq}_${Date.now()}`;
    const timestamp = String(Math.floor(Date.now() / 1000));
    const rawBody = JSON.stringify({
      type: "message.received",
      data: { object: messageObject },
    });
    const signature = signStandardWebhook(webhookSecret, id, timestamp, rawBody);
    const res = await fetch(webhookUrl, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "webhook-id": id,
        "webhook-timestamp": timestamp,
        "webhook-signature": signature,
      },
      body: rawBody,
    });
    return { delivered: res.ok, status: res.status };
  };

  const projectPrefix = `/v1/projects/${projectId}`;

  return http.createServer(async (request, response) => {
    const url = new URL(request.url || "/", "http://photon-mock.local");

    if (request.method === "GET" && url.pathname === "/health") {
      json(response, 200, { status: "ok", mode, project_id: projectId, line: linePhone });
      return;
    }

    if (request.method === "GET" && url.pathname === "/test/requests") {
      json(response, 200, { requests });
      return;
    }

    if (request.method === "GET" && url.pathname === "/test/transcript") {
      const handle = url.searchParams.get("handle");
      const filtered = handle
        ? messages.filter((m) => m.handle === handle)
        : messages;
      json(response, 200, { messages: filtered });
      return;
    }

    if (request.method === "POST" && url.pathname === "/test/reset") {
      seq = 0;
      requestId = 0;
      requests = [];
      messages = [];
      spacesByHandle.clear();
      handlesBySpace.clear();
      json(response, 200, { ok: true });
      return;
    }

    if (request.method === "POST" && url.pathname === "/test/inbound") {
      let body;
      try {
        body = await readJson(request);
      } catch (error) {
        json(response, 400, { error: error.message });
        return;
      }

      const handle = String(body.handle || "").trim();
      const text = String(body.text || "");
      if (!handle) {
        json(response, 400, { error: "handle is required" });
        return;
      }

      const spaceId = spaceForHandle(handle);
      const userId = userIdForHandle(handle);
      const id = `pho_msg_in_${++seq}`;
      const createdAt = new Date().toISOString();

      const photonMessage = {
        id,
        platform: "imessage",
        direction: "received",
        createdAt,
        space: {
          id: spaceId,
          type: "dm",
          participants: [
            { id: userId, handle, name: body.name || handle },
            { id: agentUserId, handle: linePhone, name: "Comma", isAgent: true },
          ],
        },
        sentBy: { id: userId, handle, name: body.name || handle },
        to: [{ id: agentUserId, handle: linePhone }],
        content: { type: "text", text },
      };

      messages.push({
        id,
        direction: "received",
        handle,
        space_id: spaceId,
        text,
        created_at: createdAt,
        raw: photonMessage,
      });

      const webhook = body.push_webhook === false
        ? { delivered: false, reason: "skipped" }
        : await pushWebhook(photonMessage);

      json(response, 201, {
        ok: true,
        message: photonMessage,
        webhook,
      });
      return;
    }

    if (!url.pathname.startsWith(projectPrefix)) {
      json(response, 404, { code: "NOT_FOUND" });
      return;
    }

    if (request.headers.authorization !== `Bearer ${apiKey}`) {
      json(response, 401, { code: "UNAUTHORIZED" });
      return;
    }

    const subPath = url.pathname.slice(projectPrefix.length) || "/";
    let body = {};
    if (!["GET", "HEAD", "DELETE"].includes(request.method)) {
      try {
        body = await readJson(request);
      } catch (error) {
        json(response, 400, { code: "BAD_REQUEST", message: error.message });
        return;
      }
    }

    record(request.method, subPath, body);

    if (request.method === "GET" && subPath === "/platforms/imessage") {
      json(response, 200, { mode });
      return;
    }

    if (request.method === "GET" && subPath === "/platforms/resources") {
      json(response, 200, {
        resources: [
          {
            id: "pho_res_local_1",
            state: "active",
            ability: "imessage",
            detail: { phoneNumber: linePhone },
          },
        ],
      });
      return;
    }

    if (request.method === "GET" && subPath === "/messages") {
      const direction = url.searchParams.get("direction") || "received";
      const spaceId = url.searchParams.get("spaceId");
      const items = messages
        .filter((m) => m.direction === direction)
        .filter((m) => !spaceId || m.space_id === spaceId)
        .map((m) => m.raw);
      json(response, 200, { items });
      return;
    }

    if (request.method === "POST" && subPath === "/messages") {
      const spaceId = body.spaceId || "";
      const id = `pho_msg_out_${++seq}`;

      if (body.content?.type === "typing") {
        json(response, 202, { id, status: "dispatched", content: body.content });
        return;
      }

      const handle = handlesBySpace.get(spaceId) || spaceId;
      const text = body.content?.text || "";
      const createdAt = new Date().toISOString();

      const raw = {
        id,
        platform: "imessage",
        direction: "sent",
        createdAt,
        space: { id: spaceId, type: "dm" },
        sentBy: { id: body.sendAsUserId || agentUserId, handle: linePhone, isAgent: true },
        content: body.content || { type: "text", text },
      };

      messages.push({
        id,
        direction: "sent",
        handle,
        space_id: spaceId,
        text,
        created_at: createdAt,
        raw,
      });

      json(response, 201, { id, status: "sent" });
      return;
    }

    if (request.method === "POST" && subPath === "/typing") {
      json(response, 200, { ok: true });
      return;
    }

    json(response, 404, { code: "NOT_FOUND" });
  });
}

const isMain =
  process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);

if (isMain) {
  const port = Number.parseInt(process.env.PORT || "43125", 10);
  const server = createPhotonMockServer();
  server.listen(port, "0.0.0.0", () => {
    console.log(
      JSON.stringify({
        event: "photon_mock_listening",
        port,
        mode: process.env.PHOTON_MOCK_MODE || "dedicated",
        line: process.env.PHOTON_MOCK_LINE_PHONE || "+15559990000",
      }),
    );
  });
}
