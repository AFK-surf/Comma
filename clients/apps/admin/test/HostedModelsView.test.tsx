import { Effect, SubscriptionRef } from "effect";
import { screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { expect, it, vi } from "vitest";
import type {
  HostedModelPolicy,
  HostedModelPreview,
  HostedModelWrite,
  HostedModelsOverview,
} from "../src/adminApi";
import {
  makeHostedModelsModel,
  makeOrganizationHostedModelsModel,
} from "../src/HostedModelsModel";
import { HostedModelsView } from "../src/HostedModelsView";
import { mountModel, ok, review, settle } from "./support";

const preset: HostedModelPolicy = {
  mode: "allowlist",
  models: ["deepseek-flash", "deepseek-v4.1-flash-1214"],
  families: [],
  default_model: "deepseek-flash",
};

const overview: HostedModelsOverview = {
  policies: [
    { key: "package:comma_personal", policy: { mode: "unrestricted" }, revision: 7 },
    { key: "class:team_workspace", policy: { mode: "unrestricted" }, revision: 8 },
    { key: "class:personal_free", policy: { mode: "unrestricted" }, revision: 9 },
    { key: "class:cft", policy: { mode: "unrestricted" }, revision: 10 },
  ],
  preset,
  catalog: [
    {
      id: "deepseek-flash",
      name: "DeepSeek V4.1 Flash 1214",
      vendor: "deepseek",
      family: "DeepSeek Flash",
      platform_served: true,
    },
    {
      id: "deepseek-v4-flash",
      name: "DeepSeek V4 Flash",
      vendor: "deepseek",
      family: "DeepSeek Flash",
      platform_served: true,
    },
  ],
};

const preview = (policy: HostedModelPolicy): HostedModelPreview => ({
  policy,
  models: [
    {
      id: "deepseek-flash",
      name: "DeepSeek V4.1 Flash 1214",
      vendor: "deepseek",
      family: "DeepSeek Flash",
      listed: true,
      served: true,
      routes: [
        {
          provider: "deepseek",
          sku: "deepseek-flash",
          source: "deepseek",
          priced_components: ["input", "output"],
          missing_components: [],
        },
      ],
    },
    {
      id: "deepseek-v4.1-flash-1214",
      name: "DeepSeek V4.1 Flash 1214",
      vendor: "deepseek",
      family: "DeepSeek Flash",
      listed: true,
      served: false,
      routes: [],
    },
  ],
  served: ["deepseek-flash"],
  errors: [],
});

it("applies the DeepSeek preset to the Personal plan, previews it, and saves at the read revision", async () => {
  const previewHostedModels = vi.fn((policy: HostedModelPolicy) => ok(preview(policy)));
  const updateHostedModels = vi.fn((key: string, input: HostedModelWrite) =>
    ok({ key, policy: input.policy, revision: 11 })
  );
  const view = mountModel(makeHostedModelsModel, {
    api: {
      getHostedModels: Effect.suspend(() => ok(overview)),
      previewHostedModels,
      updateHostedModels,
    },
  });
  const user = userEvent.setup({ delay: null });
  view.render(<HostedModelsView model={view.model} />);
  await settle();

  expect(screen.getByRole("button", { name: "Personal ($9.90)" })).toBeInTheDocument();
  await user.click(
    screen.getByRole("button", { name: "Apply DeepSeek V4.1 Flash preset" })
  );
  await settle();
  expect(previewHostedModels).toHaveBeenLastCalledWith(preset);
  expect(screen.getByText("Ready")).toBeInTheDocument();
  expect(screen.getByText("No platform key")).toBeInTheDocument();

  // A family shows every model it adds, V4 included, before it is chosen.
  await user.type(screen.getByRole("textbox", { name: "Search the catalog" }), "flash");
  await settle();
  expect(
    screen.getByText("Includes deepseek-flash, deepseek-v4-flash")
  ).toBeInTheDocument();

  const saveBar = screen.getByRole("region", { name: "Unsaved changes" });
  await user.click(within(saveBar).getByRole("button", { name: /Save hosted models/ }));
  await settle();
  await review(
    user,
    "Save hosted models for Personal ($9.90)?",
    "Launch Personal",
    "package:comma_personal"
  );

  expect(updateHostedModels).toHaveBeenCalledWith(
    "package:comma_personal",
    expect.objectContaining({
      confirmation: "update-hosted-models:package:comma_personal",
      expectedRevision: 7,
      policy: preset,
      reason: "Launch Personal",
    })
  );
  expect(screen.getByText("Hosted models saved.")).toBeInTheDocument();
});

it("keeps the save off while the preview names a save error", async () => {
  const view = mountModel(makeHostedModelsModel, {
    api: {
      getHostedModels: Effect.suspend(() => ok(overview)),
      previewHostedModels: (policy) =>
        ok({
          ...preview(policy),
          errors: [
            {
              code: "hosted_model_pricing_missing",
              routes: [{ model: "deepseek-flash", provider: "openrouter" }],
            },
          ],
        }),
    },
  });
  const user = userEvent.setup({ delay: null });
  view.render(<HostedModelsView model={view.model} />);
  await settle();
  await user.click(
    screen.getByRole("button", { name: "Apply DeepSeek V4.1 Flash preset" })
  );
  await settle();
  expect(screen.getByText("hosted_model_pricing_missing")).toBeInTheDocument();
  const saveBar = screen.getByRole("region", { name: "Unsaved changes" });
  expect(
    within(saveBar).getByRole("button", { name: /Save hosted models/ })
  ).toBeDisabled();
});

it("a new Organization override starts from the policy in effect with one preview, and discard previews the saved one", async () => {
  const effective: HostedModelPolicy = {
    mode: "allowlist",
    models: ["deepseek-flash"],
    families: [],
    default_model: "deepseek-flash",
  };
  const previewHostedModels = vi.fn((policy: HostedModelPolicy) => ok(preview(policy)));
  const view = mountModel(makeOrganizationHostedModelsModel("org-1"), {
    api: {
      getHostedModels: Effect.suspend(() => ok(overview)),
      getOrganizationHostedModels: () =>
        ok({
          org_id: "org-1",
          key: "account:ba_teams_org-1",
          override: null,
          default: { key: "class:cft", policy: { mode: "unrestricted" }, revision: 1 },
          effective: { key: "class:team_workspace", policy: effective, revision: 2 },
        }),
      previewHostedModels,
    },
  });
  await settle();
  view.runtime.runFork(view.model.edit);
  await settle();

  expect(previewHostedModels).toHaveBeenCalledTimes(1);
  expect(previewHostedModels).toHaveBeenLastCalledWith(effective);
  const editor = view.runtime.runSync(SubscriptionRef.get(view.model.state)).editor;
  expect(editor).toBeDefined();
  if (!editor) return;
  expect(view.runtime.runSync(SubscriptionRef.get(editor.state)).draft).toEqual(
    effective
  );

  // A row that does not exist yet discards back to all models: no allowlist preview.
  view.runtime.runFork(editor.applyPreset);
  await settle();
  view.runtime.runFork(editor.discard);
  await settle();
  expect(view.runtime.runSync(SubscriptionRef.get(editor.state)).draft).toEqual({
    mode: "unrestricted",
  });
  expect(previewHostedModels).toHaveBeenCalledTimes(2);
});
