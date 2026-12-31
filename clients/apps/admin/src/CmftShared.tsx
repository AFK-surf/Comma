import { Badge, type BadgeColor } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown, type DropdownItem } from "@comma/ui/components/dropdown";
import {
  AnthropicBrandIcon,
  CodexBrandIcon,
  CopilotBrandIcon,
  GeminiBrandIcon,
  GrokBrandIcon,
  OpencodeBrandIcon,
  PlusIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { useMemo, useState } from "react";
import type {
  CmftAuthKind,
  CmftProject,
  CmftSandbox,
  CmftSubscriptionAccount,
  CmftSubscriptionPool,
} from "./adminApi";
import { useAdminCommand } from "./adminRuntime";
import { NativeField, StatusText } from "./adminUi";
import { defaultPoolNameForProvider, type CmftModel } from "./CmftModel";
import {
  accountDisplayWindows,
  accountHasIssue,
  accountNeedsReimport,
  accountProfileGroup,
  accountStatusOf,
  accountStatusSortKey,
  alignQuotaWindows,
  normalizeQuotaMark,
  quotaPartMark,
  quotaParts,
  type PresentedQuotaWindow,
  type QuotaCompactGroup,
} from "./cmftQuota";
import { messages } from "@comma/i18n";
import { useCommaMessages } from "@comma/i18n/react";

export const cmftProviders = ["anthropic", "openai", "gemini"] as const;
export const cmftAuthKinds: ReadonlyArray<CmftAuthKind> = [
  "oauth_token",
  "api_key",
  "session_json",
];

const UNASSIGNED_VALUE = "__unassigned__";

function useProviderItems() {
  const catalog = useCommaMessages();
  return useMemo<DropdownItem[]>(
    () =>
      cmftProviders.map((item) => ({
        id: item,
        label: providerDisplayName(item, catalog),
      })),
    [catalog]
  );
}

export function providerDisplayName(provider: string, catalog = messages): string {
  switch (provider.trim().toLowerCase()) {
    case "anthropic":
      return catalog.admin_cmft_provider_anthropic();
    case "openai":
      return catalog.admin_cmft_provider_openai();
    case "gemini":
    case "google":
      return catalog.admin_cmft_provider_google();
    default: {
      const clean = provider.trim();
      return clean ? clean.charAt(0).toUpperCase() + clean.slice(1) : "—";
    }
  }
}

export function isApiKeyAccount(account: CmftSubscriptionAccount): boolean {
  const kind = account.auth_kind.trim().toLowerCase();
  return kind === "api_key" || kind === "key";
}

export function authKindShortLabel(authKind: string): string {
  const kind = authKind.trim().toLowerCase();
  return kind === "api_key" || kind === "key"
    ? messages.admin_cmft_tag_api_key()
    : messages.admin_cmft_tag_subscription();
}

export function computeNowMs(
  accounts: ReadonlyArray<CmftSubscriptionAccount>,
  loadedAtMs: number
): number {
  let latest = 0;
  for (const account of accounts) {
    if (
      typeof account.quota?.checkedAt === "number" &&
      account.quota.checkedAt > latest
    ) {
      latest = account.quota.checkedAt;
    }
  }
  return latest > 0 ? latest : loadedAtMs;
}

export interface MachineStatusDisplay {
  readonly color: BadgeColor;
  readonly label: string;
}

export function singleMachineStatus(sandbox: CmftSandbox): MachineStatusDisplay {
  const state = sandbox.state.trim().toLowerCase();
  if (state === "error") {
    return { color: "error", label: messages.admin_cmft_machine_error() };
  }
  if (state === "deleting") {
    return { color: "gray", label: messages.admin_cmft_machine_deleting() };
  }
  if (state === "provisioning" || state === "restarting") {
    return { color: "warning", label: messages.admin_cmft_machine_starting() };
  }
  if (state === "stopped") {
    return { color: "gray", label: messages.admin_cmft_machine_stopped() };
  }
  if (state === "running") {
    return sandbox.station_online
      ? { color: "success", label: messages.admin_cmft_machine_online() }
      : { color: "warning", label: messages.admin_cmft_machine_offline() };
  }
  return { color: "gray", label: messages.admin_cmft_machine_offline() };
}

export function projectMachineStatus(
  sandboxes: ReadonlyArray<CmftSandbox>
): MachineStatusDisplay {
  if (sandboxes.length === 0) {
    return { color: "gray", label: messages.admin_cmft_machine_not_created() };
  }
  if (
    sandboxes.some(
      (sandbox) =>
        sandbox.state.trim().toLowerCase() === "running" && sandbox.station_online
    )
  ) {
    return { color: "success", label: messages.admin_cmft_machine_online() };
  }
  if (
    sandboxes.some((sandbox) => {
      const state = sandbox.state.trim().toLowerCase();
      return state === "provisioning" || state === "restarting";
    })
  ) {
    return { color: "warning", label: messages.admin_cmft_machine_starting() };
  }
  if (sandboxes.some((sandbox) => sandbox.state.trim().toLowerCase() === "error")) {
    return { color: "error", label: messages.admin_cmft_machine_error() };
  }
  if (sandboxes.some((sandbox) => sandbox.state.trim().toLowerCase() === "running")) {
    return { color: "warning", label: messages.admin_cmft_machine_offline() };
  }
  if (sandboxes.some((sandbox) => sandbox.state.trim().toLowerCase() === "stopped")) {
    return { color: "gray", label: messages.admin_cmft_machine_stopped() };
  }
  if (sandboxes.some((sandbox) => sandbox.state.trim().toLowerCase() === "deleting")) {
    return { color: "gray", label: messages.admin_cmft_machine_deleting() };
  }
  return { color: "gray", label: messages.admin_cmft_machine_offline() };
}

export function primarySandboxOf(project: CmftProject): CmftSandbox | undefined {
  return (
    project.sandboxes.find(
      (sandbox) =>
        sandbox.state.trim().toLowerCase() === "running" && sandbox.station_online
    ) ?? project.sandboxes[0]
  );
}

export interface SwarmMachineOption {
  readonly id: string;
  readonly orgName: string;
  readonly projectId: string;
  readonly projectName: string;
  readonly sandboxName: string;
  readonly multiMachine: boolean;
}

export function swarmMachineOptionsOf(
  projects: ReadonlyArray<CmftProject>
): ReadonlyArray<SwarmMachineOption> {
  const options: SwarmMachineOption[] = [];
  for (const project of projects) {
    const multiMachine = project.sandboxes.length > 1;
    for (const sandbox of project.sandboxes) {
      options.push({
        id: sandbox.id,
        multiMachine,
        orgName: project.org_name,
        projectId: project.project_id,
        projectName: project.project_name,
        sandboxName: sandbox.sandbox_name,
      });
    }
  }
  return options;
}

export function ProviderBrandMark({
  account,
}: {
  account: Pick<CmftSubscriptionAccount, "auth_kind" | "metadata" | "provider">;
}) {
  const group = accountProfileGroup(account as CmftSubscriptionAccount);
  const provider = account.provider.trim().toLowerCase();

  if (group === "claude" || (group === "key" && provider === "anthropic")) {
    return <AnthropicBrandIcon aria-hidden="true" className="cmft-brand-icon" />;
  }
  if (group === "chatgpt" || (group === "key" && provider === "openai")) {
    return <CodexBrandIcon aria-hidden="true" className="cmft-brand-icon" />;
  }
  if (
    group === "agy" ||
    group === "colab" ||
    (group === "key" && (provider === "google" || provider === "gemini"))
  ) {
    return <GeminiBrandIcon aria-hidden="true" className="cmft-brand-icon" />;
  }
  if (group === "grok") {
    return <GrokBrandIcon aria-hidden="true" className="cmft-brand-icon" />;
  }
  if (group === "copilot") {
    return <CopilotBrandIcon aria-hidden="true" className="cmft-brand-icon" />;
  }
  if (group === "opencode") {
    return <OpencodeBrandIcon aria-hidden="true" className="cmft-brand-icon" />;
  }
  return (
    <span aria-hidden="true" className="cmft-brand-fallback">
      {account.provider.slice(0, 1).toUpperCase()}
    </span>
  );
}

export function QuotaPill({
  group = "",
  minWidth = 0,
  window: w,
}: {
  group?: string;
  minWidth?: number;
  window: PresentedQuotaWindow;
}) {
  const displayMark = group ? quotaPartMark(group, w.mark) : normalizeQuotaMark(w.mark);
  const clamped = Math.max(0, Math.min(100, w.left));
  const style = minWidth > 0 ? { minWidth: `${minWidth}px` } : undefined;

  if (w.left === 0 && w.refillShort) {
    return (
      <span className="cmft-q-chip" data-level="red" style={style}>
        <span className="cmft-q-mark">{displayMark}</span>
        <span className="cmft-q-reset">
          <span aria-hidden="true">↻</span> {w.refillShort}
        </span>
      </span>
    );
  }

  return (
    <span className="cmft-q-chip" data-level={w.level} style={style}>
      <span
        aria-hidden="true"
        className="cmft-q-fill"
        style={{ width: `${clamped}%` }}
      />
      <span className="cmft-q-mark">{displayMark}</span>
      <span className="cmft-q-pct">{clamped}%</span>
    </span>
  );
}

function QuotaAbsentSlot({ mark, minWidth }: { mark: string; minWidth: number }) {
  return (
    <span
      aria-hidden="true"
      className="cmft-q-absent"
      style={minWidth > 0 ? { minWidth: `${minWidth}px` } : undefined}
    >
      {mark}
    </span>
  );
}

export function AccountQuotaDisplay({
  account,
  compact = false,
  compactGroup,
  nowMs,
}: {
  account: CmftSubscriptionAccount;
  compact?: boolean;
  compactGroup?: QuotaCompactGroup;
  nowMs: number;
}) {
  const windows = accountDisplayWindows(account, nowMs);
  const detail = account.last_error?.trim() || undefined;

  if (windows.length === 0) {
    const status = accountStatusOf(account, nowMs);
    const color: BadgeColor =
      status.tone === "red" ? "error" : status.tone === "amber" ? "warning" : "success";
    return (
      <span className="cmft-quota-status-wrap" title={detail}>
        <StatusText color={color}>{status.label}</StatusText>
      </span>
    );
  }

  if (compact) {
    const visibleWindows = windows.slice(0, 2);
    return (
      <div className="cmft-q-row" title={detail}>
        {visibleWindows.map((w, idx) => (
          <QuotaPill key={`${w.mark}-${idx}`} window={w} />
        ))}
      </div>
    );
  }

  const parts = quotaParts(windows);
  const hasNamedPools = parts.some((part) => part.group !== "");

  if (!hasNamedPools) {
    if (compactGroup && compactGroup.columns.length > 0) {
      const aligned = alignQuotaWindows(windows, compactGroup.columns, (w) =>
        normalizeQuotaMark(w.mark)
      );
      return (
        <div className="cmft-q-row" title={detail}>
          {aligned.map((slot, idx) => {
            const colIdx = compactGroup.columns.indexOf(slot.mark);
            const minWidth = colIdx >= 0 ? (compactGroup.colWidths[colIdx] ?? 0) : 0;
            return slot.window ? (
              <QuotaPill
                key={`${slot.mark}-${idx}`}
                minWidth={minWidth}
                window={slot.window}
              />
            ) : (
              <QuotaAbsentSlot
                key={`absent-${slot.mark}-${idx}`}
                mark={slot.mark}
                minWidth={minWidth}
              />
            );
          })}
        </div>
      );
    }
    return (
      <div className="cmft-q-row" title={detail}>
        {windows.map((w, idx) => (
          <QuotaPill key={`${w.mark}-${idx}`} window={w} />
        ))}
      </div>
    );
  }

  return (
    <div className="cmft-q-multi" title={detail}>
      {parts.map((part, pIdx) => {
        const labelStyle =
          compactGroup && compactGroup.poolLabelW > 0
            ? { minWidth: `${compactGroup.poolLabelW}px` }
            : undefined;
        const slots =
          compactGroup && compactGroup.poolColumns.length > 0
            ? alignQuotaWindows(part.windows, compactGroup.poolColumns, (w) =>
                quotaPartMark(part.group, w.mark)
              )
            : part.windows.map((w) => ({
                mark: quotaPartMark(part.group, w.mark),
                window: w,
              }));
        return (
          <div className="cmft-q-pool-line" key={`${part.group || "base"}-${pIdx}`}>
            {part.group ? (
              <span className="cmft-q-pool-name" style={labelStyle}>
                {part.group}
              </span>
            ) : null}
            <div className="cmft-q-row">
              {slots.map((slot, idx) => {
                const colIdx = compactGroup
                  ? compactGroup.poolColumns.indexOf(slot.mark)
                  : -1;
                const minWidth =
                  compactGroup && colIdx >= 0
                    ? (compactGroup.poolColWidths[colIdx] ?? 0)
                    : 0;
                return slot.window ? (
                  <QuotaPill
                    group={part.group}
                    key={`${part.group}-${slot.mark}-${idx}`}
                    minWidth={minWidth}
                    window={slot.window}
                  />
                ) : (
                  <QuotaAbsentSlot
                    key={`absent-${part.group}-${slot.mark}-${idx}`}
                    mark={slot.mark}
                    minWidth={minWidth}
                  />
                );
              })}
            </div>
          </div>
        );
      })}
    </div>
  );
}

export function ModePill({ mode }: { mode: "cloud" | "cmft" }) {
  return (
    <Badge color={mode === "cmft" ? "blue" : "gray"} size="sm" type="pill-color">
      {mode === "cmft"
        ? messages.admin_cmft_mode_cmft()
        : messages.admin_cmft_mode_cloud()}
    </Badge>
  );
}

/** Validates user-entered credentials according to the selected account type. */
export function validateCredential(
  authKind: CmftAuthKind,
  raw: string
):
  | { readonly ok: true; readonly credential: string }
  | { readonly ok: false; readonly error: string } {
  const credential = raw.trim();
  if (!credential) {
    return { ok: false, error: messages.admin_cmft_credential_required() };
  }
  if (authKind === "session_json") {
    try {
      const parsed: unknown = JSON.parse(credential);
      if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
        return { ok: false, error: messages.admin_cmft_invalid_session_json() };
      }
    } catch {
      return { ok: false, error: messages.admin_cmft_invalid_session_json() };
    }
  }
  return { ok: true, credential };
}

