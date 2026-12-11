import type { ReactNode, Ref } from "react";
import { ScrollArea } from "../scroll-area";
import { LoadingIndicator } from "../LoadingIndicator";
import { ChevronRightSmallIcon, CubeIcon } from "../icons";
import {
  SettingsDetailHeader,
  type SettingsDetailStatus,
} from "./SettingsDetailHeader";

/**
 * Every button on Devices: the 28px toolbar button with 12px text that Drive's
 * Transfer uses. Use it with `size="sm"`: that size's `px-3` matches `px-lg`,
 * while the `px-md` of `size="xs"` would win over `px-lg` in the stylesheet.
 * A text link keeps its link style at 12px.
 */
export { settingsCompactButtonClassName as deviceSettingsButtonClassName } from "../settings-panel/SettingsPanel";
/** An overflow menu: a 28px icon button. Its padding hangs past the edge. */
export const deviceSettingsMenuClassName = "h-7 w-7";

export function DeviceSettingsSection({
  title,
  action,
  labelled = false,
  label,
  children,
}: {
  title: string;
  action?: ReactNode;
  /** Named by its title, as a region of the page. */
  labelled?: boolean;
  /** Names a region whose card says what it is itself, with no heading over it. */
  label?: string;
  children: ReactNode;
}) {
  const name = label ?? (labelled ? title : undefined);
  return (
    <section className="compute-section" {...(name ? { "aria-label": name } : {})}>
      {(title || action) && (
        <div className="compute-section-heading">
          {title && <h2>{title}</h2>}
          {action}
        </div>
      )}
      {children}
    </section>
  );
}
export function DeviceSettingsRow({
  title,
  description,
  icon,
  action,
  settingId,
  children,
}: {
  title: string;
  description?: string | undefined;
  icon?: ReactNode;
  action?: ReactNode;
  settingId?: string | undefined;
  children?: ReactNode;
}) {
  return (
    <div
      className="compute-row"
      {...(settingId ? { "data-setting-id": settingId } : {})}
    >
      <div>
        <p
          className={
            icon
              ? "compute-row-title compute-row-title--with-icon"
              : "compute-row-title"
          }
        >
          {icon ? (
            <span className="compute-row-icon" aria-hidden="true">
              {icon}
            </span>
          ) : null}
          {title}
        </p>
        {description && <p className="compute-row-description">{description}</p>}
        {children}
      </div>
      {action}
    </div>
  );
}
export function DeviceSettingsFacts({ rows }: { rows: [string, ReactNode][] }) {
  return (
    <dl>
      {rows.map(([label, value]) => (
        <div className="compute-fact" key={label}>
          <dt>{label}</dt>
          <dd>{value}</dd>
        </div>
      ))}
    </dl>
  );
}
export function DeviceSettingsStatus({
  children,
  tone = "neutral",
  pending = false,
}: {
  children: ReactNode;
  tone?: "good" | "warning" | "neutral";
  pending?: boolean;
}) {
  return (
    <output className="compute-status" data-tone={tone} data-pending={pending}>
      {pending && (
        <LoadingIndicator label={typeof children === "string" ? children : ""} />
      )}
      {children}
    </output>
  );
}
export function DeviceSettingsSteps({
  steps,
}: {
  steps: { label: string; phase: string | undefined; status: string }[];
}) {
  return (
    <ol className="compute-steps">
      {steps.map((step, i) => (
        <li key={step.label} data-phase={step.phase}>
          <span className="compute-step-number" aria-hidden>
            {step.phase === "ready" ? "✓" : i + 1}
          </span>
          <div>
            <p className="compute-row-title">{step.label}</p>
            <output className="compute-muted">{step.status}</output>
          </div>
        </li>
      ))}
    </ol>
  );
}
export function DeviceSettingsResource({
  name,
  description,
  status,
  statusNote,
  actions,
  onOpen,
}: {
  name: string;
  description: string;
  status: ReactNode;
  /** One short line under the status, such as why it is not ready. */
  statusNote?: string | undefined;
  actions: ReactNode;
  onOpen(): void;
}) {
  return (
    <div className="compute-workload">
      <button className="compute-resource" onClick={onOpen} aria-label={name}>
        <span className="comma-device__agent-mark" aria-hidden>
          <CubeIcon className="size-4" />
        </span>
        <span className="compute-resource-identity">
          <span className="compute-row-title">{name}</span>
          <span className="compute-muted">{description}</span>
        </span>
        {statusNote ? (
          <span className="compute-resource-state">
            {status}
            <span className="compute-muted">{statusNote}</span>
          </span>
        ) : (
          status
        )}
        <ChevronRightSmallIcon className="size-3 compute-chevron" />
      </button>
      {actions}
    </div>
  );
}
/**
 * A device's, a Shell's or the sandbox's own page: the same head as every
 * second-level settings page (SettingsDetailHeader), then what needs the
 * reader (a banner), then its sections.
 */
export function DeviceSettingsDetail({
  title,
  subtitle,
  icon,
  status,
  titleAction,
  banner,
  backLabel,
  onBack,
  headingRef,
  screen,
  children,
}: {
  title: string;
  subtitle: string;
  icon?: ReactNode;
  status?: SettingsDetailStatus | undefined;
  titleAction?: ReactNode;
  banner?: ReactNode;
  backLabel: string;
  onBack?: (() => void) | undefined;
  headingRef?: Ref<HTMLHeadingElement>;
  screen: string;
  children: ReactNode;
}) {
  return (
    <ScrollArea
      className="compute-scroll"
      orientation="vertical"
      edgeEffect="mask"
      edgeMask={{ endSize: 96, startSize: 48 }}
      scrollbarVisibility="hover"
    >
      <main className="compute-settings" data-compute-screen={screen}>
        <div className="compute-detail-head">
          <SettingsDetailHeader
            title={title}
            description={subtitle || undefined}
            icon={icon}
            status={status}
            backLabel={backLabel}
            onBack={onBack}
            titleAction={titleAction}
            {...(headingRef ? { headingRef } : {})}
          />
        </div>
        {banner ? <div className="compute-banner">{banner}</div> : null}
        {children}
      </main>
    </ScrollArea>
  );
}
