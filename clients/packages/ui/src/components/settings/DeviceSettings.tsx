import { useEffect, useId, useRef, useState, type ReactNode } from "react";
import { Button } from "../Button";
import { Dialog } from "../dialog";
import { SettingsAddButton, SettingsControlView } from "../settings-panel";
import {
  ChevronDownIcon,
  ChevronRightSmallIcon,
  CloudIcon,
  CodeIcon,
  ExclamationTriangleIcon,
  OpenAiIcon,
  ClaudeAiIcon,
  GeminiBrandIcon,
  GrokBrandIcon,
  DeepSeekBrandIcon,
  CopilotBrandIcon,
  CubeIcon,
  MacbookIcon,
  ReloadIcon,
} from "../icons";
import {
  CursorProviderLogo,
  DevinProviderLogo,
  HermesProviderLogo,
  KiroProviderLogo,
  PiProviderLogo,
} from "../provider-brand-logos";
import { ScrollArea, ScrollAreaLoadMore } from "../scroll-area";
import { LoadingIndicator } from "../LoadingIndicator";
import { cx } from "../utils";
import {
  DeviceSettingsDetail,
  DeviceSettingsFacts,
  DeviceSettingsRow,
  DeviceSettingsSection,
  deviceSettingsButtonClassName,
} from "./DeviceSettingsContent";
import {
  SettingsBanner,
  SettingsDisclosure,
  SettingsStatusText,
} from "./SettingsDetailHeader";

/** How far the workspace's agents may go on a computer. */
export type DeviceAccessLevel = "off" | "read" | "full";

/** The colour of a state: working, needing the person, or neither. */
export type DeviceSettingsTone = "good" | "warning" | "neutral";

export interface DeviceSettingsAgent {
  id: string;
  name: string;
  provider?: string;
  /** How it stands: shown beside its name on the computer's page. */
  status: string;
  ready: boolean;
  /** What was reported of it (its version), each a label and its value, under its name. */
  details?: readonly (readonly [string, string])[];
  /** What its runtime said of itself, under its details. */
  note?: string | undefined;
  /** The models it runs, under its name in place of its details (a still.fail station's). */
  models?: string | undefined;
}

/** One action on a computer's page: a button, or a row of its own with what it does. */
export interface DeviceSettingsAction {
  id: string;
  label: string;
  /** A row's line under its label (Manage). */
  description?: string | undefined;
  destructive?: boolean;
  onAction(): void;
}

export interface DeviceSettingsItem {
  id: string;
  name: string;
  /** Its connection, in a word (Online, Offline, Connecting). */
  status: string;
  loading?: boolean;
  connected: boolean;
  local?: boolean;
  /** A Comma device: its own icon, and no agents of its own. */
  commaDevice?: boolean;
  /** The workspace's Cloud VM: the cloud's icon. */
  cloud?: boolean;
  /** Its own mark in place of the computer's icon (a still.fail station's brand). */
  mark?: ReactNode;
  /** A short label beside its name on its page that says what it is ("still.fail station"). */
  badge?: string | undefined;
  /** The list row's line under its name: what it is and how it connects. */
  detail?: string | undefined;
  /** What needs the person on it, in place of its status at the row's trailing edge. */
  attention?: string | undefined;
  /** How this app reaches it now (Direct, Relay, Salix), on its page. */
  link?: string | undefined;
  /** What the agents section says when it has none, in place of the page's; null hides the section. */
  emptyAgentsLabel?: string | null;
  /** Hardware, source and identity, each a label and its value: its page's Details. */
  metadata?: readonly (readonly [string, string])[] | undefined;
  /** What its page lets the person open (its screen, its simulators). */
  actions?: readonly DeviceSettingsAction[];
  /** Rename and removal, a row each at the end of its page. */
  manage?: readonly DeviceSettingsAction[];
  /** What keeps it from Tasks, under its connection. */
  notice?: string | undefined;
  /** A part of its page of its own after its agents (the sandbox it hosts). */
  content?: ReactNode;
  /** Checking its agents again: running, failed, or ready to run. */
  runtimeCheck?:
    | {
        label: string;
        pending: boolean;
        disabled: boolean;
        error?: string | undefined;
        onCheck(): void;
      }
    | undefined;
  agents: DeviceSettingsAgent[];
  /** Its access value and control; none for a device without one (a still.fail station takes Tasks only). */
  access?:
    | {
        level: DeviceAccessLevel;
        disabled: boolean;
        onChange(level: DeviceAccessLevel): void;
      }
    | undefined;
}

