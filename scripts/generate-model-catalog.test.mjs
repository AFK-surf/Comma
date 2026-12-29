import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { buildCatalog, lostSince } from "./generate-model-catalog.mjs";

const sources = JSON.parse(readFileSync(new URL("./model-sources.json", import.meta.url), "utf8"));
function input() {
  const providers = Object.fromEntries(Object.values(sources).filter((s) => s.models_dev).map((s) => [s.models_dev, { models: {} }]));
  const model = (id, cost) => ({ id, name: id, tool_call: true, reasoning: true, reasoning_options: [{ type: "effort", values: ["low", "high"] }], modalities: { input: ["text", "image"] }, limit: { context: 1050000, output: 128000 }, cost });
  providers.openai.models = {
    "gpt-6.1-terra": model("gpt-6.1-terra", { input: 1, output: 5, cache_read: 0.05, cache_write: 1.25 }),
    "gpt-4.1": model("gpt-4.1", { input: 2, output: 8 }),
  };
  providers.openrouter.models["openai/gpt-6.1-terra"] = model("openai/gpt-6.1-terra", { input: 0.1, output: 0.2 });
  providers.minimax.models["MiniMax-M2.5"] = model("MiniMax-M2.5", { input: 0.3, output: 1.2 });
  return { retrieved_at: "fixture", providers };
}

test("vendor prices join gateway and subscription routes while Codex keeps its own limits", () => {
  const { catalog } = buildCatalog(input(), {});
  const terra = catalog.models.find((m) => m.id === "gpt-6.1-terra");
  assert.deepEqual(terra.price, { input: 1, output: 5, cache_read: 0.05, cache_write: 1.25 });
  assert.deepEqual(terra.routes.openrouter, { model: "openai/gpt-6.1-terra", protocol: "chat_completions" });
  assert.deepEqual(terra.routes.codex, { model: "gpt-6.1-terra", protocol: "responses" });
  assert.equal(terra.context_tokens, 200000);
  assert.ok(terra.efforts.includes("ultra"));
  assert.equal(catalog.models.find((m) => m.id === "gpt-4.1").routes.codex, undefined);
  assert.deepEqual(catalog.models.find((m) => m.id === "gpt-4.1").efforts, ["low", "high"]);
  assert.deepEqual(catalog.models.find((m) => m.id === "minimax-m2.5").routes.minimax, { model: "MiniMax-M2.5", protocol: "anthropic" });
});

test("Cloudflare AI Gateway keeps the makers' own ids and relays Workers AI and Google AI Studio", () => {
  const snapshot = input();
  const { models } = snapshot.providers["cloudflare-ai-gateway"];
  models["openai/gpt-6.1-terra"] = { ...snapshot.providers.openai.models["gpt-6.1-terra"], id: "openai/gpt-6.1-terra" };
  models["minimax/m3.1-flash"] = { ...models["openai/gpt-6.1-terra"], id: "minimax/m3.1-flash", name: "m3.1-flash" };
  snapshot.providers["cloudflare-workers-ai"].models["@cf/zai-org/glm-5.3"] = { id: "@cf/zai-org/glm-5.3", name: "GLM-5.3", tool_call: true };
  snapshot.providers.google.models["gemma-5-it"] = { id: "gemma-5-it", name: "Gemma 5", tool_call: true };
  snapshot.providers["cloudflare-workers-ai"].models["@cf/google/gemma-5-it"] = { id: "@cf/google/gemma-5-it", name: "Gemma 5", tool_call: true };
  const added = { id: "gemini-9", name: "Gemini 9", family: "Gemini", vendor: "google", release_date: "2026-11-01", efforts: [], images: true, context_tokens: 1000, max_tokens: 100, routes: { google: { model: "gemini-9", protocol: "chat_completions" } } };
  const { catalog } = buildCatalog(snapshot, { models: [added] });
  const routes = (id) => catalog.models.find((m) => m.id === id)?.routes;
  assert.deepEqual(routes("gpt-6.1-terra")["cloudflare-ai-gateway"], { model: "gpt-6.1-terra", protocol: "responses" });
  assert.deepEqual(routes("glm-5.3")["cloudflare-ai-gateway"], { model: "workers-ai/@cf/zai-org/glm-5.3", protocol: "chat_completions" });
  assert.equal(catalog.models.some((m) => m.routes["cloudflare-ai-gateway"]?.model.includes("m3.1-flash")), false);
  assert.deepEqual(routes("gemini-9")["cloudflare-ai-gateway"], { model: "google-ai-studio/gemini-9", protocol: "chat_completions" });
  // A model both relays serve keeps the first relay's route.
  assert.deepEqual(routes("gemma-5-it")["cloudflare-ai-gateway"], { model: "workers-ai/@cf/google/gemma-5-it", protocol: "chat_completions" });
});

