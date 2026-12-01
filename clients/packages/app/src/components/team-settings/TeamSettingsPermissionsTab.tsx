// Settings › Team Workspace › Permissions: what each role of the org may do (the viewer's own column as the server
// says it now), and the org model policy. An owner or admin edits the policy here: which models members may use, and
// the default Router and Task models, saved together with `teamAdmin.updateModels`. A member reads only that owners
// and admins set it (the server sends a member no policy).
import {
  useCall,
  useTopic,
  type CatalogModel,
  type TeamAdminCapabilities,
  type TeamAdminModelOption,
  type TeamAdminModelPolicy,
  type TeamOrgRole,
} from "@comma/core-client";
import { Button } from "@comma/ui/components/Button";
import {
  CheckLargeIcon,
  MinusIcon,
  MoreHorizontalIcon,
  PlusSmallIcon,
} from "@comma/ui/components/icons";
import { ModelVendorIcon } from "@comma/ui/components/model-icons/ModelVendorIcon";
import { ModelPicker, type ModelPickerModel } from "@comma/ui/components/model-picker";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { toast } from "@comma/ui/components/toast";
import { cx } from "@comma/ui/components/utils";
import { useMemo, useState } from "react";
import { CommaProductMark } from "../CommaProductMark";
import {
  allowsPaid,
  catalogChoice,
  chooseScope,
  choiceModel,
  draftOf,
  optionKey,
  policyChanges,
  policyProblems,
  togglePaid,
  type ModelPolicyDraft,
} from "./teamModelPolicyDraft";
import {
  consoleSection,
  factItem,
  formatCount,
  roleLabel,
  teamCategoryIds,
  teamStateSections,
  type Messages,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

const modelLabel = (m: Messages, option: TeamAdminModelOption | null) =>
  option
    ? (option.label ?? option.key ?? m.team_settings_none())
    : m.team_settings_platform_default();

/** What a refused policy save says, by the server's code. */
export function modelPolicySaveError(m: Messages, code: string | undefined): string {
  switch (code) {
    case "default_model_not_allowed":
      return m.team_settings_models_default_refused();
    case "invalid_model_settings":
      return m.team_settings_models_invalid();
    case "models_unavailable":
      return m.team_settings_models_unavailable();
    case "insufficient_role":
    case "forbidden":
      return m.team_settings_save_forbidden();
    default:
      return m.team_settings_save_failed();
  }
}

const codeOf = (error: unknown) =>
  typeof error === "object" && error !== null && "code" in error
    ? String((error as { code: unknown }).code)
    : undefined;

const roles: TeamOrgRole[] = ["owner", "admin", "member"];

/** A cell of the role table: a check or a dash, read out as its word. */
function RoleMark({ yes, label }: { yes: boolean; label: string }) {
  return (
    <span className="inline-flex" data-slot="role-mark">
      {yes ? (
        <CheckLargeIcon aria-hidden className="size-4 text-fg-success-primary" />
      ) : (
        <MinusIcon aria-hidden className="size-4 text-fg-quaternary" />
      )}
      <span className="sr-only">{label}</span>
    </span>
  );
}

/**
 * The org's roles side by side. Each row names a capability and the roles that have it; the viewer's column shows
 * what the server says their role may do now.
 */
function RoleMatrix({
  m,
  role,
  capabilities,
}: {
  m: Messages;
  role: TeamOrgRole;
  capabilities: TeamAdminCapabilities;
}) {
  const rows: { id: string; label: string; roles: TeamOrgRole[]; live?: boolean }[] = [
    {
      id: "read",
      label: m.team_settings_cap_read_org(),
      roles: ["owner", "admin", "member"],
    },
    {
      id: "update",
      label: m.team_settings_can_update_org(),
      roles: ["owner", "admin"],
      live: capabilities.can_update_org,
    },
    {
      id: "members",
      label: m.team_settings_can_manage_members(),
      roles: ["owner", "admin"],
      live: capabilities.can_manage_members,
    },
    {
      id: "admins",
      label: m.team_settings_cap_appoint_admins(),
      roles: ["owner"],
    },
    {
      id: "models",
      label: m.team_settings_can_manage_models(),
      roles: ["owner", "admin"],
      live: capabilities.can_manage_models,
    },
    {
      id: "leave",
      label: m.team_settings_can_leave_org(),
      roles: ["owner", "admin", "member"],
      live: capabilities.can_leave_org,
    },
  ];
  return (
    <table className="mx-xs w-[calc(100%-2*var(--spacing-xs))] table-fixed border-collapse text-sm">
      <thead>
        <tr>
          <th
            className="w-[46%] pb-sm text-left font-normal text-quaternary"
            scope="col"
          >
            <span className="sr-only">{m.team_settings_capabilities()}</span>
          </th>
          {roles.map((entry) => (
            <th
              className={cx(
                "pb-sm text-center",
                entry === role
                  ? "font-medium text-primary"
                  : "font-normal text-tertiary"
              )}
              key={entry}
              scope="col"
            >
              {entry === role
                ? m.team_settings_role_you({ role: roleLabel(m, entry) })
                : roleLabel(m, entry)}
            </th>
          ))}
        </tr>
      </thead>
      <tbody>
        {rows.map((row) => (
          <tr className="border-t-[0.5px] border-secondary" key={row.id}>
            <th
              className="py-xs pr-md text-left font-normal text-secondary"
              scope="row"
            >
              {row.label}
            </th>
            {roles.map((entry) => {
              const yes =
                entry === role && row.live !== undefined
                  ? row.live
                  : row.roles.includes(entry);
              return (
                <td className="py-xs" key={entry}>
                  <span className="flex justify-center">
                    <RoleMark
                      label={
                        yes ? m.team_settings_allowed() : m.team_settings_not_allowed()
                      }
                      yes={yes}
                    />
                  </span>
                </td>
              );
            })}
          </tr>
        ))}
      </tbody>
    </table>
  );
}

/** The catalog models a picker offers, each under its family, with its maker's mark. */
function pickerModel(
  option: TeamAdminModelOption,
  byId: ReadonlyMap<string, CatalogModel>,
  m: Messages
): ModelPickerModel {
  const model = byId.get(choiceModel(option) ?? "");
  return {
    id: optionKey(option),
    name: modelLabel(m, option),
    ...(model?.family ? { family: model.family } : {}),
    icon: <ModelVendorIcon vendor={model?.vendor ?? "other"} />,
    // A default is one of the allowed choices as it is: its effort is not chosen here.
    efforts: [],
  };
}

export function useTeamSettingsPermissionsTab(
  ctx: TeamSettingsContext,
  shown: boolean
): SettingsCategoryDefinition {
  const { m, locale } = ctx;
  const call = useCall();
  const overview = ctx.value?.overview;
  const policy = overview?.permissions.model_policy ?? null;
  const editable = !!policy && !!overview?.permissions.capabilities.can_manage_models;
  // The platform catalog, read only while an editor of the policy has this page open.
  const models = useTopic(
    shown && editable ? { topic: "models", prefer: ctx.workspace } : null
  ).value;
  const catalog = models?.catalog?.models;
  const byId = useMemo(
    () => new Map((catalog ?? []).map((model) => [model.id, model])),
    [catalog]
  );
  // The editor's changes; null while nothing is changed (the page then shows the stored policy as it is read).
  const [edit, setEdit] = useState<{
    policy: TeamAdminModelPolicy;
    draft: ModelPolicyDraft;
  } | null>(null);
  const [saving, setSaving] = useState(false);
  const [saveError, setSaveError] = useState<string>();

  const base = {
    id: teamCategoryIds.permissions,
    icon: "team-permissions" as const,
    label: m.team_settings_permissions(),
    keywords: [
      "permissions",
      "models",
      "policy",
      "roles",
      "权限",
      "模型",
      "策略",
      "角色",
    ],
  };
  const state = teamStateSections(ctx, "team.permissions");
  if (state || !overview) return { ...base, sections: state ?? [] };

  const { permissions, general } = overview;
  const caps = permissions.capabilities;

  const roleSection: SettingsPanelSection = {
    id: "team.permissions.roles",
    title: m.team_settings_roles(),
    ...(caps.is_sole_owner ? { description: m.team_settings_sole_owner_hint() } : {}),
    items: [
      {
        id: "team.permissions.matrix",
        title: m.team_settings_capabilities(),
        layout: "stack",
        content: <RoleMatrix capabilities={caps} m={m} role={permissions.my_role} />,
      },
    ],
  };

  const organization: SettingsPanelSection[] =
    permissions.department_count !== null || permissions.search_grant_count !== null
      ? [
          {
            id: "team.permissions.organization",
            title: m.team_settings_organization(),
            items: [
              factItem(
                "team.permissions.departments",
                m.team_settings_departments(),
                formatCount(locale, permissions.department_count ?? 0)
              ),
              factItem(
                "team.permissions.search-grants",
                m.team_settings_search_grants(),
                formatCount(locale, permissions.search_grant_count ?? 0)
              ),
            ],
          },
        ]
      : [];
  const consoleRows = consoleSection(
    ctx,
    "team.permissions",
    general.cft_dashboard_url
  );

  // A member, or a policy the viewer may not change: what it is, read-only.
  if (!policy || !editable) {
    const allowedModels = policy?.allowed_models ?? [];
    const policySection: SettingsPanelSection = policy
      ? {
          id: "team.permissions.models",
          title: m.team_settings_model_policy(),
          items: [
            factItem(
              "team.permissions.models.allowed",
              m.team_settings_allowed_models(),
              allowedModels.length === 0
                ? m.team_settings_all_models()
                : m.team_settings_models_count({
                    count: formatCount(locale, allowedModels.length),
                  }),
              allowedModels.length > 0
                ? {
                    description: allowedModels
                      .map((option) => modelLabel(m, option))
                      .join(", "),
                  }
                : {}
            ),
            factItem(
              "team.permissions.models.router",
              m.team_settings_default_router_model(),
              modelLabel(m, policy.default_router_model)
            ),
            factItem(
              "team.permissions.models.task",
              m.team_settings_default_task_model(),
              modelLabel(m, policy.default_task_model)
            ),
          ],
        }
      : {
          id: "team.permissions.models",
          title: m.team_settings_model_policy(),
          items: [
            {
              id: "team.permissions.models.hidden",
              title: m.team_settings_model_policy_hidden(),
              description: m.team_settings_model_policy_hidden_hint(),
            },
          ],
        };
    return {
      ...base,
      sections: [roleSection, policySection, ...organization, ...consoleRows],
    };
  }

  // Edits made against an older read of the policy are dropped once a newer one arrives.
  const current = edit && edit.policy === policy ? edit.draft : draftOf(policy);
  const changes = policyChanges(policy, current);
  const problems = policyProblems(current);
  const blocked = problems.emptyList || problems.router || problems.task;
  const change = (next: (draft: ModelPolicyDraft) => ModelPolicyDraft) => {
    setSaveError(undefined);
    setEdit({ policy, draft: next(current) });
  };
  const reset = () => {
    setSaveError(undefined);
    setEdit(null);
  };
  const save = async () => {
    if (!changes || blocked) return;
    setSaving(true);
    setSaveError(undefined);
    try {
      await call("teamAdmin.updateModels", { workspace: ctx.workspace, ...changes });
      setEdit(null);
      toast.success(m.team_settings_models_saved());
    } catch (failure) {
      setSaveError(modelPolicySaveError(m, codeOf(failure)));
    } finally {
      setSaving(false);
    }
  };

  const catalogLoading = !models || (!models.catalog && !models.error);
  const listedModels = new Set(
    current.allowed.map(choiceModel).filter((id): id is string => id !== undefined)
  );
  const addable: ModelPickerModel[] = (catalog ?? [])
    .filter((model) => !listedModels.has(model.id))
    .map((model) => pickerModel(catalogChoice(model), byId, m));
  const pickerLabels = {
    models: m.settings_providers_picker_models(),
    search: m.settings_providers_picker_search(),
    noMatch: m.settings_providers_picker_no_match(),
    effort: m.settings_providers_picker_effort(),
    defaultEffort: m.settings_providers_picker_default_effort(),
    account: m.settings_providers_picker_account(),
    auto: m.settings_providers_picker_auto(),
    autoNote: m.settings_providers_picker_auto_note(),
    allowPaid: m.settings_providers_allow_paid(),
    allowPaidHint: m.settings_providers_allow_paid_on(),
  };

  const allowedRow = (option: TeamAdminModelOption): SettingsPanelItem => {
    const model = byId.get(choiceModel(option) ?? "");
    const paid = allowsPaid(option);
    const label = modelLabel(m, option);
    const notes = [
      paid ? m.team_settings_model_paid() : m.team_settings_model_subscription(),
      ...(catalog && !model ? [m.team_settings_model_outside_catalog()] : []),
    ];
    return {
      id: `team.permissions.models.allowed.${optionKey(option)}`,
      title: label,
      density: "dense",
      icon: <ModelVendorIcon vendor={model?.vendor ?? "other"} />,
      description: notes.join(" · "),
      control: {
        type: "menu",
        label: m.team_settings_model_actions({ model: label }),
        icon: <MoreHorizontalIcon className="size-4" />,
        items: [
          ...(choiceModel(option)
            ? [
                {
                  id: "paid",
                  label: paid
                    ? m.team_settings_model_subscription_only()
                    : m.team_settings_model_allow_paid(),
                  onPress: () => change((draft) => togglePaid(draft, option, !paid)),
                },
              ]
            : []),
          {
            id: "remove",
            label: m.common_remove(),
            tone: "destructive" as const,
            onPress: () =>
              change((draft) => ({
                ...draft,
                allowed: draft.allowed.filter(
                  (entry) => optionKey(entry) !== optionKey(option)
                ),
              })),
          },
        ],
      },
    };
  };

  const scopeSection: SettingsPanelSection = {
    id: "team.permissions.models",
    title: m.team_settings_model_policy(),
    description: current.all
      ? m.team_settings_models_scope_all_hint()
      : m.team_settings_models_scope_list_hint(),
    items: [
      {
        id: "team.permissions.models.scope",
        title: m.team_settings_allowed_models(),
        control: {
          type: "segmented",
          value: current.all ? "all" : "list",
          items: [
            { id: "all", label: m.team_settings_models_scope_all() },
            { id: "list", label: m.team_settings_models_scope_list() },
          ],
          onChange: (id) => change((draft) => chooseScope(draft, id === "all")),
        },
      },
      ...(current.all ? [] : current.allowed.map(allowedRow)),
      ...(current.all
        ? []
        : [
            {
              id: "team.permissions.models.add",
              title: current.allowed.length
                ? m.team_settings_models_count({
                    count: formatCount(locale, current.allowed.length),
                  })
                : m.team_settings_models_none_chosen(),
              ...(problems.emptyList
                ? { description: m.team_settings_models_empty() }
                : {}),
              density: "dense" as const,
              controlLeading: (
                <ModelPicker
                  builtin={{
                    label: catalogLoading
                      ? m.team_settings_models_catalog_loading()
                      : m.team_settings_models_add(),
                    icon: <PlusSmallIcon className="size-4 shrink-0 text-tertiary" />,
                  }}
                  chooseAccount={false}
                  closeOnPick
                  disabled={!catalog || addable.length === 0}
                  labels={pickerLabels}
                  label={m.team_settings_models_add()}
                  models={addable}
                  offerBuiltin={false}
                  onChange={(next) => {
                    const model = byId.get(next.model?.replace(/^catalog:/, "") ?? "");
                    if (model)
                      change((draft) => ({
                        ...draft,
                        allowed: [...draft.allowed, catalogChoice(model)],
                      }));
                  }}
                  accountsFor={() => []}
                  value={{ model: null, effort: null, profile: null, allowPaid: false }}
                />
              ),
              ...(models?.error && !catalog
                ? { errorMessage: m.team_settings_models_catalog_failed() }
                : {}),
            },
          ]),
    ],
  };

  // A default may be any allowed choice; with every model allowed, any catalog model.
  const defaultOptions: TeamAdminModelOption[] = current.all
    ? (catalog ?? []).map((model) => catalogChoice(model))
    : current.allowed;
  const defaultRow = (
    id: "router" | "task",
    title: string,
    hint: string,
    value: TeamAdminModelOption | null,
    outside: boolean
  ): SettingsPanelItem => {
    const options = defaultOptions.map((option) => pickerModel(option, byId, m));
    // The stored default stays on show even where the list no longer offers it.
    const valueModel =
      value && !options.some((option) => option.id === optionKey(value))
        ? byId.get(choiceModel(value) ?? "")
        : undefined;
    return {
      id: `team.permissions.models.${id}`,
      title,
      description: hint,
      ...(outside
        ? {
            errorMessage: m.team_settings_default_not_allowed({
              model: modelLabel(m, value),
            }),
          }
        : {}),
      controlLeading: (
        <ModelPicker
          accountsFor={() => []}
          builtin={{
            label: m.team_settings_platform_default(),
            icon: <CommaProductMark className="size-4 shrink-0" />,
          }}
          chooseAccount={false}
          {...(value
            ? {
                currentLabel: modelLabel(m, value),
                currentIcon: <ModelVendorIcon vendor={valueModel?.vendor ?? "other"} />,
              }
            : {})}
          disabled={saving}
          label={title}
          labels={pickerLabels}
          models={options}
          onChange={(next) => {
            const picked =
              next.model === null
                ? null
                : (defaultOptions.find((option) => optionKey(option) === next.model) ??
                  null);
            change((draft) => ({ ...draft, [id]: picked }));
          }}
          value={{
            model: value ? optionKey(value) : null,
            effort: null,
            profile: null,
            allowPaid: false,
          }}
        />
      ),
    };
  };

  const defaultsSection: SettingsPanelSection = {
    id: "team.permissions.defaults",
    title: m.team_settings_default_models(),
    items: [
      defaultRow(
        "router",
        m.team_settings_default_router_model(),
        m.team_settings_default_router_hint(),
        current.router,
        problems.router
      ),
      defaultRow(
        "task",
        m.team_settings_default_task_model(),
        m.team_settings_default_task_hint(),
        current.task,
        problems.task
      ),
      ...(changes || saveError
        ? [
            {
              id: "team.permissions.models.save",
              title: m.team_settings_unsaved(),
              description: m.team_settings_unsaved_hint(),
              ...(saveError ? { errorMessage: saveError } : {}),
              controlLeading: (
                <>
                  <Button
                    hierarchy="secondary-gray"
                    isDisabled={saving}
                    onPress={reset}
                    size="sm"
                  >
                    {m.team_settings_reset()}
                  </Button>
                  <Button
                    hierarchy="primary"
                    isDisabled={saving || blocked || !changes}
                    onPress={() => void save()}
                    size="sm"
                  >
                    {m.settings_profile_save()}
                  </Button>
                </>
              ),
            },
          ]
        : []),
    ],
  };

  return {
    ...base,
    sections: [
      roleSection,
      scopeSection,
      defaultsSection,
      ...organization,
      ...consoleRows,
    ],
  };
}
