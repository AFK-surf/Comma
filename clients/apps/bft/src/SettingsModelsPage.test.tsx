import { cleanup, render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createBftApi, settingsModelsSchema } from "./api";
import { ApiContext } from "./resource";
import { SettingsModelsPage } from "./SettingsModelsPage";

afterEach(cleanup);

function createTestApi() {
  const api = createBftApi();
  vi.spyOn(api, "modelAccounts").mockResolvedValue({
    accounts: [],
    next: null,
  });
  return api;
}

function makeModelsData(overrides: Record<string, unknown> = {}) {
  const sonnetCatalog = {
    key: "catalog:claude-sonnet-4-6",
    choice: { kind: "catalog", model: "claude-sonnet-4-6", allow_paid: false },
    label: "Claude Sonnet 4.6",
    vendor: "anthropic",
    served_by: "subscription",
    plans: ["claude"],
    key_sources: [],
  };
  const platformTaskOpus = {
    key: "platform:worker:claude-opus-4-8",
    choice: { kind: "platform", tier: "worker", model: "claude-opus-4-8" },
    label: "Claude Opus 4.8",
    vendor: "anthropic",
    served_by: "platform",
    plans: [],
    key_sources: [],
  };
  const platformTaskGpt = {
    key: "platform:worker:gpt-5.5",
    choice: { kind: "platform", tier: "worker", model: "gpt-5.5" },
    label: "GPT-5.5",
    vendor: "openai",
    served_by: "platform",
    plans: [],
    key_sources: [],
  };
  const platformRouterSonnet = {
    key: "platform:router:claude-sonnet-4-6",
    choice: { kind: "platform", tier: "router", model: "claude-sonnet-4-6" },
    label: "Claude Sonnet 4.6",
    vendor: "anthropic",
    served_by: "platform",
    plans: [],
    key_sources: [],
  };

  return settingsModelsSchema.parse({
    catalog_status: "ok",
    servable_status: "ok",
    catalog: [sonnetCatalog],
    allowed_models: [],
    pay_per_use_fallback: false,
    default_router_model: null,
    default_task_model: null,
    default_options: {
      router: [sonnetCatalog],
      task: [sonnetCatalog],
    },
    platform_options: {
      router: [platformRouterSonnet],
      task: [platformTaskOpus, platformTaskGpt],
    },
    platform_defaults: {
      router: { label: "Comma", model_icon: "comma" },
      task: { label: "Comma", model_icon: "comma" },
    },
    platform_router: null,
    ...overrides,
  });
}

describe("SettingsModelsPage platform-provided models", () => {
  it("lists platform-provided models in Task and Router pickers and saves the selected choices", async () => {
    const user = userEvent.setup();
    const api = createTestApi();
    const initial = makeModelsData();
    const updateSpy = vi.spyOn(api, "updateSettingsModels").mockResolvedValue(
      makeModelsData({
        default_task_model: initial.platform_options.task[0],
        default_router_model: initial.platform_options.router[0],
      })
    );

    render(
      <ApiContext.Provider value={api}>
        <SettingsModelsPage data={initial} org="acme" />
      </ApiContext.Provider>
    );

    const taskTrigger = screen.getByRole("button", { name: /Default Task model/i });
    await user.click(taskTrigger);

    const platformSubmenuTrigger = screen.getByRole("menuitem", {
      name: "Provided by platform",
    });
    await user.click(platformSubmenuTrigger);

    const opusItem = screen.getByRole("menuitem", { name: "Claude Opus 4.8" });
    expect(opusItem.textContent).toContain("API usage · Credit pool");
    await user.click(opusItem);

    expect(taskTrigger.textContent).toContain("Claude Opus 4.8");
    expect(taskTrigger.textContent).toContain("API usage · Credit pool");

    const routerTrigger = screen.getByRole("button", { name: /Default Router model/i });
    await user.click(routerTrigger);

    await user.click(screen.getByRole("menuitem", { name: "Provided by platform" }));

    await user.click(screen.getByRole("menuitem", { name: "Claude Sonnet 4.6" }));

    expect(routerTrigger.textContent).toContain("Claude Sonnet 4.6");
    expect(routerTrigger.textContent).toContain("API usage · Credit pool");

    await user.click(screen.getByRole("button", { name: "Save changes" }));

    expect(updateSpy).toHaveBeenCalledTimes(1);
    expect(updateSpy).toHaveBeenCalledWith("acme", {
      allowed_models: [],
      default_task_model: {
        kind: "platform",
        tier: "worker",
        model: "claude-opus-4-8",
      },
      default_router_model: {
        kind: "platform",
        tier: "router",
        model: "claude-sonnet-4-6",
      },
      pay_per_use_fallback: false,
    });
  });

  it("keeps the tenant platform Router read-only while allowing platform Task model selection", async () => {
    const user = userEvent.setup();
    const api = createTestApi();
    const initial = makeModelsData({
      platform_router: { model: "gpt-5.5", label: "GPT-5.5" },
    });
    const updateSpy = vi.spyOn(api, "updateSettingsModels").mockResolvedValue(
      makeModelsData({
        platform_router: { model: "gpt-5.5", label: "GPT-5.5" },
        default_task_model: initial.platform_options.task[1],
      })
    );

    render(
      <ApiContext.Provider value={api}>
        <SettingsModelsPage data={initial} org="acme" />
      </ApiContext.Provider>
    );

    expect(screen.queryByRole("button", { name: /Default Router model/i })).toBeNull();
    expect(screen.getByText(/GPT-5\.5 · provided by the platform/i)).toBeTruthy();

    await user.click(screen.getByRole("button", { name: /Default Task model/i }));
    await user.click(screen.getByRole("menuitem", { name: "Provided by platform" }));
    await user.click(screen.getByRole("menuitem", { name: "GPT-5.5" }));
    await user.click(screen.getByRole("button", { name: "Save changes" }));

    expect(updateSpy).toHaveBeenCalledWith("acme", {
      allowed_models: [],
      default_task_model: {
        kind: "platform",
        tier: "worker",
        model: "gpt-5.5",
      },
      pay_per_use_fallback: false,
    });
  });
});