/** Something that runs on a device (a Shell): a row of the same list, opening its own page. */
export interface DeviceSettingsWorkload {
  id: string;
  name: string;
  /** What it is and where it runs ("Shell · Studio Mac"). */
  detail: string;
  status: string;
  tone: DeviceSettingsTone;
  pending?: boolean;
  /** What needs the person on it, under its status. */
  attention?: string | undefined;
  onOpen(): void;
}

export interface DeviceSettingsProps {
  title: string;
  /** What the page is for, in one plain line under its title. */
  description?: string | undefined;
  addLabel: string;
  /**
   * What the Add dialog shows first: the install command for another
   * computer. A function gets the dialog's close, for an option that
   * continues in a dialog or page of its own.
   */
  addContent?: ReactNode | ((close: () => void) => ReactNode);
  /** What to do with it, in a line under the dialog's title. */
  addDescription?: string | undefined;
  /**
   * The other ways to add one (a Linux server, a Shell, a Comma device), kept
   * folded under `moreOptionsLabel` so the dialog leads with the one most
   * people need.
   */
  addOptions?: ReactNode | ((close: () => void) => ReactNode);
  moreOptionsLabel: string;
  /** Asking the Router to help add one instead. */
  guidedLabel: string;
  addDisabled?: boolean;
  /** The Router is busy with the last ask. */
  guidedDisabled?: boolean;
  localLabel: string;
  loadingLabel: string;
  emptyLabel: string;
  agentsLabel: string;
  emptyAgentsLabel: string;
  accessLabel: string;
  /** A device page's folded card of its own facts (hardware, identity, how it is reached). */
  deviceLabel: string;
  /** How this app reaches it, as one of those facts. */
  connectionLabel: string;
  /** A device page's heading over its rename and removal. */
  manageLabel: string;
  /** A device page's way back to the list. */
  backLabel: string;
  /** Opens a device's page, by the device's name. */
  openLabel(name: string): string;
  /** What a row that needs the person says at its trailing edge; the whole sentence is the line under its name. */
  attentionLabel: string;
  /** Each access level: its name and what it allows. */
  accessLevels: Record<DeviceAccessLevel, { label: string; description: string }>;
  closeLabel: string;
  devices: readonly DeviceSettingsItem[];
  /** The workspace's Cloud VM, a row after the online computers. */
  cloud?: DeviceSettingsItem | undefined;
  /** What runs on the devices (Shells), rows after the online computers and the Cloud VM. */
  workloads?: readonly DeviceSettingsWorkload[];
  /** An advisory banner above the top-level device list (e.g. a duplicate standalone CLI station on this computer). */
  notice?: ReactNode | undefined;
  /** Under the list: a Shell being created, a failed read of them, their pages. */
  workloadsFooter?: ReactNode;
  /** The device whose page shows instead of the list. */
  openId?: string | undefined;
  onOpen(id: string | undefined): void;
  children?: ReactNode;
  loading?: boolean;
  error?: string;
  hasMore?: boolean;
  /** Asks the Router; absent where no Router can be asked, and then the dialog does not offer it. */
  onGuided?: (() => void) | undefined;
  onLoadMore(): void;
}

function AgentIcon({ provider }: { provider: string | undefined }) {
  switch (provider) {
    case "codex":
      return <OpenAiIcon className="size-4" />;
    case "claude":
      return <ClaudeAiIcon className="size-4" />;
    case "agy":
      return <GeminiBrandIcon className="size-4" />;
    case "grok":
      return <GrokBrandIcon className="size-4" />;
    case "devin":
      return <DevinProviderLogo className="size-4" />;
    case "hermes":
      return <HermesProviderLogo className="size-4" />;
    case "kiro":
      return <KiroProviderLogo className="size-4" />;
    case "dsh":
      return <DeepSeekBrandIcon className="size-4" />;
    case "pi":
      return <PiProviderLogo className="size-4" />;
    case "cursor":
      return <CursorProviderLogo className="size-4" />;
    case "copilot":
      return <CopilotBrandIcon className="size-4" />;
    default:
      return <CubeIcon className="size-4" />;
  }
}

