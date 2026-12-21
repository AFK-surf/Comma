// "Existing Monoid workspace" runtime of a CFT Swarm: the bound workspace, the Swarm's connected workspaces to bind,
// and a one-time connect line for a new one. The connect line holds a secret: it lives in this view's state only.
import type { BadgeColor } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { CopyIcon, ReloadIcon } from "@comma/ui/components/icons";
import { Effect } from "effect";
import { useId, useState } from "react";
import type {
  CmftBoundWorkspace,
  CmftProject,
  CmftWorkspaceDevice,
  CmftWorkspaceMode,
} from "./adminApi";
import { AdminBrowser } from "./adminBrowser";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import { StatusText } from "./adminUi";
import { workspaceDisplayName, workspaceScopeLabel, type CmftModel } from "./CmftModel";
import { messages } from "@comma/i18n";

export type RuntimeSource = "managed" | "workspace";

interface WorkspaceStatusDisplay {
  readonly color: BadgeColor;
  readonly label: string;
}

/** Bound workspace: ready only when connected with CMFT v2 and session-scoped MCP. */
export function boundWorkspaceStatus(ws: CmftBoundWorkspace): WorkspaceStatusDisplay {
  if (!ws.connected) return { color: "gray", label: messages.admin_cmft_ws_offline() };
  if (ws.ready) return { color: "success", label: messages.admin_cmft_ws_ready() };
  return { color: "warning", label: messages.admin_cmft_ws_needs_upgrade() };
}

function deviceStatus(device: CmftWorkspaceDevice): WorkspaceStatusDisplay {
  if (!device.connected) {
    return device.name || device.workspace
      ? { color: "gray", label: messages.admin_cmft_ws_offline() }
      : { color: "gray", label: messages.admin_cmft_ws_never_connected() };
  }
  return device.cmft_v2
    ? { color: "success", label: messages.admin_cmft_ws_ready() }
    : { color: "warning", label: messages.admin_cmft_ws_needs_upgrade() };
}

export function RuntimeSourceTabs({
  onChange,
  value,
}: {
  onChange: (source: RuntimeSource) => void;
  value: RuntimeSource;
}) {
  const sources: ReadonlyArray<{ id: RuntimeSource; label: string }> = [
    { id: "managed", label: messages.admin_cmft_runtime_managed() },
    { id: "workspace", label: messages.admin_cmft_runtime_workspace() },
  ];
  return (
    <div
      aria-label={messages.admin_cmft_runtime_source()}
      className="cmft-segmented"
      role="tablist"
    >
      {sources.map((source) => (
        <button
          aria-selected={value === source.id}
          className="cmft-segmented-item"
          key={source.id}
          onClick={() => onChange(source.id)}
          role="tab"
          type="button"
        >
          {source.label}
        </button>
      ))}
    </div>
  );
}

/** Full (Router + Workers) or Workers only; `onChange` fires only for the other option. */
export function WorkspaceScopeSwitch({
  label,
  onChange,
  value,
}: {
  label: string;
  onChange: (mode: CmftWorkspaceMode) => void;
  value: CmftWorkspaceMode;
}) {
  const modes: ReadonlyArray<CmftWorkspaceMode> = ["full", "workers_only"];
  const name = useId();
  return (
    <div aria-label={label} className="cmft-segmented" role="radiogroup">
      {modes.map((mode) => (
        <label
          className="cmft-segmented-item"
          data-checked={value === mode ? "true" : "false"}
          key={mode}
        >
          <input
            checked={value === mode}
            className="cmft-segmented-input"
            name={name}
            onChange={() => {
              if (mode !== value) onChange(mode);
            }}
            type="radio"
          />
          {workspaceScopeLabel(mode)}
        </label>
      ))}
    </div>
  );
}

export function workspaceScopeDescription(
  mode: CmftWorkspaceMode | null | undefined
): string {
  return mode === "workers_only"
    ? messages.admin_cmft_ws_scope_workers_desc()
    : messages.admin_cmft_ws_scope_full_desc();
}

/** Swarms table "Runtime" cell: the bound workspace, else the managed machines. */
export function WorkspaceRuntimeCell({ workspace }: { workspace: CmftBoundWorkspace }) {
  const status = boundWorkspaceStatus(workspace);
  const name = workspaceDisplayName(workspace.name);
  return (
    <div className="cmft-runtime-cell">
      <span className="cmft-runtime-name" title={name}>
        {name}
      </span>
      <div className="cmft-runtime-meta">
        <StatusText color={status.color}>{status.label}</StatusText>
        <span className="cmft-type-tag">{workspaceScopeLabel(workspace.mode)}</span>
      </div>
    </div>
  );
}

