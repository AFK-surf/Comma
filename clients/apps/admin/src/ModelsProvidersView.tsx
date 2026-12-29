import { Button } from "@comma/ui/components/Button";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { Fragment, useState, type FormEvent, type ReactNode } from "react";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import { confirmationOpen } from "./adminModel";
import {
  AdminConfirmationDialog,
  AdminDrawer,
  AdminPageHeader,
  AdminRow,
  AdminSection,
  AdminState,
  NativeField,
  StatusBadge,
} from "./adminUi";
import { HostedModelsView } from "./HostedModelsView";
import { FreeRouterModelsView } from "./FreeRouterModelsView";
import { modelTabs, type ModelsProvidersModel } from "./ModelsProvidersModel";
import {
  DefaultEditor,
  MultiplierEditor,
  ProviderEditor,
} from "./ModelsProvidersEditors";
import type {
  CatalogModel,
  PackageMultiplier,
  PlatformDefaults,
  Resolution,
} from "./modelControlSchemas";

type Drawer =
  | { kind: "preview"; model?: string }
  | { kind: "provider"; id?: string }
  | { kind: "catalog"; item: CatalogModel }
  | { kind: "multiplier"; row: PackageMultiplier }
  | {
      kind: "defaults";
      group: "llm" | "media" | "voice" | "audio";
      defaults: PlatformDefaults;
    }
  | { kind: "free" };