/** One row per agent: a computer with two Codex installs shows Codex once, with the best of their states. */
function agentRows(agents: readonly DeviceSettingsAgent[]) {
  const rows = new Map<string, DeviceSettingsAgent>();
  for (const agent of agents) {
    const key = agent.provider ?? agent.name;
    const held = rows.get(key);
    if (!held || (!held.ready && agent.ready)) rows.set(key, agent);
  }
  return [...rows.values()];
}

const deviceIcon = (device: DeviceSettingsItem) =>
  device.mark ??
  (device.cloud ? (
    <CloudIcon className="size-4" />
  ) : device.commaDevice ? (
    <CubeIcon className="size-4" />
  ) : (
    <MacbookIcon className="size-4" />
  ));

/**
 * A list row, a native settings row in height and rule: its mark, its name and what it is, how it
 * stands, and the way into its page. What needs the person takes the line under the name, whole,
 * and the trailing edge says only that it needs attention.
 */
function ListRow({
  icon,
  name,
  detail,
  status,
  tone,
  pending,
  attention,
  attentionLabel,
  dim,
  label,
  onOpen,
}: {
  icon: ReactNode;
  name: string;
  detail?: string | undefined;
  status: string;
  tone: DeviceSettingsTone;
  pending?: boolean | undefined;
  attention?: string | undefined;
  attentionLabel: string;
  dim?: boolean;
  label: string;
  onOpen(): void;
}) {
  const id = useId();
  const line = attention ?? detail;
  return (
    <button
      type="button"
      className="comma-devices__row"
      data-slot="device-row"
      data-dim={dim === true}
      aria-label={label}
      aria-describedby={line ? `${id}-line ${id}-state` : `${id}-state`}
      onClick={onOpen}
    >
      <span className="comma-devices__row-icon" aria-hidden="true">
        {icon}
      </span>
      <span className="comma-devices__row-identity">
        <span className="comma-devices__row-name">{name}</span>
        {line && (
          <span
            id={`${id}-line`}
            className="comma-devices__row-detail"
            data-attention={attention ? "true" : undefined}
          >
            {line}
          </span>
        )}
      </span>
      <span className="comma-devices__row-state" id={`${id}-state`}>
        <SettingsStatusText
          status={{
            label: attention ? attentionLabel : status,
            tone: attention ? "warning" : tone,
            ...(pending && !attention ? { loading: true } : {}),
          }}
        />
      </span>
      <ChevronRightSmallIcon className="comma-devices__row-chevron size-4" />
    </button>
  );
}

const workloadRow = (
  workload: DeviceSettingsWorkload,
  openLabel: (name: string) => string,
  attentionLabel: string
) => (
  <ListRow
    key={`workload:${workload.id}`}
    icon={<CodeIcon className="size-4" />}
    name={workload.name}
    detail={workload.detail}
    status={workload.status}
    tone={workload.tone}
    pending={workload.pending}
    attention={workload.attention}
    attentionLabel={attentionLabel}
    label={openLabel(workload.name)}
    onOpen={workload.onOpen}
  />
);

/** Shells alone in the list's card, where a page shows them without the devices (the sandbox page by itself). */
export function DeviceSettingsRows({
  workloads,
  openLabel,
  attentionLabel,
}: {
  workloads: readonly DeviceSettingsWorkload[];
  openLabel(name: string): string;
  /** What a row that needs the person says at its trailing edge. */
  attentionLabel: string;
}) {
  return (
    <div className="comma-devices__rows">
      {workloads.map((workload) => workloadRow(workload, openLabel, attentionLabel))}
    </div>
  );
}

/** One agent on a device's page: its mark, name and version, and whether it is there to run. */
function AgentRow({ agent }: { agent: DeviceSettingsAgent }) {
  const facts = agent.models
    ? agent.models
    : agent.details?.map(([, value]) => value).join(" · ");
  return (
    <div className="comma-device__agent">
      <span className="comma-device__agent-mark" aria-hidden="true">
        <AgentIcon provider={agent.provider} />
      </span>
      <span className="comma-device__agent-identity">
        <span className="comma-device__agent-name">{agent.name}</span>
        {facts && <span className="comma-device__agent-facts">{facts}</span>}
        {agent.note && <span className="comma-device__agent-facts">{agent.note}</span>}
      </span>
      {agent.status && (
        <span className="comma-device__agent-status" data-ready={agent.ready}>
          {agent.status}
        </span>
      )}
    </div>
  );
}

