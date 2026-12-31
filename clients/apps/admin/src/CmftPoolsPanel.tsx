import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import { MoreHorizontalIcon, PlusIcon, SearchIcon } from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
} from "@comma/ui/components/menu";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { useMemo, useState } from "react";
import type {
  CmftProject,
  CmftSubscriptionAccount,
  CmftSubscriptionPool,
} from "./adminApi";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import { AdminState } from "./adminUi";
import type { CmftModel } from "./CmftModel";
import {
  accountHasIssue,
  accountStatusSortKey,
  computeQuotaCompactGroup,
  unassignedAccountNeedsRotate,
} from "./cmftQuota";
import {
  AccountQuotaDisplay,
  AddAccountDialog,
  AssignSwarmDialog,
  ManagePoolsDialog,
  ProviderBrandMark,
  RotateCredentialDialog,
  authKindShortLabel,
  computeNowMs,
  providerDisplayName,
  swarmMachineOptionsOf,
} from "./CmftShared";
import { useCommaMessages } from "@comma/i18n/react";

type AccountStatusFilter = "all" | "available" | "assigned" | "attention";

type AccountModalState =
  | { readonly kind: "add" }
  | { readonly kind: "assign"; readonly account: CmftSubscriptionAccount }
  | { readonly kind: "rotate"; readonly account: CmftSubscriptionAccount }
  | { readonly kind: "manage-pools" }
  | undefined;

const emptyPools: ReadonlyArray<CmftSubscriptionPool> = [];
const emptyAccounts: ReadonlyArray<CmftSubscriptionAccount> = [];
const emptyProjects: ReadonlyArray<CmftProject> = [];

function normalizeProvider(provider: string): string {
  const lower = provider.trim().toLowerCase();
  return lower === "google" ? "gemini" : lower;
}

/**
 * Default inventory order tailored for daily inspection and account swapping:
 * 1. Attention / disabled / low-quota accounts first (most urgent at top)
 * 2. Available (unassigned & healthy) accounts second
 * 3. Assigned healthy accounts third (tightest remaining quota first)
 */
function inventoryPriorityRank(
  account: CmftSubscriptionAccount,
  nowMs: number
): readonly [number, number, number] {
  const issue = accountHasIssue(account, nowMs);
  const [statusRank, lowLeft] = accountStatusSortKey(account, nowMs);
  if (issue) return [0, statusRank, lowLeft];
  if (!account.sandbox_id) return [1, statusRank, lowLeft];
  return [2, statusRank, lowLeft];
}

