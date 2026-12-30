import { messages } from "@comma/i18n";
import { Button } from "@comma/ui/components/Button";
import {
  ChevronRightSmallIcon,
  EyeIcon,
  PlusSmallIcon,
  SearchIcon,
} from "@comma/ui/components/icons";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { useState, type FormEvent, type ReactNode } from "react";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import { confirmationOpen } from "./adminModel";
import {
  AdminConfirmationDialog,
  AdminDrawer,
  AdminPageHeader,
  AdminRow,
  AdminSection,
  AdminState,
  CopyableId,
  DetailList,
  NativeField,
  pageLocale,
  StatusBadge,
} from "./adminUi";
import { HostedModelsView } from "./HostedModelsView";
import { FreeRouterModelsView } from "./FreeRouterModelsView";
import {
  modelFieldLabel,
  modelTabs,
  type ModelsProvidersModel,
} from "./ModelsProvidersModel";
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

type ModelStatusFilter = "all" | "ready" | "unserved" | "unpriced";
type PackageFilter = "all" | "subscription" | "one_time" | "teams";

const tabLabels: Record<(typeof modelTabs)[number], () => string> = {
  Providers: messages.admin_models_providers,
  "Models & Pricing": messages.admin_models_pricing,
  Plans: messages.admin_models_plans,
  "Platform Defaults": messages.admin_models_defaults,
};

const modalityFilters = [
  { value: "", label: () => messages.admin_models_all() },
  { value: "text", label: () => modelFieldLabel("text") },
  { value: "image", label: () => modelFieldLabel("image") },
  { value: "video", label: () => modelFieldLabel("video") },
  { value: "audio", label: () => modelFieldLabel("audio") },
  { value: "voice", label: () => modelFieldLabel("voice") },
  { value: "3d", label: () => "3D" },
] as const;