/**
 * A device's own page, as a first-time reader needs it: its name and whether
 * it is online up top, what keeps it from Tasks if anything, how far agents
 * may go on it, the coding agents it has, what it hosts, and its rename and
 * removal. Its hardware and how this app reaches it stay folded at the end.
 */
function DevicePage({
  device,
  props,
}: {
  device: DeviceSettingsItem;
  props: DeviceSettingsProps;
}) {
  const heading = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    heading.current?.focus();
  }, [device.id]);
  const check = device.runtimeCheck;
  const showAgents =
    !device.commaDevice &&
    !(device.emptyAgentsLabel === null && !device.agents.length && !check);
  // What it is, once: its badge, then the list's line where that says more.
  const subtitle = [
    ...new Set([
      device.badge,
      device.detail ?? (device.local ? props.localLabel : undefined),
    ]),
  ]
    .filter(Boolean)
    .join(" · ");
  const levels = props.accessLevels;
  // What few readers need: how this app reaches it, then its hardware and identity.
  const facts: [string, string][] = [
    ...(device.link ? [[props.connectionLabel, device.link] as [string, string]] : []),
    ...(device.metadata ?? []).map(
      ([label, value]) => [label, value] as [string, string]
    ),
  ];
  return (
    <DeviceSettingsDetail
      title={device.name}
      subtitle={subtitle}
      icon={deviceIcon(device)}
      status={{
        label: device.status,
        tone: device.connected ? "good" : "neutral",
        loading: device.loading === true,
      }}
      titleAction={
        device.actions?.length
          ? device.actions.map((action) => (
              <Button
                key={action.id}
                className={deviceSettingsButtonClassName}
                hierarchy="secondary-gray"
                size="medium"
                onPress={action.onAction}
              >
                {action.label}
              </Button>
            ))
          : undefined
      }
      banner={device.notice ? <SettingsBanner title={device.notice} /> : undefined}
      backLabel={props.backLabel}
      onBack={() => props.onOpen(undefined)}
      headingRef={heading}
      screen="device"
    >
      {device.access && (
        // The card names the setting itself, so no heading repeats it over the card.
        <DeviceSettingsSection title="" label={props.accessLabel}>
          <div className="compute-panel">
            <DeviceSettingsRow
              title={props.accessLabel}
              description={levels[device.access.level].description}
              action={
                <SettingsControlView
                  label={props.accessLabel}
                  control={{
                    type: "dropdown",
                    ariaLabel: `${device.name} ${props.accessLabel}`,
                    disabled: device.access.disabled,
                    value: device.access.level,
                    items: (["off", "read", "full"] as const).map((level) => ({
                      id: level,
                      label: levels[level].label,
                      subtitle: levels[level].description,
                    })),
                    onChange: (id) => {
                      const level = id as DeviceAccessLevel;
                      if (device.access && level !== device.access.level)
                        device.access.onChange(level);
                    },
                  }}
                />
              }
            />
          </div>
        </DeviceSettingsSection>
      )}
      {showAgents && (
        <DeviceSettingsSection
          title={props.agentsLabel}
          labelled
          action={
            check?.pending ? (
              <span className="comma-devices__row-status" aria-busy="true">
                <LoadingIndicator label={check.label} />
                {check.label}
              </span>
            ) : check?.error && !check.disabled ? (
              <Button
                // It keeps the header's 24px line: the 28px button hangs 2px past it each way.
                className={cx(deviceSettingsButtonClassName, "-my-xxs")}
                hierarchy="secondary-gray"
                size="medium"
                iconLeading={<ReloadIcon className="size-3.5" />}
                onPress={check.onCheck}
              >
                {check.label}
              </Button>
            ) : undefined
          }
        >
          <div className="compute-panel comma-device__agents">
            {check?.error && (
              <div className="comma-device__agent comma-device__problem" role="alert">
                <span className="comma-device__agent-mark" aria-hidden="true">
                  <ExclamationTriangleIcon className="size-4" />
                </span>
                <span className="comma-device__problem-label">{check.error}</span>
              </div>
            )}
            {!device.agents.length && device.emptyAgentsLabel !== null && (
              <p className="comma-device__empty">
                {device.connected
                  ? (device.emptyAgentsLabel ?? props.emptyAgentsLabel)
                  : device.status}
              </p>
            )}
            {agentRows(device.agents).map((agent) => (
              <AgentRow key={agent.id} agent={agent} />
            ))}
          </div>
        </DeviceSettingsSection>
      )}
      {device.content}
      {device.manage?.length ? (
        <DeviceSettingsSection title={props.manageLabel} labelled>
          <div className="compute-panel">
            {device.manage.map((entry) => (
              <DeviceSettingsRow
                key={entry.id}
                title={entry.label}
                description={entry.description}
                // A row's control, as Access's above it and every settings row's: one height and one
                // destructive style across the settings pages.
                action={
                  <SettingsControlView
                    label={entry.label}
                    control={{
                      type: "button",
                      label: entry.label,
                      ariaLabel: `${entry.label} ${device.name}`,
                      ...(entry.destructive ? { tone: "danger" as const } : {}),
                      onPress: entry.onAction,
                    }}
                  />
                }
              />
            ))}
          </div>
        </DeviceSettingsSection>
      ) : null}
      {facts.length ? (
        <div className="compute-section">
          <SettingsDisclosure title={props.deviceLabel}>
            <div className="compute-inset">
              <DeviceSettingsFacts rows={facts} />
            </div>
          </SettingsDisclosure>
        </div>
      ) : null}
      {props.error && (
        <p role="alert" className="compute-error">
          {props.error}
        </p>
      )}
    </DeviceSettingsDetail>
  );
}