export function ModelsProvidersView({ model }: { model: ModelsProvidersModel }) {
  const run = useAdminCommand();
  const tab = useAdminState(model.tab);
  const providers = useAdminState(model.providers);
  const catalog = useAdminState(model.catalog);
  const packages = useAdminState(model.packages);
  const defaults = useAdminState(model.defaults);
  const freePolicy = useAdminState(model.free.state, (state) => state.policy);
  const freeCount =
    (freePolicy ?? defaults.data?.free_router_models)?.models.length ?? 0;
  const profile = useAdminState(model.profile);
  const confirming = useAdminState(model.confirmation.state, confirmationOpen);
  const freeConfirming = useAdminState(model.free.confirmation.state, confirmationOpen);
  const [drawer, setDrawer] = useState<Drawer>();
  const [query, setQuery] = useState("");
  const [modality, setModality] = useState("");
  const search = query.trim().toLowerCase();
  const matches = (...values: (string | null | undefined)[]) =>
    values.some((value) => value?.toLowerCase().includes(search));
  const close = () => setDrawer(undefined);
  const openPreview = (id?: string) => {
    run(model.clearPreview);
    if (!catalog.data) run(model.loadCatalog);
    setDrawer({ kind: "preview", ...(id ? { model: id } : {}) });
  };
  const showError = (error?: string) => (
    <AdminState
      title={error ? "Unable to load model controls" : "Loading…"}
      {...(error
        ? { message: error, tone: "error", onAction: () => run(model.select(tab)) }
        : {})}
    />
  );

  return (
    <section
      aria-label="Models & Providers"
      className="admin-workspace admin-settings-page admin-model-controls"
    >
      <AdminPageHeader
        title="Models & Providers"
        description="Provider profiles, public prices, plan policies, and platform defaults."
        actions={
          <>
            {(tab === "Providers" || tab === "Models & Pricing") && (
              <input
                aria-label="Search providers or models"
                type="search"
                placeholder="Search providers or models"
                value={query}
                onChange={(event) => setQuery(event.target.value)}
              />
            )}
            <Button hierarchy="secondary-gray" onPress={() => openPreview()}>
              Resolution Preview
            </Button>
          </>
        }
      />
      <div
        className="admin-model-tabs"
        role="tablist"
        aria-label="Models & Providers sections"
      >
        {modelTabs.map((name, index) => (
          <button
            key={name}
            type="button"
            id={`model-tab-${index}`}
            role="tab"
            aria-controls="model-tab-panel"
            aria-selected={tab === name}
            tabIndex={tab === name ? 0 : -1}
            onClick={() => run(model.select(name))}
            onKeyDown={(event) => {
              const offset =
                event.key === "ArrowRight" ? 1 : event.key === "ArrowLeft" ? -1 : 0;
              if (!offset && event.key !== "Home" && event.key !== "End") return;
              event.preventDefault();
              const next =
                event.key === "Home"
                  ? 0
                  : event.key === "End"
                    ? modelTabs.length - 1
                    : (index + offset + modelTabs.length) % modelTabs.length;
              const buttons =
                event.currentTarget.parentElement?.querySelectorAll("button");
              buttons?.item(next)?.focus();
              run(model.select(modelTabs[next]!));
            }}
          >
            {name}
          </button>
        ))}
      </div>
      <ScrollArea
        className="admin-page-scroll"
        contentClassName="admin-page-scroll-content"
        edgeEffect="none"
        orientation="vertical"
        scrollbarVisibility="hover"
      >
        <div
          className="admin-page-sections"
          id="model-tab-panel"
          role="tabpanel"
          aria-labelledby={`model-tab-${modelTabs.indexOf(tab)}`}
        >
          {tab === "Providers" &&
            (providers.data ? (
              <AdminSection
                title="Provider profiles"
                action={
                  <Button onPress={() => setDrawer({ kind: "provider" })}>
                    Add provider
                  </Button>
                }
              >
                {providers.data.truncated && (
                  <AdminRow title="Showing the first page of provider profiles." />
                )}
                <ControlTable
                  label="Provider profiles"
                  columns={["Profile", "Source", "Priority", "Status"]}
                  rows={providers.data.profiles
                    .filter((item) => matches(item.name, item.id, item.source))
                    .map((item) => ({
                      key: item.id,
                      cells: [
                        <button
                          key="profile"
                          className="admin-model-link"
                          type="button"
                          onClick={() => {
                            run(model.openProfile(item.id));
                            setDrawer({ kind: "provider", id: item.id });
                          }}
                        >
                          <strong>{item.name || item.id}</strong>
                          <small>{item.id}</small>
                        </button>,
                        item.source,
                        item.priority,
                        <Fragment key="status">
                          <StatusBadge status={item.disabled ? "disabled" : "active"} />
                          {item.served_models ? (
                            <small>{item.served_models.length} offered routes</small>
                          ) : null}
                        </Fragment>,
                      ],
                    }))}
                />
              </AdminSection>
            ) : (
              showError(providers.error)
            ))}
          {tab === "Models & Pricing" &&
            (catalog.data ? (
              <AdminSection
                title="Logical models"
                action={
                  <NativeField label="Modality">
                    <select
                      value={modality}
                      onChange={(event) => setModality(event.target.value)}
                    >
                      <option value="">All</option>
                      {["text", "image", "video", "audio", "voice", "3d"].map(
                        (item) => (
                          <option key={item}>{item}</option>
                        )
                      )}
                    </select>
                  </NativeField>
                }
              >
                {catalog.data.truncated && (
                  <AdminRow title="The route list is truncated." />
                )}
                <ControlTable
                  label="Models and public prices"
                  columns={[
                    "Logical model",
                    "Public prices",
                    "Serving routes",
                    "Status",
                  ]}
                  rows={catalog.data.data
                    .filter(
                      (item) =>
                        matches(item.name, item.logical_model_id) &&
                        (!modality || item.output?.includes(modality))
                    )
                    .map((item) => {
                      const active = item.routes.filter(
                        (route) => route.state === "serving"
                      );
                      return {
                        key: item.logical_model_id,
                        cells: [
                          <button
                            key="model"
                            className="admin-model-link"
                            type="button"
                            onClick={() => setDrawer({ kind: "catalog", item })}
                          >
                            <strong>{item.name || item.logical_model_id}</strong>
                            <small>{item.logical_model_id}</small>
                          </button>,
                          item.prices.length ? (
                            <Fragment key="price">
                              {priceAmount(item.prices[0]!)}
                              <small>{item.prices.length} price components</small>
                            </Fragment>
                          ) : (
                            "Unpriced"
                          ),
                          <Fragment key="routes">
                            {active.length}
                            {active[0] && (
                              <small>
                                {active[0].profile_name || active[0].profile_id}
                              </small>
                            )}
                          </Fragment>,
                          <StatusBadge
                            key="status"
                            status={active.length ? "serving" : "unserved"}
                          />,
                        ],
                      };
                    })}
                />
              </AdminSection>
            ) : (
              showError(catalog.error)
            ))}
          {tab === "Plans" && (
            <>
              <HostedModelsView model={model.hosted} embedded />
              {packages.data ? (
                <AdminSection title="Credit multiplier overrides">
                  <ControlTable
                    label="Package credit multipliers"
                    columns={["Package", "Version", "Effective multipliers", "Access"]}
                    rows={packages.data.map((row) => ({
                      key: `${row.package_code}:${row.version}`,
                      cells: [
                        row.package_code,
                        row.version,
                        summarizeMultipliers(
                          row.effective_credit_multipliers,
                          row.default_multiplier
                        ),
                        row.editable ? (
                          <Button
                            key="edit"
                            hierarchy="secondary-gray"
                            aria-label={`Edit multipliers for ${row.package_code} ${row.version}`}
                            onPress={() => setDrawer({ kind: "multiplier", row })}
                          >
                            Edit
                          </Button>
                        ) : (
                          "Read only"
                        ),
                      ],
                    }))}
                  />
                </AdminSection>
              ) : (
                showError(packages.error)
              )}
            </>
          )}
          {tab === "Platform Defaults" &&
            (defaults.data ? (
              <>
                <AdminSection
                  title="Comma LLM defaults"
                  action={
                    <Button
                      hierarchy="secondary-gray"
                      onPress={() => {
                        run(model.loadCatalog);
                        setDrawer({
                          kind: "defaults",
                          group: "llm",
                          defaults: defaults.data!,
                        });
                      }}
                    >
                      Edit LLM defaults
                    </Button>
                  }
                >
                  {defaults.data.name && (
                    <AdminRow title="Name" description={defaults.data.name} />
                  )}
                  {Object.entries(defaults.data.tiers)
                    .filter(([slot]) => slot !== "transcription")
                    .map(([slot, pin]) => (
                      <AdminRow
                        key={slot}
                        title={slot}
                        description={
                          pin ? `${pin.model} · ${pin.profile_id}` : "Automatic"
                        }
                      />
                    ))}
                </AdminSection>
                <AdminSection title="Media defaults">
                  <AdminRow
                    title="Image, video and 3D"
                    description={["image", "video", "3d"]
                      .map(
                        (slot) =>
                          `${slot}: ${defaults.data!.media_defaults[slot as "image" | "video" | "3d"] ?? "Automatic"}`
                      )
                      .join(" · ")}
                  >
                    <Button
                      hierarchy="secondary-gray"
                      onPress={() => {
                        run(model.loadCatalog);
                        setDrawer({
                          kind: "defaults",
                          group: "media",
                          defaults: defaults.data!,
                        });
                      }}
                    >
                      Edit media
                    </Button>
                  </AdminRow>
                  <AdminRow
                    title="Voice"
                    description={defaults.data.media_defaults.voice ?? "Automatic"}
                  >
                    <Button
                      hierarchy="secondary-gray"
                      onPress={() => {
                        run(model.loadCatalog);
                        setDrawer({
                          kind: "defaults",
                          group: "voice",
                          defaults: defaults.data!,
                        });
                      }}
                    >
                      Edit voice
                    </Button>
                  </AdminRow>
                  <AdminRow
                    title="Audio transcription"
                    description={
                      defaults.data.media_defaults.audio?.model ?? "Automatic"
                    }
                  >
                    <Button
                      hierarchy="secondary-gray"
                      onPress={() => {
                        run(model.loadCatalog);
                        setDrawer({
                          kind: "defaults",
                          group: "audio",
                          defaults: defaults.data!,
                        });
                      }}
                    >
                      Edit audio
                    </Button>
                  </AdminRow>
                </AdminSection>
                <AdminSection title="Worker adaptive routing">
                  {defaults.data.routing ? (
                    <dl className="admin-model-summary">
                      {Object.entries(defaults.data.routing).map(([name, value]) => (
                        <div key={name}>
                          <dt>{name}</dt>
                          <dd>{JSON.stringify(value, null, 2)}</dd>
                        </div>
                      ))}
                    </dl>
                  ) : (
                    <AdminRow title="No adaptive routing configured" />
                  )}
                </AdminSection>
                <AdminSection title="Free Router models">
                  <AdminRow
                    title={`${freeCount} free ${freeCount === 1 ? "model" : "models"}`}
                  >
                    <Button
                      hierarchy="secondary-gray"
                      onPress={() => {
                        run(model.free.reload);
                        setDrawer({ kind: "free" });
                      }}
                    >
                      Edit Free Router models
                    </Button>
                  </AdminRow>
                </AdminSection>
              </>
            ) : (
              showError(defaults.error)
            ))}
        </div>
      </ScrollArea>
      {drawer && (
        <AdminDrawer
          eyebrow="Models & Providers"
          title={drawerTitle(drawer)}
          onClose={close}
          isDismissable={!confirming && !freeConfirming}
        >
          {drawer.kind === "preview" && (
            <Preview
              model={model}
              catalog={catalog.data?.data ?? []}
              initialModel={drawer.model}
            />
          )}
          {drawer.kind === "provider" &&
            (drawer.id && profile.data?.id !== drawer.id ? (
              <AdminState
                title={profile.error ?? "Loading provider…"}
                {...(profile.error ? { tone: "error" } : {})}
              />
            ) : (
              <ProviderEditor
                model={model}
                provider={drawer.id ? profile.data : undefined}
                offered={
                  providers.data?.profiles.find((item) => item.id === drawer.id)
                    ?.offered_models ?? []
                }
                onSaved={close}
              />
            ))}
          {drawer.kind === "catalog" && (
            <>
              <AdminSection title={drawer.item.name ?? drawer.item.logical_model_id}>
                <AdminRow
                  title={drawer.item.logical_model_id}
                  description={[
                    drawer.item.vendor,
                    drawer.item.family,
                    drawer.item.output?.join(", "),
                  ]
                    .filter(Boolean)
                    .join(" · ")}
                />
              </AdminSection>
              <Prices prices={drawer.item.prices} />
              <AdminSection title="Provider routes">
                {drawer.item.routes.length ? (
                  drawer.item.routes.map((route) => (
                    <AdminRow
                      key={route.profile_id}
                      title={route.profile_name ?? route.profile_id}
                      description={[
                        route.source,
                        route.request_model,
                        route.protocol,
                        `Priority ${route.priority}`,
                      ]
                        .filter(Boolean)
                        .join(" · ")}
                    >
                      <StatusBadge status={route.state} />
                      {route.route_override && (
                        <small>Override: {JSON.stringify(route.route_override)}</small>
                      )}
                    </AdminRow>
                  ))
                ) : (
                  <AdminRow title="No provider routes" />
                )}
              </AdminSection>
              <Button onPress={() => openPreview(drawer.item.logical_model_id)}>
                Resolution Preview
              </Button>
            </>
          )}
          {drawer.kind === "multiplier" && (
            <MultiplierEditor model={model} row={drawer.row} onSaved={close} />
          )}
          {drawer.kind === "defaults" && (
            <DefaultEditor
              model={model}
              group={drawer.group}
              defaults={drawer.defaults}
              catalog={catalog.data?.data ?? []}
              onSaved={close}
            />
          )}
          {drawer.kind === "free" && (
            <FreeRouterModelsView model={model.free} embedded />
          )}
        </AdminDrawer>
      )}
      <AdminConfirmationDialog confirmation={model.confirmation} />
    </section>
  );
}

