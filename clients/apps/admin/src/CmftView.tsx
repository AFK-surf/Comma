import { Button } from "@comma/ui/components/Button";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { useMemo } from "react";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import { AdminConfirmationDialog, AdminNotice, AdminPageHeader } from "./adminUi";
import type { CmftModel, CmftTab } from "./CmftModel";
import { CmftPoolsPanel } from "./CmftPoolsPanel";
import { CmftProjectsPanel } from "./CmftProjectsPanel";
import { accountHasIssue } from "./cmftQuota";
import { computeNowMs } from "./CmftShared";
import { messages } from "@comma/i18n";

export function CmftView({ model }: { model: CmftModel }) {
  const run = useAdminCommand();
  const { notice, pools, projects, tab } = useAdminState(model.state);

  const summary = useMemo(() => {
    const projectList = projects.status === "ready" ? projects.projects : [];
    const accountList = pools.status === "ready" ? pools.accounts : [];
    const loadedAtMs = pools.status === "ready" ? pools.loadedAtMs : 0;
    const nowMs = computeNowMs(accountList, loadedAtMs);

    let runningOnCmft = 0;
    let machinesOnline = 0;
    for (const project of projectList) {
      if (project.execution_mode === "cmft") runningOnCmft += 1;
      for (const sandbox of project.sandboxes) {
        if (
          sandbox.station_online &&
          sandbox.state.trim().toLowerCase() === "running"
        ) {
          machinesOnline += 1;
        }
      }
    }

    let availableAccounts = 0;
    for (const account of accountList) {
      if (!account.sandbox_id && account.enabled && !accountHasIssue(account, nowMs)) {
        availableAccounts += 1;
      }
    }

    return {
      availableAccounts,
      machinesOnline,
      runningOnCmft,
      swarms: projectList.length,
    };
  }, [pools, projects]);

  const tabs: ReadonlyArray<{
    readonly count: number | undefined;
    readonly id: CmftTab;
    readonly label: string;
  }> = [
    {
      count: projects.status === "ready" ? projects.projects.length : undefined,
      id: "projects",
      label: messages.admin_cmft_tab_projects(),
    },
    {
      count: pools.status === "ready" ? pools.accounts.length : undefined,
      id: "pools",
      label: messages.admin_cmft_tab_pools(),
    },
  ];

  return (
    <section
      aria-label={messages.admin_section_cmft()}
      className="admin-workspace cmft-workspace"
      data-testid="admin-cmft"
    >
      <AdminPageHeader
        actions={
          <div className="cmft-header-actions">
            <Button
              hierarchy="secondary-gray"
              onPress={() => run(model.refresh)}
              size="medium"
            >
              {messages.admin_refresh()}
            </Button>
          </div>
        }
        description={messages.admin_cmft_description()}
        title={messages.admin_section_cmft()}
      />

      <div aria-label={messages.admin_cmft_kpi_summary()} className="cmft-kpi-strip">
        <div className="cmft-kpi-item">
          <span>{messages.admin_cmft_stat_projects()}</span>
          <strong className="admin-tabular-value">{summary.swarms}</strong>
        </div>
        <div className="cmft-kpi-item">
          <span>{messages.admin_cmft_stat_cmft_active()}</span>
          <strong className="admin-tabular-value">{summary.runningOnCmft}</strong>
        </div>
        <div className="cmft-kpi-item">
          <span>{messages.admin_cmft_stat_online_stations()}</span>
          <strong className="admin-tabular-value">{summary.machinesOnline}</strong>
        </div>
        <div className="cmft-kpi-item">
          <span>{messages.admin_cmft_stat_available_accounts()}</span>
          <strong className="admin-tabular-value">{summary.availableAccounts}</strong>
        </div>
      </div>

      <div
        aria-label={messages.admin_section_cmft()}
        className="cmft-tablist"
        role="tablist"
      >
        {tabs.map((item) => (
          <button
            aria-selected={tab === item.id}
            className="cmft-tab-button"
            data-active={tab === item.id ? "true" : "false"}
            id={`cmft-tab-${item.id}`}
            key={item.id}
            onClick={() => run(model.selectTab(item.id))}
            role="tab"
            type="button"
          >
            <span>{item.label}</span>
            {item.count !== undefined ? (
              <span className="cmft-tab-count admin-tabular-value">{item.count}</span>
            ) : null}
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
        {notice ? (
          <AdminNotice
            message={notice.message}
            onDismiss={() => run(model.dismissNotice)}
            tone={notice.tone}
          />
        ) : null}

        <div aria-labelledby={`cmft-tab-${tab}`} role="tabpanel">
          {tab === "projects" ? <CmftProjectsPanel model={model} /> : null}
          {tab === "pools" ? <CmftPoolsPanel model={model} /> : null}
        </div>
      </ScrollArea>

      <AdminConfirmationDialog confirmation={model.confirmation} />
    </section>
  );
}