/**
 * The Add dialog's other ways in, folded under one quiet row: most people add
 * a computer with the command above it, and the rest is there when asked for.
 */
function MoreOptions({ label, children }: { label: string; children: ReactNode }) {
  const [open, setOpen] = useState(false);
  const contentId = useId();
  return (
    <div className="flex flex-col gap-md" data-slot="device-add-more">
      <button
        type="button"
        aria-controls={contentId}
        aria-expanded={open}
        // A 44px target that keeps its quiet one-line look: the padding hangs past its neighbours.
        className="-mx-xs -my-lg flex w-fit cursor-pointer items-center gap-xs rounded-sm px-xs py-lg text-sm text-tertiary outline-none transition-colors duration-[var(--motion-duration-state-change)] ease-out hover:text-secondary focus-visible:ring-2 focus-visible:ring-brand"
        onClick={() => setOpen((shown) => !shown)}
      >
        {label}
        <ChevronDownIcon
          aria-hidden="true"
          className={cx(
            "size-4 transition-transform duration-[var(--motion-duration-disclosure-turn)] ease-out motion-reduce:transition-none",
            open && "rotate-180"
          )}
        />
      </button>
      <div id={contentId} className="flex flex-col gap-md" hidden={!open}>
        {children}
      </div>
    </div>
  );
}

export interface DeviceAddDialogProps {
  title: string;
  description?: string | undefined;
  closeLabel: string;
  /** Asking the Router to help add one instead; offered only with `onGuided`. */
  guidedLabel?: string | undefined;
  guidedDisabled?: boolean | undefined;
  onGuided?: (() => void) | undefined;
  /** The install command; a function gets the dialog's close. */
  content?: ReactNode | ((close: () => void) => ReactNode);
  /** The other ways in, folded under `moreOptionsLabel`; a function gets the dialog's close. */
  options?: ReactNode | ((close: () => void) => ReactNode);
  moreOptionsLabel: string;
  onClose(): void;
}

/**
 * Add device's dialog: the install command first, the other ways in folded under More options, Close (and help from
 * the Router where one can be asked). Settings › Devices and the New task window's machine menu both open it.
 */