function drawerTitle(drawer: Drawer) {
  switch (drawer.kind) {
    case "provider":
      return drawer.id ? "Provider details" : "Add provider";
    case "preview":
      return "Resolution Preview";
    case "catalog":
      return "Model details";
    case "multiplier":
      return "Edit credit multipliers";
    case "defaults":
      return "Edit platform defaults";
    case "free":
      return "Free Router models";
  }
}

function ControlTable({
  label,
  columns,
  rows,
}: {
  label: string;
  columns: readonly string[];
  rows: readonly { key: string; cells: readonly ReactNode[] }[];
}) {
  if (!rows.length) return <AdminRow title="No matching results" />;
  return (
    <table aria-label={label} className="admin-model-table">
      <thead>
        <tr>
          {columns.map((column) => (
            <th key={column} scope="col">
              {column}
            </th>
          ))}
        </tr>
      </thead>
      <tbody>
        {rows.map((row) => (
          <tr key={row.key}>
            {columns.map((column, index) => (
              <td key={column} data-label={column}>
                {row.cells[index]}
              </td>
            ))}
          </tr>
        ))}
      </tbody>
    </table>
  );
}

function priceAmount(price: Resolution["prices"][number]) {
  return `${price.usd_micros_per_unit} µUSD / ${price.meter_unit}`;
}

