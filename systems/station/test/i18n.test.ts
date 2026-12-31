import assert from "node:assert/strict";
import { describe, test } from "node:test";
import enStation from "../i18n/en/station.json" with { type: "json" };
import zhStation from "../i18n/zh/station.json" with { type: "json" };
import { tr } from "../src/ops/i18n.ts";

function sampleParams(n: number): Record<string, unknown> {
  const base: Record<string, string | number> = {
    ...SAMPLE_PARAMS,
    n,
  };
  return new Proxy(base, {
    has: () => true,
    get: (target, prop) => (typeof prop === "string" && prop in target ? target[prop] : "sample"),
  });
}

const SAMPLE_PARAMS: Record<string, string | number> = {
  action: "edit",
  at: "2026-09-21T00:00:00Z",
  channel: "nightly",
  code: 4004,
  command: "claude login",
  current: "1.0.0",
  detail: "token expired",
  dir: "/var/lib/station",
  email: "lin@example.com",
  error: "connection refused",
  file: "notes.txt",
  how: "removed by admin",
  id: "st_01",
  join: "comma-station station enroll https://comma.example tok",
  label: "Approve",
  limit: "100 MB",
  max: 10,
  message: "permission denied",
  model: "gpt-5",
  n: 2,
  name: "Mac Studio",
  origin: "https://comma.example",
  other: "station-2",
  path: "/tmp/work",
  pid: 1234,
  plane: "Comma",
  profile: "default",
  provider: "OpenAI",
  reason: "disk full",
  runtime: "Claude",
  said: "Account suspended",
  seconds: 30,
  size: "12 MB",
  source: "local",
  station: "sf-02",
  status: 403,
  target: "1.1.0",
  title: "Weekly Review",
  tool: "bash",
  url: "https://comma.example",
  user: "Lin",
  version: "1.0.0",
  why: "offline",
  workspace: "Acme",
};

describe("station i18n", () => {
  test("renders station.quota messages with spacing and actionable next steps", () => {
    assert.equal(
      tr("en", "station.quota.providerStatus", { provider: "OpenAI", status: 503 }),
      "OpenAI returned 503. Try again later.",
    );
    assert.equal(
      tr("en", "station.quota.refused", { provider: "OpenAI", status: 403 }),
      "OpenAI refused this account (403). Check the account credentials or sign in again.",
    );
    assert.equal(
      tr("en", "station.quota.refusedSaying", {
        provider: "OpenAI",
        status: 403,
        said: "Account suspended",
      }),
      "OpenAI refused this account (403): Account suspended. Check the account credentials or sign in again.",
    );

    assert.equal(
      tr("zh", "station.quota.providerStatus", { provider: "OpenAI", status: 503 }),
      "OpenAI 返回 503。稍后重试。",
    );
    assert.equal(
      tr("zh", "station.quota.refused", { provider: "OpenAI", status: 403 }),
      "OpenAI 拒绝了这个账号（403）。检查账号凭据或重新登录。",
    );
    assert.equal(
      tr("zh", "station.quota.refusedSaying", {
        provider: "OpenAI",
        status: 403,
        said: "Account suspended",
      }),
      "OpenAI 拒绝了这个账号（403）：Account suspended。检查账号凭据或重新登录。",
    );
  });

  test("renders progressive Chinese connecting label and workspace terminology", () => {
    assert.equal(tr("zh", "station.core.connecting"), "连接中");
    assert.equal(tr("zh", "station.updates.notJoined"), "还没加入工作区，无从更新");
    assert.equal(
      tr("zh", "station.cli.joined", { workspace: "Acme", name: "Mac", id: "st_1" }),
      "已加入工作区“Acme”，这台 station 叫“Mac”（st_1）。",
    );
  });

  test("rendered EN and ZH catalog outputs have clean spacing, punctuation, and quotes", () => {
    const enKeys = Object.keys(enStation);
    const zhKeys = Object.keys(zhStation);

    for (const key of enKeys) {
      for (const n of [1, 2]) {
        const rendered = tr("en", key, sampleParams(n));
        assert.ok(!rendered.includes("..."), `EN ${key} renders ASCII ellipsis: ${rendered}`);
        assert.ok(!/OpenAI[A-Za-z]/.test(rendered), `EN ${key} glues provider word: ${rendered}`);
        assert.ok(!/\{[A-Za-z0-9_]+\}/.test(rendered), `EN ${key} has unexpanded placeholder: ${rendered}`);
      }
    }

    for (const key of zhKeys) {
      for (const n of [1, 2]) {
        const rendered = tr("zh", key, sampleParams(n));
        assert.ok(!rendered.includes("..."), `ZH ${key} renders ASCII ellipsis: ${rendered}`);
        assert.ok(!/[「」]/.test(rendered), `ZH ${key} renders corner brackets: ${rendered}`);
        assert.ok(
          !/[一-鿿],|,[一-鿿]/.test(rendered),
          `ZH ${key} renders half-width comma next to CJK: ${rendered}`,
        );
        assert.ok(!/\{[A-Za-z0-9_]+\}/.test(rendered), `ZH ${key} has unexpanded placeholder: ${rendered}`);
      }
    }
  });
});