export function WorkspaceRuntimePanel({
  model,
  project,
}: {
  model: CmftModel;
  project: CmftProject;
}) {
  const run = useAdminCommand();
  const { workspaces } = useAdminState(model.state);
  const [bindMode, setBindMode] = useState<CmftWorkspaceMode>("full");
  const [connectLine, setConnectLine] = useState<string | undefined>(undefined);
  const [copied, setCopied] = useState(false);

  const state = workspaces?.projectId === project.project_id ? workspaces : undefined;
  const allDevices = state?.list?.workspaces ?? [];
  const bound = project.cmft_workspace ?? null;
  const boundDevice = bound
    ? allDevices.find((device) => device.id === bound.device_id)
    : undefined;
  // The bound workspace has its own card above; the list holds the ones to bind instead.
  const devices = allDevices.filter((device) => device.id !== bound?.device_id);
  const boundName = boundDevice
    ? workspaceDisplayName(boundDevice.name, boundDevice.workspace)
    : workspaceDisplayName(bound?.name);

  return (
    <div className="cmft-ws-panel" data-testid="cmft-workspace-panel">
      {bound ? (
        <BoundWorkspaceCard
          name={boundName}
          onUnbind={() => run(model.requestUnbindWorkspace(project))}
          station={boundDevice?.workspace?.station ?? undefined}
          workspace={bound}
        />
      ) : null}

      <div className="cmft-ws-block">
        <div className="cmft-ws-block-header">
          <h5>
            {bound
              ? messages.admin_cmft_ws_other_title()
              : messages.admin_cmft_ws_list_title()}
          </h5>
          <Button
            aria-label={messages.admin_cmft_ws_refresh()}
            hierarchy="tertiary-gray"
            iconLeading={<ReloadIcon />}
            iconOnly
            isDisabled={state?.loading ?? false}
            onPress={() => run(model.loadWorkspaces(project.project_id))}
            size="medium"
          />
        </div>

        {/* A failed refresh keeps the last list and says so; the next successful read clears it. */}
        {state?.error ? (
          <div className="cmft-inline-alert" role="alert">
            <span aria-hidden="true" className="cmft-alert-dot" />
            <span>{state.error}</span>
          </div>
        ) : null}
        {!state?.list ? (
          state?.error ? null : (
            <p className="cmft-muted-empty">{messages.admin_cmft_ws_loading()}</p>
          )
        ) : devices.length === 0 ? (
          <p className="cmft-muted-empty">
            {bound
              ? messages.admin_cmft_ws_other_empty()
              : messages.admin_cmft_ws_empty()}
          </p>
        ) : (
          <>
            <div className="cmft-ws-bind-mode">
              <span className="cmft-ws-field-label">
                {messages.admin_cmft_ws_bind_scope_label()}
              </span>
              <WorkspaceScopeSwitch
                label={messages.admin_cmft_ws_bind_scope_label()}
                onChange={setBindMode}
                value={bindMode}
              />
            </div>
            <ul
              className="cmft-machine-list"
              aria-label={messages.admin_cmft_ws_list_title()}
            >
              {devices.map((device) => (
                <WorkspaceRow
                  device={device}
                  key={device.id}
                  onBind={() =>
                    run(model.requestBindWorkspace(project, device, bindMode))
                  }
                />
              ))}
            </ul>
          </>
        )}
      </div>

      <div className="cmft-ws-block">
        <div className="cmft-ws-block-header">
          <h5>{messages.admin_cmft_ws_connect_title()}</h5>
        </div>
        {connectLine ? (
          <div className="cmft-ws-connect">
            <div className="cmft-ws-command">
              <code>{connectLine}</code>
              <Button
                aria-label={
                  copied
                    ? messages.admin_cmft_ws_command_copied()
                    : messages.admin_cmft_ws_copy_command()
                }
                hierarchy="tertiary-gray"
                iconLeading={<CopyIcon />}
                iconOnly
                onPress={() =>
                  run(
                    AdminBrowser.use((browser) => browser.copy(connectLine)).pipe(
                      Effect.tap(() => Effect.sync(() => setCopied(true))),
                      Effect.ignore
                    )
                  )
                }
                size="medium"
              />
            </div>
            <p className="cmft-step-hint">{messages.admin_cmft_ws_connect_steps()}</p>
          </div>
        ) : (
          <div className="cmft-step-empty">
            <p>{messages.admin_cmft_ws_connect_desc()}</p>
            <div className="cmft-step-actions">
              <Button
                hierarchy={
                  devices.length === 0 && !bound ? "primary" : "secondary-gray"
                }
                onPress={() =>
                  run(
                    model.requestConnectLine(project, (line) => {
                      setCopied(false);
                      setConnectLine(line);
                    })
                  )
                }
                size="medium"
              >
                {messages.admin_cmft_ws_generate_command()}
              </Button>
            </div>
          </div>
        )}
      </div>
    </div>
  );
}

