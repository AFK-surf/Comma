import { Fragment, useEffect, useRef, type ReactNode } from "react";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { InputField } from "@comma/ui/components/input";
import { SettingsControlView } from "@comma/ui/components/settings-panel";
import { CodeIcon, CubeIcon, ReloadIcon } from "@comma/ui/components/icons";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import {
  DeviceSettingsSection as Section,
  DeviceSettingsRow as Row,
  DeviceSettingsFacts as Facts,
  DeviceSettingsStatus as Status,
  DeviceSettingsDetail,
  DeviceSettingsRows,
  SettingsBanner,
  SettingsDisclosure,
  deviceSettingsButtonClassName,
  type DeviceSettingsWorkload,
} from "@comma/ui/components/settings";
import {
  ComputeDiskUsage,
  formatComputeBytes,
} from "@comma/ui/components/compute-disk/ComputeDiskUsage";
import type { useComputeSettingsController } from "./useComputeSettingsController";
import type { ComputeWorkload as CommaComputeWorkload } from "@comma/core/contract";
import { needsDesktopApp, requestDesktopApp } from "./DesktopAppPrompt";
import {
  forceRecoveryReason,
  maintenanceFailureReason,
  maintenanceNeedsReset,
  reinstallLabel,
} from "./computeNodeCard";

type Controller = ReturnType<typeof useComputeSettingsController>;