export function CmftPoolsPanel({ model }: { model: CmftModel }) {
  const messages = useCommaMessages();
  const run = useAdminCommand();
  const { pools: poolsState, projects: projectsState } = useAdminState(model.state);
  const [search, setSearch] = useState("");
  const [providerFilter, setProviderFilter] = useState("all");
  const [statusFilter, setStatusFilter] = useState<AccountStatusFilter>("all");
  const [modal, setModal] = useState<AccountModalState>(undefined);

  const pools = poolsState.status === "ready" ? poolsState.pools : emptyPools;
  const allAccounts =
    poolsState.status === "ready" ? poolsState.accounts : emptyAccounts;
  const loadedAtMs = poolsState.status === "ready" ? poolsState.loadedAtMs : 0;
  const nowMs = useMemo(
    () => computeNowMs(allAccounts, loadedAtMs),
    [allAccounts, loadedAtMs]
  );

  const projects =
    projectsState.status === "ready" ? projectsState.projects : emptyProjects;

  const swarmOptions = useMemo(() => swarmMachineOptionsOf(projects), [projects]);

  const projectBySandboxId = useMemo(() => {
    const map = new Map<string, CmftProject>();
    for (const project of projects) {
      for (const sandbox of project.sandboxes) {
        map.set(sandbox.id, project);
      }
    }
    return map;
  }, [projects]);

  const projectById = useMemo(
    () => new Map(projects.map((project) => [project.project_id, project])),
    [projects]
  );

  const providerOptions = useMemo(() => {
    const seen = new Set<string>(["anthropic", "openai", "gemini"]);
    for (const account of allAccounts) {
      const key = normalizeProvider(account.provider);
      if (key) seen.add(key);
    }
    return [...seen].map((id) => ({
      id,
      label: providerDisplayName(id, messages),
    }));
  }, [allAccounts, messages]);

  const visibleAccounts = useMemo(() => {
    const needle = search.trim().toLowerCase();
    return allAccounts
      .filter((account) => {
        if (
          providerFilter !== "all" &&
          normalizeProvider(account.provider) !== providerFilter
        ) {
          return false;
        }
        const issue = accountHasIssue(account, nowMs);
        if (statusFilter === "available" && (Boolean(account.sandbox_id) || issue)) {
          return false;
        }
        if (statusFilter === "assigned" && !account.sandbox_id) {
          return false;
        }
        if (statusFilter === "attention" && !issue) {
          return false;
        }
        if (needle) {
          const project =
            (account.sandbox_id
              ? projectBySandboxId.get(account.sandbox_id)
              : undefined) ??
            (account.project_id ? projectById.get(account.project_id) : undefined);
          const matched = [
            account.label,
            account.provider,
            providerDisplayName(account.provider, messages),
            account.sandbox_name,
            project?.project_name,
            project?.org_name,
          ].some((value) => value?.toLowerCase().includes(needle));
          if (!matched) return false;
        }
        return true;
      })
      .toSorted((a, b) => {
        const [a0, a1, a2] = inventoryPriorityRank(a, nowMs);
        const [b0, b1, b2] = inventoryPriorityRank(b, nowMs);
        if (a0 !== b0) return a0 - b0;
        if (a1 !== b1) return a1 - b1;
        if (a2 !== b2) return a2 - b2;
        return a.label.localeCompare(b.label);
      });
  }, [
    allAccounts,
    messages,
    nowMs,
    projectById,
    projectBySandboxId,
    providerFilter,
    search,
    statusFilter,
  ]);

  const compactGroup = useMemo(
    () => computeQuotaCompactGroup(visibleAccounts, nowMs),
    [visibleAccounts, nowMs]
  );

  if (poolsState.status === "loading") {
    return <AdminState title={messages.admin_cmft_pools_loading()} />;
  }
  if (poolsState.status === "error") {
    return (
      <AdminState
        message={poolsState.message}
        onAction={() => run(model.refresh)}
        title={messages.admin_cmft_pools_load_error()}
        tone="error"
      />
    );
  }

  return (
    <div className="cmft-tab-stack" data-testid="cmft-pools-panel">
      <div className="admin-table-card admin-table-card--flow">
        <div className="admin-table-card-header cmft-table-header">
          <div className="admin-filter-form">
            <InputField
              aria-label={messages.admin_cmft_search_accounts()}
              className="admin-filter-input"
              fieldSize="sm"
              leadingIcon={<SearchIcon />}
              onChange={(event) => setSearch(event.target.value)}
              placeholder={messages.admin_cmft_search_accounts_placeholder()}
              type="search"
              value={search}
            />
            <Dropdown
              ariaLabel={messages.admin_cmft_account_provider()}
              className="cmft-accounts-filter-dropdown"
              items={[
                { id: "all", label: messages.admin_cmft_filter_provider_all() },
                ...providerOptions,
              ]}
              onChange={setProviderFilter}
              size="sm"
              value={providerFilter}
            />
            <Dropdown
              ariaLabel={messages.admin_cmft_col_enabled()}
              className="cmft-accounts-filter-dropdown"
              items={[
                { id: "all", label: messages.admin_cmft_filter_status_all() },
                {
                  id: "available",
                  label: messages.admin_cmft_filter_status_available(),
                },
                { id: "assigned", label: messages.admin_cmft_filter_status_assigned() },
                {
                  id: "attention",
                  label: messages.admin_cmft_filter_status_attention(),
                },
              ]}
              onChange={(value) => setStatusFilter(value as AccountStatusFilter)}
              size="sm"
              value={statusFilter}
            />
          </div>

          <div className="cmft-accounts-toolbar-actions">
            <Button
              hierarchy="primary"
              iconLeading={<PlusIcon />}
              onPress={() => setModal({ kind: "add" })}
              size="medium"
            >
              {messages.admin_cmft_add_account()}
            </Button>

            <MenuTrigger>
              <Button
                aria-label={messages.admin_cmft_more_actions()}
                hierarchy="tertiary-gray"
                iconLeading={<MoreHorizontalIcon />}
                iconOnly
                size="medium"
              />
              <MenuPopover placement="bottom end">
                <Menu
                  aria-label={messages.admin_cmft_more_actions()}
                  onAction={(key) => {
                    if (key === "manage-pools") setModal({ kind: "manage-pools" });
                  }}
                >
                  <MenuItem id="manage-pools">
                    {messages.admin_cmft_manage_pools()}
                  </MenuItem>
                </Menu>
              </MenuPopover>
            </MenuTrigger>
          </div>
        </div>

        {visibleAccounts.length === 0 ? (
          <AdminState
            message={messages.admin_cmft_accounts_empty_body()}
            title={messages.admin_cmft_accounts_empty()}
          />
        ) : (
          <ScrollArea
            className="admin-table-scroll"
            contentClassName="admin-table-content"
            edgeEffect="none"
            orientation="both"
            scrollbarVisibility="hover"
            viewportClassName="admin-table-viewport"
          >
            <table
              aria-label={messages.admin_cmft_accounts_title()}
              className="admin-data-table cmft-accounts-table"
            >
              <thead>
                <tr>
                  <th scope="col">{messages.admin_cmft_col_account()}</th>
                  <th scope="col">{messages.admin_cmft_col_quota_health()}</th>
                  <th scope="col">{messages.admin_cmft_col_assigned_swarm()}</th>
                  <th aria-label={messages.admin_cmft_more_actions()} scope="col" />
                </tr>
              </thead>
              <tbody>
                {visibleAccounts.map((account) => {
                  const assignedProject =
                    (account.sandbox_id
                      ? projectBySandboxId.get(account.sandbox_id)
                      : undefined) ??
                    (account.project_id
                      ? projectById.get(account.project_id)
                      : undefined);

                  return (
                    <tr key={account.id}>
                      <th aria-label={account.label} scope="row">
                        <div className="cmft-account-cell">
                          <ProviderBrandMark account={account} />
                          <div className="cmft-account-cell-copy">
                            <div className="cmft-account-title-row">
                              <strong
                                className="cmft-account-label"
                                title={account.label}
                              >
                                {account.label}
                              </strong>
                              <span className="cmft-type-tag">
                                {authKindShortLabel(account.auth_kind)}
                              </span>
                              {!account.enabled ? (
                                <span className="cmft-type-tag cmft-type-tag--muted">
                                  {messages.admin_cmft_disabled()}
                                </span>
                              ) : null}
                            </div>
                          </div>
                        </div>
                      </th>

                      <td>
                        <div className="cmft-quota-cell">
                          <AccountQuotaDisplay
                            account={account}
                            compactGroup={compactGroup}
                            nowMs={nowMs}
                          />
                          {account.last_error ? (
                            <span className="cmft-account-error-line">
                              {account.last_error}
                            </span>
                          ) : null}
                        </div>
                      </td>

                      <td>
                        {account.sandbox_id ? (
                          assignedProject ? (
                            <button
                              className="cmft-swarm-link"
                              onClick={() =>
                                run(
                                  model.openProjectFromAccounts(
                                    assignedProject.project_id
                                  )
                                )
                              }
                              type="button"
                            >
                              <strong>{assignedProject.project_name}</strong>
                              <span>{assignedProject.org_name}</span>
                            </button>
                          ) : (
                            <span className="cmft-cell-sub">
                              {account.sandbox_name || account.sandbox_id}
                            </span>
                          )
                        ) : unassignedAccountNeedsRotate(account, nowMs) ? (
                          <Button
                            hierarchy="secondary-gray"
                            onPress={() => setModal({ account, kind: "rotate" })}
                            size="medium"
                          >
                            {messages.admin_cmft_rotate_short()}
                          </Button>
                        ) : (
                          <Button
                            hierarchy="secondary-gray"
                            isDisabled={swarmOptions.length === 0}
                            onPress={() => setModal({ account, kind: "assign" })}
                            size="medium"
                          >
                            {messages.admin_cmft_assign()}
                          </Button>
                        )}
                      </td>

                      <td className="admin-row-action-cell">
                        <MenuTrigger>
                          <Button
                            aria-label={messages.admin_cmft_more_actions()}
                            hierarchy="tertiary-gray"
                            iconLeading={<MoreHorizontalIcon />}
                            iconOnly
                            size="medium"
                          />
                          <MenuPopover placement="bottom end">
                            <Menu
                              aria-label={messages.admin_cmft_more_actions()}
                              onAction={(key) => {
                                if (key === "refresh") {
                                  run(model.requestRefreshAccount(account));
                                }
                                if (key === "rotate") {
                                  setModal({ account, kind: "rotate" });
                                }
                                if (key === "assign") {
                                  setModal({ account, kind: "assign" });
                                }
                                if (key === "toggle") {
                                  run(
                                    model.requestSetAccountEnabled(
                                      account,
                                      !account.enabled
                                    )
                                  );
                                }
                                if (key === "unassign") {
                                  run(
                                    model.requestAssignAccount(account, null, () => {})
                                  );
                                }
                                if (key === "delete") {
                                  run(model.requestDeleteAccount(account));
                                }
                              }}
                            >
                              {account.sandbox_id ? (
                                <MenuItem id="refresh">
                                  {messages.admin_cmft_refresh_quota()}
                                </MenuItem>
                              ) : null}
                              <MenuItem id="rotate">
                                {messages.admin_cmft_rotate()}
                              </MenuItem>
                              <MenuItem
                                id="assign"
                                isDisabled={
                                  !account.sandbox_id && swarmOptions.length === 0
                                }
                              >
                                {account.sandbox_id
                                  ? messages.admin_cmft_reassign()
                                  : messages.admin_cmft_assign()}
                              </MenuItem>
                              <MenuItem id="toggle">
                                {account.enabled
                                  ? messages.admin_cmft_disable()
                                  : messages.admin_cmft_enable()}
                              </MenuItem>
                              {account.sandbox_id ? (
                                <MenuItem id="unassign">
                                  {messages.admin_cmft_unassign()}
                                </MenuItem>
                              ) : null}
                              <MenuSeparator />
                              <MenuItem id="delete" tone="destructive">
                                {messages.admin_cmft_account_delete()}
                              </MenuItem>
                            </Menu>
                          </MenuPopover>
                        </MenuTrigger>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </ScrollArea>
        )}
      </div>

      {modal?.kind === "add" ? (
        <AddAccountDialog
          isOpen
          model={model}
          onClose={() => setModal(undefined)}
          pools={pools}
          swarmOptions={swarmOptions}
        />
      ) : null}

      {modal?.kind === "assign" ? (
        <AssignSwarmDialog
          account={modal.account}
          isOpen
          model={model}
          onClose={() => setModal(undefined)}
          swarmOptions={swarmOptions}
        />
      ) : null}

      {modal?.kind === "rotate" ? (
        <RotateCredentialDialog
          account={modal.account}
          isOpen
          model={model}
          onClose={() => setModal(undefined)}
        />
      ) : null}

      {modal?.kind === "manage-pools" ? (
        <ManagePoolsDialog
          isOpen
          model={model}
          onClose={() => setModal(undefined)}
          pools={pools}
        />
      ) : null}
    </div>
  );
}
