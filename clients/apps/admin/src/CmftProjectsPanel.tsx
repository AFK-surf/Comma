import { Badge } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import {
  CheckIcon,
  ChevronDownSmallIcon,
  ChevronRightSmallIcon,
  MoreHorizontalIcon,
  PlusIcon,
  ReloadIcon,
  SearchIcon,
} from "@comma/ui/components/icons";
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
  CmftSandbox,
  CmftSandboxAction,
  CmftSubscriptionAccount,
  CmftSubscriptionPool,
} from "./adminApi";
import { confirmationOpen } from "./adminModel";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import {
  AdminDrawer,
  AdminState,
  CopyableId,
  DetailList,
  NativeField,
  StatusText,
  displayText,
  formatIso,
} from "./adminUi";
import type { CmftModel, CmftProjectsState } from "./CmftModel";
import { accountHasIssue, accountStatusSortKey } from "./cmftQuota";
import {
  AccountQuotaDisplay,
  AddAccountDialog,
  AssignExistingAccountDialog,
  ModePill,
  ProviderBrandMark,
  RotateCredentialDialog,
  authKindShortLabel,
  computeNowMs,
  primarySandboxOf,
  projectMachineStatus,
  singleMachineStatus,
  swarmMachineOptionsOf,
} from "./CmftShared";
import {
  RuntimeSourceTabs,
  RuntimeSummary,
  WorkspaceRuntimeCell,
  WorkspaceRuntimePanel,
  type RuntimeSource,
} from "./CmftWorkspacePanel";
import { messages } from "@comma/i18n";

const sandboxSizeOptions = ["small", "standard", "large", "xlarge"] as const;
const allOrgs = "__all__";
const noAccounts: ReadonlyArray<CmftSubscriptionAccount> = [];
const noPools: ReadonlyArray<CmftSubscriptionPool> = [];
const noProjects: ReadonlyArray<CmftProject> = [];

type DrawerModalState =
  | { readonly kind: "assign-existing"; readonly sandboxId: string }
  | { readonly kind: "add-account"; readonly sandboxId: string }
  | { readonly kind: "rotate"; readonly account: CmftSubscriptionAccount }
  | undefined;

function projectMatches(project: CmftProject, query: string): boolean {
  if (!query) return true;
  const needle = query.toLowerCase();
  return [
    project.project_name,
    project.project_slug,
    project.org_name,
    project.org_slug,
  ].some((value) => value?.toLowerCase().includes(needle));
}

function accountsForProject(
  project: CmftProject,
  accounts: ReadonlyArray<CmftSubscriptionAccount>
): ReadonlyArray<CmftSubscriptionAccount> {
  const sandboxIds = new Set(project.sandboxes.map((sandbox) => sandbox.id));
  return accounts.filter(
    (account) =>
      account.project_id === project.project_id ||
      (account.sandbox_id !== null && sandboxIds.has(account.sandbox_id))
  );
}

