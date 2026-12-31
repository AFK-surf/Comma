import { renderWithLocale } from "../../../test/renderWithLocale";
import { messages } from "@comma/i18n";
import type { ModelsValue, ShownProfile } from "@comma/core-client";
import { createScriptedCore, resolvedWorkspace } from "@comma/test-utils/scripted-core";
import { act, fireEvent, render, screen } from "@comma/test-utils/render";
import { SettingsDetailView } from "@comma/ui/components/settings";
import { SettingsPanel } from "@comma/ui/components/settings-panel";
import { expect, it } from "vitest";
import { useModelsCategory } from "../useModelsCategory";

async function press(element: HTMLElement) {
  await act(async () => {
    fireEvent.click(element);
  });
}

function ModelsHarness() {
  const { category } = useModelsCategory(true);
  const detail = category.detail;
  return (
    <>
      {category.overlay}
      {detail ? (
        <SettingsDetailView {...detail}>{detail.content}</SettingsDetailView>
      ) : (
        <SettingsPanel sections={[...category.sections]} title={category.label} />
      )}
    </>
  );
}

function openAiFixture() {
  const profile: ShownProfile = {
    id: "profile-openai",
    credential_kind: "provider_api_key",
    source: "openai",
    name: "OpenAI",
    disabled: false,
    status: "active",
    version: "1",
    subscription: false,
    usable: true,
    preset: "openai",
    tokenDance: false,
    meters: [],
    servable: [],
  };
  const page: ModelsValue = {
    workspace: "ws-1",
    agents: null,
    catalog: {
      models: [],
      sources: { codex: { name: "Codex", kind: "subscription" } },
    },
    models: [],
    profiles: [],
    presets: [
      {
        id: "openai",
        brand: "openai",
        group: "labs",
        keySource: "openai",
        subscriptionSource: "codex",
        name: "OpenAI",
      },
    ],
    moreProfiles: false,
    cloudTaskModels: [],
    sandboxTaskRuns: [],
    error: false,
  };
  return { profile, page };
}

it("translates the custom family in the open model list", async () => {
  const { profile, page } = openAiFixture();
  page.models = ["catalog", "custom"].map((id) => ({
    id,
    name: id + " model",
    vendor: id,
    efforts: [],
    routes: {},
    serving: [profile.id],
    ...(id === "custom" ? { custom: true as const } : {}),
  }));
  page.profiles = [
    { ...profile, servable: page.models.map(({ id }) => ({ model: id, request: id })) },
  ];
  const core = createScriptedCore({
    values: ({ topic }) =>
      topic === "workspace"
        ? resolvedWorkspace("ws-1")
        : topic === "models"
          ? page
          : undefined,
    calls: () => null,
  });
  const { switchLocale } = renderWithLocale(core.wrap(<ModelsHarness />));
  await press(
    await screen.findByRole("button", {
      name: messages.settings_providers_open_named({ name: "OpenAI" }),
    })
  );
  await press(
    screen.getByRole("button", { name: messages.settings_providers_models_choose() })
  );
  expect(screen.getByText("Custom")).toBeVisible();
  switchLocale("zh-CN");
  expect(screen.getByText("自定义")).toBeVisible();
  expect(screen.getByText("custom model")).toBeVisible();
});

it("explains profile use before connecting and saves on/off changes directly", async () => {
  const { profile, page } = openAiFixture();
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspace"
        ? resolvedWorkspace("ws-1")
        : topic.topic === "models"
          ? page
          : undefined,
    calls: (name, params) => {
      if (name === "models.createProfile") {
        core.emit("models", { ...page, profiles: [profile] });
        return profile;
      }
      if (name === "models.updateProfile") {
        const { disabled } = params as { disabled: boolean };
        core.emit("models", {
          ...page,
          profiles: [{ ...profile, disabled, usable: !disabled }],
        });
      }
      return null;
    },
  });
  await act(async () => {
    render(core.wrap(<ModelsHarness />));
  });

  await press(
    screen.getByRole("button", { name: messages.settings_providers_add_profile() })
  );
  expect(
    screen.getByText(
      [
        messages.settings_providers_pick_hint(),
        messages.settings_providers_enable_hint(),
      ].join(" ")
    )
  ).toBeVisible();
  await press(screen.getByRole("button", { name: /OpenAI/u }));
  expect(screen.getByText(messages.settings_providers_enable_hint())).toBeVisible();
  await press(
    screen.getByRole("button", { name: messages.settings_providers_method_api() })
  );
  expect(
    screen.getByText(
      [
        messages.settings_providers_connect_hint(),
        messages.settings_providers_enable_hint(),
      ].join(" ")
    )
  ).toBeVisible();
  expect(core.sentTo("models.createProfile")).toEqual([]);

  fireEvent.change(
    screen.getByLabelText(messages.settings_providers_key(), { selector: "input" }),
    {
      target: { value: "example-api-key" },
    }
  );
  await press(
    screen.getByRole("button", { name: messages.settings_providers_connect() })
  );
  const account = await screen.findByRole("button", {
    name: messages.settings_providers_open_named({ name: "OpenAI" }),
  });
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  expect(core.sentTo("models.updateProfile")).toEqual([]);

  await press(account);
  const enabled = screen.getByLabelText(messages.settings_providers_enabled());
  expect(enabled).toBeChecked();
  await press(enabled);
  expect(enabled).not.toBeChecked();
  await press(enabled);
  expect(enabled).toBeChecked();
  expect(core.sentTo("models.updateProfile")).toEqual([
    { workspace: "ws-1", profile: profile.id, disabled: true },
    { workspace: "ws-1", profile: profile.id, disabled: false },
  ]);
});
