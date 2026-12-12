import { describe, expect, it } from "vitest";
import type { ModelCatalog, ModelProfile } from "../src/contract.ts";
import {
  cloudTaskModels,
  modelKey,
  modelsView,
  sandboxTaskRuns,
} from "../src/model-view.ts";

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

  it("shares a discovered subscription model across agent, cloud task, and sandbox choices", () => {
    const id = "gpt-7-preview";
    const account = {
      ...profile("plan", "codex", [id, "gpt-6.2-sol-20261201"]),
      model_info: { [id]: { name: "GPT-7 Preview", efforts: ["low", "high"] } },
    };
    const custom = {
      ...profile("key", "custom", [id]),
      connection: { protocol: "openai_completions" },
    };
    const view = modelsView(catalog, [
      custom,
      profile("unlisted", "codex"),
      profile("alias-only", "codex", [`${id}-20261201`]),
      {
        ...account,
        id: "disabled-model",
        disabled_models: [id],
        model_info: { [id]: { name: "Disabled listing", efforts: ["low"] } },
      },
      account,
    ]);

    const expected = {
      id,
      name: "GPT-7 Preview",
      vendor: "openai",
      efforts: ["low", "high"],
    };
    expect(view.models.filter((model) => model.id === id)).toMatchObject([
      { ...expected, listed: true, serving: ["key", "plan"] },
    ]);
    expect(view.models.map((model) => model.id)).not.toContain("gpt-6.2-sol-20261201");
    expect(
      cloudTaskModels(
        view.models.filter((model) => model.serving.length > 0),
        undefined,
        false
      )
    ).toContainEqual(expected);
    expect(
      sandboxTaskRuns(view.profiles, view.models, ["codex"]).filter(
        (run) => run.model === id
      )
    ).toMatchObject([
      {
        runtime: "codex",
        accountId: "plan",
        model: id,
        modelName: expected.name,
        efforts: expected.efforts,
      },
    ]);
  });

  it("filters old and aliased discoveries and fills metadata from later active subscriptions", () => {
    const old = "claude-3-opus-20240229";
    const alias = "claude-opus-4-1-20250805";
    const id = "claude-next-preview";
    const claudeCatalog = {
      ...catalog,
      models: [
        ...catalog.models,
        {
          id: "claude-opus-4.1",
          name: "Opus 4.1",
          vendor: "anthropic",
          efforts: [],
          routes: {},
          listed: false,
        },
      ],
    };
    const first: ModelProfile = {
      ...profile("first", "claude", [old, alias, id]),
      credential_kind: "subscription_oauth",
      model_info: { [old]: { listed: false }, [id]: { listed: false } },
    };
    const second: ModelProfile = {
      ...first,
      id: "second",
      models: [id],
      model_info: { [id]: { name: "Claude Next", efforts: ["medium"] } },
    };
    const view = modelsView(claudeCatalog, [first, second]);

    expect(view.models.some((model) => model.id === alias)).toBe(false);
    expect(view.models.find((model) => model.id === old)?.listed).toBe(false);
    expect(view.models.find((model) => model.id === id)).toMatchObject({
      name: "Claude Next",
      vendor: "anthropic",
      efforts: ["medium"],
      listed: true,
      serving: ["first", "second"],
    });
    expect(
      cloudTaskModels(view.models, undefined, false).map((model) => model.id)
    ).not.toContain(old);
    expect(
      sandboxTaskRuns(view.profiles, view.models, ["claude"]).map((run) => run.model)
    ).not.toContain(old);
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
