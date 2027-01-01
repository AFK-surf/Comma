import { useEffect, useId, useRef, useState, type ReactNode } from "react";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { InputField } from "@comma/ui/components/input";
import { SettingsControlView } from "@comma/ui/components/settings-panel";
import {
  ChevronDownIcon,
  CodeIcon,
  CubeIcon,
  ExclamationTriangleIcon,
  ReloadIcon,
} from "@comma/ui/components/icons";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import {
  DeviceSettingsSection as Section,
  DeviceSettingsRow as Row,
  DeviceSettingsFacts as Facts,
  DeviceSettingsDetail,
  SettingsBanner,
  deviceSettingsButtonClassName,
  type DeviceSettingsWorkload,
} from "@comma/ui/components/settings";
import type { useComputeSettingsController } from "./useComputeSettingsController";
import type { ComputeWorkload as CommaComputeWorkload } from "@comma/core/contract";
import { needsDesktopApp } from "./DesktopAppPrompt";
import { formatSandboxBytes } from "./computeNodeCard";

type Controller = ReturnType<typeof useComputeSettingsController>;

const act = (
  label: string,
  onPress: () => void,
  disabled = false,
  hierarchy: "primary" | "secondary-gray" | "destructive" = "secondary-gray"
) => (
  <Button
    hierarchy={hierarchy}
    className={deviceSettingsButtonClassName}
    isDisabled={disabled}
    onPress={onPress}
    size="medium"
  >
    {label}
  </Button>
);

const workTone = (item: CommaComputeWorkload) =>
  item.phase === "ready" && !item.deletion && item.desired_state !== "draining"
    ? "good"
    : item.deletion
      ? "neutral"
      : item.phase === "action_required" ||
          item.phase === "waiting_connection" ||
          item.observed_state === "failed"
        ? "warning"
        : "neutral";

export interface ComputeHomeContent {
  /** This Mac's managed local sandbox card under Settings › Devices › This Mac. */
  host: ReactNode;
  /** The workspace's Shells, a row each in the devices list. */
  workloads: DeviceSettingsWorkload[];
  /** Under the list: a Shell being created, a failed read, more pages, a paused check. */
  workloadsFooter: ReactNode;
}