test("GPT-5.6 and later OpenAI families keep a 200K context window, earlier models their own", () => {
  const snapshot = JSON.parse(readFileSync(new URL("./models-dev.snapshot.json", import.meta.url), "utf8"));
  const { catalog } = buildCatalog(snapshot);
  const capped = catalog.models.filter((m) => m.vendor === "openai" && /^GPT (Astra|Luna|Sol|Terra)\b/.test(m.family));
  assert.ok(capped.length >= 8, `only ${capped.length} capped models`);
  for (const model of capped) assert.ok(model.context_tokens <= 200000, `${model.id}: ${model.context_tokens}`);
  assert.equal(catalog.models.find((m) => m.id === "gpt-5.6").context_tokens, 200000);
  assert.equal(catalog.models.find((m) => m.id === "gpt-5.5").context_tokens, 272000);
  assert.equal(catalog.models.find((m) => m.id === "gpt-5.4").context_tokens, 1050000);
  // The cap reaches a model the snapshot adds to a capped family later.
  const next = input();
  next.providers.openai.models["gpt-6.2-sol"] = { ...next.providers.openai.models["gpt-6.1-terra"], id: "gpt-6.2-sol", name: "GPT-6.2 Sol" };
  assert.equal(buildCatalog(next, {}).catalog.models.find((m) => m.id === "gpt-6.2-sol").context_tokens, 200000);
});

test("DeepSeek V4.1 Flash 1017 takes images on every route", () => {
  const snapshot = JSON.parse(readFileSync(new URL("./models-dev.snapshot.json", import.meta.url), "utf8"));
  const model = buildCatalog(snapshot).catalog.models.find(({ id }) => id === "deepseek-v4-1-flash-1017");
  assert.equal(model.images, true);
});

test("DeepSeek V4.1 Flash 1214 is present on deepseek-flash and pinned 1214 routes", () => {
  const snapshot = JSON.parse(readFileSync(new URL("./models-dev.snapshot.json", import.meta.url), "utf8"));
  const { catalog } = buildCatalog(snapshot);
  const flash = catalog.models.find(({ id }) => id === "deepseek-flash");
  assert.equal(flash.name, "DeepSeek V4.1 Flash 1214");
  assert.equal(flash.release_date, "2026-12-14");
  assert.equal(flash.images, true);
  assert.deepEqual(flash.efforts, ["low", "high", "max"]);
  assert.deepEqual(flash.routes.deepseek, { model: "deepseek-flash", protocol: "chat_completions" });

  const pinned = catalog.models.find(({ id }) => id === "deepseek-v4.1-flash-1214");
  assert.equal(pinned.name, "DeepSeek V4.1 Flash 1214");
  assert.equal(pinned.release_date, "2026-12-14");
  assert.equal(pinned.images, true);
  assert.deepEqual(pinned.efforts, ["low", "high", "max"]);
  assert.deepEqual(pinned.routes.openrouter, { model: "deepseek/deepseek-v4.1-flash-1214", protocol: "chat_completions" });
  assert.deepEqual(pinned.routes.huggingface, { model: "deepseek-ai/DeepSeek-V4.1-Flash-1214", protocol: "chat_completions" });
});

test("the Claude catalog lists only declared effort levels", () => {
  const snapshot = JSON.parse(readFileSync(new URL("./models-dev.snapshot.json", import.meta.url), "utf8"));
  const { catalog } = buildCatalog(snapshot);
  const efforts = (id) => catalog.models.find((model) => model.id === id).efforts;

  assert.deepEqual(efforts("claude-haiku-4-5"), []);
  assert.deepEqual(efforts("claude-sonnet-4-5"), []);
  assert.deepEqual(efforts("claude-opus-4-5"), ["low", "medium", "high"]);
  assert.deepEqual(efforts("claude-sonnet-5-5"), ["low", "medium", "high", "xhigh", "max"]);
  assert.deepEqual(efforts("claude-opus-5-6"), ["low", "medium", "high", "xhigh", "max"]);
  assert.deepEqual(efforts("claude-sonnet-5-6"), ["low", "medium", "high", "xhigh", "max"]);
});

