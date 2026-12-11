import { describe, expect, it } from "vitest";
import type { ModelCatalog, ModelProfile } from "../src/contract.ts";
import { modelKey, modelsView } from "../src/model-view.ts";

const catalog: ModelCatalog = {
  sources: {
    codex: { name: "ChatGPT", kind: "subscription" },
    openrouter: { name: "OpenRouter", kind: "api_key" },
  },
  models: [
    {
      id: "gpt-6.1-sol",
      name: "GPT-6.1 Sol",
      vendor: "openai",
      efforts: [],
      routes: {
        codex: { model: "gpt-6.1-sol", protocol: "responses" },
        openrouter: { model: "openai/gpt-6.1-sol", protocol: "chat_completions" },
      },
    },
    {
      id: "gpt-6.2-sol",
      name: "GPT-6.2 Sol",
      vendor: "openai",
      efforts: [],
      routes: {
        openrouter: { model: "openai/gpt-6.2-sol", protocol: "chat_completions" },
      },
      listed_routes: { codex: { model: "gpt-6.2-sol", protocol: "responses" } },
    },
  ],
};

const profile = (id: string, source: string, models?: string[]): ModelProfile => ({
  id,
  credential_kind: source === "codex" ? "subscription_oauth" : "provider_api_key",
  source,
  disabled: false,
  status: "active",
  version: "1",
  ...(models ? { models } : {}),
});

const serving = (profiles: ModelProfile[]) =>
  Object.fromEntries(
    modelsView(catalog, profiles).models.map((m) => [m.id, m.serving])
  );

describe("which profiles serve a model", () => {
  it("keeps baseline routes servable and additively enables listed-only plan models when listed", () => {
    expect(serving([profile("plan", "codex")])).toEqual({
      "gpt-6.1-sol": ["plan"],
      "gpt-6.2-sol": [],
    });
    // Additive-only: baseline gpt-6.1-sol remains servable even when only gpt-6.2-sol is listed.
    expect(serving([profile("plan", "codex", ["gpt-6.2-sol"])])).toEqual({
      "gpt-6.1-sol": ["plan"],
      "gpt-6.2-sol": ["plan"],
    });
    // A provider's dated spelling matches the listed_routes provider model id via modelKey.
    expect(serving([profile("plan", "codex", ["gpt-6.2-sol-20261201"])])).toEqual({
      "gpt-6.1-sol": ["plan"],
      "gpt-6.2-sol": ["plan"],
    });
    // API keys are not filtered by discovered listings.
    expect(serving([profile("key", "openrouter", ["openai/gpt-6.1-sol"])])).toEqual({
      "gpt-6.1-sol": ["key"],
      "gpt-6.2-sol": ["key"],
    });
  });

  it("spells a model as the server's shared logic does", () => {
    expect(modelKey("anthropic/claude-opus-5-5")).toBe("claude-opus-5-5");
    expect(modelKey("us.anthropic.claude-sonnet-4-5-20250929-v1:0")).toBe(
      "claude-sonnet-4-5"
    );
    expect(modelKey("gpt-5.1")).toBe("gpt-5.1");
    expect(modelKey("gpt-4o-2024-08-06")).toBe("gpt-4o");
    expect(modelKey("Claude-Opus-5-5[1m]")).toBe("claude-opus-5-5[1m]");
    expect(modelKey("gemini-2.5-pro@001")).toBe("gemini-2.5-pro");
  });
});
