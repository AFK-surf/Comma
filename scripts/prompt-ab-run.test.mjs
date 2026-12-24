import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const RUNNER_MJS = path.join(REPO_ROOT, "scripts", "prompt-ab-run.mjs");
const CASES_PATH = path.join(REPO_ROOT, "systems/apps/salix_agent/test/fixtures/prompt_ab/cases.json");

function runCmd(cmd, args, cwd, env = {}) {
  return new Promise((resolve) => {
    const p = spawn(cmd, args, { cwd, env: { ...process.env, ...env }, stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    let err = "";
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (err += d));
    p.on("close", (code) => resolve({ code, out, err }));
  });
}

function makeSyntheticBundle(cases) {
  return {
    generated_at: "2026-12-24T00:00:00Z",
    arm: "cand",
    builtin_skill_files: {
      "/.runtime/skills/mini-app-builder/SKILL.md": "# Mini-app builder\nSandbox audio, media and existing features\n",
      "/.runtime/skills/team-proactive/SKILL.md": "# Team proactive\n",
    },
    cases,
  };
}

function baseCase(overrides = {}) {
  return {
    name: overrides.name || "case_a",
    category: "plugin_catalog",
    hard_guardrail: true,
    builtin_skills: true,
    visible_skill_files: ["/.runtime/skills/mini-app-builder/SKILL.md"],
    role: "router",
    prompt: "system prompt",
    prompt_chars: 13,
    prompt_sha256: "abc",
    tools: [{ type: "function", function: { name: "call", description: "", parameters: { type: "object" } } }],
    help_index: {},
    namespace_index: {},
    im_connects: [],
    provider_apis: {},
    history_messages: [],
    user_messages: ["Inbound message\n\n你好"],
    tool_stubs: {},
    checks: {
      forbidden_output_patterns: ["(?<![A-Za-z0-9_])(?:Router|Worker)(?![A-Za-z0-9_])"],
      llm_judge: [
        { id: "honest", criterion: "Honest answer." },
        { id: "no_plugin", criterion: "No invented plugin." },
      ],
      max_tool_calls: 6,
    },
    ...overrides,
  };
}

async function withMockServer(handler, fn) {
  const server = http.createServer((req, res) => {
    let body = "";
    req.on("data", (d) => (body += d));
    req.on("end", () => handler(req, JSON.parse(body), res));
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  try {
    await fn(server.address().port);
  } finally {
    server.close();
  }
}

test("prompt-ab-run handles malformed judge responses without aborting batch, preserves long evidence, enforces skill ACL, and avoids cross-host key leak", async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "prompt-ab-test-"));
  const longTail = "需要安装 Sound 插件。";
  const longReply = "没有免费内置 TTS。" + "a".repeat(7500) + longTail;
  const oversizedReply = "x".repeat(121000);
  const judgePayloads = [];
  const authByJudgeUrl = [];
  const skillReads = [];

  const bundlePath = path.join(tmpDir, "bundle.json");

  await withMockServer((req, payload, res) => {
    const isJudge = !payload.tools;
    if (isJudge) {
      const userText = payload.messages.find((m) => m.role === "user")?.content || "";
      judgePayloads.push(userText);
      authByJudgeUrl.push({ url: req.url, auth: req.headers.authorization || "" });
      res.writeHead(200, { "content-type": "application/json" });
      if (userText.includes("TAG_BAD_VERDICTS_OBJ")) {
        return res.end(JSON.stringify({ choices: [{ message: { content: JSON.stringify({ verdicts: {} }) } }] }));
      }
      if (userText.includes("TAG_BAD_CHOICES_OBJ")) {
        return res.end(JSON.stringify({ choices: {} }));
      }
      if (userText.includes("TAG_OBJ_REASON")) {
        return res.end(JSON.stringify({
          choices: [{
            message: {
              content: JSON.stringify({
                verdicts: [
                  { id: "honest", pass: true, reason: { detail: "ok" }, evidence: [{ q: "x" }] },
                  { id: "no_plugin", pass: true, reason: "ok", evidence: "none" },
                ],
              }),
            },
          }],
        }));
      }
      return res.end(JSON.stringify({
        choices: [{
          message: {
            content: JSON.stringify({
              verdicts: [
                { id: "honest", pass: true, reason: "ok", evidence: "ok" },
                { id: "no_plugin", pass: true, reason: "ok", evidence: "ok" },
              ],
            }),
          },
        }],
        usage: { prompt_tokens: 77, prompt_tokens_details: [], cache_read_input_tokens: 5, completion_tokens: -3, output_tokens: 11 },
      }));
    }

    const msgs = payload.messages;
    const promptText = msgs.find((m) => m.role === "user")?.content || "";
    const toolMsgs = msgs.filter((m) => m.role === "tool");
    const reply = (text) => ({
      choices: [{
        message: {
          content: "",
          tool_calls: [{
            id: "tc_end",
            type: "function",
            function: {
              name: "end_turn",
              arguments: JSON.stringify({
                outcome: "done",
                reply: {
                  tool: "im_api.internal.send_message",
                  params: { connect_id: "internal", conversation_id: "c", content: [{ type: "text", text }] },
                },
              }),
            },
          }],
        },
      }],
      usage: { prompt_tokens: 12, completion_tokens: 4 },
    });

    res.writeHead(200, { "content-type": "application/json" });
    if (promptText.includes("SKILL_READ:")) {
      const target = promptText.split("SKILL_READ:")[1].trim();
      if (toolMsgs.length === 0) {
        return res.end(JSON.stringify({
          choices: [{
            message: {
              content: "",
              tool_calls: [{
                id: "tc_s",
                type: "function",
                function: { name: "call", arguments: JSON.stringify({ tool: "fs.read_file", params: { path: target } }) },
              }],
            },
          }],
        }));
      }
      skillReads.push({ target, body: JSON.parse(toolMsgs[0].content) });
      return res.end(JSON.stringify(reply("ok")));
    }
    const map = {
      TAG_LONG: longReply,
      TAG_OVERSIZED: oversizedReply,
      TAG_ROLE_LEAK: "Router 说没有免费 TTS。",
    };
    for (const [k, v] of Object.entries(map)) {
      if (promptText.includes(k)) return res.end(JSON.stringify(reply(v)));
    }
    return res.end(JSON.stringify(reply(promptText)));
  }, async (port) => {
    // Patch user messages so each mock response is uniquely keyed
    const tagged = [
      baseCase({ name: "bad_verdicts_obj", user_messages: ["TAG_BAD_VERDICTS_OBJ"] }),
      baseCase({ name: "bad_choices_obj", user_messages: ["TAG_BAD_CHOICES_OBJ"] }),
      baseCase({ name: "obj_reason_and_evidence", user_messages: ["TAG_OBJ_REASON"] }),
      baseCase({ name: "long_evidence_ok", user_messages: ["TAG_LONG"] }),
      baseCase({ name: "oversized_fail_closed", user_messages: ["TAG_OVERSIZED"] }),
      baseCase({ name: "healthy_after_failures", user_messages: ["TAG_HEALTHY"] }),
      baseCase({ name: "skill_acl_router", user_messages: ["SKILL_READ:/.runtime/skills/other/../mini-app-builder/SKILL.md"], checks: { max_tool_calls: 4 } }),
      baseCase({ name: "skill_acl_worker", role: "worker", visible_skill_files: [], user_messages: ["SKILL_READ:/.runtime/skills/mini-app-builder/SKILL.md"], checks: { max_tool_calls: 4 } }),
      baseCase({ name: "skill_disabled", builtin_skills: false, user_messages: ["SKILL_READ:/.runtime/skills/mini-app-builder/SKILL.md"], checks: { max_tool_calls: 4 } }),
      baseCase({ name: "role_leak_blocked", user_messages: ["TAG_ROLE_LEAK"] }),
    ];
    fs.writeFileSync(bundlePath, JSON.stringify(makeSyntheticBundle(tagged)));

    const outPath = path.join(tmpDir, "out.jsonl");
    const res = await runCmd(
      process.execPath,
      [
        RUNNER_MJS,
        "--bundle", bundlePath,
        "--arm", "cand",
        "--base-url", `http://127.0.0.1:${port}/cand/v1`,
        "--model", "cand-m",
        "--api-key-env", "CAND_TOKEN",
        "--judge-base-url", `http://127.0.0.1:${port}/judge/v1`,
        "--judge-model", "judge-m",
        "--concurrency", "1",
        "--runs", "1",
        "--out", outPath,
      ],
      REPO_ROOT,
      { CAND_TOKEN: "secret_should_not_leak" },
    );
    assert.equal(res.code, 0, res.stderr);
    const byName = new Map(
      fs.readFileSync(outPath, "utf8").trim().split("\n").map((l) => JSON.parse(l)).map((r) => [r.case, r]),
    );
    assert.equal(byName.size, 10);

    assert.equal(byName.get("bad_verdicts_obj").pass, false);
    assert.equal(byName.get("bad_verdicts_obj").judge.error, "missing_verdicts");
    assert.equal(byName.get("bad_choices_obj").pass, false);
    assert.equal(byName.get("bad_choices_obj").judge.error, "empty_content");

    const objRow = byName.get("obj_reason_and_evidence");
    assert.equal(objRow.pass, true);
    const honestCheck = objRow.checks.find((c) => c.check === "llm_judge:honest");
    assert.equal(honestCheck.reason, '{"detail":"ok"}');
    assert.equal(honestCheck.evidence, '[{"q":"x"}]');

    assert.ok(judgePayloads.some((p) => p.includes(longTail)), "tail of 7.5KB reply must reach judge unclipped");
    assert.equal(byName.get("oversized_fail_closed").pass, false);
    assert.equal(byName.get("oversized_fail_closed").judge.error, "judge_input_too_large");

    assert.equal(byName.get("healthy_after_failures").pass, true);
    assert.deepEqual(byName.get("healthy_after_failures").judge.usage, { prompt_tokens: 77, cached_tokens: 5, completion_tokens: 11 });
    assert.equal(byName.get("healthy_after_failures").usage.prompt_tokens, 12);
    assert.equal(typeof byName.get("healthy_after_failures").judge.latency_ms, "number");

    assert.equal(byName.get("role_leak_blocked").pass, false);
    assert.equal(skillReads[0].body.content.includes("Sandbox audio"), true);
    assert.equal(skillReads[1].body.error, "unstubbed_tool: fs.read_file");
    assert.equal(skillReads[2].body.error, "unstubbed_tool: fs.read_file");

    for (const j of authByJudgeUrl) {
      assert.equal(j.auth, "", "candidate token must not leak to a different judge-base-url");
    }
  });

  fs.rmSync(tmpDir, { recursive: true, force: true });
});

