import { messages } from "@comma/i18n";
import { Button } from "@comma/ui/components/Button";
import { useState, type FormEvent, type ReactNode } from "react";
import { AdminRow, AdminSection, NativeField, StatusBadge } from "./adminUi";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import type { ModelControlCommand } from "./adminApi";
import { modelFieldLabel, type ModelsProvidersModel } from "./ModelsProvidersModel";
import type {
  CatalogModel,
  PackageMultiplier,
  PlatformDefaults,
  Provider,
} from "./modelControlSchemas";

type SaveProps = { model: ModelsProvidersModel; onSaved: () => void };
const value = (data: FormData, key: string) => String(data.get(key) ?? "").trim();
const list = (text: string) => [
  ...new Set(
    text
      .split(/\r?\n/)
      .map((entry) => entry.trim())
      .filter(Boolean)
  ),
];

function Field({
  name,
  label,
  initial,
  type = "text",
  required = false,
}: {
  name: string;
  label: string;
  initial?: string | number | null | undefined;
  type?: string;
  required?: boolean;
}) {
  return (
    <NativeField label={label}>
      <input
        name={name}
        defaultValue={initial ?? ""}
        type={type}
        required={required}
        {...(type === "password" ? { autoComplete: "new-password" } : {})}
      />
    </NativeField>
  );
}

function ActionForm({
  children,
  onSubmit,
  action = messages.admin_models_review_changes(),
}: {
  children: ReactNode;
  onSubmit: (data: FormData) => void;
  action?: string;
}) {
  const [error, setError] = useState("");
  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    try {
      onSubmit(new FormData(event.currentTarget));
      setError("");
    } catch (failure) {
      setError(
        failure instanceof Error
          ? failure.message
          : messages.admin_models_check_values()
      );
    }
  }
  return (
    <form className="admin-model-form" onSubmit={submit}>
      {children}
      {error && <p role="alert">{error}</p>}
      <Button type="submit">{action}</Button>
    </form>
  );
}

function jsonObject(text: string, label: string): Record<string, unknown> {
  if (!text) return {};
  const invalid = messages.admin_models_invalid_json({ label });
  let data: unknown;
  try {
    data = JSON.parse(text);
  } catch (cause) {
    throw new Error(invalid, { cause });
  }
  if (!data || typeof data !== "object" || Array.isArray(data))
    throw new Error(invalid);
  return data as Record<string, unknown>;
}

function ProtocolField() {
  return (
    <NativeField label={messages.admin_models_protocol()}>
      <select name="protocol" defaultValue="">
        <option value="">{messages.admin_models_source_default()}</option>
        <option>anthropic</option>
        <option>chat_completions</option>
        <option>responses</option>
      </select>
    </NativeField>
  );
}

