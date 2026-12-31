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
  hostedModelPlanKeys,
  hostedPolicyChanged,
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

const planNames = [
  "Personal ($9.90)",
  "Team Workspace ($80)",
  "Free Personal",
  "Plus",
  "Pro",
  "Ultra",
  "CFT",
];

it("opens each plan with no changes and saves commercial plans at a null revision", async () => {
  const unrestricted: HostedModelPolicy = { mode: "unrestricted" };
  const updateHostedModels = vi.fn((key: string, input: HostedModelWrite) =>
    ok({ key, policy: input.policy, revision: 11 })
  );
  const view = mountModel(makeHostedModelsModel, {
    api: {
      getHostedModels: Effect.succeed({
        ...overview,
        policies: [
          ...overview.policies,
          { key: "package:comma_plus", policy: null, revision: null },
          { key: "package:comma_ultra", policy: null, revision: null },
        ],
      }),
      previewHostedModels: (policy) => ok(preview(policy)),
      updateHostedModels,
    },
  });
  const user = userEvent.setup({ delay: null });
  view.render(<HostedModelsView model={view.model} />);
  await settle();

  for (const [index, name] of planNames.entries()) {
    const key = hostedModelPlanKeys[index]!;
    await user.click(screen.getByRole("button", { name }));
    await settle();
    expect(screen.getByText("All models")).toBeVisible();
    expect(screen.queryByRole("region", { name: "Unsaved changes" })).toBeNull();
    if (name !== "Plus" && name !== "Pro" && name !== "Ultra") continue;

    const editor = view.runtime.runSync(SubscriptionRef.get(view.model.editors))[key]!;
    const readEditor = () => view.runtime.runSync(SubscriptionRef.get(editor.state));
    expect(readEditor()).toMatchObject({
      saved: null,
      revision: null,
      draft: unrestricted,
    });

    const apply = screen.getByRole("button", {
      name: "Apply DeepSeek V4.1 Flash preset",
    });
    await user.click(apply);
    await settle();
    const saveBar = screen.getByRole("region", { name: "Unsaved changes" });
    await user.click(within(saveBar).getByRole("button", { name: "Discard" }));
    await settle();
    expect(readEditor().draft).toEqual(unrestricted);
    expect(screen.queryByRole("region", { name: "Unsaved changes" })).toBeNull();

    await user.click(apply);
    await settle();
    await user.click(screen.getByRole("button", { name: "Save hosted models" }));
    await review(user, `Save hosted models for ${name}?`, "Set hosted models", key);
    expect(updateHostedModels).toHaveBeenLastCalledWith(
      key,
      expect.objectContaining({ expectedRevision: null, policy: preset })
    );
    expect(readEditor()).toMatchObject({ saved: preset, revision: 11 });
    expect(screen.queryByRole("region", { name: "Unsaved changes" })).toBeNull();
  }
});

it("offers to initialize each required policy when its row is missing", async () => {
  const view = mountModel(makeHostedModelsModel, {
    api: { getHostedModels: Effect.succeed({ ...overview, policies: [] }) },
  });
  const user = userEvent.setup({ delay: null });
  view.render(<HostedModelsView model={view.model} />);
  await settle();

  for (const name of [planNames[0]!, planNames[1]!, planNames[2]!, planNames[6]!]) {
    await user.click(screen.getByRole("button", { name }));
    await settle();
    await user.click(
      within(screen.getByRole("region", { name: "Unsaved changes" })).getByRole(
        "button",
        { name: "Save hosted models" }
      )
    );
    await settle();
    const dialog = within(
      screen.getByRole("dialog", { name: `Save hosted models for ${name}?` })
    );
    expect(dialog.getByText("None")).toBeVisible();
    expect(dialog.getByText("All models")).toBeVisible();
    await user.click(dialog.getByRole("button", { name: "Cancel" }));
    await settle();
  }
});

it("previews each allowlist when its plan is first selected", async () => {
  const policies = hostedModelPlanKeys.map((key, index) => ({
    key,
    policy: { ...preset, models: [`model-${index}`], default_model: `model-${index}` },
    revision: 1,
  }));
  const previewHostedModels = vi.fn((policy: HostedModelPolicy) => ok(preview(policy)));
  const view = mountModel(makeHostedModelsModel, {
    api: {
      getHostedModels: Effect.succeed({ ...overview, policies }),
      previewHostedModels,
    },
  });
  const user = userEvent.setup({ delay: null });
  view.render(<HostedModelsView model={view.model} embedded />);
  await settle();

  expect(previewHostedModels.mock.calls).toEqual([[policies[0]!.policy]]);
  for (const [index, name] of planNames.entries()) {
    if (index === 0) continue;
    await user.click(screen.getByRole("button", { name }));
    await settle();
    expect(previewHostedModels).toHaveBeenCalledTimes(index + 1);
    expect(previewHostedModels).toHaveBeenLastCalledWith(policies[index]!.policy);
  }
  await user.click(screen.getByRole("button", { name: planNames[0]! }));
  await settle();
  expect(previewHostedModels).toHaveBeenCalledTimes(7);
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
  const initial = view.runtime.runSync(SubscriptionRef.get(editor.state));
  expect(initial).toMatchObject({ draft: effective, saved: null, revision: null });
  expect(hostedPolicyChanged(initial)).toBe(true);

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