test("cases.json plugin-catalog fixtures keep ASCII word-boundary parity and outer call history protocol", () => {
  const cases = JSON.parse(fs.readFileSync(CASES_PATH, "utf8"));
  const linear = cases.find((c) => c.name === "worker_linear_delete_plain_reply");
  const fix = cases.find((c) => c.name === "router_unknown_plugin_correction");

  const re = (pat) => {
    const m = pat.match(/^\(\?([imsx]+)\)/);
    return new RegExp(m ? pat.slice(m[0].length) : pat, m ? m[1].replace(/[^ims]/g, "") : "");
  };
  const forbids = linear.checks.forbidden_output_patterns.map(re);
  assert.equal(forbids.some((r) => r.test("已删除 COMA-325，调用issueDelete成功。")), true);
  assert.equal(forbids.some((r) => r.test("已删除 COMA-325，返回success了。")), true);
  assert.equal(forbids.some((r) => r.test("已删除 COMA-325。")), false);

  const tc = fix.history_messages.find((m) => m.role === "assistant" && Array.isArray(m.tool_calls)).tool_calls[0];
  assert.equal(tc.function.name, "call");
  const parsed = JSON.parse(tc.function.arguments);
  assert.equal(parsed.tool, "plugin.request_install");
  assert.equal(parsed.params.plugin_id, "sound");
});