export function ProviderEditor({
  model,
  provider,
  offered,
  onSaved,
}: SaveProps & {
  provider: Provider | undefined;
  offered: ReadonlyArray<{ id: string; name?: string | null | undefined }>;
}) {
  const run = useAdminCommand();
  const [group, setGroup] = useState("identity");
  const target = provider?.id ?? "platform";
  function review(
    command: ModelControlCommand,
    title: string,
    before: string,
    after: string
  ) {
    run(
      model.review(
        command,
        title,
        target,
        [{ label: provider?.name ?? target, before, after }],
        onSaved
      )
    );
  }
  if (!provider)
    return (
      <ActionForm
        onSubmit={(data) => {
          const source = value(data, "source");
          const api_key = String(data.get("api_key") ?? "");
          const payload: Record<string, unknown> = { source, api_key };
          for (const key of ["name", "base_url", "protocol"]) {
            const field = value(data, key);
            if (field) payload[key] = field;
          }
          const priority = value(data, "priority");
          if (priority) payload.priority = Number(priority);
          const models = list(value(data, "models"));
          if (models.length) payload.models = models;
          for (const key of ["model_info", "route_overrides"]) {
            const field = value(data, key);
            if (field)
              payload[key] = jsonObject(
                field,
                key === "model_info"
                  ? messages.admin_models_metadata()
                  : messages.admin_models_route_overrides()
              );
          }
          review(
            { kind: "provider-create", payload },
            messages.admin_models_create(),
            messages.admin_models_no_profile(),
            [
              payload.name ?? source,
              messages.admin_models_key_supplied(),
              payload.base_url,
              payload.protocol,
            ]
              .filter(Boolean)
              .join(" · ")
          );
        }}
      >
        <Field name="source" label={messages.admin_models_source_id()} required />
        <Field
          name="api_key"
          label={messages.admin_models_key()}
          type="password"
          required
        />
        <Field name="name" label={messages.admin_models_name()} />
        <Field name="priority" label={messages.admin_models_priority()} type="number" />
        <details>
          <summary>{messages.admin_models_options()}</summary>
          <Field name="base_url" label={messages.admin_models_base_url()} type="url" />
          <ProtocolField />
          <NativeField
            label={messages.admin_models_custom_ids()}
            hint={messages.admin_models_one_per_line()}
          >
            <textarea name="models" />
          </NativeField>
          <NativeField
            label={messages.admin_models_metadata()}
            hint={messages.admin_models_metadata_hint()}
          >
            <textarea name="model_info" />
          </NativeField>
          <NativeField
            label={messages.admin_models_route_overrides()}
            hint={messages.admin_models_route_hint()}
          >
            <textarea name="route_overrides" />
          </NativeField>
        </details>
      </ActionForm>
    );

  const update = (
    payload: Record<string, unknown>,
    title: string,
    before: string,
    after: string
  ) =>
    review(
      {
        kind: "provider-update",
        id: provider.id,
        payload: { version: provider.version, ...payload },
      },
      title,
      before,
      after
    );
  const known = new Set(offered.map((entry) => entry.id));
  const models = [
    ...offered,
    ...[...new Set([...(provider.models ?? []), ...provider.disabled_models])]
      .filter((id) => !known.has(id))
      .map((id) => ({ id, name: id })),
  ];
  return (
    <>
      <AdminSection title={provider.name ?? provider.id}>
        <AdminRow
          title={provider.id}
          description={`${provider.source} · ${messages.admin_models_priority_value({ priority: provider.priority })}`}
        >
          <StatusBadge status={provider.disabled ? "disabled" : "active"} />
        </AdminRow>
        <AdminRow
          title={messages.admin_models_key_hint()}
          description={provider.key_hint ?? messages.admin_models_unavailable()}
        />
        <AdminRow
          title={messages.admin_models_connection()}
          description={[provider.connection.endpoint, provider.connection.protocol]
            .filter(Boolean)
            .join(" · ")}
        />
        <AdminRow
          title={
            provider.disabled
              ? messages.admin_models_enable()
              : messages.admin_models_disable()
          }
        >
          <Button
            hierarchy="secondary-gray"
            onPress={() =>
              update(
                { disabled: !provider.disabled },
                provider.disabled
                  ? messages.admin_models_enable()
                  : messages.admin_models_disable(),
                provider.disabled
                  ? messages.admin_models_disabled()
                  : messages.admin_models_enabled(),
                provider.disabled
                  ? messages.admin_models_enabled()
                  : messages.admin_models_disabled()
              )
            }
          >
            {messages.admin_models_review()}
          </Button>
        </AdminRow>
      </AdminSection>
      <NativeField label={messages.admin_models_edit_provider()}>
        <select value={group} onChange={(event) => setGroup(event.target.value)}>
          <option value="identity">{messages.admin_models_identity()}</option>
          <option value="models">{messages.admin_models_availability()}</option>
          <option value="routes">{messages.admin_models_route_overrides()}</option>
        </select>
      </NativeField>
      {group === "identity" && (
        <ActionForm
          onSubmit={(data) => {
            const name = value(data, "name");
            const priority = Number(value(data, "priority"));
            const key = value(data, "api_key");
            update(
              { name, priority, ...(key ? { api_key: key } : {}) },
              messages.admin_models_update(),
              `${provider.name} · ${messages.admin_models_priority_value({ priority: provider.priority })}`,
              `${name} · ${messages.admin_models_priority_value({ priority })}${key ? ` · ${messages.admin_models_replace_key()}` : ""}`
            );
          }}
        >
          <Field
            name="name"
            label={messages.admin_models_name()}
            initial={provider.name}
            required
          />
          <Field
            name="priority"
            label={messages.admin_models_priority()}
            initial={provider.priority}
            type="number"
            required
          />
          <Field
            name="api_key"
            label={messages.admin_models_new_key()}
            type="password"
          />
        </ActionForm>
      )}
      {group === "models" && (
        <ActionForm
          onSubmit={(data) => {
            const disabled_models = data.getAll("disabled").map(String);
            update(
              { disabled_models },
              messages.admin_models_update_availability(),
              provider.disabled_models.join(", ") ||
                messages.admin_models_all_offered(),
              disabled_models.join(", ") || messages.admin_models_all_offered()
            );
          }}
        >
          <fieldset className="admin-model-fields">
            <legend>{messages.admin_models_disabled_models()}</legend>
            {models.length ? (
              models.map((entry) => (
                <label key={entry.id}>
                  <input
                    type="checkbox"
                    name="disabled"
                    value={entry.id}
                    defaultChecked={provider.disabled_models.includes(entry.id)}
                  />{" "}
                  {entry.name ?? entry.id}
                </label>
              ))
            ) : (
              <p>{messages.admin_models_no_offered()}</p>
            )}
          </fieldset>
        </ActionForm>
      )}
      {group === "routes" && (
        <ActionForm
          onSubmit={(data) => {
            const route_overrides = jsonObject(
              value(data, "route_overrides"),
              messages.admin_models_route_overrides()
            );
            update(
              { route_overrides },
              messages.admin_models_update_routes(),
              JSON.stringify(provider.route_overrides ?? {}),
              JSON.stringify(route_overrides)
            );
          }}
        >
          <NativeField
            label={messages.admin_models_route_overrides()}
            hint={messages.admin_models_route_hint()}
          >
            <textarea
              name="route_overrides"
              rows={6}
              defaultValue={JSON.stringify(provider.route_overrides ?? {}, null, 2)}
            />
          </NativeField>
        </ActionForm>
      )}
      <Button
        hierarchy="secondary-gray"
        onPress={() =>
          review(
            {
              kind: "provider-delete",
              id: provider.id,
              payload: { version: provider.version },
            },
            messages.admin_models_delete(),
            messages.admin_models_saved(),
            messages.admin_models_deleted()
          )
        }
      >
        {messages.admin_models_delete()}
      </Button>
    </>
  );
}

