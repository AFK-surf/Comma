import { screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { beforeEach, expect, it } from "vitest";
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
