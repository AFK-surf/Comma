import { Button } from "@comma/ui/components/Button";
import { useState, type FormEvent, type ReactNode } from "react";
import { AdminRow, AdminSection, NativeField, StatusBadge } from "./adminUi";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import type { ModelControlCommand } from "./adminApi";
import type { ModelsProvidersModel } from "./ModelsProvidersModel";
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
  action = "Review changes",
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
        failure instanceof Error ? failure.message : "Check the entered values."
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
  const data: unknown = JSON.parse(text);
  if (!data || typeof data !== "object" || Array.isArray(data))
    throw new Error(`${label} must be a JSON object.`);
  return data as Record<string, unknown>;
}

function ProtocolField() {
  return (
    <NativeField label="Protocol">
      <select name="protocol" defaultValue="">
        <option value="">Source default</option>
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
            if (field) payload[key] = jsonObject(field, key);
          }
          review(
            { kind: "provider-create", payload },
            "Create provider",
            "No profile",
            [
              payload.name ?? source,
              "API key supplied",
              payload.base_url,
              payload.protocol,
            ]
              .filter(Boolean)
              .join(" · ")
          );
        }}
      >
        <Field name="source" label="Source ID" required />
        <Field name="api_key" label="API key" type="password" required />
        <Field name="name" label="Name" />
        <Field name="priority" label="Priority" type="number" />
        <details>
          <summary>Connection and model options</summary>
          <Field name="base_url" label="Base URL" type="url" />
          <ProtocolField />
          <NativeField label="Custom model IDs" hint="One model ID per line.">
            <textarea name="models" />
          </NativeField>
          <NativeField label="Model metadata" hint="JSON object keyed by model ID.">
            <textarea name="model_info" />
          </NativeField>
          <NativeField
            label="Route overrides"
            hint="JSON object keyed by logical model ID. Each entry contains request and protocol."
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
          description={`${provider.source} · Priority ${provider.priority}`}
        >
          <StatusBadge status={provider.disabled ? "disabled" : "active"} />
        </AdminRow>
        <AdminRow
          title="API key hint"
          description={provider.key_hint ?? "Unavailable"}
        />
        <AdminRow
          title="Connection"
          description={[provider.connection.endpoint, provider.connection.protocol]
            .filter(Boolean)
            .join(" · ")}
        />
        <AdminRow title={provider.disabled ? "Enable provider" : "Disable provider"}>
          <Button
            hierarchy="secondary-gray"
            onPress={() =>
              update(
                { disabled: !provider.disabled },
                provider.disabled ? "Enable provider" : "Disable provider",
                provider.disabled ? "Disabled" : "Enabled",
                provider.disabled ? "Enabled" : "Disabled"
              )
            }
          >
            Review
          </Button>
        </AdminRow>
      </AdminSection>
      <NativeField label="Edit provider">
        <select value={group} onChange={(event) => setGroup(event.target.value)}>
          <option value="identity">Name, priority and API key</option>
          <option value="models">Model availability</option>
          <option value="routes">Route overrides</option>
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
              "Update provider",
              `${provider.name} · Priority ${provider.priority}`,
              `${name} · Priority ${priority}${key ? " · Replace API key" : ""}`
            );
          }}
        >
          <Field name="name" label="Name" initial={provider.name} required />
          <Field
            name="priority"
            label="Priority"
            initial={provider.priority}
            type="number"
            required
          />
          <Field name="api_key" label="New API key" type="password" />
        </ActionForm>
      )}
      {group === "models" && (
        <ActionForm
          onSubmit={(data) => {
            const disabled_models = data.getAll("disabled").map(String);
            update(
              { disabled_models },
              "Update model availability",
              provider.disabled_models.join(", ") || "All models offered",
              disabled_models.join(", ") || "All models offered"
            );
          }}
        >
          <fieldset className="admin-model-fields">
            <legend>Disabled models</legend>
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
              <p>No offered models</p>
            )}
          </fieldset>
        </ActionForm>
      )}
      {group === "routes" && (
        <ActionForm
          onSubmit={(data) => {
            const route_overrides = jsonObject(
              value(data, "route_overrides"),
              "Route overrides"
            );
            update(
              { route_overrides },
              "Update route overrides",
              JSON.stringify(provider.route_overrides ?? {}),
              JSON.stringify(route_overrides)
            );
          }}
        >
          <NativeField
            label="Route overrides"
            hint="JSON object keyed by logical model ID. Each entry contains request and protocol."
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
            "Delete provider",
            "Saved provider",
            "Deleted"
          )
        }
      >
        Delete provider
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
    ? "Inherit baseline"
    : Object.entries(override)
        .map(([key, amount]) => `${key} ${amount}×`)
        .join(", ") || "1× for every meter";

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
  if (!row.editable) return <p>Read only</p>;
  return (
    <>
      <AdminSection title={row.package_code}>
        <AdminRow title="Version" description={row.version} />
        <AdminRow
          title="Baseline multipliers"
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
              throw new Error(
                "Enter a unique resource:model key for every multiplier, or choose 1×."
              );
            }
            override = Object.fromEntries(
              entries.map(({ key, amount }) => [key.trim(), amount])
            );
          }
          run(
            model.review(
              { kind: "multiplier", row, override },
              "Update credit multipliers",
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
        <NativeField label="Override mode">
          <select value={mode} onChange={(event) => setMode(event.target.value)}>
            <option value="inherit">Inherit baseline</option>
            <option value="reset">Set every multiplier to 1×</option>
            <option value="replace">Replace multiplier map</option>
          </select>
        </NativeField>
        {mode === "replace" && (
          <>
            {entries.map((entry, index) => (
              <fieldset className="admin-model-fields" key={entry.id}>
                <legend>Multiplier {index + 1}</legend>
                <NativeField label="Meter key">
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
                <NativeField label="Multiplier">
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
                  Remove multiplier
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
              Add multiplier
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
      <legend>{slot}</legend>
      <Field
        label="Provider profile ID"
        name={`${slot}-profile`}
        initial={pin?.profile_id}
      />
      <Field label="Model ID" name={`${slot}-model`} initial={pin?.model} />
      <Field
        label="Fallback model ID"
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
  if (!profile_id || !model) throw new Error(`Enter a profile and model for ${slot}.`);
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
            "Update platform defaults",
            "platform",
            [
              {
                label: group,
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
          <Field name="name" label="Name" initial={defaults.name} />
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
          <NativeField key={slot} label={slot}>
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
          label="Voice model ID"
          initial={defaults.media_defaults.voice}
          required
        />
      )}
      {group === "media" && catalogState.error && <p>{catalogState.error}</p>}
    </ActionForm>
  );
}