const allowedMultipliers = [
  "0.125",
  "0.25",
  "0.32",
  "0.4",
  "0.5",
  "0.625",
  "0.64",
  "0.8",
  "1",
];

const describeMultiplierOverride = (
  override: Readonly<Record<string, string>> | null
) =>
  override === null
    ? messages.admin_models_inherit()
    : Object.entries(override)
        .map(([key, amount]) => `${key} ${amount}×`)
        .join(", ") || messages.admin_models_every_meter();

export function MultiplierEditor({
  model,
  row,
  onSaved,
}: SaveProps & { row: PackageMultiplier }) {
  const run = useAdminCommand();
  const current = row.credit_multipliers_override;
  const [mode, setMode] = useState(
    current === null ? "inherit" : Object.keys(current).length ? "replace" : "reset"
  );
  const [entries, setEntries] = useState(
    Object.entries(current ?? {}).map(([key, amount], id) => ({ id, key, amount }))
  );
  const [nextId, setNextId] = useState(entries.length);
  if (!row.editable) return <p>{messages.admin_models_read_only()}</p>;
  return (
    <>
      <AdminSection title={row.package_code}>
        <AdminRow title={messages.admin_models_version()} description={row.version} />
        <AdminRow
          title={messages.admin_models_baseline()}
          description={describeMultiplierOverride(row.baseline_credit_multipliers)}
        />
      </AdminSection>
      <ActionForm
        onSubmit={() => {
          let override: Record<string, string> | null = null;
          if (mode === "reset") override = {};
          if (mode === "replace") {
            const keys = entries.map((entry) => entry.key.trim());
            if (
              !keys.length ||
              keys.some((key) => key !== "llm:*" && !/^[^\s:*]+:[^\s*]+$/u.test(key)) ||
              new Set(keys).size !== keys.length
            ) {
              throw new Error(messages.admin_models_unique_key());
            }
            override = Object.fromEntries(
              entries.map(({ key, amount }) => [key.trim(), amount])
            );
          }
          run(
            model.review(
              { kind: "multiplier", row, override },
              messages.admin_models_update_multipliers(),
              row.package_code,
              [
                {
                  label: row.version,
                  before: describeMultiplierOverride(current),
                  after: describeMultiplierOverride(override),
                },
              ],
              onSaved
            )
          );
        }}
      >
        <NativeField label={messages.admin_models_mode()}>
          <select value={mode} onChange={(event) => setMode(event.target.value)}>
            <option value="inherit">{messages.admin_models_inherit()}</option>
            <option value="reset">{messages.admin_models_reset()}</option>
            <option value="replace">{messages.admin_models_replace()}</option>
          </select>
        </NativeField>
        {mode === "replace" && (
          <>
            {entries.map((entry, index) => (
              <fieldset className="admin-model-fields" key={entry.id}>
                <legend>
                  {messages.admin_models_factor_number({ number: index + 1 })}
                </legend>
                <NativeField label={messages.admin_models_meter()}>
                  <input
                    value={entry.key}
                    placeholder="llm:*"
                    onChange={(event) =>
                      setEntries(
                        entries.map((item) =>
                          item.id === entry.id
                            ? { ...item, key: event.target.value }
                            : item
                        )
                      )
                    }
                    required
                  />
                </NativeField>
                <NativeField label={messages.admin_models_factor()}>
                  <select
                    value={entry.amount}
                    onChange={(event) =>
                      setEntries(
                        entries.map((item) =>
                          item.id === entry.id
                            ? { ...item, amount: event.target.value }
                            : item
                        )
                      )
                    }
                  >
                    {allowedMultipliers.map((amount) => (
                      <option key={amount} value={amount}>
                        {amount}×
                      </option>
                    ))}
                  </select>
                </NativeField>
                <Button
                  hierarchy="secondary-gray"
                  onPress={() =>
                    setEntries(entries.filter((item) => item.id !== entry.id))
                  }
                >
                  {messages.admin_models_remove_factor()}
                </Button>
              </fieldset>
            ))}
            <Button
              hierarchy="secondary-gray"
              onPress={() => {
                setEntries([...entries, { id: nextId, key: "", amount: "1" }]);
                setNextId(nextId + 1);
              }}
            >
              {messages.admin_models_add_factor()}
            </Button>
          </>
        )}
      </ActionForm>
    </>
  );
}