function Prices({ prices }: { prices: Resolution["prices"] }) {
  return (
    <AdminSection title="Public list prices">
      {prices.length ? (
        prices.map((price) => (
          <AdminRow
            key={`${price.provider}:${price.component}:${price.meter_unit}`}
            title={price.component}
            description={price.provider}
          >
            <span>{priceAmount(price)}</span>
          </AdminRow>
        ))
      ) : (
        <AdminRow title="No public prices" />
      )}
    </AdminSection>
  );
}

function summarizeMultipliers(
  entries: Readonly<Record<string, string>>,
  fallback: string
) {
  const pairs = Object.entries(entries);
  return pairs.length
    ? pairs.map(([key, value]) => `${key} ${value}×`).join(", ")
    : `${fallback}×`;
}

function Preview({
  model,
  catalog,
  initialModel,
}: {
  model: ModelsProvidersModel;
  catalog: readonly CatalogModel[];
  initialModel: string | undefined;
}) {
  const run = useAdminCommand();
  const preview = useAdminState(model.preview);
  const [pending, setPending] = useState(false);
  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const data = new FormData(event.currentTarget);
    setPending(true);
    run(model.resolve(String(data.get("plan")), String(data.get("model")).trim()));
  }
  const plans = [
    ["free", "Free"],
    ["comma_personal", "Personal"],
    ["comma_plus", "Plus"],
    ["comma_pro", "Pro"],
    ["comma_ultra", "Ultra"],
    ["team", "Team"],
    ["cft", "CFT"],
  ];
  return (
    <>
      <form
        className="admin-model-form"
        onSubmit={submit}
        onChange={() => {
          setPending(false);
          run(model.clearPreview);
        }}
      >
        <NativeField label="Plan">
          <select name="plan">
            {plans.map(([key, label]) => (
              <option key={key} value={key}>
                {label}
              </option>
            ))}
          </select>
        </NativeField>
        <NativeField label="Logical model">
          <input
            defaultValue={initialModel}
            name="model"
            list="resolution-models"
            required
          />
        </NativeField>
        <datalist id="resolution-models">
          {catalog.map((item) => (
            <option key={item.logical_model_id} value={item.logical_model_id}>
              {item.name}
            </option>
          ))}
        </datalist>
        <Button type="submit">Run preview</Button>
      </form>
      {preview.error && (
        <AdminState
          title="Resolution preview failed"
          message={preview.error}
          tone="error"
        />
      )}
      {pending && !preview.data && !preview.error && <AdminState title="Resolving…" />}
      {preview.data && <ResolutionResult result={preview.data} />}
    </>
  );
}

function ResolutionResult({ result }: { result: Resolution }) {
  return (
    <>
      <AdminSection title="Resolution result">
        <AdminRow title={result.logical_model_id} description={result.plan_code} />
        <AdminRow
          title="Plan policy"
          description={result.allowed ? "Allowed" : "Restricted"}
        />
        <AdminRow
          title="Admission"
          description={result.admitted ? "Admitted" : "Unavailable"}
        />
        <AdminRow
          title="Credit multiplier"
          description={`${result.credit_multiplier}×`}
        />
      </AdminSection>
      <Prices prices={result.prices} />
      <AdminSection title="Provider chain">
        {result.provider_chain.length ? (
          result.provider_chain.map((route) => (
            <AdminRow
              key={route.key_id}
              title={route.source}
              description={`${route.key_id} · ${route.protocol} · ${route.provider}/${route.sku} · ${route.request_model}`}
            />
          ))
        ) : (
          <AdminRow title="No serving providers" />
        )}
      </AdminSection>
    </>
  );
}