function AuthKindSelector({
  onChange,
  value,
}: {
  onChange: (kind: CmftAuthKind) => void;
  value: CmftAuthKind;
}) {
  const options: ReadonlyArray<{
    readonly description: string;
    readonly id: CmftAuthKind;
    readonly title: string;
  }> = [
    {
      description: messages.admin_cmft_access_oauth_desc(),
      id: "oauth_token",
      title: messages.admin_cmft_access_oauth_title(),
    },
    {
      description: messages.admin_cmft_access_api_key_desc(),
      id: "api_key",
      title: messages.admin_cmft_access_api_key_title(),
    },
    {
      description: messages.admin_cmft_access_session_json_desc(),
      id: "session_json",
      title: messages.admin_cmft_access_session_json_title(),
    },
  ];

  return (
    <fieldset className="cmft-kind-fieldset">
      <legend>{messages.admin_cmft_account_access_kind()}</legend>
      <div className="cmft-kind-grid">
        {options.map((option) => {
          const selected = value === option.id;
          return (
            <button
              aria-pressed={selected}
              className="cmft-kind-card"
              data-selected={selected ? "true" : "false"}
              key={option.id}
              onClick={() => onChange(option.id)}
              type="button"
            >
              <strong>{option.title}</strong>
              <span>{option.description}</span>
            </button>
          );
        })}
      </div>
    </fieldset>
  );
}