export function CmftProjectsPanel({ model }: { model: CmftModel }) {
  const run = useAdminCommand();
  const { orgFilter, pools, projectDetail, projects, search } = useAdminState(
    model.state
  );
  const isConfirmationOpen = useAdminState(model.confirmation.state, confirmationOpen);
  const [drawerModal, setDrawerModal] = useState<DrawerModalState>(undefined);

  const allProjects = projects.status === "ready" ? projects.projects : noProjects;
  const allAccounts = pools.status === "ready" ? pools.accounts : noAccounts;
  const allPools = pools.status === "ready" ? pools.pools : noPools;
  const loadedAtMs = pools.status === "ready" ? pools.loadedAtMs : 0;
  const nowMs = useMemo(
    () => computeNowMs(allAccounts, loadedAtMs),
    [allAccounts, loadedAtMs]
  );

  const orgs = useMemo(() => {
    const seen = new Map<string, string>();
    for (const project of allProjects) seen.set(project.org_id, project.org_name);
    // An Organization opened from Organizations stays choosable even when it has no Swarm.
    if (orgFilter && !seen.has(orgFilter)) seen.set(orgFilter, orgFilter);
    return [...seen];
  }, [allProjects, orgFilter]);

  const visibleProjects = useMemo(
    () =>
      allProjects.filter(
        (project) =>
          (!orgFilter || project.org_id === orgFilter) &&
          projectMatches(project, search.trim())
      ),
    [allProjects, orgFilter, search]
  );

  const swarmOptions = useMemo(() => swarmMachineOptionsOf(allProjects), [allProjects]);

  const openProject =
    projectDetail &&
    (projectDetail.detail ??
      allProjects.find((project) => project.project_id === projectDetail.projectId));

  const handleCloseDrawer = () => {
    setDrawerModal(undefined);
    run(model.closeProject);
  };

  return (
    <div className="cmft-tab-stack" data-testid="cmft-projects-panel">
      <div className="admin-table-card admin-table-card--flow">
        <div className="admin-table-card-header cmft-table-header">
          <div className="admin-filter-form">
            <InputField
              aria-label={messages.admin_cmft_search_projects()}
              className="admin-filter-input"
              fieldSize="sm"
              leadingIcon={<SearchIcon />}
              onChange={(event) => run(model.setSearch(event.target.value))}
              placeholder={messages.admin_cmft_search_placeholder()}
              type="search"
              value={search}
            />
            <Dropdown
              ariaLabel={messages.admin_cmft_col_org()}
              className="admin-filter-dropdown"
              items={[
                { id: allOrgs, label: messages.admin_cmft_filter_org_all() },
                ...orgs.map(([id, name]) => ({ id, label: name })),
              ]}
              onChange={(id) => run(model.setOrgFilter(id === allOrgs ? "" : id))}
              size="sm"
              value={orgFilter || allOrgs}
            />
          </div>
        </div>

        <SwarmsTable
          accounts={allAccounts}
          nowMs={nowMs}
          onRetry={() => run(model.refresh)}
          onSelect={(projectId) => run(model.openProject(projectId))}
          state={projects}
          visible={visibleProjects}
        />
      </div>

      {projectDetail ? (
        <AdminDrawer
          eyebrow={openProject?.org_name ?? messages.admin_cmft_drawer_eyebrow()}
          isDismissable={!drawerModal && !isConfirmationOpen}
          onClose={handleCloseDrawer}
          title={openProject?.project_name ?? projectDetail.projectId}
        >
          {projectDetail.error && !openProject ? (
            <AdminState
              message={projectDetail.error}
              onAction={() => run(model.openProject(projectDetail.projectId))}
              title={messages.admin_cmft_project_load_error()}
              tone="error"
            />
          ) : openProject ? (
            <SwarmDetailDrawerBody
              accounts={allAccounts}
              key={openProject.project_id}
              model={model}
              nowMs={nowMs}
              onOpenAddAccount={(sandboxId) =>
                setDrawerModal({ kind: "add-account", sandboxId })
              }
              onOpenAssignExisting={(sandboxId) =>
                setDrawerModal({ kind: "assign-existing", sandboxId })
              }
              onOpenRotate={(account) => setDrawerModal({ account, kind: "rotate" })}
              project={openProject}
            />
          ) : (
            <AdminState title={messages.admin_loading_details()} />
          )}
        </AdminDrawer>
      ) : null}

      {openProject && drawerModal?.kind === "assign-existing" ? (
        <AssignExistingAccountDialog
          accounts={allAccounts}
          isOpen
          model={model}
          nowMs={nowMs}
          onClose={() => setDrawerModal(undefined)}
          onSwitchToAdd={() =>
            setDrawerModal({ kind: "add-account", sandboxId: drawerModal.sandboxId })
          }
          sandboxId={drawerModal.sandboxId}
          swarmName={openProject.project_name}
        />
      ) : null}

      {openProject && drawerModal?.kind === "add-account" ? (
        <AddAccountDialog
          fixedTarget={{
            orgName: openProject.org_name,
            projectName: openProject.project_name,
            sandboxId: drawerModal.sandboxId,
          }}
          isOpen
          model={model}
          onClose={() => setDrawerModal(undefined)}
          pools={allPools}
          swarmOptions={swarmOptions}
        />
      ) : null}

      {drawerModal?.kind === "rotate" ? (
        <RotateCredentialDialog
          account={drawerModal.account}
          isOpen
          model={model}
          onClose={() => setDrawerModal(undefined)}
        />
      ) : null}
    </div>
  );
}