const act = (
  label: string,
  onPress: () => void,
  disabled = false,
  hierarchy:
    | "primary"
    | "secondary-gray"
    | "tertiary-gray"
    | "link-gray"
    | "destructive" = "secondary-gray",
  filledDanger = false
) => (
  <Button
    hierarchy={
      hierarchy === "destructive" && !filledDanger ? "secondary-gray" : hierarchy
    }
    className={[
      hierarchy === "link-gray" ? "text-xs" : deviceSettingsButtonClassName,
      hierarchy === "destructive" && !filledDanger ? "compute-danger" : "",
    ].join(" ")}
    isDisabled={disabled}
    onPress={onPress}
    size="sm"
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
  /** This Mac's sandbox as a part of its device page: its state, storage, its actions and a new Shell. */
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
  const { workloads: w, local: l, state: s } = c;
  const h = l.maintenance;
  const heading = useRef<HTMLHeadingElement>(null);
  const screen = w.mode ?? c.detail ?? "home";
  useEffect(() => {
    heading.current?.focus();
  }, [screen]);
  const go = (detail: Controller["detail"]) => {
    w.close();
    c.setDetail(detail);
  };
  const home = () => go(c.localOnly ? "settings" : undefined);
  const back = home;
  // What it is, in words; a kind this app does not know yet says nothing rather than its internal name.
  const kindLabel = (kind: string) =>
    kind === "shell"
      ? "Shell"
      : kind === "meeting"
        ? m.settings_meeting()
        : kind === "service"
          ? m.compute_use_service()
          : undefined;
  const card = c.card;
  const cardActions = (actions = card.actions) =>
    actions.map((action, index) => (
      <Fragment key={action.id}>
        {act(
          action.label,
          () => c.run(action.id),
          !c.canRun(action.id),
          index === 0 ? "primary" : "secondary-gray"
        )}
      </Fragment>
    ));
  const available = card.kind === "available";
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
  // A Shell's network as a person reads it; a mode this app does not know yet shows as the Shell reports it.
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
                  : formatComputeBytes(
                      String(item.runtime_policy.resources.writable_quota_bytes)
                    )
                : item
                  ? "—"
                  : "2 GiB",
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
  const maintenance = c.startMaintenance;
  const title =
    screen === "home"
      ? m.settings_compute_node()
      : screen === "settings"
        ? m.compute_sandbox_settings_title()
        : screen === "authorization"
          ? m.compute_recovery_title()
          : screen === "create"
            ? m.compute_new_shell()
            : w.current
              ? w.workloadLabel(w.current)
              : m.compute_details();
  const disk = l.data?.disk;
  const diskSummary = disk
    ? m.compute_disk_summary({
        used: formatComputeBytes(disk.usedBytes),
        capacity: formatComputeBytes(disk.capacityBytes),
      })
    : m.compute_disk_unavailable();
  const time = l.data?.collectedAt
    ? new Date(l.data.collectedAt).toLocaleString()
    : undefined;
  const storageTime = time
    ? l.fresh
      ? m.compute_disk_read_at({ time })
      : m.compute_disk_old_at({ time })
    : m.compute_disk_unavailable();
  // What support asks for, folded at the end of the page like a device's details.
  const diagnostics = (
    <div className="compute-section">
      <SettingsDisclosure title={m.compute_diagnostics()}>
        <Row
          title={m.compute_last_check()}
          description={
            s?.observedAt
              ? new Date(s.observedAt).toLocaleString()
              : m.compute_activity_unknown()
          }
          action={act(m.compute_check_status(), c.checkWorkspace)}
        />
        <div className="compute-inset compute-advanced-facts">
          <Facts
            rows={[
              [m.compute_bound_workspace(), c.binding ?? m.compute_no_workspace()],
              [
                m.compute_maintenance_version(),
                h.state?.installedReleaseId ?? m.compute_maintenance_unknown(),
              ],
              [
                m.compute_maintenance_target_version(),
                h.state?.selectedReleaseId ?? m.compute_maintenance_version_unknown(),
              ],
              [
                m.settings_compute_node_status(),
                s
                  ? `${s.facets.connection}, ${s.facets.admission}, ${s.facets.runtimeReadiness}, work: ${s.facets.workActivity}`
                  : m.compute_activity_unknown(),
              ],
            ]}
          />
          {s?.problemDetail && (
            <p className="compute-muted compute-note">{s.problemDetail}</p>
          )}
          {s?.preparation?.error && (
            <p className="compute-muted compute-note">{s.preparation.error}</p>
          )}
          {h.state?.operation?.problem && (
            <p className="compute-muted compute-note">{h.state.operation.problem}</p>
          )}
        </div>
      </SettingsDisclosure>
    </div>
  );
  // In the desktop app on a computer that cannot host one (Windows, an Intel Mac) there is nothing to show of it:
  // a person who never heard of compute environments is not told about one they cannot have.
  // On the computer's card the sandbox is one row like an agent's: its name, the card's reason while it is not
  // available (its progress while preparing), and the card's actions. Stopping, disconnecting and its settings are
  // in the computer's menu.
  const unavailable = !c.node.available || !c.eligible;
  const localNode =
    !needsDesktopApp() && unavailable ? null : (
      <section
        className="compute-node-summary"
        aria-label={m.compute_capability_title()}
        data-ready={!unavailable && available}
      >
        <div className="comma-device__agent">
          <span className="comma-device__agent-mark" aria-hidden="true">
            <CubeIcon className="size-4" />
          </span>
          <span className="comma-device__agent-identity">
            <span className="comma-device__agent-name">
              {m.compute_capability_title()}
            </span>
            {unavailable ? (
              <span className="comma-device__agent-status">
                {m.compute_ui_desktop_help()}
              </span>
            ) : card.kind === "available" ? (
              <span className="comma-device__agent-status" data-ready="true">
                {disk
                  ? m.compute_sandbox_ready_used({
                      used: formatComputeBytes(disk.usedBytes),
                    })
                  : m.compute_sandbox_ready()}
              </span>
            ) : card.kind === "preparing" ? (
              <Status pending>{card.reason}</Status>
            ) : card.kind === "attention" ||
              (card.kind === "not_enabled" && card.actions.length === 0) ? (
              <span className="comma-device__agent-status" data-attention="true">
                {card.reason}
              </span>
            ) : card.showReason ? (
              <span className="comma-device__agent-status">{card.reason}</span>
            ) : null}
            {!unavailable && card.notice && (
              <span className="comma-device__agent-status">{card.notice}</span>
            )}
          </span>
          <div className="compute-actions">
            {unavailable ? (
              act(m.compute_ui_desktop(), () => requestDesktopApp("compute-node"))
            ) : (
              <>{cardActions()}</>
            )}
          </div>
        </div>
        {/* On a computer's card these are in its menu; on the page alone they follow the row. */}
        {!unavailable && !renderHome && (
          <div className="compute-summary-actions">
            {c.binding &&
              c.canManage &&
              act(
                m.compute_ui_stop(),
                () => c.openConfirm("drain"),
                false,
                "link-gray"
              )}
            {c.binding &&
              c.canManage &&
              !card.actions.some((action) => action.id === "remove") &&
              act(
                m.compute_ui_disconnect(),
                () => c.openConfirm("remove"),
                false,
                "link-gray"
              )}
            {act(
              m.compute_sandbox_settings_title(),
              () => go("settings"),
              false,
              "link-gray"
            )}
          </div>
        )}
      </section>
    );
  const deletionAction = (
    item: CommaComputeWorkload,
    hierarchy: "link-gray" | "tertiary-gray" | "secondary-gray"
  ) => {
    const reconfirm =
      w.legacyDeleteTargetId === item.id &&
      item.generation !== undefined &&
      item.actions?.delete;
    return act(
      w.canContinueDeletion
        ? m.compute_continue_deletion()
        : reconfirm
          ? m.compute_reconfirm_deletion()
          : m.compute_check_status(),
      w.canContinueDeletion
        ? w.resumeDeletion
        : reconfirm
          ? () => w.openDialog("delete", item)
          : w.checkDeletion,
      w.pending,
      hierarchy
    );
  };
  // Each Shell as a row of the devices list: what it is and where it runs, how it stands, and its page.
  const workloadRows: DeviceSettingsWorkload[] = w.rows.map((item) => {
    const uncertain = w.deleteUncertainId === item.id;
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
      attention: uncertain
        ? undefined
        : w.rowActionError?.id === item.id
          ? w.rowActionError.message
          : item.phase === "action_required"
            ? (w.problemReason(item) ?? workloadStatus(item))
            : undefined,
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
      {(w.observationPaused ||
        w.hasPreviousPage ||
        w.projection?.next_workload_cursor) && (
        <div className="compute-actions">
          {w.observationPaused && act(m.compute_continue_checking(), w.refresh)}
          {w.hasPreviousPage && act(m.compute_first_page(), w.firstPage)}
          {w.projection?.next_workload_cursor && act(m.compute_next_page(), w.nextPage)}
        </div>
      )}
    </>
  );
  // On this Mac's device page: its sandbox's row, its storage, and what to do with it, a new Shell first.
  const host = unavailable ? null : (
    <Section
      title={m.compute_capability_title()}
      action={
        w.canManage && available
          ? act(
              m.compute_new_shell(),
              w.openCreate,
              w.pending || !!w.creation,
              "primary"
            )
          : undefined
      }
    >
      <div className="compute-panel">
        {localNode}
        {!h.needsInstall && (
          <Row
            title={m.compute_sandbox_storage_title()}
            description={time || disk ? `${diskSummary} · ${storageTime}` : diskSummary}
          />
        )}
        <div className="compute-foot">
          <div className="compute-actions">
            {act(m.compute_sandbox_settings_title(), () => go("settings"))}
            {c.binding &&
              c.canManage &&
              act(
                m.compute_ui_stop(),
                () => c.openConfirm("drain"),
                false,
                "tertiary-gray"
              )}
            {c.binding &&
              c.canManage &&
              !card.actions.some((action) => action.id === "remove") &&
              act(
                m.compute_ui_disconnect(),
                () => c.openConfirm("remove"),
                false,
                "destructive"
              )}
          </div>
        </div>
      </div>
    </Section>
  );
  const resetAndUninstall = (
    <>
      <Row
        title={m.compute_sandbox_reset_title()}
        description={m.compute_sandbox_reset_description()}
        action={act(
          m.compute_sandbox_reset_action(),
          () => maintenance("reinstall_reset"),
          h.clearBlocked,
          "destructive"
        )}
      />
      <Row
        title={m.compute_sandbox_uninstall_title()}
        description={m.compute_sandbox_uninstall_description()}
        action={act(
          m.compute_sandbox_uninstall_action(),
          () => maintenance("uninstall_reset"),
          h.uninstallBlocked,
          "destructive"
        )}
      />
    </>
  );
  const forceRecommended = h.state?.forceRecoveryRecommended && h.state.operation;
  const forceRecovery = h.forceAvailable && (
    <Row
      title={m.compute_maintenance_force_title()}
      description={
        forceRecommended
          ? forceRecoveryReason(forceRecommended, m)
          : h.state?.recordUnreadable
            ? m.compute_maintenance_force_unreadable()
            : m.compute_maintenance_force_description()
      }
      action={act(
        m.compute_maintenance_force_action(),
        () => maintenance("force_recovery"),
        h.pending,
        forceRecommended ? "destructive" : "secondary-gray"
      )}
    />
  );
  let body: ReactNode;
  if (screen === "home")
    body = (
      <>
        <div className="compute-panel">{localNode}</div>
        <div className="comma-devices__list">
          {workloadRows.length > 0 && (
            <DeviceSettingsRows
              workloads={workloadRows}
              openLabel={(name) => m.settings_devices_open({ name })}
              attentionLabel={m.settings_devices_needs_attention()}
            />
          )}
          {workloadsFooter}
        </div>
      </>
    );
  else if (screen === "settings")
    body = (
      <>
        <Section title={m.compute_sandbox_storage_title()}>
          <div className="compute-panel compute-inset">
            {h.needsInstall ? (
              <p>{m.compute_disk_needs_install()}</p>
            ) : disk && l.data?.collectedAt ? (
              <ComputeDiskUsage
                usedBytes={disk.usedBytes}
                capacityBytes={disk.capacityBytes}
                collectedAt={l.data.collectedAt}
                breakdown={l.fresh ? disk : undefined}
                labels={{
                  used: m.compute_disk_used(),
                  imageRuntime: m.compute_disk_image_runtime(),
                  buildCache: m.compute_disk_build_cache(),
                  privateData: m.compute_disk_private_data(),
                  otherUsed: m.compute_disk_other(),
                  remaining: m.compute_disk_remaining(),
                  detailUnavailable: m.compute_disk_detail_unavailable(),
                  summary: (used, capacity) =>
                    m.compute_disk_summary({ used, capacity }),
                }}
              />
            ) : (
              <p>{diskSummary}</p>
            )}
            {!h.needsInstall && (time || disk) && (
              <p className="compute-muted compute-note">{storageTime}</p>
            )}
          </div>
        </Section>
        <Section title={m.compute_sandbox_maintenance_title()}>
          <div className="compute-panel">
            {h.unfinished ? (
              <>
                <Row
                  title={h.title}
                  description={
                    h.failed && h.state?.operation
                      ? maintenanceFailureReason(h.state.operation, m)
                      : m.compute_maintenance_shared_scope()
                  }
                  action={
                    h.state?.operation?.canResume !== false &&
                    !(h.state?.operation && maintenanceNeedsReset(h.state.operation))
                      ? act(m.compute_maintenance_continue(), h.resume, h.pending)
                      : undefined
                  }
                />
                {!h.running && resetAndUninstall}
              </>
            ) : h.needsInstall ? (
              <Row
                title={h.title}
                description={m.compute_maintenance_shared_scope()}
                action={act(
                  reinstallLabel(h.state?.operation, m),
                  () => maintenance("reinstall"),
                  h.blocked,
                  "primary"
                )}
              />
            ) : (
              <>
                <Row
                  title={m.compute_sandbox_repair_title()}
                  description={m.compute_sandbox_repair_description()}
                  action={act(
                    m.compute_sandbox_repair_action(),
                    c.confirmRepair,
                    h.blocked
                  )}
                />
                {resetAndUninstall}
              </>
            )}
            {forceRecovery}
          </div>
          {h.error && !h.state?.operation?.problem && (
            <p role="alert" className="compute-error">
              {h.error}
            </p>
          )}
        </Section>
        {l.error && (
          <p role="alert" className="compute-error">
            {l.error}
          </p>
        )}
        {diagnostics}
      </>
    );
  else if (screen === "authorization") {
    const r = c.recovery;
    const candidates = r.page?.candidates ?? [];
    body = (
      <>
        <p className="compute-muted">{m.compute_recovery_explanation()}</p>
        {r.pending && <output>{m.compute_loading()}</output>}
        {r.error && <p role="alert">{r.error}</p>}
        {r.selected ? (
          <Section title="">
            <div className="compute-panel compute-inset">
              <Facts
                rows={[
                  [m.compute_ui_account(), r.account ?? m.compute_ui_account_unknown()],
                  [m.compute_ui_device(), r.selected.machine ?? r.selected.label],
                  [m.compute_ui_workspace(), c.workspaceLabel(r.selected.workspaceId)],
                  [
                    m.compute_ui_service(),
                    r.selected.endpoint ?? m.compute_activity_unknown(),
                  ],
                ]}
              />
            </div>
            <div className="compute-actions compute-note">
              {candidates.length > 1 && act(m.settings_profile_cancel(), r.cancel)}
              {act(m.compute_recovery_title(), r.confirm, r.pending, "primary")}
            </div>
          </Section>
        ) : (
          candidates.map((row) => (
            <div className="compute-panel" key={row.key}>
              <Row
                title={row.machine ?? m.compute_recovery_candidate({ id: row.label })}
                description={[c.workspaceLabel(row.workspaceId), row.endpoint]
                  .filter(Boolean)
                  .join(", ")}
                action={act(
                  m.compute_recovery_select(),
                  () => r.select(row.key),
                  r.pending
                )}
              />
            </div>
          ))
        )}
        {!r.pending && r.page && !candidates.length && (
          <output>{m.compute_recovery_none()}</output>
        )}
        <div className="compute-actions compute-recovery-actions">
          {!r.pending &&
            !candidates.length &&
            act(m.compute_retry(), () => void r.discover())}
          {r.page?.nextCursor &&
            act(m.compute_recovery_next(), () => void r.discover(r.page?.nextCursor))}
        </div>
      </>
    );
  } else if (screen === "create")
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
            size="sm"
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
          <div className="compute-actions compute-note">
            {act(m.compute_workloads_refresh(), w.refresh)}
          </div>
        </div>
      </Section>
    );
  else if (screen === "workload" && w.current) {
    const item = w.current;
    const uncertain = w.deleteUncertainId === item.id;
    const actionError =
      w.detailError ||
      (w.rowActionError?.id === item.id && !uncertain && w.rowActionError.message);
    const canRename = !item.owner && !uncertain && item.actions?.rename;
    const canDelete = item.actions?.delete && !uncertain;
    const checkedAt = item.phase_observed_at ?? item.updated_at;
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
              {item.deletion.error !== "original_device_offline" &&
                act(m.compute_check_status(), w.refreshDetail)}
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
        {/* Its name and its removal, as a device's page has them. */}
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
        {/* What few readers need: when it was last confirmed, its limits, and what support asks for. */}
        <div className="compute-section">
          <SettingsDisclosure title={m.compute_advanced()}>
            <div className="compute-inset">
              <Facts
                rows={[
                  [
                    m.compute_last_check(),
                    checkedAt ? new Date(checkedAt).toLocaleString() : "—",
                  ],
                  [
                    m.compute_ui_disk_limit(),
                    item.runtime_policy?.resources.writable_quota_bytes === undefined
                      ? "—"
                      : formatComputeBytes(
                          String(item.runtime_policy.resources.writable_quota_bytes)
                        ),
                  ],
                  [
                    m.compute_ui_pid_limit(),
                    item.runtime_policy?.resources.pid_max ?? "—",
                  ],
                  [
                    m.compute_ui_network(),
                    // In words, with the mode as the Shell reports it where support needs to tell modes apart.
                    item.runtime_policy?.egress_mode &&
                    item.runtime_policy.egress_mode !== networkLabel(item)
                      ? `${networkLabel(item)} (${item.runtime_policy.egress_mode})`
                      : networkLabel(item),
                  ],
                  [m.compute_identifier(), item.id],
                  [m.compute_runtime_image(), item.runtime_policy?.image || "—"],
                  [
                    m.compute_runtime_command(),
                    // Each argument exactly: one that is empty or holds a space, a quote, a backslash or
                    // a `$` is quoted and escaped, so no two commands read the same.
                    [
                      ...(item.runtime_policy?.entrypoint ?? []),
                      ...(item.runtime_policy?.command ?? []),
                    ]
                      .map((arg) =>
                        arg === "" || /[\s"'\\$`]/.test(arg) ? JSON.stringify(arg) : arg
                      )
                      .join(" ") || "—",
                  ],
                ]}
              />
            </div>
          </SettingsDisclosure>
        </div>
      </>
    );
  } else body = null;
  if (screen === "home" && renderHome)
    return (
      <div className="compute-home" data-compute-screen="home">
        {renderHome({ host, workloads: workloadRows, workloadsFooter })}
      </div>
    );
  // A Shell's page heads like a device's: its mark, its name and how it stands, and what it is and where it runs.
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
      // A Shell opened from the devices list goes back to it, and says so.
      backLabel={
        renderHome && screen === "workload" ? m.settings_devices() : m.compute_back()
      }
      onBack={
        screen !== "home" && !(c.localOnly && screen === "settings") ? back : undefined
      }
      subtitle={
        shown
          ? [kindLabel(shown.kind), w.location(shown)].filter(Boolean).join(" · ")
          : screen === "settings"
            ? m.compute_this_mac()
            : (w.workspaceName ?? c.workspaceLabel(c.workspaceId))
      }
      {...(shown
        ? {
            icon: shown.kind === "shell" ? <CodeIcon /> : <CubeIcon />,
            // Reading it again is the page's one action on the Shell as a whole, as Check now is a profile's.
            titleAction: shownUncertain ? (
              deletionAction(shown, "secondary-gray")
            ) : (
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
                size="sm"
              >
                {m.compute_check_status()}
              </Button>
            ),
            // How it stands beside its name; what needs the person is the banner instead, said once.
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