function CredentialSecretInput({
  authKind,
  onChange,
  value,
}: {
  authKind: CmftAuthKind;
  onChange: (value: string) => void;
  value: string;
}) {
  if (authKind === "session_json") {
    return (
      <NativeField
        hint={messages.admin_cmft_secret_write_only_hint()}
        label={messages.admin_cmft_session_json_label()}
      >
        <textarea
          onChange={(event) => onChange(event.target.value)}
          placeholder={messages.admin_cmft_session_json_placeholder()}
          required
          value={value}
        />
      </NativeField>
    );
  }
  return (
    <InputField
      autoComplete="off"
      className="w-full"
      hint={messages.admin_cmft_secret_write_only_hint()}
      label={
        authKind === "api_key"
          ? messages.admin_cmft_api_key_label()
          : messages.admin_cmft_oauth_token_label()
      }
      onChange={(event) => onChange(event.target.value)}
      placeholder={
        authKind === "api_key"
          ? messages.admin_cmft_api_key_placeholder()
          : messages.admin_cmft_oauth_token_placeholder()
      }
      required
      type="password"
      value={value}
    />
  );
}

export function AddAccountDialog({
  fixedTarget,
  isOpen,
  model,
  onClose,
  pools,
  swarmOptions,
}: {
  fixedTarget?: {
    readonly orgName: string;
    readonly projectName: string;
    readonly sandboxId: string;
  };
  isOpen: boolean;
  model: CmftModel;
  onClose: () => void;
  pools: ReadonlyArray<CmftSubscriptionPool>;
  swarmOptions: ReadonlyArray<SwarmMachineOption>;
}) {
  const unassignedLabel = useCommaMessages().admin_cmft_assign_swarm_unassigned();
  const run = useAdminCommand();
  const [provider, setProvider] = useState<string>(cmftProviders[0]);
  const [poolId, setPoolId] = useState("");
  const [label, setLabel] = useState("");
  const [authKind, setAuthKind] = useState<CmftAuthKind>("oauth_token");
  const [credential, setCredential] = useState("");
  const [sandboxId, setSandboxId] = useState(
    fixedTarget ? fixedTarget.sandboxId : UNASSIGNED_VALUE
  );
  const [enabled, setEnabled] = useState(true);
  const [validationError, setValidationError] = useState<string | undefined>(undefined);

  const matchingPools = useMemo(
    () =>
      pools.filter(
        (pool) => pool.provider.trim().toLowerCase() === provider.trim().toLowerCase()
      ),
    [pools, provider]
  );

  const resolvedPoolId = matchingPools.some((pool) => pool.id === poolId)
    ? poolId
    : (matchingPools[0]?.id ?? "");

  const providerItems = useProviderItems();

  const swarmDropdownItems: DropdownItem[] = useMemo(
    () => [
      {
        id: UNASSIGNED_VALUE,
        label: unassignedLabel,
      },
      ...swarmOptions.map((option) => ({
        id: option.id,
        label: option.projectName,
        subtitle: option.multiMachine
          ? `${option.orgName} (${option.sandboxName})`
          : option.orgName,
      })),
    ],
    [swarmOptions, unassignedLabel]
  );

  const selectedSandboxId = fixedTarget
    ? fixedTarget.sandboxId
    : sandboxId === UNASSIGNED_VALUE
      ? undefined
      : sandboxId;

  const selectedSwarmName = fixedTarget
    ? fixedTarget.projectName
    : swarmOptions.find((item) => item.id === selectedSandboxId)?.projectName;

  const handleSubmit = () => {
    const trimmedLabel = label.trim();
    if (!trimmedLabel) return;
    const validated = validateCredential(authKind, credential);
    if (!validated.ok) {
      setValidationError(validated.error);
      return;
    }
    setValidationError(undefined);
    run(
      model.requestCreateAccount(
        {
          input: {
            authKind,
            credential: validated.credential,
            enabled,
            label: trimmedLabel,
            provider,
            ...(selectedSandboxId ? { sandboxId: selectedSandboxId } : {}),
          },
          ...(resolvedPoolId ? { poolId: resolvedPoolId } : {}),
          ...(selectedSwarmName ? { targetSwarmName: selectedSwarmName } : {}),
        },
        () => {
          setCredential("");
          onClose();
        }
      )
    );
  };

  return (
    <Dialog
      actions={[
        {
          hierarchy: "secondary-gray",
          label: messages.admin_cancel(),
          onPress: onClose,
        },
        {
          disabled: !label.trim() || !credential.trim(),
          hierarchy: "primary",
          label: fixedTarget
            ? messages.admin_cmft_add_and_assign()
            : messages.admin_cmft_add_account(),
          onPress: handleSubmit,
        },
      ]}
      className="cmft-modal-dialog"
      description={
        fixedTarget
          ? messages.admin_cmft_add_account_for_swarm({
              name: `${fixedTarget.projectName} (${fixedTarget.orgName})`,
            })
          : messages.admin_cmft_add_account_desc()
      }
      isOpen={isOpen}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      showCloseButton
      title={messages.admin_cmft_add_account()}
    >
      <div className="cmft-dialog-body">
        <div className="cmft-form-row-two">
          <Dropdown
            ariaLabel={messages.admin_cmft_account_provider()}
            className="w-full"
            items={providerItems}
            label={messages.admin_cmft_account_provider()}
            onChange={(value) => {
              setProvider(value);
              setPoolId("");
            }}
            size="sm"
            value={provider}
          />
          <InputField
            className="w-full"
            fieldSize="sm"
            label={messages.admin_cmft_account_label()}
            onChange={(event) => setLabel(event.target.value)}
            placeholder={messages.admin_cmft_account_label_placeholder()}
            required
            value={label}
          />
        </div>

        <AuthKindSelector
          onChange={(kind) => {
            setAuthKind(kind);
            setValidationError(undefined);
          }}
          value={authKind}
        />

        <CredentialSecretInput
          authKind={authKind}
          onChange={(value) => {
            setCredential(value);
            if (validationError) setValidationError(undefined);
          }}
          value={credential}
        />

        {!fixedTarget ? (
          <Dropdown
            ariaLabel={messages.admin_cmft_assign_swarm_label()}
            className="w-full"
            disabled={swarmOptions.length === 0}
            {...(swarmOptions.length === 0
              ? { hint: messages.admin_cmft_assign_swarm_none() }
              : {})}
            items={swarmDropdownItems}
            label={messages.admin_cmft_assign_swarm_label()}
            onChange={setSandboxId}
            size="sm"
            value={sandboxId}
          />
        ) : null}

        {matchingPools.length > 1 ? (
          <Dropdown
            ariaLabel={messages.admin_cmft_pool_label()}
            className="w-full"
            items={matchingPools.map((pool) => ({
              id: pool.id,
              label: pool.name,
            }))}
            label={messages.admin_cmft_pool_label()}
            onChange={setPoolId}
            size="sm"
            value={resolvedPoolId}
          />
        ) : matchingPools.length === 0 ? (
          <p className="cmft-auto-pool-hint">
            {messages.admin_cmft_pool_auto_hint({
              name: defaultPoolNameForProvider(provider),
            })}
          </p>
        ) : null}

        <label className="cmft-checkbox-row">
          <input
            checked={enabled}
            onChange={(event) => setEnabled(event.target.checked)}
            type="checkbox"
          />
          <span>{messages.admin_cmft_account_enabled_label()}</span>
        </label>

        {validationError ? (
          <p className="admin-review-error" role="alert">
            {validationError}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}

export function AssignExistingAccountDialog({
  accounts,
  isOpen,
  model,
  nowMs,
  onClose,
  onSwitchToAdd,
  sandboxId,
  swarmName,
}: {
  accounts: ReadonlyArray<CmftSubscriptionAccount>;
  isOpen: boolean;
  model: CmftModel;
  nowMs: number;
  onClose: () => void;
  onSwitchToAdd: () => void;
  sandboxId: string;
  swarmName: string;
}) {
  const run = useAdminCommand();
  const candidates = useMemo(() => {
    return accounts
      .filter((account) => !account.sandbox_id)
      .map((account) => ({
        account,
        blocked: accountNeedsReimport(account, sandboxId),
      }))
      .toSorted((a, b) => {
        if (a.blocked !== b.blocked) return a.blocked ? 1 : -1;
        const aHealthy =
          a.account.enabled && !accountHasIssue(a.account, nowMs) ? 0 : 1;
        const bHealthy =
          b.account.enabled && !accountHasIssue(b.account, nowMs) ? 0 : 1;
        if (aHealthy !== bHealthy) return aHealthy - bHealthy;
        const [ka0, ka1] = accountStatusSortKey(a.account, nowMs);
        const [kb0, kb1] = accountStatusSortKey(b.account, nowMs);
        if (ka0 !== kb0) return kb0 - ka0;
        if (ka1 !== kb1) return kb1 - ka1;
        return a.account.label.localeCompare(b.account.label);
      });
  }, [accounts, nowMs, sandboxId]);

  const assignableCount = candidates.filter((item) => !item.blocked).length;
  const hasBlocked = candidates.some((item) => item.blocked);

  return (
    <Dialog
      actions={[
        {
          hierarchy: "secondary-gray",
          label: messages.admin_cancel(),
          onPress: onClose,
        },
      ]}
      className="cmft-modal-dialog"
      description={messages.admin_cmft_assign_existing_desc({ name: swarmName })}
      isOpen={isOpen}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      showCloseButton
      title={messages.admin_cmft_assign_existing_title()}
    >
      <div className="cmft-dialog-body">
        {candidates.length === 0 ? (
          <div className="cmft-picker-empty">
            <p>{messages.admin_cmft_assign_existing_empty()}</p>
            <Button
              hierarchy="secondary-gray"
              iconLeading={<PlusIcon />}
              onPress={() => {
                onClose();
                onSwitchToAdd();
              }}
              size="medium"
            >
              {messages.admin_cmft_assign_existing_empty_action()}
            </Button>
          </div>
        ) : (
          <>
            <ul className="cmft-picker-list">
              {candidates.map(({ account, blocked }) => (
                <li key={account.id}>
                  <button
                    className="cmft-picker-item"
                    data-blocked={blocked ? "true" : "false"}
                    disabled={blocked}
                    onClick={() =>
                      run(model.requestAssignAccount(account, sandboxId, onClose))
                    }
                    type="button"
                  >
                    <div className="cmft-picker-item-main">
                      <ProviderBrandMark account={account} />
                      <div className="cmft-picker-item-copy">
                        <div className="cmft-account-title-row">
                          <strong className="cmft-account-label">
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
                        <AccountQuotaDisplay account={account} compact nowMs={nowMs} />
                      </div>
                    </div>
                    <span className="cmft-picker-cta">
                      {blocked
                        ? messages.admin_cmft_assign_rotate_required_hint()
                        : messages.admin_cmft_assign()}
                    </span>
                  </button>
                </li>
              ))}
            </ul>

            {hasBlocked ? (
              <div className="cmft-warning-callout" role="note">
                <span aria-hidden="true" className="cmft-callout-dot" />
                <p>{messages.admin_cmft_assign_reimport_blocked_note()}</p>
              </div>
            ) : null}

            {assignableCount === 0 ? (
              <div>
                <Button
                  hierarchy="secondary-gray"
                  iconLeading={<PlusIcon />}
                  onPress={() => {
                    onClose();
                    onSwitchToAdd();
                  }}
                  size="medium"
                >
                  {messages.admin_cmft_assign_existing_empty_action()}
                </Button>
              </div>
            ) : null}
          </>
        )}
      </div>
    </Dialog>
  );
}

export function AssignSwarmDialog({
  account,
  isOpen,
  model,
  onClose,
  swarmOptions,
}: {
  account: CmftSubscriptionAccount;
  isOpen: boolean;
  model: CmftModel;
  onClose: () => void;
  swarmOptions: ReadonlyArray<SwarmMachineOption>;
}) {
  const unassignedLabel = useCommaMessages().admin_cmft_assign_swarm_unassigned();
  const run = useAdminCommand();
  const initialValue = account.sandbox_id ?? UNASSIGNED_VALUE;
  const [selected, setSelected] = useState(initialValue);

  const items: DropdownItem[] = useMemo(() => {
    const out: DropdownItem[] = [
      {
        id: UNASSIGNED_VALUE,
        label: unassignedLabel,
      },
      ...swarmOptions.map((option) => ({
        id: option.id,
        label: option.projectName,
        subtitle: option.multiMachine
          ? `${option.orgName} (${option.sandboxName})`
          : option.orgName,
      })),
    ];
    if (
      account.sandbox_id &&
      !swarmOptions.some((option) => option.id === account.sandbox_id)
    ) {
      out.push({
        id: account.sandbox_id,
        label: account.sandbox_name || account.sandbox_id,
      });
    }
    return out;
  }, [account.sandbox_id, account.sandbox_name, swarmOptions, unassignedLabel]);

  const targetSandboxId = selected === UNASSIGNED_VALUE ? null : selected;
  const unchanged = targetSandboxId === (account.sandbox_id ?? null);
  const blockedByHandover =
    targetSandboxId !== null && accountNeedsReimport(account, targetSandboxId);
  const movingOauth =
    !blockedByHandover && !isApiKeyAccount(account) && Boolean(account.sandbox_id);

  return (
    <Dialog
      actions={[
        {
          hierarchy: "secondary-gray",
          label: messages.admin_cancel(),
          onPress: onClose,
        },
        {
          disabled: unchanged || blockedByHandover,
          hierarchy: "primary",
          label: messages.admin_cmft_assign_submit(),
          onPress: () =>
            run(model.requestAssignAccount(account, targetSandboxId, onClose)),
        },
      ]}
      className="cmft-modal-dialog"
      description={account.label}
      isOpen={isOpen}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      showCloseButton
      title={messages.admin_cmft_assign_title()}
    >
      <div className="cmft-dialog-body">
        {blockedByHandover ? (
          <div className="cmft-inline-alert" role="alert">
            <span aria-hidden="true" className="cmft-alert-dot" />
            <span>{messages.admin_cmft_error_oauth_handover()}</span>
          </div>
        ) : movingOauth ? (
          <div className="cmft-warning-callout" role="note">
            <span aria-hidden="true" className="cmft-callout-dot" />
            <p>{messages.admin_cmft_oauth_move_warning()}</p>
          </div>
        ) : null}

        <Dropdown
          ariaLabel={messages.admin_cmft_assign_swarm_label()}
          className="w-full"
          items={items}
          label={messages.admin_cmft_assign_swarm_label()}
          onChange={setSelected}
          size="sm"
          value={selected}
        />
      </div>
    </Dialog>
  );
}

export function RotateCredentialDialog({
  account,
  isOpen,
  model,
  onClose,
}: {
  account: CmftSubscriptionAccount;
  isOpen: boolean;
  model: CmftModel;
  onClose: () => void;
}) {
  const run = useAdminCommand();
  const [authKind, setAuthKind] = useState<CmftAuthKind>(
    cmftAuthKinds.find((kind) => kind === account.auth_kind) ?? "oauth_token"
  );
  const [credential, setCredential] = useState("");
  const [validationError, setValidationError] = useState<string | undefined>(undefined);

  const handleSubmit = () => {
    const validated = validateCredential(authKind, credential);
    if (!validated.ok) {
      setValidationError(validated.error);
      return;
    }
    setValidationError(undefined);
    run(
      model.requestRotateAccount(
        account,
        { authKind, credential: validated.credential },
        () => {
          setCredential("");
          onClose();
        }
      )
    );
  };

  return (
    <Dialog
      actions={[
        {
          hierarchy: "secondary-gray",
          label: messages.admin_cancel(),
          onPress: onClose,
        },
        {
          disabled: !credential.trim(),
          hierarchy: "primary",
          label: messages.admin_cmft_rotate_submit(),
          onPress: handleSubmit,
        },
      ]}
      className="cmft-modal-dialog"
      description={account.label}
      isOpen={isOpen}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      showCloseButton
      title={messages.admin_cmft_rotate_title()}
    >
      <div className="cmft-dialog-body">
        <AuthKindSelector
          onChange={(kind) => {
            setAuthKind(kind);
            setValidationError(undefined);
          }}
          value={authKind}
        />
        <CredentialSecretInput
          authKind={authKind}
          onChange={(value) => {
            setCredential(value);
            if (validationError) setValidationError(undefined);
          }}
          value={credential}
        />
        {validationError ? (
          <p className="admin-review-error" role="alert">
            {validationError}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}

export function ManagePoolsDialog({
  isOpen,
  model,
  onClose,
  pools,
}: {
  isOpen: boolean;
  model: CmftModel;
  onClose: () => void;
  pools: ReadonlyArray<CmftSubscriptionPool>;
}) {
  const run = useAdminCommand();
  const [showCreate, setShowCreate] = useState(false);
  const [name, setName] = useState("");
  const [provider, setProvider] = useState<string>(cmftProviders[0]);
  const [description, setDescription] = useState("");

  const providerItems = useProviderItems();

  return (
    <Dialog
      actions={[
        {
          hierarchy: "secondary-gray",
          label: messages.admin_close(),
          onPress: onClose,
        },
      ]}
      className="cmft-modal-dialog"
      description={messages.admin_cmft_manage_pools_desc()}
      isOpen={isOpen}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      showCloseButton
      title={messages.admin_cmft_manage_pools()}
    >
      <div className="cmft-dialog-body">
        {pools.length === 0 ? (
          <p className="cmft-muted-empty">{messages.admin_cmft_pools_empty()}</p>
        ) : (
          <ul className="cmft-pool-manage-list">
            {pools.map((pool) => {
              const count = pool.account_count ?? 0;
              return (
                <li className="cmft-pool-manage-row" key={pool.id}>
                  <div className="cmft-pool-manage-copy">
                    <strong>{pool.name}</strong>
                    <div className="cmft-pool-manage-meta">
                      <span>{providerDisplayName(pool.provider)}</span>
                      <span className="admin-tabular-value">
                        {messages.admin_cmft_pool_accounts_count({ count })}
                      </span>
                    </div>
                  </div>
                  <Button
                    hierarchy="tertiary-gray"
                    isDisabled={count > 0}
                    onPress={() => run(model.requestDeletePool(pool))}
                    size="medium"
                  >
                    {messages.admin_cmft_delete_pool()}
                  </Button>
                </li>
              );
            })}
          </ul>
        )}

        {showCreate ? (
          <form
            className="cmft-inline-form"
            onSubmit={(event) => {
              event.preventDefault();
              if (!name.trim()) return;
              run(
                model.requestCreatePool(
                  {
                    ...(description.trim() ? { description: description.trim() } : {}),
                    name: name.trim(),
                    provider,
                  },
                  () => {
                    setName("");
                    setDescription("");
                    setShowCreate(false);
                  }
                )
              );
            }}
          >
            <div className="cmft-form-row-two">
              <InputField
                className="w-full"
                fieldSize="sm"
                label={messages.admin_cmft_pool_name()}
                onChange={(event) => setName(event.target.value)}
                placeholder={messages.admin_cmft_pool_name_placeholder()}
                required
                value={name}
              />
              <Dropdown
                ariaLabel={messages.admin_cmft_account_provider()}
                className="w-full"
                items={providerItems}
                label={messages.admin_cmft_account_provider()}
                onChange={setProvider}
                size="sm"
                value={provider}
              />
            </div>
            <InputField
              className="w-full"
              fieldSize="sm"
              label={messages.admin_cmft_pool_description()}
              onChange={(event) => setDescription(event.target.value)}
              placeholder={messages.admin_cmft_pool_description_placeholder()}
              value={description}
            />
            <div className="cmft-inline-form-actions">
              <Button
                hierarchy="secondary-gray"
                onPress={() => setShowCreate(false)}
                size="medium"
              >
                {messages.admin_cancel()}
              </Button>
              <Button isDisabled={!name.trim()} size="medium" type="submit">
                {messages.admin_cmft_create_pool_submit()}
              </Button>
            </div>
          </form>
        ) : (
          <div>
            <Button
              hierarchy="secondary-gray"
              iconLeading={<PlusIcon />}
              onPress={() => setShowCreate(true)}
              size="medium"
            >
              {messages.admin_cmft_new_pool()}
            </Button>
          </div>
        )}
      </div>
    </Dialog>
  );
}