function SwarmsTable({
  accounts,
  nowMs,
  onRetry,
  onSelect,
  state,
  visible,
}: {
  accounts: ReadonlyArray<CmftSubscriptionAccount>;
  nowMs: number;
  onRetry: () => void;
  onSelect: (projectId: string) => void;
  state: CmftProjectsState;
  visible: ReadonlyArray<CmftProject>;
}) {
  if (state.status === "loading") {
    return <AdminState title={messages.admin_cmft_loading_projects()} />;
  }
  if (state.status === "error") {
    return (
      <AdminState
        message={state.message}
        onAction={onRetry}
        title={messages.admin_cmft_projects_load_error()}
        tone="error"
      />
    );
  }
  if (visible.length === 0) {
    return (
      <AdminState
        message={messages.admin_cmft_projects_empty_body()}
        title={messages.admin_cmft_projects_empty()}
      />
    );
  }

  return (
    <ScrollArea
      className="admin-table-scroll"
      contentClassName="admin-table-content"
      edgeEffect="none"
      orientation="both"
      scrollbarVisibility="hover"
      viewportClassName="admin-table-viewport"
    >
      <table
        aria-label={messages.admin_cmft_tab_projects()}
        className="admin-data-table cmft-swarms-table"
      >
        <thead>
          <tr>
            <th scope="col">{messages.admin_cmft_col_project()}</th>
            <th scope="col">{messages.admin_cmft_col_mode()}</th>
            <th scope="col">{messages.admin_cmft_col_machine()}</th>
            <th scope="col">{messages.admin_cmft_col_subscription()}</th>
            <th aria-label={messages.admin_manage()} scope="col" />
          </tr>
        </thead>
        <tbody>
          {visible.map((project) => {
            const machineStatus = projectMachineStatus(project.sandboxes);
            const assigned = accountsForProject(project, accounts).toSorted((a, b) => {
              const [ka0, ka1] = accountStatusSortKey(a, nowMs);
              const [kb0, kb1] = accountStatusSortKey(b, nowMs);
              if (ka0 !== kb0) return ka0 - kb0;
              if (ka1 !== kb1) return ka1 - kb1;
              return a.label.localeCompare(b.label);
            });
            const primaryAccount = assigned[0];
            const extraCount = assigned.length - 1;

            return (
              <tr
                className="admin-row-link"
                key={project.project_id}
                onClick={() => onSelect(project.project_id)}
              >
                <th aria-label={project.project_name} scope="row">
                  <div className="cmft-swarm-cell">
                    <strong title={project.project_name}>{project.project_name}</strong>
                    <span className="cmft-swarm-org">{project.org_name}</span>
                  </div>
                </th>
                <td>
                  <ModePill mode={project.execution_mode} />
                </td>
                <td>
                  {project.cmft_workspace ? (
                    <WorkspaceRuntimeCell workspace={project.cmft_workspace} />
                  ) : project.sandboxes.length > 0 ? (
                    <div className="cmft-runtime-cell">
                      <span className="cmft-runtime-name">
                        {messages.admin_cmft_runtime_managed()}
                      </span>
                      <div className="cmft-runtime-meta">
                        <StatusText color={machineStatus.color}>
                          {machineStatus.label}
                        </StatusText>
                        {project.sandboxes.length > 1 ? (
                          <span className="cmft-type-tag admin-tabular-value">
                            {messages.admin_cmft_machine_count_extra({
                              count: project.sandboxes.length,
                            })}
                          </span>
                        ) : null}
                      </div>
                    </div>
                  ) : (
                    <StatusText color={machineStatus.color}>
                      {machineStatus.label}
                    </StatusText>
                  )}
                </td>
                <td>
                  {primaryAccount ? (
                    <div className="cmft-table-sub-cell">
                      <div className="cmft-table-sub-account">
                        <ProviderBrandMark account={primaryAccount} />
                        <span
                          className="cmft-table-sub-label"
                          title={primaryAccount.label}
                        >
                          {primaryAccount.label}
                        </span>
                        {extraCount > 0 ? (
                          <span className="cmft-type-tag admin-tabular-value">
                            {messages.admin_cmft_accounts_extra({ count: extraCount })}
                          </span>
                        ) : null}
                      </div>
                      <AccountQuotaDisplay
                        account={primaryAccount}
                        compact
                        nowMs={nowMs}
                      />
                    </div>
                  ) : (
                    <span className="cmft-muted-cell">
                      {messages.admin_cmft_unassigned()}
                    </span>
                  )}
                </td>
                <td
                  className="admin-row-action-cell"
                  onClick={(event) => event.stopPropagation()}
                >
                  <Button
                    hierarchy="secondary-gray"
                    onPress={() => onSelect(project.project_id)}
                    size="medium"
                  >
                    {messages.admin_manage()}
                  </Button>
                </td>
              </tr>
            );
          })}
        </tbody>
      </table>
    </ScrollArea>
  );
}