function BoundWorkspaceCard({
  name,
  onUnbind,
  station,
  workspace,
}: {
  name: string;
  onUnbind: () => void;
  station: string | undefined;
  workspace: CmftBoundWorkspace;
}) {
  const status = boundWorkspaceStatus(workspace);
  return (
    <section
      aria-label={messages.admin_cmft_ws_bound_label()}
      className="cmft-ws-bound"
      data-testid="cmft-bound-workspace"
    >
      <div className="cmft-ws-bound-top">
        <div className="cmft-ws-identity">
          <span className="cmft-ws-eyebrow">
            {messages.admin_cmft_ws_bound_label()}
          </span>
          <strong title={name}>{name}</strong>
          {station ? <span className="cmft-ws-station">{station}</span> : null}
        </div>
        <Button hierarchy="secondary-gray" onPress={onUnbind} size="medium">
          {messages.admin_cmft_ws_unbind()}
        </Button>
      </div>
      <dl className="cmft-ws-facts">
        <div>
          <dt>{messages.admin_cmft_ws_connection()}</dt>
          <dd>
            <StatusText color={status.color}>{status.label}</StatusText>
          </dd>
        </div>
        <div>
          <dt>{messages.admin_cmft_ws_protocol()}</dt>
          <dd>
            {workspace.cmft_v2 && workspace.session_scoped_mcp
              ? messages.admin_cmft_ws_protocol_v2()
              : messages.admin_cmft_ws_protocol_upgrade()}
          </dd>
        </div>
        <div>
          <dt>{messages.admin_cmft_ws_scope_label()}</dt>
          <dd>{workspaceScopeLabel(workspace.mode)}</dd>
        </div>
      </dl>
    </section>
  );
}

function WorkspaceRow({
  device,
  onBind,
}: {
  device: CmftWorkspaceDevice;
  onBind: () => void;
}) {
  const status = deviceStatus(device);
  const name = workspaceDisplayName(device.name, device.workspace);
  const station = device.workspace?.station;
  return (
    <li className="cmft-machine-row">
      <div className="cmft-machine-row-top">
        <div className="cmft-ws-identity">
          <strong title={name}>{name}</strong>
          {station ? <span className="cmft-ws-station">{station}</span> : null}
          <div className="cmft-runtime-meta">
            <StatusText color={status.color}>{status.label}</StatusText>
            {device.cmft_v2 ? (
              <span className="cmft-type-tag">{messages.admin_cmft_ws_tag_v2()}</span>
            ) : null}
          </div>
        </div>
        <div className="cmft-machine-row-controls">
          <Button hierarchy="secondary-gray" onPress={onBind} size="medium">
            {messages.admin_cmft_ws_bind()}
          </Button>
        </div>
      </div>
    </li>
  );
}

/** The bound workspace's name, preferring what the Swarm's workspace list says of it. */
export function useBoundWorkspaceName(model: CmftModel, project: CmftProject): string {
  const { workspaces } = useAdminState(model.state);
  const bound = project.cmft_workspace;
  const device =
    bound && workspaces?.projectId === project.project_id
      ? workspaces.list?.workspaces.find(
          (candidate) => candidate.id === bound.device_id
        )
      : undefined;
  return device
    ? workspaceDisplayName(device.name, device.workspace)
    : workspaceDisplayName(bound?.name);
}

/** Where the Swarm's CMFT work runs and, for a bound workspace, which part of it. */
export function RuntimeSummary({
  model,
  project,
}: {
  model: CmftModel;
  project: CmftProject;
}) {
  const run = useAdminCommand();
  const workspace = project.cmft_workspace ?? null;
  const workspaceName = useBoundWorkspaceName(model, project);
  const online = project.sandboxes.filter(
    (sandbox) =>
      sandbox.state.trim().toLowerCase() === "running" && sandbox.station_online
  ).length;
  const scope = workspace?.mode ?? "full";

  return (
    <dl className="cmft-runtime-summary" data-testid="cmft-runtime-summary">
      <div className="cmft-runtime-summary-row">
        <dt>{messages.admin_cmft_runtime_label()}</dt>
        <dd>
          {workspace ? (
            <div className="cmft-runtime-summary-value">
              <strong title={workspaceName}>{workspaceName}</strong>
              <span>{messages.admin_cmft_runtime_workspace()}</span>
            </div>
          ) : project.sandboxes.length > 0 ? (
            <div className="cmft-runtime-summary-value">
              <strong>{messages.admin_cmft_runtime_managed()}</strong>
              <span className="admin-tabular-value">
                {messages.admin_cmft_runtime_managed_count({
                  online,
                  total: project.sandboxes.length,
                })}
              </span>
            </div>
          ) : (
            <span className="cmft-muted-cell">
              {messages.admin_cmft_runtime_none()}
            </span>
          )}
        </dd>
      </div>
      {workspace ? (
        <div className="cmft-runtime-summary-row">
          <dt>{messages.admin_cmft_ws_scope_label()}</dt>
          <dd>
            <div className="cmft-runtime-summary-value">
              <WorkspaceScopeSwitch
                label={messages.admin_cmft_ws_scope_label()}
                onChange={(mode) => run(model.requestSetWorkspaceMode(project, mode))}
                value={scope}
              />
              <span>{workspaceScopeDescription(scope)}</span>
            </div>
          </dd>
        </div>
      ) : null}
    </dl>
  );
}