export function ComputeSettingsView({
  controller: c,
  renderHome,
}: {
  controller: Controller;
  renderHome?: (content: ComputeHomeContent) => ReactNode;
}) {
  const m = useCommaMessages();
  const { workloads: w } = c;
  const heading = useRef<HTMLHeadingElement>(null);
  const screen = w.mode ?? "home";
  useEffect(() => {
    heading.current?.focus();
  }, [screen]);
  const home = () => w.close();

  const kindLabel = (kind: string) =>
    kind === "shell"
      ? "Shell"
      : kind === "meeting"
        ? m.settings_meeting()
        : kind === "service"
          ? m.compute_use_service()
          : undefined;

  const workloadStatus = (item: CommaComputeWorkload) =>
    w.deleteUncertainId === item.id
      ? m.compute_delete_result_unknown()
      : item.phase === "cloud_retired"
        ? m.compute_cloud_retired()
        : item.phase === "deleted" || item.deletion?.phase === "complete"
          ? m.compute_deleted()
          : item.deletion?.error === "original_device_offline"
            ? m.compute_delete_waiting_original_device()
            : item.deletion
              ? m.compute_deleting()
              : w.stateLabel(item);

  const networkLabel = (item?: CommaComputeWorkload) => {
    const mode = item?.runtime_policy?.egress_mode;
    if (!item || ["none", "deny_all"].includes(mode ?? ""))
      return m.compute_ui_no_network();
    if (mode === "public_internet") return m.compute_network_internet();
    if (mode === "allow_all") return m.compute_network_allowed();
    return mode ?? "—";
  };

  const policy = (item?: CommaComputeWorkload) => (
    <Section title={m.compute_shell_policy()}>
      <div className="compute-panel compute-inset">
        <Facts
          rows={[
            [
              m.compute_ui_disk_limit(),
              item?.runtime_policy
                ? item.runtime_policy.resources.writable_quota_bytes === undefined
                  ? "—"
                  : formatSandboxBytes(
                      Number(item.runtime_policy.resources.writable_quota_bytes)
                    )
                : item
                  ? "—"
                  : "2 GB",
            ],
            [
              m.compute_ui_pid_limit(),
              item?.runtime_policy
                ? (item.runtime_policy.resources.pid_max ?? "—")
                : item
                  ? "—"
                  : "512",
            ],
            [m.compute_ui_network(), networkLabel(item)],
          ]}
        />
      </div>
    </Section>
  );

  const card = c.card;
  const detailsId = useId();
  const [expanded, setExpanded] = useState(false);
  const unavailable = !c.node.available || !c.eligible;
  const isWeb = needsDesktopApp();
  const details = unavailable ? undefined : card.details;
  const hasDetails = Boolean(details);
  useEffect(() => {
    if (!hasDetails) setExpanded(false);
  }, [hasDetails]);

  const renderSandboxDescription = () => {
    if (unavailable) {
      return <span>{m.compute_sandbox_desktop_only()}</span>;
    }
    if (card.status === "disabled") {
      return <span>{m.compute_sandbox_desc()}</span>;
    }
    if (card.status === "preparing") {
      const pct = card.downloadPercent ?? 0;
      return (
        <span className="inline-flex items-center gap-md">
          <LoadingIndicator
            label={m.compute_sandbox_downloading({ percent: String(pct) })}
          />
          <span>{m.compute_sandbox_downloading({ percent: String(pct) })}</span>
          <progress
            className="inline-block h-1 w-28 overflow-hidden rounded-full bg-quaternary align-middle accent-fg-primary"
            value={pct}
            max={100}
            aria-label={m.compute_sandbox_downloading({ percent: String(pct) })}
          />
        </span>
      );
    }
    if (card.status === "migrating") {
      return (
        <span className="inline-flex items-center gap-sm">
          <LoadingIndicator label={m.compute_sandbox_migrating()} />
          <span>{m.compute_sandbox_migrating()}</span>
        </span>
      );
    }
    if (card.status === "ready") {
      return (
        <span className="inline-flex items-center gap-md">
          <span className="inline-flex items-center gap-sm text-secondary">
            <span
              className="inline-block size-2 rounded-full bg-fg-success-primary"
              aria-hidden="true"
            />
            <span>{m.compute_sandbox_running()}</span>
          </span>
          <span className="text-tertiary">
            {m.compute_sandbox_used({ size: formatSandboxBytes(card.usedBytes) })}
          </span>
        </span>
      );
    }
    return (
      <span className="inline-flex items-center gap-sm text-error-primary" role="alert">
        <ExclamationTriangleIcon className="size-3.5 shrink-0" aria-hidden="true" />
        <span>{card.errorMessage ?? m.compute_sandbox_start_failed()}</span>
      </span>
    );
  };

  // Hidden on ineligible desktop hosts (Windows, Intel Mac).
  const host =
    !isWeb && unavailable ? null : (
      <Section title={m.compute_sandbox_title()} labelled>
        <div className="compute-panel" data-sandbox-status={card.status}>
          <Row
            settingId="devices.local-sandbox"
            title={m.compute_sandbox_title()}
            icon={<CubeIcon className="size-4" />}
            action={
              !unavailable && card.action ? (
                <div className="inline-flex flex-wrap items-center justify-end gap-sm">
                  {act(
                    card.action.label,
                    () => {
                      if (
                        card.action?.id === "retry" ||
                        card.action?.id === "disable"
                      ) {
                        setExpanded(false);
                      }
                      c.run(card.action!.id);
                    },
                    !c.canRun(),
                    card.action.hierarchy
                  )}
                  {card.secondaryAction
                    ? act(
                        card.secondaryAction.label,
                        () => {
                          if (card.secondaryAction?.id === "disable") {
                            setExpanded(false);
                          }
                          c.run(card.secondaryAction!.id);
                        },
                        !c.canRun(),
                        card.secondaryAction.hierarchy
                      )
                    : null}
                  {details && (
                    <Button
                      hierarchy="tertiary-gray"
                      size="medium"
                      iconOnly
                      aria-label={
                        expanded
                          ? m.compute_sandbox_hide_details()
                          : m.compute_sandbox_details()
                      }
                      aria-expanded={expanded}
                      {...(expanded ? { "aria-controls": detailsId } : {})}
                      isDisabled={!expanded && !c.canRun()}
                      onPress={() => {
                        setExpanded(!expanded);
                        if (!expanded) void c.node.refresh();
                      }}
                      iconLeading={
                        <ChevronDownIcon
                          aria-hidden="true"
                          className={`size-4 shrink-0 text-fg-quaternary transition-transform duration-[var(--motion-duration-disclosure-turn)] ease-out motion-reduce:transition-none${expanded ? " rotate-180" : ""}`}
                        />
                      }
                    />
                  )}
                </div>
              ) : undefined
            }
          >
            <div className="compute-row-description">{renderSandboxDescription()}</div>
          </Row>
          {expanded && details && (
            <div id={detailsId} className="border-t-[0.5px] border-primary">
              <dl className="m-0 text-sm tabular-nums">
                <div className="flex items-baseline justify-between gap-xl px-xl py-md">
                  <dt className="shrink-0 text-tertiary">{m.compute_sandbox_vm()}</dt>
                  <dd className="m-0 min-w-0 max-w-[65%] wrap-anywhere text-right text-primary">
                    {details.vm}
                  </dd>
                </div>
                <div className="flex items-baseline justify-between gap-xl border-t-[0.5px] border-primary px-xl py-md">
                  <dt className="shrink-0 text-tertiary">
                    {m.compute_sandbox_quota()}
                  </dt>
                  <dd className="m-0 min-w-0 max-w-[65%] wrap-anywhere text-right text-primary">
                    {details.quota ?? "—"}
                  </dd>
                </div>
                <div className="flex items-baseline justify-between gap-xl border-t-[0.5px] border-primary px-xl py-md">
                  <dt className="shrink-0 text-tertiary">
                    {m.compute_sandbox_images()}
                  </dt>
                  <dd className="m-0 min-w-0 max-w-[65%] wrap-anywhere text-right text-primary">
                    {details.images ?? "—"}
                  </dd>
                </div>
                {details.process && (
                  <div className="flex items-baseline justify-between gap-xl border-t-[0.5px] border-primary px-xl py-md">
                    <dt className="shrink-0 text-tertiary">
                      {m.compute_sandbox_process()}
                    </dt>
                    <dd className="m-0 min-w-0 max-w-[65%] wrap-anywhere text-right font-mono text-primary">
                      {details.process}
                    </dd>
                  </div>
                )}
                <div className="flex items-start justify-between gap-xl border-t-[0.5px] border-primary px-xl py-md">
                  <dt className="shrink-0 text-tertiary">{m.compute_sandbox_disk()}</dt>
                  <dd className="m-0 flex min-w-0 max-w-[65%] flex-col items-end gap-xxs text-right">
                    <span className="wrap-anywhere text-primary">
                      {details.diskUsage ?? "—"}
                    </span>
                    {details.diskBreakdown && (
                      <span className="wrap-anywhere text-xs text-tertiary">
                        {details.diskBreakdown}
                      </span>
                    )}
                  </dd>
                </div>
              </dl>
              {details.errorReason && (
                <div className="px-xl pb-md">
                  <p className="m-0 wrap-anywhere whitespace-pre-wrap rounded-md bg-secondary px-md py-sm font-mono text-xs text-error-primary">
                    {details.errorReason}
                  </p>
                </div>
              )}
              <div className="flex flex-wrap items-center gap-xs border-t-[0.5px] border-primary px-sm py-sm">
                <Button
                  hierarchy="tertiary-gray"
                  size="medium"
                  isDisabled={!c.canRun()}
                  onPress={() => void c.node.openLogs()}
                >
                  {m.compute_sandbox_open_logs()}
                </Button>
                <Button
                  hierarchy="tertiary-gray"
                  size="medium"
                  isDisabled={!c.canRun() || !details.hasCache}
                  onPress={() => c.run("clear_cache")}
                >
                  {m.compute_sandbox_clear_cache()}
                </Button>
                <Button
                  hierarchy="tertiary-gray"
                  size="medium"
                  iconLeading={<ReloadIcon className="size-3.5" />}
                  isDisabled={!c.canRun()}
                  onPress={() => void c.node.refresh()}
                >
                  {m.compute_sandbox_refresh()}
                </Button>
              </div>
            </div>
          )}
        </div>
      </Section>
    );

  const deletionAction = (
    item: CommaComputeWorkload,
    hierarchy: "secondary-gray" | "destructive" = "destructive"
  ) =>
    w.deleteUncertainId === item.id
      ? act(m.compute_check_status(), w.refresh, w.pending, "secondary-gray")
      : item.actions?.delete
        ? act(
            w.deleteLabel(item),
            () => w.openDialog("delete", item),
            w.pending,
            hierarchy
          )
        : undefined;

  const showWorkloadInList = (item: CommaComputeWorkload) =>
    item.kind === "external_worker" ||
    item.phase === "action_required" ||
    w.needsRetry(item) ||
    Boolean(item.deletion) ||
    w.deleteUncertainId === item.id;

  const workloadRows: DeviceSettingsWorkload[] = w.rows
    .filter(showWorkloadInList)
    .map((item) => {
      const uncertain = w.deleteUncertainId === item.id;
      const attention = uncertain
        ? undefined
        : w.rowActionError?.id === item.id
          ? w.rowActionError.message
          : item.phase === "action_required"
            ? (w.problemReason(item) ?? workloadStatus(item))
            : undefined;
      return {
        id: item.id,
        name: w.workloadLabel(item),
        detail: [kindLabel(item.kind), w.location(item)].filter(Boolean).join(" · "),
        status: workloadStatus(item),
        tone: uncertain ? "warning" : workTone(item),
        pending:
          !w.observationPaused &&
          !uncertain &&
          ["allocating", "starting"].includes(item.phase ?? ""),
        attention,
        onOpen: () => w.openWorkload(item),
      };
    });

  const workloadsFooter = (
    <>
      {(w.creation || w.createError) && (
        <div className="compute-notice">
          <p role={w.createError ? "alert" : undefined}>
            {w.creation && w.pending
              ? m.compute_workloads_creating()
              : w.createError || m.compute_creation_unknown()}
          </p>
          {w.creation && (
            <>
              <p className="compute-muted">{m.compute_creation_recovery()}</p>
              {act(m.compute_retry_creation(), () => void w.create(), w.pending)}
            </>
          )}
        </div>
      )}
      {w.error && (
        <p role="alert" className="compute-error">
          {w.error}
        </p>
      )}
      {w.observationPaused && (
        <div className="compute-notice">
          <p>{m.compute_continue_checking()}</p>
          {act(m.compute_check_status(), w.refresh, w.pending)}
        </div>
      )}
      {(w.hasPreviousPage || w.projection?.next_workload_cursor) && (
        <div className="compute-actions">
          {w.hasPreviousPage && act(m.compute_first_page(), w.firstPage, w.pending)}
          {w.projection?.next_workload_cursor &&
            act(m.compute_next_page(), w.nextPage, w.pending)}
        </div>
      )}
    </>
  );

  if (screen === "home" && renderHome) {
    return (
      <div className="compute-home" data-compute-screen="home">
        {renderHome({ host, workloads: workloadRows, workloadsFooter })}
      </div>
    );
  }

  let body: ReactNode = null;
  if (screen === "create") {
    body = w.canPrepare ? (
      <form
        onSubmit={(event) => {
          event.preventDefault();
          void w.create();
        }}
      >
        <div className="compute-form">
          <InputField
            label={m.compute_name()}
            value={w.name}
            placeholder={m.compute_ui_new_name()}
            maxLength={80}
            onChange={(event) => w.setName(event.target.value)}
            disabled={w.pending || !!w.creation}
          />
        </div>
        {w.environments.length > 1 && (
          <Section title="">
            <div className="compute-panel">
              <Row
                title={m.compute_host_environment()}
                action={
                  <SettingsControlView
                    label={m.compute_host_environment()}
                    control={{
                      type: "dropdown",
                      ariaLabel: m.compute_host_environment(),
                      value: w.environmentId,
                      disabled: w.pending || !!w.creation,
                      items: w.environments.map((environment) => ({
                        id: environment.id,
                        label: m.compute_host_environment_option({
                          id: environment.id.slice(-8),
                        }),
                      })),
                      onChange: w.setEnvironment,
                    }}
                  />
                }
              />
            </div>
          </Section>
        )}
        <Section title="">
          <div className="compute-panel compute-inset">
            <Facts
              rows={[
                [m.compute_ui_workspace(), w.workspaceName ?? m.compute_no_workspace()],
                [m.compute_location(), m.compute_ui_allocation()],
              ]}
            />
          </div>
        </Section>
        {policy()}
        {w.createError && <p role="alert">{w.createError}</p>}
        <div className="compute-bottom">
          {act(m.settings_profile_cancel(), home)}
          <Button
            className={deviceSettingsButtonClassName}
            hierarchy="primary"
            size="medium"
            type="submit"
            isDisabled={w.pending || !w.name.trim()}
          >
            {m.compute_confirm_create()}
          </Button>
        </div>
      </form>
    ) : (
      <Section title={m.compute_ui_node_available()}>
        <div className="compute-panel compute-empty">
          <p className="compute-muted">{w.createUnavailable()}</p>
          <p className="compute-muted compute-note">{m.compute_create_needs_host()}</p>
        </div>
      </Section>
    );
  } else if (screen === "workload" && w.current) {
    const item = w.current;
    const uncertain = w.deleteUncertainId === item.id;
    const actionError =
      w.detailError ||
      (w.rowActionError?.id === item.id && !uncertain && w.rowActionError.message);
    const canRename = !item.owner && !uncertain && item.actions?.rename;
    const canDelete = item.actions?.delete && !uncertain;
    body = (
      <>
        {actionError && (
          <p role="alert" className="compute-error">
            {actionError}
          </p>
        )}
        {item.phase === "cloud_retired" && (
          <output className="compute-notice">
            {m.compute_cloud_retired_local_data()}
          </output>
        )}
        {item.deletion &&
          !["complete", "cloud_retired"].includes(item.deletion.phase) && (
            <div className="compute-notice">
              <p>
                {item.deletion.error === "original_device_offline"
                  ? m.compute_delete_original_device_help()
                  : m.compute_delete_cleanup_pending()}
              </p>
            </div>
          )}
        {item.owner || item.uses?.length ? (
          <Section title={m.compute_usage()}>
            <p className="compute-muted">{m.compute_ui_owner_note()}</p>
            <div className="compute-actions compute-note">
              {item.uses?.map((use) => (
                <p key={`${use.kind}-${use.id}`}>
                  {use.label ??
                    (use.kind === "meeting"
                      ? m.settings_meeting()
                      : m.compute_use_service())}
                </p>
              ))}
            </div>
            {item.uses_truncated && <p>{m.compute_more_uses()}</p>}
          </Section>
        ) : null}
        {canRename || canDelete ? (
          <Section title={m.settings_devices_manage()} labelled>
            <div className="compute-panel">
              {canRename && (
                <Row
                  title={m.compute_rename()}
                  description={m.settings_devices_rename_description()}
                  action={
                    <SettingsControlView
                      label={m.compute_rename()}
                      control={{
                        type: "button",
                        label: m.compute_rename(),
                        disabled: w.pending,
                        onPress: () => w.openDialog("rename", item),
                      }}
                    />
                  }
                />
              )}
              {canDelete && (
                <Row
                  title={w.deleteLabel(item)}
                  description={m.compute_ui_delete_note()}
                  action={
                    <SettingsControlView
                      label={w.deleteLabel(item)}
                      control={{
                        type: "button",
                        label: w.deleteLabel(item),
                        tone: "danger",
                        disabled: w.pending,
                        onPress: () => w.openDialog("delete", item),
                      }}
                    />
                  }
                />
              )}
            </div>
          </Section>
        ) : null}
      </>
    );
  }

  const title =
    screen === "create"
      ? m.compute_new_shell()
      : w.current
        ? w.workloadLabel(w.current)
        : m.compute_sandbox_title();
  const shown = screen === "workload" ? w.current : undefined;
  const shownUncertain = shown !== undefined && w.deleteUncertainId === shown.id;
  const shownProblem =
    shown && !shownUncertain && shown.phase === "action_required"
      ? w.problemReason(shown)
      : undefined;
  const shownRetry = shown && !shownUncertain && w.needsRetry(shown);

  return (
    <DeviceSettingsDetail
      title={title}
      headingRef={heading}
      screen={screen}
      backLabel={
        renderHome && screen === "workload" ? m.settings_devices() : m.compute_back()
      }
      onBack={screen !== "home" ? home : undefined}
      subtitle={
        shown
          ? [kindLabel(shown.kind), w.location(shown)].filter(Boolean).join(" · ")
          : (w.workspaceName ?? m.compute_no_workspace())
      }
      {...(shown
        ? {
            icon: shown.kind === "shell" ? <CodeIcon /> : <CubeIcon />,
            titleAction: shownUncertain ? (
              deletionAction(shown, "secondary-gray")
            ) : w.detailError ? (
              <Button
                className={deviceSettingsButtonClassName}
                hierarchy="secondary-gray"
                iconLeading={
                  w.pending ? (
                    <LoadingIndicator label={m.compute_check_status()} />
                  ) : (
                    <ReloadIcon className="size-3.5" />
                  )
                }
                isDisabled={w.pending}
                onPress={w.refreshDetail}
                size="medium"
              >
                {m.compute_check_status()}
              </Button>
            ) : undefined,
            ...(shownProblem || shownRetry
              ? {}
              : {
                  status: {
                    label: workloadStatus(shown),
                    tone: shownUncertain ? "warning" : workTone(shown),
                    loading:
                      !w.observationPaused &&
                      !shownUncertain &&
                      ["allocating", "starting"].includes(shown.phase ?? ""),
                  },
                }),
            ...(shownProblem || shownRetry
              ? {
                  banner: (
                    <SettingsBanner
                      title={workloadStatus(shown)}
                      description={shownProblem}
                      action={
                        shownRetry
                          ? act(
                              m.compute_retry_workload(),
                              () => void w.retry(shown),
                              w.pending
                            )
                          : undefined
                      }
                    />
                  ),
                }
              : {}),
          }
        : {})}
    >
      {body}
    </DeviceSettingsDetail>
  );
}
