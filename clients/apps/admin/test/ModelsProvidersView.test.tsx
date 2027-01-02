import { initializeCommaI18n } from "@comma/i18n";
import { act, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { beforeEach, expect, onTestFinished, it } from "vitest";
import { mountAdminApp } from "./app";
import { jsonResponse } from "./http";
import { review, settle } from "./support";

const prefix = "/v1/comma/admin";
const profile = {
  id: "provider-1",
  version: "v1",
  name: "Example Provider",
  source: "custom",
  priority: 10,
  disabled: false,
  key_hint: "…1234",
  disabled_models: [],
  models: ["example-model"],
  connection: {},
};
const preferredProfile = {
  ...profile,
  id: "provider-preferred",
  name: "Preferred Provider",
  priority: 100,
};
const price = {
  provider: "example",
  component: "input",
  meter_unit: "token",
  usd_micros_per_unit: "2.5",
};
const logical = {
  logical_model_id: "example-model",
  name: "Example Model",
  output: ["text"],
  prices: [price],
  routes: [],
};
const row = {
  package_code: "comma_personal",
  version: "v2",
  kind: "subscription",
  editable: true,
  default_multiplier: "1",
  baseline_credit_multipliers: { "llm:*": "0.5" },
  credit_multipliers_override: null,
  effective_credit_multipliers: { "llm:*": "0.5" },
  override_revision: 3,
};
const workerPin = {
  profile_id: profile.id,
  model: "example-worker",
  protocol: "responses",
  reasoning_effort: "high",
  context_tokens: 128_000,
  max_tokens: 8192,
  images: false,
};
const audioPin = {
  ...workerPin,
  model: "example-audio",
  protocol: "chat_completions",
  reasoning_effort: "low",
  context_tokens: 32_000,
  max_tokens: 4096,
  images: true,
};
const defaults = {
  tiers: { worker: workerPin },
  media_defaults: { voice: "voice-test", audio: audioPin },
  routing: { enabled: true },
  free_router_models: { revision: 1, models: [] },
};
const writesReason = "Verify admin configuration";

beforeEach(() => {
  window.history.replaceState(null, "", "/?section=models-providers");
});

async function app() {
  const calls: { method: string; path: string; body: unknown }[] = [];
  let profiles = [preferredProfile, profile];
  let multiplier: unknown = null;
  await mountAdminApp(async (input, init) => {
    const path = new URL(input).pathname.slice(prefix.length);
    const method = init?.method ?? "GET";
    const body: unknown =
      typeof init?.body === "string" ? JSON.parse(init.body) : undefined;
    calls.push({ path, method, body });
    switch (`${method} ${path}`) {
      case "GET /models/providers":
        return jsonResponse({ profiles, truncated: false });
      case "GET /models/providers/provider-1":
        return jsonResponse(profile);
      case "POST /models/providers":
        profiles = [profile];
        return jsonResponse(profile);
      case "PATCH /models/providers/provider-1":
        return jsonResponse({ error: "model_in_use" }, 409);
      case "DELETE /models/providers/provider-1":
        profiles = [];
        return jsonResponse({ id: profile.id, deleted: true });
      case "GET /models/catalog":
        return jsonResponse({ data: [logical], truncated: false });
      case "GET /billing/hosted-models":
        return jsonResponse({
          policies: [
            {
              key: "package:comma_personal",
              policy: { mode: "unrestricted" },
              revision: 2,
            },
          ],
          preset: { mode: "unrestricted" },
          catalog: [],
        });
      case "GET /billing/package-multipliers":
        return jsonResponse({
          data: [
            { ...row, credit_multipliers_override: multiplier },
            { ...row, version: "v1", editable: false },
            { ...row, package_code: "credits", kind: "one_time", editable: false },
          ],
        });
      case "PUT /billing/package-multipliers":
        multiplier = (body as { credit_multipliers_override: unknown })
          .credit_multipliers_override;
        return jsonResponse(row);
      case "GET /models/platform-defaults":
        return jsonResponse(defaults);
      case "PUT /models/platform-defaults":
        return jsonResponse(defaults);
      case "POST /models/preview":
        return jsonResponse({
          plan_code: "free",
          logical_model_id: logical.logical_model_id,
          allowed: true,
          admitted: true,
          credit_multiplier: "0.5",
          prices: [price],
          provider_chain: [],
        });
      default:
        return jsonResponse({ error: "not_found" }, 404);
    }
  });
  const user = userEvent.setup({ delay: null });
  const tab = async (name: string) => {
    await user.click(screen.getByRole("tab", { name }));
    await settle();
  };
  return { calls, user, tab };
}

function envelope(confirmation: string) {
  return { confirmation, reason: writesReason, idempotency_key: expect.any(String) };
}

it("consolidates navigation and shows catalog prices, defaults, and resolution", async () => {
  const { calls, user, tab } = await app();
  expect(screen.getByRole("button", { name: "Models & Providers" })).toBeVisible();
  expect(
    screen.queryByRole("button", { name: "Free Router models" })
  ).not.toBeInTheDocument();
  expect(
    screen.queryByRole("button", { name: "Hosted models" })
  ).not.toBeInTheDocument();
  await tab("Models & Pricing");
  expect(screen.getByText("2.5 µUSD / token")).toBeVisible();
  await tab("Platform Defaults");
  expect(screen.getByText("Worker adaptive routing")).toBeVisible();
  expect(screen.getByText("voice-test")).toBeVisible();
  await user.click(screen.getByRole("button", { name: "Edit voice" }));
  const voice = within(screen.getByRole("dialog", { name: "Edit platform defaults" }));
  await user.clear(voice.getByLabelText("Voice model ID"));
  await user.type(voice.getByLabelText("Voice model ID"), "voice-next");
  await user.click(voice.getByRole("button", { name: "Review changes" }));
  await review(user, "Update platform defaults", writesReason, "platform");
  expect(calls.filter(({ path }) => path === "/models/platform-defaults")).toEqual([
    { method: "GET", path: "/models/platform-defaults", body: undefined },
    {
      method: "PUT",
      path: "/models/platform-defaults",
      body: {
        ...envelope("update-platform-defaults:platform"),
        media_defaults: { voice: "voice-next" },
      },
    },
    { method: "GET", path: "/models/platform-defaults", body: undefined },
  ]);
  await user.click(screen.getByRole("button", { name: "Resolution Preview" }));
  const drawer = within(screen.getByRole("dialog", { name: "Resolution Preview" }));
  await user.type(drawer.getByLabelText("Logical model"), "example-model");
  await user.click(drawer.getByRole("button", { name: "Run preview" }));
  await settle();
  expect(drawer.getByText("Admitted")).toBeVisible();
  expect(calls.at(-1)).toEqual({
    method: "POST",
    path: "/models/preview",
    body: { plan_code: "free", logical_model_id: "example-model" },
  });
});

it("writes the three distinct override shapes and leaves read-only rows without edit actions", async () => {
  const { calls, user, tab } = await app();
  await tab("Plans");
  expect(screen.getAllByText("Read only")).toHaveLength(2);
  expect(screen.getByRole("button", { name: "CFT" })).toBeVisible();
  for (const mode of ["inherit", "reset", "replace"]) {
    await user.click(
      screen.getByRole("button", { name: "Edit multipliers for comma_personal v2" })
    );
    const drawer = within(
      screen.getByRole("dialog", { name: "Edit credit multipliers" })
    );
    await user.selectOptions(drawer.getByLabelText("Override mode"), mode);
    if (mode === "replace") {
      await user.click(drawer.getByRole("button", { name: "Add multiplier" }));
      await user.type(drawer.getByLabelText("Meter key"), "llm:*");
      await user.selectOptions(drawer.getByLabelText("Multiplier"), "0.5");
    }
    await user.click(drawer.getByRole("button", { name: "Review changes" }));
    await review(user, "Update credit multipliers", writesReason, "comma_personal");
  }
  expect(calls.filter(({ method }) => method === "PUT")).toEqual(
    [null, {}, { "llm:*": "0.5" }].map((credit_multipliers_override) => ({
      method: "PUT",
      path: "/billing/package-multipliers",
      body: {
        ...envelope("update-package-multipliers:comma_personal:v2"),
        package_code: "comma_personal",
        version: "v2",
        expected_revision: 3,
        credit_multipliers_override,
      },
    }))
  );
});

it("creates, reads, guards and deletes a provider with the exact command envelopes", async () => {
  const { calls, user } = await app();
  await user.click(screen.getByRole("button", { name: "Add provider" }));
  const create = within(screen.getByRole("dialog", { name: "Add provider" }));
  await user.type(create.getByLabelText("Source ID"), "custom");
  await user.type(create.getByLabelText("API key"), "test-only");
  await user.click(create.getByRole("button", { name: "Review changes" }));
  await review(user, "Create provider", writesReason, "platform");
  await user.click(screen.getByRole("button", { name: /Example Provider/ }));
  await settle();
  const provider = within(screen.getByRole("dialog", { name: "Provider details" }));
  expect(provider.getByText("…1234")).toBeVisible();
  expect(provider.queryByText("test-only")).not.toBeInTheDocument();
  await user.click(provider.getByRole("button", { name: "Review" }));
  await review(user, "Disable provider", writesReason, profile.id);
  const conflict = within(screen.getByRole("dialog", { name: "Disable provider" }));
  expect(conflict.getByText(/protected reference/)).toBeVisible();
  await user.click(conflict.getByRole("button", { name: "Cancel" }));
  await user.click(provider.getByRole("button", { name: "Delete provider" }));
  await review(user, "Delete provider", writesReason, profile.id);
  expect(calls.filter(({ path }) => path === "/models/providers/provider-1")).toEqual([
    { method: "GET", path: "/models/providers/provider-1", body: undefined },
    {
      method: "PATCH",
      path: "/models/providers/provider-1",
      body: {
        ...envelope("update-provider:provider-1"),
        version: "v1",
        disabled: true,
      },
    },
    {
      method: "DELETE",
      path: "/models/providers/provider-1",
      body: { ...envelope("delete-provider:provider-1"), version: "v1" },
    },
  ]);
  expect(calls).toContainEqual({
    method: "POST",
    path: "/models/providers",
    body: {
      ...envelope("create-provider:platform"),
      source: "custom",
      api_key: "test-only",
    },
  });
  expect(screen.getByText("No matching results")).toBeVisible();
});

it("preserves the server order of provider profiles", async () => {
  await app();
  const table = within(screen.getByRole("table", { name: "Provider profiles" }));
  expect(table.getAllByRole("button").map((button) => button.textContent)).toEqual([
    expect.stringContaining(preferredProfile.name),
    expect.stringContaining(profile.name),
  ]);
});

it("preserves the runtime fields of existing LLM and audio pins", async () => {
  const { calls, user, tab } = await app();
  await tab("Platform Defaults");
  await user.click(screen.getByRole("button", { name: "Edit LLM defaults" }));
  const llm = within(screen.getByRole("dialog", { name: "Edit platform defaults" }));
  const worker = within(llm.getByRole("group", { name: "worker" }));
  await user.clear(worker.getByLabelText("Model ID"));
  await user.type(worker.getByLabelText("Model ID"), "replacement-worker");
  await user.click(llm.getByRole("button", { name: "Review changes" }));
  await review(user, "Update platform defaults", writesReason, "platform");

  await user.click(screen.getByRole("button", { name: "Edit audio" }));
  const audio = within(screen.getByRole("dialog", { name: "Edit platform defaults" }));
  await user.clear(audio.getByLabelText("Model ID"));
  await user.type(audio.getByLabelText("Model ID"), "replacement-audio");
  await user.click(audio.getByRole("button", { name: "Review changes" }));
  await review(user, "Update platform defaults", writesReason, "platform");

  const writes = calls.filter(
    ({ method, path }) => method === "PUT" && path === "/models/platform-defaults"
  );
  expect(writes.map(({ body }) => body)).toEqual([
    {
      ...envelope("update-platform-defaults:platform"),
      tiers: {
        router: null,
        worker: { ...workerPin, model: "replacement-worker" },
        summary: null,
      },
    },
    {
      ...envelope("update-platform-defaults:platform"),
      media_defaults: { audio: { ...audioPin, model: "replacement-audio" } },
    },
  ]);
});

it("restores Escape and backdrop dismissal after cancelling provider confirmation", async () => {
  const { user } = await app();
  for (const dismiss of ["Escape", "backdrop"]) {
    await user.click(screen.getByRole("button", { name: "Add provider" }));
    const drawer = screen.getByRole("dialog", { name: "Add provider" });
    const panel = within(drawer);
    await user.type(panel.getByLabelText("Source ID"), "custom");
    await user.type(panel.getByLabelText("API key"), "test-only");
    await user.click(panel.getByRole("button", { name: "Review changes" }));
    const confirmation = within(
      screen.getByRole("dialog", { name: "Create provider" })
    );
    await user.click(confirmation.getByRole("button", { name: "Cancel" }));
    await settle();
    expect(drawer).toBeInTheDocument();
    if (dismiss === "Escape") await user.keyboard("{Escape}");
    else await user.click(panel.getByRole("button", { name: "Close details" }));
    expect(drawer).not.toBeInTheDocument();
  }
});

it("blocks Free Router drawer dismissal while its confirmation is open", async () => {
  const { user, tab } = await app();
  await tab("Platform Defaults");
  await user.click(screen.getByRole("button", { name: "Edit Free Router models" }));
  await settle();
  const drawer = screen.getByRole("dialog", { name: "Free Router models" });
  const panel = within(drawer);
  const close = panel.getByRole("button", { name: "Close" });
  await user.type(panel.getByRole("textbox", { name: "Provider" }), "openai");
  await user.type(panel.getByRole("textbox", { name: "Model SKU" }), "example-model");
  await user.click(panel.getByRole("button", { name: "Add model" }));
  await user.click(panel.getByRole("button", { name: "Save free Router models…" }));
  expect(
    screen.getByRole("dialog", { name: "Save free Router models?" })
  ).toBeVisible();
  expect(close).not.toBeInTheDocument();
  await user.keyboard("{Escape}");
  expect(drawer).toBeInTheDocument();
  const confirmation = screen.queryByRole("dialog", {
    name: "Save free Router models?",
  });
  if (confirmation)
    await user.click(within(confirmation).getByRole("button", { name: "Cancel" }));
  await settle();
  await user.click(panel.getByRole("button", { name: "Close details" }));
  expect(drawer).not.toBeInTheDocument();
});

function setTestLocale(locale: "en" | "zh-CN") {
  initializeCommaI18n([locale]);
  onTestFinished(() => {
    initializeCommaI18n(["en"]);
  });
  return locale === "zh-CN";
}

it.each(["en", "zh-CN"] as const)(
  "localizes navigation, tabs and provider fields in %s",
  async (locale) => {
    const zh = setTestLocale(locale);
    const { user } = await app();
    const name = zh ? "模型与供应商" : "Models & Providers";
    expect(screen.getByRole("button", { name })).toBeVisible();
    expect(screen.getByRole("heading", { name })).toBeVisible();
    for (const tab of zh
      ? ["供应商", "模型与定价", "套餐", "平台默认设置"]
      : ["Providers", "Models & Pricing", "Plans", "Platform Defaults"]) {
      expect(screen.getByRole("tab", { name: tab })).toBeVisible();
    }
    expect(
      screen.getByPlaceholderText(
        zh ? "搜索供应商或模型" : "Search providers or models"
      )
    ).toBeVisible();
    const panel = screen.getByRole("tabpanel");
    expect(panel).toHaveTextContent(zh ? "2 个配置" : "2 profiles");
    expect(panel).toHaveTextContent(zh ? "2 个已启用" : "2 active");
    expect(
      screen.getByRole("columnheader", { name: zh ? "配置" : "Profile" })
    ).toBeVisible();
    const search = screen.getByRole("searchbox");
    await user.type(search, "Example");
    expect(panel).toHaveTextContent(zh ? "1 个匹配" : "1 matching");
    await user.click(screen.getByRole("button", { name: /Example Provider/ }));
    await settle();
    expect(
      within(screen.getByRole("dialog")).getByText(
        zh ? "供应商配置" : "Provider profile"
      )
    ).toBeVisible();
    await user.keyboard("{Escape}");
    await user.click(
      screen.getByRole("button", { name: zh ? "添加供应商" : "Add provider" })
    );
    expect(screen.getByText(zh ? "新建供应商" : "New provider")).toBeVisible();
    await user.click(
      screen.getByText(zh ? "连接与模型选项" : "Connection and model options")
    );
    expect(
      screen.getByText(zh ? "每行输入一个模型 ID。" : "One model ID per line.")
    ).toBeVisible();
  }
);

it.each(["en", "zh-CN"] as const)(
  "localizes pricing, filters and model drawers in %s",
  async (locale) => {
    const zh = setTestLocale(locale);
    const { user, tab } = await app();
    await tab(zh ? "模型与定价" : "Models & Pricing");
    expect(
      screen.getByRole("columnheader", { name: zh ? "公开价格" : "Public prices" })
    ).toBeVisible();
    expect(
      screen.getByRole("group", { name: zh ? "按模态筛选" : "Filter by modality" })
    ).toHaveTextContent(zh ? "文本" : "text");
    const status = screen.getByRole("group", {
      name: zh ? "按模型状态筛选" : "Filter by model status",
    });
    expect(
      within(status)
        .getAllByRole("button")
        .map((button) => button.textContent)
    ).toEqual(
      zh
        ? ["全部1", "就绪0", "未提供服务1", "未定价0"]
        : ["All1", "Ready0", "Unserved1", "Unpriced0"]
    );
    expect(screen.getByRole("tabpanel")).toHaveTextContent(
      zh
        ? "公开价格只读，同步自 price_catalog.json"
        : "Public prices are read-only, synced from price_catalog.json"
    );
    expect(screen.getByText(zh ? "没有可用路由" : "No active route")).toBeVisible();
    await user.click(
      within(status).getByRole("button", { name: zh ? /就绪/ : /Ready/ })
    );
    await user.click(
      screen.getByRole("button", { name: zh ? "重置筛选条件" : "Reset filters" })
    );
    await user.click(screen.getByRole("button", { name: /Example Model/ }));
    const detail = within(screen.getByRole("dialog"));
    expect(
      detail.getByText(zh ? "逻辑模型 / 文本" : "Logical model / text")
    ).toBeVisible();
    expect(detail.getByText(zh ? "逻辑模型 ID" : "Logical model ID")).toBeVisible();
    const preview = zh ? "路由预览" : "Resolution Preview";
    await user.click(detail.getByRole("button", { name: preview }));
    const drawer = within(screen.getByRole("dialog", { name: preview }));
    expect(drawer.getAllByText(preview)).toHaveLength(2);
    expect(drawer.getByText(zh ? "模拟参数" : "Simulation input")).toBeVisible();
    await user.click(
      drawer.getByRole("button", { name: zh ? "运行预览" : "Run preview" })
    );
    await settle();
    expect(drawer.getByText(zh ? "已准入" : "Admitted")).toBeVisible();
  }
);

it.each(["en", "zh-CN"] as const)(
  "localizes plan and platform default drawers in %s",
  async (locale) => {
    const zh = setTestLocale(locale);
    const { user, tab } = await app();
    const plans = zh ? "套餐" : "Plans";
    await tab(plans);
    await user.click(
      screen.getByRole("button", {
        name: zh
          ? "编辑 comma_personal v2 的倍率"
          : "Edit multipliers for comma_personal v2",
      })
    );
    expect(within(screen.getByRole("dialog")).getByText(plans)).toBeVisible();
    await user.keyboard("{Escape}");
    const platform = zh ? "平台默认设置" : "Platform Defaults";
    await tab(platform);
    expect(
      screen.getByText(zh ? "配置 provider-1" : "Profile provider-1")
    ).toBeVisible();
    expect(
      screen.getByText(
        zh
          ? "通过免费 Router 调用这些模型时，不扣除用户积分。"
          : "Exempt from user credit deductions when routed through Free Router."
      )
    ).toBeVisible();
    for (const name of zh
      ? ["编辑语音", "编辑免费 Router 模型"]
      : ["Edit voice", "Edit Free Router models"]) {
      await user.click(screen.getByRole("button", { name }));
      await settle();
      expect(within(screen.getByRole("dialog")).getByText(platform)).toBeVisible();
      await user.keyboard("{Escape}");
    }
  }
);

it("sorts priced serving models ahead of unpriced models and filters by status", async () => {
  const unpriced = {
    logical_model_id: "aaa-legacy-unpriced",
    name: "AAA Legacy Unpriced",
    output: ["text"],
    prices: [],
    routes: [
      {
        profile_id: "provider-1",
        profile_name: "Example Provider",
        source: "openrouter",
        priority: 40,
        state: "serving",
      },
    ],
  };
  const ready = {
    logical_model_id: "zzz-ready-model",
    name: "ZZZ Ready Model",
    output: ["text"],
    prices: [price],
    routes: [
      {
        profile_id: "provider-1",
        profile_name: "Example Provider",
        source: "anthropic",
        priority: 10,
        state: "serving",
      },
    ],
  };
  await mountAdminApp(async (input, init) => {
    const path = new URL(input).pathname.slice(prefix.length);
    const method = init?.method ?? "GET";
    if (`${method} ${path}` === "GET /models/providers") {
      return jsonResponse({ profiles: [profile], truncated: false });
    }
    if (`${method} ${path}` === "GET /models/catalog") {
      return jsonResponse({ data: [unpriced, ready], truncated: false });
    }
    return jsonResponse({ error: "not_found" }, 404);
  });
  const user = userEvent.setup({ delay: null });
  await user.click(screen.getByRole("tab", { name: "Models & Pricing" }));
  await settle();
  const table = within(screen.getByRole("table", { name: "Models and public prices" }));
  expect(table.getAllByRole("button").map((button) => button.textContent)).toEqual([
    expect.stringContaining("ZZZ Ready Model"),
    expect.stringContaining("AAA Legacy Unpriced"),
  ]);
  await user.click(
    within(screen.getByRole("group", { name: "Filter by model status" })).getByRole(
      "button",
      { name: /Unpriced/ }
    )
  );
  expect(table.getAllByRole("button").map((button) => button.textContent)).toEqual([
    expect.stringContaining("AAA Legacy Unpriced"),
  ]);
});

async function saleApp(
  locale: "en" | "zh-CN",
  options: {
    failure?: { status: number; code: string };
    holdRefresh?: boolean;
    holdResponseBody?: boolean;
    teamOverride?: Record<string, string>;
  } = {}
) {
  const zh = setTestLocale(locale);
  const calls: { method: string; path: string; body: unknown }[] = [];
  const plus = {
    ...row,
    package_code: "comma_plus",
    package_name: "Plus",
    surface: "personal",
    billing_period: "month",
    amount_minor: 5000,
    currency: "USD",
    grant_credits: 50_000_000,
    stripe_synced: true,
    provider_price_id: "price_1PlusTest1234",
    purchasable: false,
    purchasable_editable: true,
  };
  const mounted = await mountAdminApp(async (input, init) => {
    const path = new URL(input).pathname.slice(prefix.length);
    const method = init?.method ?? "GET";
    const body: unknown =
      typeof init?.body === "string" ? JSON.parse(init.body) : undefined;
    calls.push({ path, method, body });
    switch (`${method} ${path}`) {
      case "GET /models/providers":
        return jsonResponse({ profiles: [profile], truncated: false });
      case "GET /billing/hosted-models":
        return jsonResponse({
          policies: [
            {
              key: "package:comma_plus",
              policy: { mode: "unrestricted" },
              revision: 1,
            },
          ],
          preset: { mode: "unrestricted" },
          catalog: [],
        });
      case "GET /billing/package-multipliers":
        if (options.holdRefresh && calls.some((call) => call.method === "PUT")) {
          return new Promise<Response>(() => {});
        }
        return jsonResponse({
          data: [
            { ...plus, credit_multipliers_override: { "llm:*": "0.75" } },
            {
              ...row,
              package_code: "credits_25",
              package_name: "Credit Pack 25",
              kind: "one_time",
              surface: "personal",
              billing_period: "one_time",
              amount_minor: 2500,
              currency: "USD",
              grant_credits: 25_000_000,
              editable: false,
              stripe_synced: false,
              provider_price_id: null,
              purchasable: false,
              purchasable_editable: true,
            },
            {
              ...row,
              package_code: "team_seat",
              package_name: "Team Seat",
              credit_multipliers_override: options.teamOverride ?? null,
              surface: "bridge",
              billing_period: "month",
              amount_minor: 8000,
              currency: "USD",
              grant_credits: 0,
              stripe_synced: true,
              provider_price_id: "price_1TeamBridge1234",
              purchasable: true,
              purchasable_editable: true,
            },
          ],
        });
      case "PUT /billing/package-multipliers/purchasable":
        if (options.failure) {
          return jsonResponse({ error: options.failure.code }, options.failure.status);
        }
        if (options.holdResponseBody) {
          return new Response(new ReadableStream({ start() {} }), {
            headers: { "content-type": "application/json" },
          });
        }
        return jsonResponse({
          ...plus,
          purchasable: (body as { purchasable: boolean }).purchasable,
        });
      default:
        return jsonResponse({ error: "not_found" }, 404);
    }
  });
  const user = userEvent.setup({ delay: null });
  await user.click(screen.getByRole("tab", { name: zh ? "套餐" : "Plans" }));
  await settle();
  return { user, calls, zh, advance: mounted.advance };
}

it("updates the sale row and closes the review even when a follow-up GET would hang", async () => {
  const { user, calls } = await saleApp("en", { holdRefresh: true });
  expect(
    screen.getByRole("button", { name: "Put credits_25 v2 on sale" })
  ).toBeDisabled();
  await user.click(screen.getByRole("button", { name: "Put comma_plus v2 on sale" }));
  await review(user, "Put package on sale", writesReason, "comma_plus");
  expect(
    calls.filter(({ path }) => path === "/billing/package-multipliers/purchasable")
  ).toEqual([
    {
      method: "PUT",
      path: "/billing/package-multipliers/purchasable",
      body: {
        ...envelope("update-package-purchasable:comma_plus:v2"),
        package_code: "comma_plus",
        version: "v2",
        purchasable: true,
      },
    },
  ]);
  expect(screen.queryByRole("dialog", { name: "Put package on sale" })).toBeNull();
  const plus = within(screen.getByRole("row", { name: /Plus/ }));
  expect(plus.getByText("On sale")).toBeVisible();
  expect(plus.getByText("Admin override")).toBeVisible();
  expect(screen.getAllByText("On sale")).toHaveLength(2);
  expect(
    calls.filter(
      ({ method, path }) => method === "GET" && path === "/billing/package-multipliers"
    )
  ).toHaveLength(1);
});

it.each(["en", "zh-CN"] as const)(
  "localizes sale controls and Stripe errors in %s",
  async (locale) => {
    const { zh, user } = await saleApp(locale, {
      failure: { status: 422, code: "provider_price_not_synced" },
    });
    const team = within(screen.getByRole("row", { name: /Team Seat/ }));
    expect(team.getByText(zh ? "团队版" : "Teams")).toBeVisible();
    expect(team.getByText(zh ? "代码默认值" : "Code default")).toBeVisible();
    for (const name of zh
      ? ["价格与积分", "Stripe 与上下架状态"]
      : ["Price & Credits", "Stripe & Sale"]) {
      expect(screen.getByRole("columnheader", { name })).toBeVisible();
    }
    for (const text of zh
      ? [
          "50,000 积分",
          "25,000 积分",
          "按席位发放积分",
          "未同步",
          "此开关暂不影响团队版注册",
          "充值",
        ]
      : [
          "50,000 credits",
          "25,000 credits",
          "Per-seat credits",
          "Not Synced",
          "Teams signup flow is not gated by this toggle yet",
          "Top-up",
        ]) {
      expect(screen.getByText(text)).toBeVisible();
    }
    expect(screen.queryByText(zh ? "0 积分" : "0 credits")).not.toBeInTheDocument();
    const filters = screen.getByRole("group", {
      name: zh ? "按套餐类型筛选" : "Filter packages by type",
    });
    expect(
      within(filters)
        .getAllByRole("button")
        .map((button) => button.textContent)
    ).toEqual(
      zh
        ? ["全部3", "订阅1", "充值包1", "团队版1"]
        : ["All3", "Subscriptions1", "Top-up packs1", "Teams1"]
    );
    await user.click(
      screen.getByRole("button", {
        name: zh ? "上架 comma_plus v2" : "Put comma_plus v2 on sale",
      })
    );
    const dialog = screen.getByRole("dialog", {
      name: zh ? "上架套餐" : "Put package on sale",
    });
    expect(dialog).toHaveTextContent(zh ? "已下架→已上架" : "Off sale→On sale");
    await submitSale(user, dialog, zh, "comma_plus");
    expect(
      within(dialog).getByText(zh ? /尚未同步至 Stripe/ : /not synced to Stripe/i)
    ).toBeVisible();
  }
);

it.each(["en", "zh-CN"] as const)(
  "explains the Teams sale change and Stripe outage in %s",
  async (locale) => {
    const { zh, user } = await saleApp(locale, {
      failure: { status: 503, code: "stripe_price_update_failed" },
      teamOverride: { "llm:*": "0.5" },
    });
    const team = within(screen.getByRole("row", { name: /Team Seat/ }));
    expect(team.getByText(zh ? "管理员自定义" : "Admin override")).toBeVisible();
    await user.click(
      screen.getByRole("button", {
        name: zh ? "下架 team_seat v2" : "Take team_seat v2 off sale",
      })
    );
    const dialog = screen.getByRole("dialog", {
      name: zh ? "下架套餐" : "Take package off sale",
    });
    expect(dialog).toHaveTextContent(zh ? "已上架→已下架" : "On sale→Off sale");
    expect(dialog).toHaveTextContent(
      zh
        ? "此开关暂不影响团队版注册，只会更新 Stripe 元数据。"
        : "Teams signup flow is not gated by this toggle yet. Changing it only updates Stripe metadata."
    );
    await submitSale(user, dialog, zh, "team_seat");
    expect(
      within(dialog).getByText(
        zh
          ? /Stripe 尚未配置或暂时不可用/
          : /Stripe is not configured or temporarily unavailable/
      )
    ).toBeVisible();
  }
);

it("shows the billing policy error for a non-Stripe 503", async () => {
  const { user } = await saleApp("en", {
    failure: { status: 503, code: "billing_policy_unavailable" },
  });
  await user.click(screen.getByRole("button", { name: "Put comma_plus v2 on sale" }));
  const dialog = screen.getByRole("dialog", { name: "Put package on sale" });
  await submitSale(user, dialog, false, "comma_plus");
  expect(within(dialog).getByText("billing_policy_unavailable")).toBeVisible();
  expect(within(dialog).getByRole("button", { name: "Confirm" })).toBeEnabled();
});

it.each([
  { status: 504, code: "stripe_price_update_timed_out" },
  { status: 503, code: "stripe_price_update_uncertain" },
])("keeps the same idempotency key when retrying $code", async (failure) => {
  const { user, calls } = await saleApp("en", { failure });
  await user.click(screen.getByRole("button", { name: "Put comma_plus v2 on sale" }));
  const dialog = screen.getByRole("dialog", { name: "Put package on sale" });
  await submitSale(user, dialog, false, "comma_plus");
  const form = within(dialog);
  expect(
    form.getByText(/The result is unknown.*same request key.*refresh/)
  ).toBeVisible();

  const saleWrites = () => calls.filter(({ method }) => method === "PUT");
  expect(saleWrites()).toHaveLength(1);
  const [first] = saleWrites();
  expect(first?.body).toEqual(
    expect.objectContaining(envelope("update-package-purchasable:comma_plus:v2"))
  );
  await user.click(form.getByRole("button", { name: "Confirm" }));
  await settle();
  expect(saleWrites()).toEqual([first, first]);
});

it("uses a new idempotency key after a sale command conflict", async () => {
  const { user, calls } = await saleApp("en", {
    failure: { status: 409, code: "admin_command_in_progress" },
  });
  await user.click(screen.getByRole("button", { name: "Put comma_plus v2 on sale" }));
  const dialog = screen.getByRole("dialog", { name: "Put package on sale" });
  await submitSale(user, dialog, false, "comma_plus");
  const form = within(dialog);
  expect(
    form.getByText(
      "A sale change for this price is still in progress. Refresh later to check the sale status."
    )
  ).toBeVisible();

  await user.click(form.getByRole("button", { name: "Confirm" }));
  await settle();
  const writes = calls.filter(({ method }) => method === "PUT");
  expect(writes).toHaveLength(2);
  const [first, second] = writes.map(({ body }) => body as { idempotency_key: string });
  expect(first?.idempotency_key).toEqual(expect.any(String));
  expect(second?.idempotency_key).toEqual(expect.any(String));
  expect(second).toEqual({ ...first, idempotency_key: second?.idempotency_key });
  expect(second?.idempotency_key).not.toBe(first?.idempotency_key);
});

it.each(["en", "zh-CN"] as const)(
  "releases the sale review after the response body times out in %s",
  async (locale) => {
    const { user, calls, zh, advance } = await saleApp(locale, {
      holdResponseBody: true,
    });
    await user.click(
      screen.getByRole("button", {
        name: zh ? "上架 comma_plus v2" : "Put comma_plus v2 on sale",
      })
    );
    const dialog = screen.getByRole("dialog", {
      name: zh ? "上架套餐" : "Put package on sale",
    });
    const cancel = () =>
      within(dialog).queryByRole("button", { name: zh ? "取消" : "Cancel" });
    await submitSale(user, dialog, zh, "comma_plus");
    await act(() => advance(19_999));
    expect(cancel()).toBeNull();
    await act(() => advance(1));
    expect(
      within(dialog).getByText(
        zh
          ? "结果待核实，请刷新确认状态。"
          : "The result is unknown. Refresh to check the sale status."
      )
    ).toBeVisible();
    expect(cancel()).toBeEnabled();
    expect(calls.filter(({ method }) => method === "PUT")).toHaveLength(1);
  }
);

async function submitSale(
  user: ReturnType<typeof userEvent.setup>,
  dialog: HTMLElement,
  zh: boolean,
  code: string
) {
  const form = within(dialog);
  await user.type(
    form.getByRole("textbox", { name: zh ? "原因" : "Reason" }),
    writesReason
  );
  await user.type(
    form.getByRole("textbox", {
      name: zh ? `输入“${code}”以确认` : `Type “${code}” to confirm`,
    }),
    code
  );
  await user.click(form.getByRole("button", { name: zh ? "确认" : "Confirm" }));
  await settle();
}

it("prefers input/output price summary even when cache_read is first in prices", async () => {
  await mountAdminApp(async (input, init) => {
    const path = new URL(input).pathname.slice(prefix.length);
    const method = init?.method ?? "GET";
    if (`${method} ${path}` === "GET /models/providers") {
      return jsonResponse({ profiles: [profile], truncated: false });
    }
    if (`${method} ${path}` === "GET /models/catalog") {
      return jsonResponse({
        data: [
          {
            logical_model_id: "claude-opus-4-6",
            name: "Claude Opus 4.6",
            prices: [
              {
                provider: "anthropic",
                component: "cache_read",
                meter_unit: "token",
                usd_micros_per_unit: "0.5",
              },
              {
                provider: "anthropic",
                component: "input",
                meter_unit: "token",
                usd_micros_per_unit: "5.0",
              },
              {
                provider: "anthropic",
                component: "output",
                meter_unit: "token",
                usd_micros_per_unit: "25.0",
              },
            ],
            routes: [],
          },
        ],
        truncated: false,
      });
    }
    return jsonResponse({ error: "not_found" }, 404);
  });
  const user = userEvent.setup({ delay: null });
  await user.click(screen.getByRole("tab", { name: "Models & Pricing" }));
  await settle();
  expect(screen.getByText("$5.00 / $25.00")).toBeVisible();
  expect(screen.getByText("per 1M tokens (3 price components)")).toBeVisible();
  expect(screen.queryByText("0.5 µUSD / token")).not.toBeInTheDocument();
  expect(
    screen.queryByRole("group", { name: "Filter by modality" })
  ).not.toBeInTheDocument();
});
