import assert from "node:assert/strict";
import http from "node:http";
import test from "node:test";

import { createPhotonMockServer, signStandardWebhook } from "./local-photon-mock.mjs";

async function listen(server) {
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return `http://127.0.0.1:${port}`;
}

test("local Photon mock serves dedicated mode, records outbound replies, and pushes signed webhooks", async (t) => {
  const receivedWebhooks = [];
  const webhookSecret = `whsec_${Buffer.from("test-photon-secret").toString("base64")}`;

  const receiver = http.createServer((req, res) => {
    let raw = "";
    req.setEncoding("utf8");
    req.on("data", (chunk) => {
      raw += chunk;
    });
    req.on("end", () => {
      receivedWebhooks.push({ headers: req.headers, raw });
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: true }));
    });
  });

  const webhookBase = await listen(receiver);
  const server = createPhotonMockServer({
    projectId: "pho_prj_test_1",
    apiKey: "pho_sk_test_1",
    mode: "dedicated",
    linePhone: "+15559990000",
    webhookUrl: `${webhookBase}/webhook`,
    webhookSecret,
  });
  const baseUrl = await listen(server);

  t.after(() => {
    server.close();
    receiver.close();
  });

  const modeRes = await fetch(`${baseUrl}/v1/projects/pho_prj_test_1/platforms/imessage`, {
    headers: { authorization: "Bearer pho_sk_test_1" },
  });
  assert.equal(modeRes.status, 200);
  assert.deepEqual(await modeRes.json(), { mode: "dedicated" });

  const inboundRes = await fetch(`${baseUrl}/test/inbound`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ handle: "+15550100", text: "Hello Comma!" }),
  });
  assert.equal(inboundRes.status, 201);
  const inbound = await inboundRes.json();
  assert.equal(inbound.webhook.delivered, true);
  assert.equal(receivedWebhooks.length, 1);

  const hook = receivedWebhooks[0];
  const expectedSig = signStandardWebhook(
    webhookSecret,
    hook.headers["webhook-id"],
    hook.headers["webhook-timestamp"],
    hook.raw,
  );
  assert.equal(hook.headers["webhook-signature"], expectedSig);

  const spaceId = inbound.message.space.id;
  const typingRes = await fetch(`${baseUrl}/v1/projects/pho_prj_test_1/messages`, {
    method: "POST",
    headers: {
      authorization: "Bearer pho_sk_test_1",
      "content-type": "application/json",
    },
    body: JSON.stringify({
      senderId: "pho_usr_local_agent",
      spaceId,
      content: { type: "typing", active: true },
    }),
  });
  assert.equal(typingRes.status, 202);

  const sendRes = await fetch(`${baseUrl}/v1/projects/pho_prj_test_1/messages`, {
    method: "POST",
    headers: {
      authorization: "Bearer pho_sk_test_1",
      "content-type": "application/json",
    },
    body: JSON.stringify({
      spaceId,
      content: { type: "text", text: "Hi from guest preview!" },
    }),
  });
  assert.equal(sendRes.status, 201);

  const transcriptRes = await fetch(
    `${baseUrl}/test/transcript?handle=${encodeURIComponent("+15550100")}`,
  );
  const transcript = await transcriptRes.json();
  assert.equal(transcript.messages.length, 2);
  assert.equal(transcript.messages[0].direction, "received");
  assert.equal(transcript.messages[0].text, "Hello Comma!");
  assert.equal(transcript.messages[1].direction, "sent");
  assert.equal(transcript.messages[1].text, "Hi from guest preview!");
});