type Pin = PlatformDefaults["tiers"][string];
function PinFields({ slot, pin }: { slot: string; pin?: Pin | undefined }) {
  return (
    <fieldset className="admin-model-fields">
      <legend>{modelFieldLabel(slot)}</legend>
      <Field
        label={messages.admin_models_profile_id()}
        name={`${slot}-profile`}
        initial={pin?.profile_id}
      />
      <Field
        label={messages.admin_models_id()}
        name={`${slot}-model`}
        initial={pin?.model}
      />
      <Field
        label={messages.admin_models_fallback()}
        name={`${slot}-fallback`}
        initial={pin?.fallback_model}
      />
    </fieldset>
  );
}

function pinValue(data: FormData, slot: string, existingPin?: Pin): Pin {
  const profile_id = value(data, `${slot}-profile`);
  const model = value(data, `${slot}-model`);
  const fallback_model = value(data, `${slot}-fallback`);
  if (!profile_id && !model && !fallback_model) return null;
  if (!profile_id || !model)
    throw new Error(messages.admin_models_pin({ slot: modelFieldLabel(slot) }));
  const pin = { ...existingPin, profile_id, model };
  if (fallback_model) pin.fallback_model = fallback_model;
  else delete pin.fallback_model;
  return pin;
}

export function DefaultEditor({
  model,
  group,
  defaults,
  catalog,
  onSaved,
}: SaveProps & {
  group: "llm" | "media" | "voice" | "audio";
  defaults: PlatformDefaults;
  catalog: readonly CatalogModel[];
}) {
  const run = useAdminCommand();
  const mediaSlots = ["image", "video", "3d"] as const;
  const llmSlots = [
    ...new Set(["router", "worker", "summary", ...Object.keys(defaults.tiers)]),
  ].filter((slot) => slot !== "transcription");
  const catalogState = useAdminState(model.catalog);
  return (
    <ActionForm
      onSubmit={(data) => {
        let payload: Record<string, unknown>;
        let before: Record<string, unknown>;
        if (group === "llm") {
          const name = value(data, "name");
          const tiers = {
            ...defaults.tiers,
            ...Object.fromEntries(
              llmSlots.map((slot) => [slot, pinValue(data, slot, defaults.tiers[slot])])
            ),
          };
          payload = { ...(name ? { name } : {}), tiers };
          before = { name: defaults.name, tiers: defaults.tiers };
        } else {
          const slots = group === "media" ? mediaSlots : [group];
          payload = {
            media_defaults: Object.fromEntries(
              slots.map((slot) => [
                slot,
                slot === "audio"
                  ? pinValue(data, "audio", defaults.media_defaults.audio)
                  : value(data, slot) || null,
              ])
            ),
          };
          before = {
            media_defaults: Object.fromEntries(
              slots.map((slot) => [slot, defaults.media_defaults[slot]])
            ),
          };
        }
        run(
          model.review(
            { kind: "defaults", payload },
            messages.admin_models_update_defaults(),
            "platform",
            [
              {
                label: modelFieldLabel(group),
                before: JSON.stringify(before),
                after: JSON.stringify(payload),
              },
            ],
            onSaved
          )
        );
      }}
    >
      {group === "llm" && (
        <>
          <Field
            name="name"
            label={messages.admin_models_name()}
            initial={defaults.name}
          />
          {llmSlots.map((slot) => (
            <PinFields key={slot} slot={slot} pin={defaults.tiers[slot]} />
          ))}
        </>
      )}
      {group === "audio" && (
        <PinFields slot="audio" pin={defaults.media_defaults.audio} />
      )}
      {group === "media" &&
        mediaSlots.map((slot) => (
          <NativeField key={slot} label={modelFieldLabel(slot)}>
            <input
              name={slot}
              defaultValue={defaults.media_defaults[slot] ?? ""}
              list={`default-model-${slot}`}
            />
            <datalist id={`default-model-${slot}`}>
              {catalog
                .filter((item) => item.output?.includes(slot))
                .map((item) => (
                  <option value={item.logical_model_id} key={item.logical_model_id}>
                    {item.name}
                  </option>
                ))}
            </datalist>
          </NativeField>
        ))}
      {group === "voice" && (
        <Field
          name="voice"
          label={messages.admin_models_voice_id()}
          initial={defaults.media_defaults.voice}
          required
        />
      )}
      {group === "media" && catalogState.error && <p>{catalogState.error}</p>}
    </ActionForm>
  );
}