function SwarmDetailDrawerBody({
  accounts,
  model,
  nowMs,
  onOpenAddAccount,
  onOpenAssignExisting,
  onOpenRotate,
  project,
}: {
  accounts: ReadonlyArray<CmftSubscriptionAccount>;
  model: CmftModel;
  nowMs: number;
  onOpenAddAccount: (sandboxId: string) => void;
  onOpenAssignExisting: (sandboxId: string) => void;
  onOpenRotate: (account: CmftSubscriptionAccount) => void;
  project: CmftProject;
}) {
  const run = useAdminCommand();
  const [showTechnical, setShowTechnical] = useState(false);
  const [showAddMachine, setShowAddMachine] = useState(false);
  const [machineSize, setMachineSize] = useState("standard");
  const [machineImage, setMachineImage] = useState("");
  const [forceChecked, setForceChecked] = useState(false);
  const workspace = project.cmft_workspace ?? null;
  const workspaceReady = workspace?.ready === true;
  const [runtimeSource, setRuntimeSource] = useState<RuntimeSource>(
    workspace ? "workspace" : "managed"
  );

  const isCmft = project.execution_mode === "cmft";
  const isCmftDegraded = isCmft && !project.ready_for_cmft;
  const assignedAccounts = useMemo(
    () => accountsForProject(project, accounts),
    [accounts, project]
  );
  const targetSandbox = primarySandboxOf(project);
  const hasOnlineMachine = project.sandboxes.some(
    (sandbox) =>
      sandbox.state.trim().toLowerCase() === "running" && sandbox.station_online
  );
  const hasEnabledAccount = assignedAccounts.some((account) => account.enabled);
  const hasHealthyAccount = assignedAccounts.some(
    (account) => account.enabled && !accountHasIssue(account, nowMs)
  );
  const step1Done = hasOnlineMachine || workspaceReady;
  const step2Done = workspaceReady || hasHealthyAccount;
  // A bound workspace that is not ready explains the gap unless a managed machine is already online.
  const workspaceBlocks = workspace !== null && !workspaceReady && !hasOnlineMachine;

  const step3Hint = (() => {
    if (project.ready_for_cmft) {
      return workspaceReady
        ? messages.admin_cmft_step3_ws_ready_hint()
        : messages.admin_cmft_step3_ready_hint();
    }
    if (workspaceBlocks) {
      return workspace.connected
        ? messages.admin_cmft_step3_ws_need_upgrade()
        : messages.admin_cmft_step3_ws_need_online();
    }
    if (project.sandboxes.length === 0) {
      return messages.admin_cmft_step3_need_machine();
    }
    if (!hasOnlineMachine) {
      return messages.admin_cmft_step3_need_online();
    }
    if (!hasEnabledAccount) {
      return messages.admin_cmft_step3_need_account();
    }
    return messages.admin_cmft_step3_need_sync();
  })();

  const cmftDegradedHint = (() => {
    if (workspaceBlocks) {
      return workspace.connected
        ? messages.admin_cmft_degraded_ws_upgrade()
        : messages.admin_cmft_degraded_ws_offline();
    }
    if (project.sandboxes.length === 0) {
      return messages.admin_cmft_degraded_need_machine();
    }
    if (!hasOnlineMachine) {
      return messages.admin_cmft_degraded_need_online();
    }
    if (!hasEnabledAccount) {
      return messages.admin_cmft_degraded_need_account();
    }
    return messages.admin_cmft_degraded_need_sync();
  })();

  return (
    <div className="cmft-detail-stack">
      {!isCmft ? (
        <section
          aria-label={messages.admin_cmft_setup_title()}
          className="cmft-setup-card"
          data-testid="cmft-guided-setup"
        >
          <div className="cmft-setup-header">
            <h3>{messages.admin_cmft_setup_title()}</h3>
            <div className="cmft-card-header-end">
              <Button
                aria-label={messages.admin_refresh()}
                hierarchy="tertiary-gray"
                iconLeading={<ReloadIcon />}
                iconOnly
                onPress={() => run(model.refresh)}
                size="medium"
              />
              <ModePill mode="cloud" />
            </div>
          </div>

          <ol className="cmft-step-list">
            {/* Step 1: Dedicated machine */}
            <li className="cmft-step-item" data-done={step1Done ? "true" : "false"}>
              <StepIndicator done={step1Done} step={1} />
              <div className="cmft-step-body">
                <div className="cmft-step-heading">
                  <h4>{messages.admin_cmft_setup_step1_title()}</h4>
                </div>
                <RuntimeSourceTabs onChange={setRuntimeSource} value={runtimeSource} />
                {runtimeSource === "workspace" ? (
                  <WorkspaceRuntimePanel model={model} project={project} />
                ) : project.sandboxes.length === 0 ? (
                  <div className="cmft-step-empty">
                    <p>{messages.admin_cmft_setup_step1_empty_desc()}</p>
                    <div className="cmft-step-actions">
                      <Button
                        hierarchy="primary"
                        onPress={() =>
                          run(
                            model.requestLaunchSandbox(
                              project,
                              { size: "standard" },
                              () => {}
                            )
                          )
                        }
                        size="medium"
                      >
                        {messages.admin_cmft_create_machine()}
                      </Button>
                    </div>
                  </div>
                ) : (
                  <div className="cmft-step-content">
                    {!step1Done ? (
                      <p className="cmft-step-hint">
                        {messages.admin_cmft_setup_step1_offline_desc()}
                      </p>
                    ) : null}
                    <ul className="cmft-machine-list">
                      {project.sandboxes.map((sandbox) => (
                        <MachineRow
                          key={sandbox.id}
                          onAction={(action) =>
                            run(model.requestSandboxAction(sandbox, action))
                          }
                          onDelete={() => run(model.requestDeleteSandbox(sandbox))}
                          sandbox={sandbox}
                        />
                      ))}
                    </ul>
                  </div>
                )}
              </div>
            </li>

            {/* Step 2: Subscription account */}
            <li className="cmft-step-item" data-done={step2Done ? "true" : "false"}>
              <StepIndicator done={step2Done} step={2} />
              <div className="cmft-step-body">
                <div className="cmft-step-heading">
                  <h4>
                    {messages.admin_cmft_setup_step2_title()}
                    {workspace ? (
                      <span className="cmft-type-tag cmft-heading-tag">
                        {messages.admin_cmft_optional()}
                      </span>
                    ) : null}
                  </h4>
                  {(assignedAccounts.length > 0 || workspace) && targetSandbox ? (
                    <AssignAccountMenuButton
                      onAddNew={() => onOpenAddAccount(targetSandbox.id)}
                      onAssignExisting={() => onOpenAssignExisting(targetSandbox.id)}
                    />
                  ) : null}
                </div>

                {workspace ? (
                  <div className="cmft-step-content">
                    <div
                      className="cmft-readiness-note"
                      data-ready={workspaceReady ? "true" : "false"}
                    >
                      <span aria-hidden="true" className="cmft-readiness-dot" />
                      <p>
                        {workspaceReady
                          ? messages.admin_cmft_step2_ws_ready()
                          : messages.admin_cmft_step2_ws_pending()}
                      </p>
                    </div>
                    {assignedAccounts.length > 0 ? (
                      <ul className="cmft-drawer-account-list">
                        {assignedAccounts.map((account) => (
                          <DrawerAccountRow
                            account={account}
                            key={account.id}
                            model={model}
                            nowMs={nowMs}
                            onRotate={() => onOpenRotate(account)}
                          />
                        ))}
                      </ul>
                    ) : null}
                  </div>
                ) : assignedAccounts.length === 0 ? (
                  <div className="cmft-step-empty">
                    <p>
                      {targetSandbox
                        ? messages.admin_cmft_setup_step2_empty_desc()
                        : messages.admin_cmft_setup_step2_need_machine()}
                    </p>
                    <div className="cmft-step-actions">
                      <Button
                        hierarchy="secondary-gray"
                        isDisabled={!targetSandbox}
                        onPress={() => {
                          if (targetSandbox) onOpenAssignExisting(targetSandbox.id);
                        }}
                        size="medium"
                      >
                        {messages.admin_cmft_assign_existing()}
                      </Button>
                      <Button
                        hierarchy={step1Done ? "primary" : "secondary-gray"}
                        iconLeading={<PlusIcon />}
                        isDisabled={!targetSandbox}
                        onPress={() => {
                          if (targetSandbox) onOpenAddAccount(targetSandbox.id);
                        }}
                        size="medium"
                      >
                        {messages.admin_cmft_add_and_assign()}
                      </Button>
                    </div>
                  </div>
                ) : (
                  <ul className="cmft-drawer-account-list">
                    {assignedAccounts.map((account) => (
                      <DrawerAccountRow
                        account={account}
                        key={account.id}
                        model={model}
                        nowMs={nowMs}
                        onRotate={() => onOpenRotate(account)}
                      />
                    ))}
                  </ul>
                )}
              </div>
            </li>

            {/* Step 3: Switch traffic */}
            <li className="cmft-step-item" data-done="false">
              <StepIndicator done={false} step={3} />
              <div className="cmft-step-body">
                <div className="cmft-step-heading">
                  <h4>{messages.admin_cmft_setup_step3_title()}</h4>
                </div>
                <div className="cmft-step-switch-block">
                  <RuntimeSummary model={model} project={project} />
                  <div className="cmft-step-actions">
                    <Button
                      hierarchy="primary"
                      isDisabled={!project.ready_for_cmft}
                      onPress={() => run(model.requestSetMode(project, "cmft", false))}
                      size="medium"
                    >
                      {messages.admin_cmft_switch_to_cmft()}
                    </Button>
                  </div>
                  <div
                    className="cmft-readiness-note"
                    data-ready={project.ready_for_cmft ? "true" : "false"}
                  >
                    <span aria-hidden="true" className="cmft-readiness-dot" />
                    <p>{step3Hint}</p>
                  </div>
                </div>
              </div>
            </li>
          </ol>
        </section>
      ) : (
        <>
          <section
            aria-label={
              isCmftDegraded
                ? messages.admin_cmft_degraded_title()
                : messages.admin_cmft_active_title()
            }
            className="cmft-active-card"
            data-degraded={isCmftDegraded ? "true" : "false"}
            data-testid="cmft-active-card"
          >
            <div className="cmft-active-card-header">
              <div className="cmft-active-card-copy">
                <h3>
                  {isCmftDegraded
                    ? messages.admin_cmft_degraded_title()
                    : messages.admin_cmft_active_title()}
                </h3>
                <p>
                  {isCmftDegraded
                    ? cmftDegradedHint
                    : workspaceReady
                      ? messages.admin_cmft_active_ws_desc()
                      : messages.admin_cmft_active_desc()}
                </p>
              </div>
              <div className="cmft-card-header-end">
                <Button
                  aria-label={messages.admin_refresh()}
                  hierarchy="tertiary-gray"
                  iconLeading={<ReloadIcon />}
                  iconOnly
                  onPress={() => run(model.refresh)}
                  size="medium"
                />
                {isCmftDegraded ? (
                  <Badge color="error" size="sm" type="pill-color">
                    {messages.admin_cmft_mode_cmft()}
                  </Badge>
                ) : (
                  <ModePill mode="cmft" />
                )}
              </div>
            </div>
            <RuntimeSummary model={model} project={project} />
            <div className="cmft-active-card-actions">
              <Button
                hierarchy={isCmftDegraded ? "destructive" : "secondary-gray"}
                onPress={() => run(model.requestSetMode(project, "cloud", false))}
                size="medium"
              >
                {messages.admin_cmft_rollback_to_cloud()}
              </Button>
            </div>
          </section>

          <section className="cmft-drawer-card-section">
            <div className="cmft-drawer-section-header">
              <h3>{messages.admin_cmft_machine_section_title()}</h3>
              {runtimeSource === "managed" && project.sandboxes.length === 0 ? (
                <Button
                  hierarchy="secondary-gray"
                  iconLeading={<PlusIcon />}
                  onPress={() =>
                    run(
                      model.requestLaunchSandbox(
                        project,
                        { size: "standard" },
                        () => {}
                      )
                    )
                  }
                  size="medium"
                >
                  {messages.admin_cmft_create_machine()}
                </Button>
              ) : null}
            </div>
            <RuntimeSourceTabs onChange={setRuntimeSource} value={runtimeSource} />
            {runtimeSource === "workspace" ? (
              <WorkspaceRuntimePanel model={model} project={project} />
            ) : project.sandboxes.length === 0 ? (
              <p className="cmft-muted-empty">
                {messages.admin_cmft_setup_step1_empty_desc()}
              </p>
            ) : (
              <ul className="cmft-machine-list">
                {project.sandboxes.map((sandbox) => (
                  <MachineRow
                    key={sandbox.id}
                    onAction={(action) =>
                      run(model.requestSandboxAction(sandbox, action))
                    }
                    onDelete={() => run(model.requestDeleteSandbox(sandbox))}
                    sandbox={sandbox}
                  />
                ))}
              </ul>
            )}
          </section>

          <section className="cmft-drawer-card-section">
            <div className="cmft-drawer-section-header">
              <h3>
                {messages.admin_cmft_assigned_accounts_title()}
                <span className="cmft-count-muted">{assignedAccounts.length}</span>
              </h3>
              {targetSandbox ? (
                <AssignAccountMenuButton
                  onAddNew={() => onOpenAddAccount(targetSandbox.id)}
                  onAssignExisting={() => onOpenAssignExisting(targetSandbox.id)}
                />
              ) : null}
            </div>
            {assignedAccounts.length === 0 ? (
              <p className="cmft-muted-empty">
                {workspaceReady
                  ? messages.admin_cmft_step2_ws_ready()
                  : workspace
                    ? messages.admin_cmft_step2_ws_pending()
                    : messages.admin_cmft_assigned_accounts_empty()}
              </p>
            ) : (
              <ul className="cmft-drawer-account-list">
                {assignedAccounts.map((account) => (
                  <DrawerAccountRow
                    account={account}
                    key={account.id}
                    model={model}
                    nowMs={nowMs}
                    onRotate={() => onOpenRotate(account)}
                  />
                ))}
              </ul>
            )}
          </section>
        </>
      )}

      {/* Collapsed by default: Technical details & advanced */}
      <section className="cmft-tech-section" data-testid="cmft-technical-details">
        <button
          aria-expanded={showTechnical}
          className="cmft-tech-toggle"
          onClick={() => setShowTechnical((open) => !open)}
          type="button"
        >
          {showTechnical ? (
            <ChevronDownSmallIcon aria-hidden="true" className="cmft-tech-chevron" />
          ) : (
            <ChevronRightSmallIcon aria-hidden="true" className="cmft-tech-chevron" />
          )}
          <span>{messages.admin_cmft_technical_details()}</span>
        </button>

        {showTechnical ? (
          <div className="cmft-tech-body">
            <DetailList
              items={[
                {
                  label: messages.admin_cmft_project_id(),
                  value: <CopyableId value={project.project_id} />,
                },
                {
                  label: messages.admin_cmft_org_id(),
                  value: <CopyableId value={project.org_id} />,
                },
                {
                  label: messages.admin_cmft_project_slug(),
                  value: displayText(project.project_slug),
                },
              ]}
            />

            {project.sandboxes.map((sandbox) => {
              const applied = sandbox.applied_profile_revision ?? 0;
              const synced = applied >= sandbox.profile_revision;
              return (
                <div className="cmft-tech-machine-block" key={sandbox.id}>
                  <div className="cmft-tech-machine-title">
                    <strong>{sandbox.sandbox_name}</strong>
                    <Badge
                      color={synced ? "success" : "warning"}
                      size="sm"
                      type="pill-color"
                    >
                      {synced
                        ? messages.admin_cmft_sub_synced()
                        : messages.admin_cmft_sub_pending()}
                    </Badge>
                  </div>
                  <DetailList
                    items={[
                      {
                        label: messages.admin_cmft_station_id(),
                        value: <CopyableId value={sandbox.station_id} />,
                      },
                      {
                        label: messages.admin_cmft_profile_rev(),
                        value: (
                          <span className="admin-tabular-value">
                            {messages.admin_cmft_profile_rev_value({
                              applied,
                              desired: sandbox.profile_revision,
                            })}
                          </span>
                        ),
                      },
                      {
                        label: messages.admin_cmft_sandbox_size(),
                        value: displayText(sandbox.size),
                      },
                      {
                        label: messages.admin_cmft_last_reported(),
                        value: formatIso(sandbox.last_synced_at),
                      },
                    ]}
                  />
                </div>
              );
            })}

            <div className="cmft-tech-advanced-block">
              {showAddMachine ? (
                <form
                  className="cmft-inline-form"
                  onSubmit={(event) => {
                    event.preventDefault();
                    run(
                      model.requestLaunchSandbox(
                        project,
                        {
                          ...(machineImage.trim()
                            ? { image: machineImage.trim() }
                            : {}),
                          ...(machineSize ? { size: machineSize } : {}),
                        },
                        () => {
                          setMachineImage("");
                          setShowAddMachine(false);
                        }
                      )
                    );
                  }}
                >
                  <div className="admin-form-grid">
                    <NativeField label={messages.admin_cmft_sandbox_size()}>
                      <select
                        onChange={(event) => setMachineSize(event.target.value)}
                        value={machineSize}
                      >
                        {sandboxSizeOptions.map((option) => (
                          <option key={option} value={option}>
                            {option}
                          </option>
                        ))}
                      </select>
                    </NativeField>
                    <InputField
                      fieldSize="sm"
                      label={messages.admin_cmft_sandbox_image()}
                      onChange={(event) => setMachineImage(event.target.value)}
                      placeholder={messages.admin_cmft_sandbox_image_placeholder()}
                      value={machineImage}
                    />
                  </div>
                  <div className="cmft-inline-form-actions">
                    <Button
                      hierarchy="secondary-gray"
                      onPress={() => setShowAddMachine(false)}
                      size="medium"
                    >
                      {messages.admin_cancel()}
                    </Button>
                    <Button size="medium" type="submit">
                      {messages.admin_cmft_create_machine()}
                    </Button>
                  </div>
                </form>
              ) : (
                <div>
                  <Button
                    hierarchy="secondary-gray"
                    iconLeading={<PlusIcon />}
                    onPress={() => setShowAddMachine(true)}
                    size="medium"
                  >
                    {messages.admin_cmft_add_machine()}
                  </Button>
                </div>
              )}

              {!isCmft && !project.ready_for_cmft ? (
                <div className="cmft-force-box">
                  <h4>{messages.admin_cmft_force_switch_title()}</h4>
                  <div className="cmft-warning-callout" role="note">
                    <span aria-hidden="true" className="cmft-callout-dot" />
                    <p>{messages.admin_cmft_force_switch_warning()}</p>
                  </div>
                  <label className="cmft-checkbox-row">
                    <input
                      checked={forceChecked}
                      onChange={(event) => setForceChecked(event.target.checked)}
                      type="checkbox"
                    />
                    <span>{messages.admin_cmft_force_switch_label()}</span>
                  </label>
                  <div>
                    <Button
                      hierarchy="destructive"
                      isDisabled={!forceChecked}
                      onPress={() => run(model.requestSetMode(project, "cmft", true))}
                      size="medium"
                    >
                      {messages.admin_cmft_force_switch_to_cmft()}
                    </Button>
                  </div>
                </div>
              ) : null}
            </div>
          </div>
        ) : null}
      </section>
    </div>
  );
}