export function DeviceAddDialog(props: DeviceAddDialogProps) {
  const close = props.onClose;
  return (
    <Dialog
      isOpen
      title={props.title}
      {...(props.description ? { description: props.description } : {})}
      onOpenChange={(open) => {
        if (!open) close();
      }}
      actions={[
        // Help from the Router where one can be asked, opposite Close.
        ...(props.onGuided && props.guidedLabel
          ? [
              {
                label: props.guidedLabel,
                hierarchy: "tertiary-gray" as const,
                leading: true,
                disabled: props.guidedDisabled === true,
                onPress: () => {
                  close();
                  props.onGuided?.();
                },
              },
            ]
          : []),
        {
          label: props.closeLabel,
          hierarchy: "secondary-gray",
          onPress: close,
        },
      ]}
    >
      <div className="flex flex-col gap-xl">
        {typeof props.content === "function" ? props.content(close) : props.content}
        {props.options ? (
          <MoreOptions label={props.moreOptionsLabel}>
            {typeof props.options === "function" ? props.options(close) : props.options}
          </MoreOptions>
        ) : null}
      </div>
    </Dialog>
  );
}

export function DeviceSettings(props: DeviceSettingsProps) {
  const [adding, setAdding] = useState(false);
  const all = [...props.devices, ...(props.cloud ? [props.cloud] : [])];
  const opened = all.find((device) => device.id === props.openId);
  // This computer first, then the others online, the Cloud VM, what runs on them, and the offline ones last.
  const online = props.devices.filter((device) => device.local || device.connected);
  const offline = props.devices.filter((device) => !device.local && !device.connected);
  const deviceRow = (device: DeviceSettingsItem) => (
    <ListRow
      key={device.id}
      icon={deviceIcon(device)}
      name={device.name}
      detail={device.detail}
      status={device.status}
      tone={device.connected ? "good" : "neutral"}
      pending={device.loading}
      attention={device.attention}
      attentionLabel={props.attentionLabel}
      dim={!device.connected && !device.local && !device.loading}
      label={props.openLabel(device.name)}
      onOpen={() => props.onOpen(device.id)}
    />
  );
  const rows = [
    ...online.map(deviceRow),
    ...(props.cloud ? [deviceRow(props.cloud)] : []),
    ...(props.workloads ?? []).map((workload) =>
      workloadRow(workload, props.openLabel, props.attentionLabel)
    ),
    ...offline.map(deviceRow),
  ];
  return (
    <div className="comma-devices" data-slot="device-settings">
      {opened ? (
        <DevicePage device={opened} props={props} />
      ) : (
        <ScrollArea
          className="min-h-0 flex-1"
          viewportClassName="h-full"
          edgeEffect="mask"
          orientation="vertical"
          scrollbarVisibility="hover"
        >
          {/* The title is part of the page and scrolls with the list. */}
          <div className="comma-devices__column">
            <header className="comma-devices__header">
              <h1>{props.title}</h1>
              <SettingsAddButton
                label={props.addLabel}
                disabled={props.addDisabled === true}
                onPress={() => setAdding(true)}
              />
              {props.description ? (
                <p className="comma-devices__description">{props.description}</p>
              ) : null}
            </header>
            <div className="comma-devices__list">
              {props.notice ? (
                <p className="comma-devices__notice">{props.notice}</p>
              ) : null}
              {/* A later page shows its progress at the end of the list. */}
              {props.loading && !props.hasMore && !rows.length && (
                <output className="comma-devices__notice">{props.loadingLabel}</output>
              )}
              {props.error && (
                <p className="comma-devices__notice" role="alert">
                  {props.error}
                </p>
              )}
              {!props.loading && !props.error && !rows.length && (
                <p className="comma-devices__notice">{props.emptyLabel}</p>
              )}
              {rows.length > 0 && <div className="comma-devices__rows">{rows}</div>}
              {props.workloadsFooter}
            </div>
            {props.children}
            <ScrollAreaLoadMore
              className="comma-devices__pagination"
              failed={props.error !== undefined}
              hasMore={props.hasMore === true}
              loading={props.loading}
              onLoadMore={props.onLoadMore}
            />
          </div>
        </ScrollArea>
      )}
      {adding && (
        <DeviceAddDialog
          title={props.addLabel}
          description={props.addDescription}
          closeLabel={props.closeLabel}
          guidedLabel={props.guidedLabel}
          guidedDisabled={props.guidedDisabled}
          onGuided={props.onGuided}
          content={props.addContent}
          options={props.addOptions}
          moreOptionsLabel={props.moreOptionsLabel}
          onClose={() => setAdding(false)}
        />
      )}
    </div>
  );
}