function modelReadinessRank(item: CatalogModel): number {
  const priced = item.prices.length > 0;
  const serving = item.routes.some((route) => route.state === "serving");
  if (priced && serving) return 0;
  if (priced && !serving) return 1;
  if (!priced && serving) return 2;
  return 3;
}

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
  const [statusFilter, setStatusFilter] = useState<ModelStatusFilter>("all");
  const [packageFilter, setPackageFilter] = useState<PackageFilter>("all");
  const search = query.trim().toLowerCase();
  const matches = (...values: (string | null | undefined)[]) =>
    !search || values.some((value) => value?.toLowerCase().includes(search));
  const close = () => setDrawer(undefined);
  const openPreview = (id?: string) => {
    run(model.clearPreview);
    if (!catalog.data) run(model.loadCatalog);
    setDrawer({ kind: "preview", ...(id ? { model: id } : {}) });
  };
  const showError = (error?: string) => (
    <AdminState
      title={error ? messages.admin_models_load_failed() : messages.admin_loading()}
      {...(error
        ? { message: error, tone: "error", onAction: () => run(model.select(tab)) }
        : {})}
    />
  );

  const filteredProviders = providers.data
    ? providers.data.profiles.filter((item) => matches(item.name, item.id, item.source))
    : [];
  const activeProviderCount = providers.data
    ? providers.data.profiles.filter((item) => !item.disabled).length
    : 0;

  const availableModalities = catalog.data
    ? modalityFilters.filter(
        (entry) =>
          entry.value === "" ||
          catalog.data!.data.some((item) => item.output?.includes(entry.value))
      )
    : [];

  const modalityMatchedModels = catalog.data
    ? catalog.data.data
        .filter(
          (item) =>
            matches(
              item.name,
              item.logical_model_id,
              item.vendor,
              item.family,
              ...item.routes.flatMap((route) => [
                route.profile_name,
                route.profile_id,
                route.source,
              ])
            ) &&
            (!modality || item.output?.includes(modality))
        )
        .toSorted((a, b) => modelReadinessRank(a) - modelReadinessRank(b))
    : [];

  const modelCounts = modalityMatchedModels.reduce(
    (acc, item) => {
      const serving = item.routes.some((route) => route.state === "serving");
      const priced = item.prices.length > 0;
      acc.all += 1;
      if (priced && serving) acc.ready += 1;
      if (!serving) acc.unserved += 1;
      if (!priced) acc.unpriced += 1;
      return acc;
    },
    { all: 0, ready: 0, unserved: 0, unpriced: 0 }
  );

  const filteredModels = modalityMatchedModels.filter((item) => {
    const serving = item.routes.some((route) => route.state === "serving");
    const priced = item.prices.length > 0;
    if (statusFilter === "ready") return priced && serving;
    if (statusFilter === "unserved") return !serving;
    if (statusFilter === "unpriced") return !priced;
    return true;
  });

  return (
    <section
      aria-label={messages.admin_section_models_providers()}
      className="admin-workspace admin-model-controls"
    >
      <AdminPageHeader
        title={messages.admin_section_models_providers()}
        description={messages.admin_models_description()}
        actions={
          <div className="admin-mp-header-actions">
            {(tab === "Providers" || tab === "Models & Pricing") && (
              <label className="admin-mp-search">
                <SearchIcon aria-hidden="true" className="admin-mp-search-icon" />
                <input
                  aria-label={messages.admin_models_search()}
                  type="search"
                  placeholder={messages.admin_models_search()}
                  value={query}
                  onChange={(event) => setQuery(event.target.value)}
                />
              </label>
            )}
            <Button
              hierarchy="secondary-gray"
              iconLeading={<EyeIcon />}
              onPress={() => openPreview()}
            >
              {messages.admin_models_preview()}
            </Button>
          </div>
        }
      />

      <div className="admin-mp-tab-bar">
        <div
          className="admin-mp-seg-track"
          role="tablist"
          aria-label={messages.admin_models_sections()}
        >
          {modelTabs.map((name, index) => (
            <button
              key={name}
              type="button"
              id={`model-tab-${index}`}
              className="admin-mp-seg-btn"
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
              {tabLabels[name]()}
            </button>
          ))}
        </div>
      </div>

      <ScrollArea
        className="admin-page-scroll"
        contentClassName="admin-page-scroll-content"
        edgeEffect="none"
        orientation="vertical"
        scrollbarVisibility="hover"
      >
        <div
          className="admin-mp-tab-panel"
          id="model-tab-panel"
          role="tabpanel"
          aria-labelledby={`model-tab-${modelTabs.indexOf(tab)}`}
        >
          {tab === "Providers" &&
            (providers.data ? (
              <>
                <div className="admin-mp-toolbar">
                  <div className="admin-mp-toolbar-meta">
                    <span>
                      <strong>{providers.data.profiles.length}</strong>{" "}
                      {providers.data.profiles.length === 1
                        ? messages.admin_models_profile_single()
                        : messages.admin_models_profile_plural()}
                    </span>
                    <span>
                      <strong>{activeProviderCount}</strong>{" "}
                      {messages.admin_models_active_count()}
                    </span>
                    {search && (
                      <span>
                        <strong>{filteredProviders.length}</strong>{" "}
                        {messages.admin_models_matching_count()}
                      </span>
                    )}
                  </div>
                  <Button
                    iconLeading={<PlusSmallIcon />}
                    onPress={() => setDrawer({ kind: "provider" })}
                  >
                    {messages.admin_models_add()}
                  </Button>
                </div>

                {providers.data.truncated && (
                  <p className="admin-mp-inline-banner">
                    {messages.admin_models_first_page()}
                  </p>
                )}

                <ControlTable
                  label={messages.admin_models_profiles()}
                  columns={[
                    { label: messages.admin_models_profile(), width: "36%" },
                    { label: messages.admin_models_source(), width: "20%" },
                    { label: messages.admin_models_priority(), width: "14%" },
                    { label: messages.admin_models_status(), width: "30%" },
                  ]}
                  rows={filteredProviders.map((item) => {
                    const selected =
                      drawer?.kind === "provider" && drawer.id === item.id;
                    const openProvider = () => {
                      run(model.openProfile(item.id));
                      setDrawer({ kind: "provider", id: item.id });
                    };
                    return {
                      key: item.id,
                      selected,
                      onActivate: openProvider,
                      cells: [
                        <button
                          key="profile"
                          className="admin-mp-row-trigger"
                          type="button"
                          onClick={(event) => {
                            event.stopPropagation();
                            openProvider();
                          }}
                        >
                          <span className="admin-mp-cell-primary">
                            {item.name || item.id}
                          </span>
                          <span className="admin-mp-cell-sub admin-mp-mono">
                            {item.id}
                          </span>
                        </button>,
                        <span key="source" className="admin-mp-source-text">
                          {item.source}
                        </span>,
                        <span key="priority" className="admin-mp-mono admin-mp-num">
                          {item.priority}
                        </span>,
                        <div key="status" className="admin-mp-status-cell">
                          <div className="admin-mp-status-pair">
                            <StatusBadge
                              status={item.disabled ? "disabled" : "active"}
                            />
                            {item.served_models ? (
                              <span className="admin-mp-muted admin-mp-num">
                                {messages.admin_models_offered({
                                  count: item.served_models.length,
                                })}
                              </span>
                            ) : null}
                          </div>
                          <ChevronRightSmallIcon
                            aria-hidden="true"
                            className="admin-mp-row-chevron"
                          />
                        </div>,
                      ],
                    };
                  })}
                  emptyAction={
                    search
                      ? {
                          label: messages.coding_repo_search_clear(),
                          onPress: () => setQuery(""),
                        }
                      : undefined
                  }
                />
              </>
            ) : (
              showError(providers.error)
            ))}

          {tab === "Models & Pricing" &&
            (catalog.data ? (
              <>
                <div className="admin-mp-toolbar">
                  {availableModalities.length > 1 && (
                    <fieldset
                      className="admin-mp-seg-track admin-mp-seg-track--compact"
                      aria-label={messages.admin_models_filter_modality()}
                    >
                      {availableModalities.map((entry) => (
                        <button
                          key={entry.value || "all"}
                          type="button"
                          className="admin-mp-seg-btn"
                          aria-pressed={modality === entry.value}
                          onClick={() => setModality(entry.value)}
                        >
                          {entry.label()}
                        </button>
                      ))}
                    </fieldset>
                  )}
                  <fieldset
                    className="admin-mp-seg-track admin-mp-seg-track--compact"
                    aria-label={messages.admin_models_filter_status()}
                  >
                    {(
                      [
                        {
                          id: "all",
                          label: messages.admin_models_all(),
                          count: modelCounts.all,
                        },
                        {
                          id: "ready",
                          label: messages.admin_state_ready(),
                          count: modelCounts.ready,
                        },
                        {
                          id: "unserved",
                          label: messages.admin_state_unserved(),
                          count: modelCounts.unserved,
                        },
                        {
                          id: "unpriced",
                          label: messages.admin_models_unpriced(),
                          count: modelCounts.unpriced,
                        },
                      ] as const
                    ).map((entry) => (
                      <button
                        key={entry.id}
                        type="button"
                        className="admin-mp-seg-btn"
                        aria-pressed={statusFilter === entry.id}
                        onClick={() => setStatusFilter(entry.id)}
                      >
                        <span>{entry.label}</span>
                        <span className="admin-mp-seg-count admin-mp-num">
                          {entry.count}
                        </span>
                      </button>
                    ))}
                  </fieldset>
                </div>

                <div className="admin-mp-submeta">
                  <span>
                    {messages.admin_models_price_source()}{" "}
                    <code className="admin-mp-mono">price_catalog.json</code>
                  </span>
                </div>

                {catalog.data.truncated && (
                  <p className="admin-mp-inline-banner">
                    {messages.admin_models_truncated()}
                  </p>
                )}

                <ControlTable
                  label={messages.admin_models_public()}
                  columns={[
                    { label: messages.admin_models_logical(), width: "33%" },
                    { label: messages.admin_models_prices(), width: "26%" },
                    { label: messages.admin_models_routes(), width: "23%" },
                    { label: messages.admin_models_status(), width: "18%" },
                  ]}
                  rows={filteredModels.map((item) => {
                    const active = item.routes.filter(
                      (route) => route.state === "serving"
                    );
                    const selected =
                      drawer?.kind === "catalog" &&
                      drawer.item.logical_model_id === item.logical_model_id;
                    const openModel = () => setDrawer({ kind: "catalog", item });
                    return {
                      key: item.logical_model_id,
                      selected,
                      onActivate: openModel,
                      cells: [
                        <button
                          key="model"
                          className="admin-mp-row-trigger"
                          type="button"
                          onClick={(event) => {
                            event.stopPropagation();
                            openModel();
                          }}
                        >
                          <span className="admin-mp-cell-primary">
                            {item.name || item.logical_model_id}
                          </span>
                          <span className="admin-mp-cell-sub admin-mp-mono">
                            {item.logical_model_id}
                          </span>
                        </button>,
                        (() => {
                          const summary = summarizeModelPrice(item.prices);
                          return summary ? (
                            <div key="price" className="admin-mp-cell-stack">
                              <span className="admin-mp-cell-primary admin-mp-mono admin-mp-num">
                                {summary.primary}
                              </span>
                              <span className="admin-mp-cell-sub admin-mp-num">
                                {summary.sub}
                              </span>
                            </div>
                          ) : (
                            <div key="price" className="admin-mp-cell-stack">
                              <span>
                                <span className="admin-mp-wash-tag" data-tone="warn">
                                  {messages.admin_models_unpriced()}
                                </span>
                              </span>
                              <span className="admin-mp-cell-sub">
                                {messages.admin_models_missing_price()}
                              </span>
                            </div>
                          );
                        })(),
                        <div key="routes" className="admin-mp-cell-stack">
                          <span className="admin-mp-cell-primary admin-mp-num">
                            {active.length === 1
                              ? messages.admin_models_one_route()
                              : messages.admin_models_route_count({
                                  count: active.length,
                                })}
                          </span>
                          <span className="admin-mp-cell-sub">
                            {active[0]
                              ? active[0].profile_name || active[0].profile_id
                              : messages.admin_models_no_active_route()}
                          </span>
                        </div>,
                        <div key="status" className="admin-mp-status-cell">
                          <StatusBadge
                            status={active.length ? "serving" : "unserved"}
                          />
                          <ChevronRightSmallIcon
                            aria-hidden="true"
                            className="admin-mp-row-chevron"
                          />
                        </div>,
                      ],
                    };
                  })}
                  emptyAction={
                    search || modality || statusFilter !== "all"
                      ? {
                          label: messages.admin_models_reset_filters(),
                          onPress: () => {
                            setQuery("");
                            setModality("");
                            setStatusFilter("all");
                          },
                        }
                      : undefined
                  }
                />
              </>
            ) : (
              showError(catalog.error)
            ))}

          {tab === "Plans" && (
            <div className="admin-mp-plans-stack">
              <HostedModelsView model={model.hosted} embedded />
              {packages.data ? (
                <PackageCatalogSection
                  rows={packages.data}
                  filter={packageFilter}
                  onFilter={setPackageFilter}
                  onEditMultiplier={(row) => setDrawer({ kind: "multiplier", row })}
                  onTogglePurchasable={(row, nextPurchasable) => {
                    run(
                      model.review(
                        { kind: "purchasable", row, purchasable: nextPurchasable },
                        nextPurchasable
                          ? messages.admin_models_put_package()
                          : messages.admin_models_take_package(),
                        row.package_code,
                        [
                          {
                            label: `${row.package_name || row.package_code} (${row.version})`,
                            before: row.purchasable
                              ? messages.admin_state_on_sale()
                              : messages.admin_state_off_sale(),
                            after: nextPurchasable
                              ? messages.admin_state_on_sale()
                              : messages.admin_state_off_sale(),
                          },
                        ],
                        () => {},
                        isTeamsPackage(row)
                          ? messages.admin_models_teams_warning()
                          : undefined
                      )
                    );
                  }}
                />
              ) : (
                showError(packages.error)
              )}
            </div>
          )}

          {tab === "Platform Defaults" &&
            (defaults.data ? (
              <div className="admin-mp-defaults-stack">
                <AdminSection
                  title={messages.admin_models_llm()}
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
                      {messages.admin_models_edit_llm()}
                    </Button>
                  }
                >
                  {defaults.data.name && (
                    <AdminRow title={messages.admin_models_name()}>
                      <span className="admin-row-value">{defaults.data.name}</span>
                    </AdminRow>
                  )}
                  {Object.entries(defaults.data.tiers)
                    .filter(([slot]) => slot !== "transcription")
                    .map(([slot, pin]) => (
                      <AdminRow
                        key={slot}
                        title={
                          <span className="admin-mp-mono">{modelFieldLabel(slot)}</span>
                        }
                        description={
                          pin ? (
                            <span className="admin-mp-mono">
                              {messages.admin_models_profile()} {pin.profile_id}
                            </span>
                          ) : (
                            messages.admin_models_auto_route()
                          )
                        }
                      >
                        {pin ? (
                          <span
                            className="admin-mp-wash-tag admin-mp-mono"
                            data-tone="brand"
                          >
                            {pin.model}
                          </span>
                        ) : (
                          <span className="admin-mp-wash-tag">
                            {messages.admin_models_auto()}
                          </span>
                        )}
                      </AdminRow>
                    ))}
                </AdminSection>

                <AdminSection title={messages.admin_models_media()}>
                  <AdminRow
                    title={messages.admin_models_visual()}
                    description={
                      <span className="admin-mp-tag-list">
                        {(["image", "video", "3d"] as const).map((slot) => (
                          <span key={slot} className="admin-mp-wash-tag">
                            <span className="admin-mp-muted">
                              {modelFieldLabel(slot)}:
                            </span>{" "}
                            <span className="admin-mp-mono">
                              {defaults.data!.media_defaults[slot] ??
                                messages.admin_models_auto()}
                            </span>
                          </span>
                        ))}
                      </span>
                    }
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
                      {messages.admin_models_edit_media()}
                    </Button>
                  </AdminRow>
                  <AdminRow
                    title={messages.admin_models_voice()}
                    description={
                      defaults.data.media_defaults.voice ? (
                        <span className="admin-mp-mono">
                          {defaults.data.media_defaults.voice}
                        </span>
                      ) : (
                        messages.admin_models_auto()
                      )
                    }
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
                      {messages.admin_models_edit_voice()}
                    </Button>
                  </AdminRow>
                  <AdminRow
                    title={messages.admin_models_transcription()}
                    description={
                      defaults.data.media_defaults.audio?.model ? (
                        <span className="admin-mp-mono">
                          {defaults.data.media_defaults.audio.model}
                        </span>
                      ) : (
                        messages.admin_models_auto()
                      )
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
                      {messages.admin_models_edit_audio()}
                    </Button>
                  </AdminRow>
                </AdminSection>

                <AdminSection title={messages.admin_models_adaptive()}>
                  {defaults.data.routing ? (
                    <DetailList
                      items={Object.entries(defaults.data.routing).map(
                        ([name, value]) => ({
                          label: modelFieldLabel(name),
                          value: (
                            <code className="admin-mp-mono">
                              {typeof value === "object" && value !== null
                                ? JSON.stringify(value)
                                : String(value)}
                            </code>
                          ),
                        })
                      )}
                    />
                  ) : (
                    <AdminRow title={messages.admin_models_no_adaptive()} />
                  )}
                </AdminSection>

                <AdminSection title={messages.admin_section_free_models()}>
                  <AdminRow
                    title={
                      freeCount === 1
                        ? messages.admin_models_one_free()
                        : messages.admin_models_free_count({ count: freeCount })
                    }
                    description={messages.admin_models_free_exemption()}
                  >
                    <Button
                      hierarchy="secondary-gray"
                      onPress={() => {
                        run(model.free.reload);
                        setDrawer({ kind: "free" });
                      }}
                    >
                      {messages.admin_models_edit_free()}
                    </Button>
                  </AdminRow>
                </AdminSection>
              </div>
            ) : (
              showError(defaults.error)
            ))}
        </div>
      </ScrollArea>

      {drawer && (
        <AdminDrawer
          eyebrow={drawerEyebrow(drawer)}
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
                title={profile.error ?? messages.admin_models_provider_loading()}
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
                <DetailList
                  items={[
                    {
                      label: messages.admin_models_logical_id(),
                      value: (
                        <code className="admin-mp-mono">
                          {drawer.item.logical_model_id}
                        </code>
                      ),
                    },
                    ...(drawer.item.vendor
                      ? [
                          {
                            label: messages.admin_models_vendor(),
                            value: drawer.item.vendor,
                          },
                        ]
                      : []),
                    ...(drawer.item.family
                      ? [
                          {
                            label: messages.admin_models_family(),
                            value: drawer.item.family,
                          },
                        ]
                      : []),
                    ...(drawer.item.output?.length
                      ? [
                          {
                            label: messages.admin_models_modalities(),
                            value: (
                              <span className="admin-mp-tag-list">
                                {drawer.item.output.map((mod) => (
                                  <span key={mod} className="admin-mp-wash-tag">
                                    {modelFieldLabel(mod)}
                                  </span>
                                ))}
                              </span>
                            ),
                          },
                        ]
                      : []),
                  ]}
                />
              </AdminSection>
              <Prices prices={drawer.item.prices} />
              <AdminSection title={messages.admin_models_provider_routes()}>
                {drawer.item.routes.length ? (
                  drawer.item.routes.map((route, idx) => (
                    <AdminRow
                      key={route.profile_id}
                      title={
                        <span className="admin-mp-route-title">
                          <span className="admin-mp-route-rank">#{idx + 1}</span>
                          <span>{route.profile_name ?? route.profile_id}</span>
                        </span>
                      }
                      description={
                        <span className="admin-mp-mono">
                          {route.request_model ?? route.source}
                        </span>
                      }
                    >
                      <span className="admin-mp-muted admin-mp-mono">
                        P{route.priority}
                      </span>
                      {route.protocol && (
                        <span className="admin-mp-wash-tag">{route.protocol}</span>
                      )}
                      <StatusBadge status={route.state} />
                    </AdminRow>
                  ))
                ) : (
                  <AdminRow title={messages.admin_models_no_routes()} />
                )}
              </AdminSection>
              <div className="admin-mp-drawer-actions">
                <Button
                  iconLeading={<EyeIcon />}
                  onPress={() => openPreview(drawer.item.logical_model_id)}
                >
                  {messages.admin_models_preview()}
                </Button>
              </div>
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

function drawerEyebrow(drawer: Drawer) {
  switch (drawer.kind) {
    case "provider":
      return drawer.id
        ? messages.admin_models_provider_profile()
        : messages.admin_models_new_provider();
    case "preview":
      return messages.admin_models_preview();
    case "catalog":
      return drawer.item.output?.length
        ? `${messages.admin_models_logical()} / ${drawer.item.output.map(modelFieldLabel).join(", ")}`
        : messages.admin_models_logical();
    case "multiplier":
      return messages.admin_models_plans();
    case "defaults":
    case "free":
      return messages.admin_models_defaults();
  }
}

function drawerTitle(drawer: Drawer) {
  switch (drawer.kind) {
    case "provider":
      return drawer.id
        ? messages.admin_models_provider_details()
        : messages.admin_models_add();
    case "preview":
      return messages.admin_models_preview();
    case "catalog":
      return messages.admin_models_details();
    case "multiplier":
      return messages.admin_models_edit_multipliers();
    case "defaults":
      return messages.admin_models_edit_defaults();
    case "free":
      return messages.admin_section_free_models();
  }
}

function ControlTable({
  label,
  columns,
  rows,
  emptyAction,
  tableClassName,
}: {
  label: string;
  columns: readonly { readonly label: string; readonly width?: string }[];
  rows: readonly {
    readonly key: string;
    readonly selected?: boolean;
    readonly onActivate?: () => void;
    readonly cells: readonly ReactNode[];
  }[];
  emptyAction?: { readonly label: string; readonly onPress: () => void } | undefined;
  tableClassName?: string | undefined;
}) {
  if (!rows.length) {
    return (
      <div className="admin-mp-table-card">
        <div className="admin-mp-empty">
          <p>{messages.admin_models_no_results()}</p>
          {emptyAction && (
            <Button hierarchy="secondary-gray" onPress={emptyAction.onPress}>
              {emptyAction.label}
            </Button>
          )}
        </div>
      </div>
    );
  }
  return (
    <div className="admin-mp-table-card">
      <table
        aria-label={label}
        className={
          tableClassName ? `admin-mp-table ${tableClassName}` : "admin-mp-table"
        }
      >
        <thead>
          <tr>
            {columns.map((column) => (
              <th
                key={column.label}
                scope="col"
                style={column.width ? { width: column.width } : undefined}
              >
                {column.label}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>
          {rows.map((row) => (
            <tr
              key={row.key}
              className={row.onActivate ? "admin-mp-clickable-row" : undefined}
              data-selected={row.selected ? "true" : "false"}
              onClick={row.onActivate}
            >
              {columns.map((column, index) => (
                <td key={column.label} data-label={column.label}>
                  {row.cells[index]}
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

function priceAmount(price: Resolution["prices"][number]) {
  return `${price.usd_micros_per_unit} µUSD / ${price.meter_unit}`;
}

function formatUsdPerMillion(usdMicrosPerToken: string): string | null {
  const value = Number(usdMicrosPerToken);
  if (!Number.isFinite(value)) return null;
  const decimals = value > 0 && value < 0.01 ? 4 : 2;
  return `$${value.toFixed(decimals)}`;
}

function summarizeModelPrice(
  prices: Resolution["prices"]
): { primary: string; sub: string } | null {
  if (!prices.length) return null;
  const countLabel =
    prices.length === 1
      ? messages.admin_models_one_component()
      : messages.admin_models_components({ count: prices.length });
  const input = prices.find((entry) => entry.component === "input");
  const output = prices.find((entry) => entry.component === "output");
  if (
    input &&
    output &&
    input.meter_unit === "token" &&
    output.meter_unit === "token"
  ) {
    const inUsd = formatUsdPerMillion(input.usd_micros_per_unit);
    const outUsd = formatUsdPerMillion(output.usd_micros_per_unit);
    if (inUsd && outUsd) {
      return {
        primary: `${inUsd} / ${outUsd}`,
        sub: messages.admin_models_million({ components: countLabel }),
      };
    }
  }
  if (input) {
    return { primary: priceAmount(input), sub: countLabel };
  }
  if (output) {
    return {
      primary: `${modelFieldLabel(output.component)}: ${priceAmount(output)}`,
      sub: countLabel,
    };
  }
  const first = prices[0]!;
  return {
    primary: `${modelFieldLabel(first.component)}: ${priceAmount(first)}`,
    sub: countLabel,
  };
}

function Prices({ prices }: { prices: Resolution["prices"] }) {
  return (
    <AdminSection title={messages.admin_models_list_prices()}>
      {prices.length ? (
        <DetailList
          items={prices.map((price) => ({
            label: `${modelFieldLabel(price.component)} (${price.provider})`,
            value: (
              <span className="admin-mp-mono admin-mp-num">{priceAmount(price)}</span>
            ),
          }))}
        />
      ) : (
        <AdminRow
          title={messages.admin_models_no_prices()}
          description={messages.admin_models_missing_catalog()}
        >
          <span className="admin-mp-wash-tag" data-tone="warn">
            {messages.admin_models_unpriced()}
          </span>
        </AdminRow>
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

function formatPackagePrice(row: PackageMultiplier): string | null {
  if (row.amount_minor === undefined || row.amount_minor === null) return null;
  const currency = (row.currency ?? "USD").toUpperCase();
  const amount = row.amount_minor / 100;
  let formatted: string;
  try {
    formatted = new Intl.NumberFormat("en-US", {
      style: "currency",
      currency,
      minimumFractionDigits: amount % 1 === 0 ? 0 : 2,
      maximumFractionDigits: 2,
    }).format(amount);
  } catch {
    formatted = `${amount.toFixed(amount % 1 === 0 ? 0 : 2)} ${currency}`;
  }
  const period = row.billing_period ?? (row.kind === "one_time" ? "one_time" : "month");
  return period === "month"
    ? messages.admin_models_monthly({ price: formatted })
    : messages.admin_models_one_time({ price: formatted });
}

const microcreditsPerCredit = 1_000;

function formatDisplayCredits(rawCredits: number): string {
  if (!Number.isFinite(rawCredits) || rawCredits <= 0) return "0";
  if (rawCredits < microcreditsPerCredit) return "<1";
  return new Intl.NumberFormat(pageLocale(), {
    maximumFractionDigits: 0,
    useGrouping: "always",
  }).format(Math.floor(rawCredits / microcreditsPerCredit));
}

function formatPackageCredits(row: PackageMultiplier): string | null {
  if (isTeamsPackage(row) && (row.grant_credits ?? 0) === 0) {
    return messages.admin_models_seat_credits();
  }
  if (row.grant_credits === undefined || row.grant_credits === null) return null;
  return messages.admin_models_credits({
    count: formatDisplayCredits(row.grant_credits),
  });
}

function isOneTimePackage(row: PackageMultiplier) {
  return row.billing_period === "one_time" || row.kind === "one_time";
}

function isTeamsPackage(row: PackageMultiplier) {
  return row.surface === "bridge" || row.surface === "teams";
}

function isSubscriptionPackage(row: PackageMultiplier) {
  return !isOneTimePackage(row) && !isTeamsPackage(row);
}

function PackageCatalogSection({
  rows,
  filter,
  onFilter,
  onEditMultiplier,
  onTogglePurchasable,
}: {
  rows: readonly PackageMultiplier[];
  filter: PackageFilter;
  onFilter: (next: PackageFilter) => void;
  onEditMultiplier: (row: PackageMultiplier) => void;
  onTogglePurchasable: (row: PackageMultiplier, nextPurchasable: boolean) => void;
}) {
  const counts = rows.reduce(
    (acc, row) => {
      acc.all += 1;
      if (isTeamsPackage(row)) acc.teams += 1;
      else if (isOneTimePackage(row)) acc.one_time += 1;
      else acc.subscription += 1;
      return acc;
    },
    { all: 0, subscription: 0, one_time: 0, teams: 0 }
  );

  const filtered = rows.filter((row) => {
    if (filter === "subscription") return isSubscriptionPackage(row);
    if (filter === "one_time") return isOneTimePackage(row);
    if (filter === "teams") return isTeamsPackage(row);
    return true;
  });

  return (
    <section
      aria-label={messages.admin_models_overrides()}
      className="admin-mp-section-block"
    >
      <div className="admin-mp-section-head">
        <div className="admin-mp-section-title-group">
          <h2>{messages.admin_models_sale_title()}</h2>
          <span className="admin-mp-wash-tag">{messages.admin_models_grants()}</span>
        </div>
        <span className="admin-mp-muted">{messages.admin_models_topup_fixed()}</span>
      </div>

      {rows.length > 0 && (
        <div className="admin-mp-toolbar">
          <fieldset
            className="admin-mp-seg-track admin-mp-seg-track--compact"
            aria-label={messages.admin_models_filter_package()}
          >
            {(
              [
                { id: "all", label: messages.admin_models_all(), count: counts.all },
                {
                  id: "subscription",
                  label: messages.asc_iap_subscriptions(),
                  count: counts.subscription,
                },
                {
                  id: "one_time",
                  label: messages.admin_models_topup_packs(),
                  count: counts.one_time,
                },
                {
                  id: "teams",
                  label: messages.admin_models_teams(),
                  count: counts.teams,
                },
              ] as const
            )
              .filter((entry) => entry.id === "all" || entry.count > 0)
              .map((entry) => (
                <button
                  key={entry.id}
                  type="button"
                  className="admin-mp-seg-btn"
                  aria-pressed={filter === entry.id}
                  onClick={() => onFilter(entry.id)}
                >
                  <span>{entry.label}</span>
                  <span className="admin-mp-seg-count admin-mp-num">{entry.count}</span>
                </button>
              ))}
          </fieldset>
        </div>
      )}

      <ControlTable
        label={messages.admin_models_package_multipliers()}
        tableClassName="admin-mp-table--plans"
        columns={[
          { label: messages.admin_models_package(), width: "24%" },
          { label: messages.admin_models_price_credits(), width: "17%" },
          { label: messages.admin_models_stripe_sale(), width: "22%" },
          { label: messages.admin_models_effective(), width: "18%" },
          { label: messages.admin_models_access(), width: "19%" },
        ]}
        rows={filtered.map((row) => {
          const priceLabel = formatPackagePrice(row);
          const creditsLabel = formatPackageCredits(row);
          const notSynced = row.stripe_synced === false;
          const hasSaleState =
            row.stripe_synced === true && typeof row.purchasable === "boolean";
          const canToggleSale = hasSaleState && row.purchasable_editable === true;
          const showSaleControl =
            (notSynced && row.purchasable_editable === true) || canToggleSale;
          const pkgLabel = row.package_name || row.package_code;

          return {
            key: `${row.package_code}:${row.version}`,
            cells: [
              <div key="pkg" className="admin-mp-cell-stack">
                <div className="admin-mp-pkg-title">
                  <span className="admin-mp-cell-primary">{pkgLabel}</span>
                  {isTeamsPackage(row) && (
                    <span className="admin-mp-wash-tag" data-tone="brand">
                      {messages.admin_models_teams()}
                    </span>
                  )}
                  {isOneTimePackage(row) && (
                    <span className="admin-mp-wash-tag">
                      {messages.admin_models_topup()}
                    </span>
                  )}
                </div>
                <span className="admin-mp-cell-sub admin-mp-mono">
                  {row.package_code} {row.version}
                </span>
              </div>,
              <div key="price" className="admin-mp-cell-stack">
                <span className="admin-mp-cell-primary admin-mp-num">
                  {priceLabel ?? "—"}
                </span>
                <span className="admin-mp-cell-sub admin-mp-num">
                  {creditsLabel ?? "—"}
                </span>
              </div>,
              <div key="sale" className="admin-mp-cell-stack">
                {notSynced ? (
                  <>
                    <span>
                      <span className="admin-mp-wash-tag" data-tone="warn">
                        {messages.admin_models_not_synced()}
                      </span>
                    </span>
                    <span className="admin-mp-cell-sub">
                      {messages.admin_models_sync_first()}
                    </span>
                  </>
                ) : hasSaleState ? (
                  <>
                    <StatusBadge status={row.purchasable ? "on_sale" : "off_sale"} />
                    {row.provider_price_id ? (
                      <span className="admin-mp-price-id" title={row.provider_price_id}>
                        <CopyableId value={row.provider_price_id} />
                      </span>
                    ) : (
                      <span className="admin-mp-cell-sub">
                        {messages.admin_models_synced()}
                      </span>
                    )}
                    {isTeamsPackage(row) && (
                      <span className="admin-mp-cell-sub admin-mp-cell-sub--wrap">
                        {messages.admin_models_teams_note()}
                      </span>
                    )}
                  </>
                ) : (
                  <span className="admin-mp-cell-sub">—</span>
                )}
              </div>,
              <div key="mult" className="admin-mp-cell-stack">
                <span className="admin-mp-mono admin-mp-num">
                  {summarizeMultipliers(
                    row.effective_credit_multipliers,
                    row.default_multiplier
                  )}
                </span>
                <span className="admin-mp-cell-sub">
                  {row.credit_multipliers_override === null
                    ? messages.admin_models_code_default()
                    : messages.admin_models_admin_override()}
                </span>
              </div>,
              <div key="actions" className="admin-mp-row-actions">
                {showSaleControl && (
                  <Button
                    hierarchy={
                      canToggleSale && !row.purchasable ? "primary" : "secondary-gray"
                    }
                    isDisabled={!canToggleSale}
                    aria-label={
                      row.purchasable
                        ? messages.admin_models_take_code({
                            code: row.package_code,
                            version: row.version,
                          })
                        : messages.admin_models_put_code({
                            code: row.package_code,
                            version: row.version,
                          })
                    }
                    onPress={() => onTogglePurchasable(row, !row.purchasable)}
                  >
                    {row.purchasable
                      ? messages.admin_models_take()
                      : messages.admin_models_put()}
                  </Button>
                )}
                {row.editable ? (
                  <Button
                    hierarchy="secondary-gray"
                    aria-label={messages.admin_models_edit_package({
                      code: row.package_code,
                      version: row.version,
                    })}
                    onPress={() => onEditMultiplier(row)}
                  >
                    {messages.admin_models_edit()}
                  </Button>
                ) : (
                  <span className="admin-mp-wash-tag">
                    {messages.admin_models_read_only()}
                  </span>
                )}
              </div>,
            ],
          };
        })}
      />
    </section>
  );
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
    ["free", messages.admin_models_free()],
    ["comma_personal", messages.admin_models_personal()],
    ["comma_plus", "Plus"],
    ["comma_pro", "Pro"],
    ["comma_ultra", "Ultra"],
    ["team", messages.admin_models_team()],
    ["cft", "CFT"],
  ];
  return (
    <>
      <AdminSection title={messages.admin_models_simulation()}>
        <form
          className="admin-model-form admin-mp-preview-form"
          onSubmit={submit}
          onChange={() => {
            setPending(false);
            run(model.clearPreview);
          }}
        >
          <div className="admin-mp-field-grid">
            <NativeField label={messages.admin_models_plan()}>
              <select name="plan">
                {plans.map(([key, label]) => (
                  <option key={key} value={key}>
                    {label}
                  </option>
                ))}
              </select>
            </NativeField>
            <NativeField label={messages.admin_models_logical()}>
              <input
                defaultValue={initialModel}
                name="model"
                list="resolution-models"
                placeholder={messages.admin_models_example({
                  model: "claude-sonnet-4-6",
                })}
                required
              />
            </NativeField>
          </div>
          <datalist id="resolution-models">
            {catalog.map((item) => (
              <option key={item.logical_model_id} value={item.logical_model_id}>
                {item.name}
              </option>
            ))}
          </datalist>
          <div className="admin-mp-form-footer">
            <Button type="submit">{messages.admin_models_run_preview()}</Button>
          </div>
        </form>
      </AdminSection>
      {preview.error && (
        <AdminState
          title={messages.admin_models_preview_failed()}
          message={preview.error}
          tone="error"
        />
      )}
      {pending && !preview.data && !preview.error && (
        <AdminState title={messages.admin_models_resolving()} />
      )}
      {preview.data && <ResolutionResult result={preview.data} />}
    </>
  );
}

function ResolutionResult({ result }: { result: Resolution }) {
  return (
    <>
      <AdminSection title={messages.admin_models_result()}>
        <DetailList
          items={[
            {
              label: messages.admin_models_logical(),
              value: <code className="admin-mp-mono">{result.logical_model_id}</code>,
            },
            {
              label: messages.admin_models_plan(),
              value: <span className="admin-mp-mono">{result.plan_code}</span>,
            },
            {
              label: messages.admin_models_policy(),
              value: <StatusBadge status={result.allowed ? "allowed" : "restricted"} />,
            },
            {
              label: messages.admin_models_admission(),
              value: (
                <StatusBadge status={result.admitted ? "admitted" : "unavailable"} />
              ),
            },
            {
              label: messages.admin_models_multiplier(),
              value: (
                <span className="admin-mp-mono admin-mp-num">
                  {result.credit_multiplier}×
                </span>
              ),
            },
          ]}
        />
      </AdminSection>
      <Prices prices={result.prices} />
      <AdminSection title={messages.admin_models_chain()}>
        {result.provider_chain.length ? (
          result.provider_chain.map((route, idx) => (
            <AdminRow
              key={route.key_id}
              title={
                <span className="admin-mp-route-title">
                  <span className="admin-mp-route-rank">#{idx + 1}</span>
                  <span>{route.source}</span>
                </span>
              }
              description={<span className="admin-mp-mono">{route.request_model}</span>}
            >
              <div className="admin-mp-route-end">
                <span className="admin-mp-wash-tag">{route.protocol}</span>
                <span className="admin-mp-muted admin-mp-mono">
                  {route.provider}/{route.sku}
                </span>
              </div>
            </AdminRow>
          ))
        ) : (
          <AdminRow title={messages.admin_models_none_serving()} />
        )}
      </AdminSection>
    </>
  );
}