function StepIndicator({ done, step }: { done: boolean; step: number }) {
  return (
    <span
      aria-hidden="true"
      className="cmft-step-circle"
      data-done={done ? "true" : "false"}
    >
      {done ? <CheckIcon /> : step}
    </span>
  );
}

function AssignAccountMenuButton({
  onAddNew,
  onAssignExisting,
}: {
  onAddNew: () => void;
  onAssignExisting: () => void;
}) {
  return (
    <MenuTrigger>
      <Button hierarchy="secondary-gray" iconLeading={<PlusIcon />} size="medium">
        {messages.admin_cmft_assign_more()}
      </Button>
      <MenuPopover placement="bottom end">
        <Menu
          aria-label={messages.admin_cmft_assign_more()}
          onAction={(key) => {
            if (key === "existing") onAssignExisting();
            if (key === "add") onAddNew();
          }}
        >
          <MenuItem id="existing">{messages.admin_cmft_assign_existing()}</MenuItem>
          <MenuItem id="add">{messages.admin_cmft_add_and_assign()}</MenuItem>
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}

function MachineRow({
  onAction,
  onDelete,
  sandbox,
}: {
  onAction: (action: CmftSandboxAction) => void;
  onDelete: () => void;
  sandbox: CmftSandbox;
}) {
  const status = singleMachineStatus(sandbox);
  const state = sandbox.state.trim().toLowerCase();
  const isStopped = state === "stopped";
  const isDeleting = state === "deleting";
  const isTransitioning = state === "provisioning" || state === "restarting";

  return (
    <li className="cmft-machine-row">
      <div className="cmft-machine-row-top">
        <div className="cmft-machine-row-identity">
          <strong title={sandbox.sandbox_name}>{sandbox.sandbox_name}</strong>
          <StatusText color={status.color}>{status.label}</StatusText>
        </div>

        <div className="cmft-machine-row-controls">
          {isStopped ? (
            <Button
              hierarchy="secondary-gray"
              isDisabled={isDeleting || isTransitioning}
              onPress={() => onAction("start")}
              size="medium"
            >
              {messages.admin_cmft_sandbox_start()}
            </Button>
          ) : (
            <Button
              hierarchy="secondary-gray"
              isDisabled={isDeleting || isTransitioning}
              onPress={() => onAction("restart")}
              size="medium"
            >
              {messages.admin_cmft_sandbox_restart()}
            </Button>
          )}

          <MenuTrigger>
            <Button
              aria-label={messages.admin_cmft_more_actions()}
              hierarchy="tertiary-gray"
              iconLeading={<MoreHorizontalIcon />}
              iconOnly
              isDisabled={isDeleting}
              size="medium"
            />
            <MenuPopover placement="bottom end">
              <Menu
                aria-label={messages.admin_cmft_more_actions()}
                onAction={(key) => {
                  if (key === "stop") onAction("stop");
                  if (key === "sync") onAction("sync");
                  if (key === "delete") onDelete();
                }}
              >
                {!isStopped ? (
                  <>
                    <MenuItem id="stop">{messages.admin_cmft_sandbox_stop()}</MenuItem>
                    <MenuItem id="sync">{messages.admin_cmft_sandbox_sync()}</MenuItem>
                    <MenuSeparator />
                  </>
                ) : null}
                <MenuItem id="delete" tone="destructive">
                  {messages.admin_cmft_sandbox_delete()}
                </MenuItem>
              </Menu>
            </MenuPopover>
          </MenuTrigger>
        </div>
      </div>

      {sandbox.profile_sync_error ? (
        <div className="cmft-inline-alert" role="alert">
          <span aria-hidden="true" className="cmft-alert-dot" />
          <span>{sandbox.profile_sync_error}</span>
        </div>
      ) : null}
      {sandbox.last_error ? (
        <div className="cmft-inline-alert" role="alert">
          <span aria-hidden="true" className="cmft-alert-dot" />
          <span>{sandbox.last_error}</span>
        </div>
      ) : null}
    </li>
  );
}

function DrawerAccountRow({
  account,
  model,
  nowMs,
  onRotate,
}: {
  account: CmftSubscriptionAccount;
  model: CmftModel;
  nowMs: number;
  onRotate: () => void;
}) {
  const run = useAdminCommand();

  return (
    <li className="cmft-drawer-account-row">
      <div className="cmft-drawer-account-main">
        <ProviderBrandMark account={account} />
        <div className="cmft-drawer-account-copy">
          <div className="cmft-account-title-row">
            <strong className="cmft-account-label" title={account.label}>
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
          <AccountQuotaDisplay account={account} nowMs={nowMs} />
          {account.last_error ? (
            <p className="cmft-account-error-line">{account.last_error}</p>
          ) : null}
        </div>
      </div>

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
              if (key === "refresh") run(model.requestRefreshAccount(account));
              if (key === "rotate") onRotate();
              if (key === "toggle")
                run(model.requestSetAccountEnabled(account, !account.enabled));
              if (key === "unassign")
                run(model.requestAssignAccount(account, null, () => {}));
            }}
          >
            {account.sandbox_id ? (
              <MenuItem id="refresh">{messages.admin_cmft_refresh_quota()}</MenuItem>
            ) : null}
            <MenuItem id="rotate">{messages.admin_cmft_rotate()}</MenuItem>
            <MenuItem id="toggle">
              {account.enabled
                ? messages.admin_cmft_disable()
                : messages.admin_cmft_enable()}
            </MenuItem>
            <MenuSeparator />
            <MenuItem id="unassign" tone="destructive">
              {messages.admin_cmft_unassign()}
            </MenuItem>
          </Menu>
        </MenuPopover>
      </MenuTrigger>
    </li>
  );
}