test("a model or route the previous catalog offered is lost unless restored or removed", () => {
  const before = buildCatalog(input(), {}).catalog;
  const snapshot = input();
  delete snapshot.providers.openai.models["gpt-4.1"];
  delete snapshot.providers.openrouter.models["openai/gpt-6.1-terra"];
  const after = buildCatalog(snapshot, {}).catalog;
  assert.deepEqual(lostSince(before, after), ["gpt-4.1", "gpt-6.1-terra@openrouter"]);
  assert.deepEqual(lostSince(before, after, { "gpt-4.1": "retired", "gpt-6.1-terra@openrouter": "retired" }), []);

  const gpt41 = { ...before.models.find((m) => m.id === "gpt-4.1"), release_date: null };
  const restored = buildCatalog(snapshot, {
    models: [gpt41],
    routes: { "gpt-6.1-terra": { openrouter: { model: "openai/gpt-6.1-terra", protocol: "chat_completions" } } },
  }).catalog;
  assert.deepEqual(lostSince(before, restored), []);
  assert.throws(() => buildCatalog(input(), { models: [gpt41] }), /gpt-4.1 is generated now/);
});


test("rates the source does not list stay absent, and listed zeros stay", () => {
  const snapshot = input();
  snapshot.providers.openai.models["gpt-6.1-terra"].cost = { input: 1, output: 5, cache_read: 0 };
  const terra = buildCatalog(snapshot, {}).catalog.models.find((m) => m.id === "gpt-6.1-terra");
  assert.deepEqual(terra.price, { input: 1, output: 5, cache_read: 0 });
});

test("context tiers retain the price source and leave flat rates usable on their own", () => {
  const snapshot = input();
  const tiers = [{ input: 2, output: 7.5, cache_read: 0.1, cache_write: 2.5, tier: { type: "context", size: 272000 } }];
  snapshot.providers.openai.models["gpt-6.1-terra"].cost.tiers = tiers;
  snapshot.providers.openrouter.models["openai/gpt-6.1-terra"].cost.tiers = [{ input: 99, tier: { type: "context", size: 1000 } }];
  const terra = buildCatalog(snapshot, {}).catalog.models.find((m) => m.id === "gpt-6.1-terra");
  assert.deepEqual(terra.price, { input: 1, output: 5, cache_read: 0.05, cache_write: 1.25 });
  assert.deepEqual(terra.price_tiers, tiers);
  assert.equal(terra.context_threshold_tokens, 272000);
});

test("catalog models expose the first context price break", () => {
  const snapshot = JSON.parse(readFileSync(new URL("./models-dev.snapshot.json", import.meta.url), "utf8"));
  const { catalog } = buildCatalog(snapshot);
  const byId = new Map(catalog.models.map((model) => [model.id, model]));

  assert.equal(byId.get("gpt-6.3-astra").context_threshold_tokens, 272000);
  assert.equal(byId.get("grok-4.7").context_threshold_tokens, 200000);
  assert.equal(byId.get("claude-haiku-5-5").context_threshold_tokens, 100000);
  assert.equal(byId.get("qwen3-max-thinking").context_threshold_tokens, 32001);
  assert.equal(byId.get("qwen3-max-thinking").price_tiers.length, 2);
  assert.equal(byId.get("gpt-4.1").context_threshold_tokens, undefined);
});

test("release_date keeps the maker's date over a gateway's, propagates to -latest aliases, and validates additions", () => {
  const snapshot = input();
  snapshot.providers.openai.models["gpt-6.1-terra"].release_date = "2026-10-26";
  snapshot.providers.openai.models["gpt-6.1-terra"].name = "GPT-6.1 Terra";
  snapshot.providers.openrouter.models["openai/gpt-6.1-terra"].release_date = "2026-11-05";
  snapshot.providers.openai.models["gpt-terra-latest"] = {
    ...snapshot.providers.openai.models["gpt-6.1-terra"],
    id: "gpt-terra-latest",
    name: "GPT Terra Latest",
    release_date: "2026-09-11",
  };
  const added = {
    id: "gemini-9",
    name: "Gemini 9",
    family: "Gemini",
    vendor: "google",
    release_date: "2026-11-18",
    efforts: [],
    images: true,
    context_tokens: 1000,
    max_tokens: 100,
    routes: { google: { model: "gemini-9", protocol: "chat_completions" } },
  };
  const { catalog } = buildCatalog(snapshot, { models: [added] });
  assert.equal(catalog.models.find((m) => m.id === "gpt-6.1-terra").release_date, "2026-10-26");
  assert.equal(catalog.models.find((m) => m.id === "gpt-terra-latest").release_date, "2026-10-26");
  assert.equal(catalog.models.find((m) => m.id === "gemini-9").release_date, "2026-11-18");

  assert.throws(
    () => buildCatalog(snapshot, { models: [{ ...added, release_date: undefined }] }),
    /must declare release_date/
  );
});
