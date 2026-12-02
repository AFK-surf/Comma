import { Toggle } from "@comma/ui/components/toggle";
import { useState } from "react";
import {
  billingChatChannels,
  type BillingChatChannel,
  type BillingControls,
  type BillingControlsUpdate,
} from "./billingApi";
import {
  BillingPicker,
  BillingResource,
  BillingStatus,
  BillingTable,
  parseUsd,
  usdCredits,
  usdInput,
} from "./billingView";
import { formatDateTime } from "./format";
import { messages } from "./messages";
import { useApi, useResource } from "./resource";
import {
  EditableData,
  FormActions,
  FormSection,
  SaveButton,
  TextField,
  useWrite,
} from "./settingsForm";

const t = messages.billing;
type Swarms = readonly { id: string; name: string }[];
type Target = { project: string; connect: string; chat: string };
type Targets = Record<BillingChatChannel, Target>;
const targetIdPattern = /^[A-Za-z0-9_-]{1,128}$/;

const chatKey = (channel: BillingChatChannel) =>
  channel === "slack" ? "slack_channel_id" : (`${channel}_chat_id` as const);

const targetsOf = (stored: BillingControls["alert_targets"]): Targets => ({
  slack: {
    project: stored.slack_project_id ?? "",
    connect: stored.slack_connect_id ?? "",
    chat: stored.slack_channel_id ?? "",
  },
  feishu: {
    project: stored.feishu_project_id ?? "",
    connect: stored.feishu_connect_id ?? "",
    chat: stored.feishu_chat_id ?? "",
  },
  lark: {
    project: stored.lark_project_id ?? "",
    connect: stored.lark_connect_id ?? "",
    chat: stored.lark_chat_id ?? "",
  },
});

function controlsDraft(data: BillingControls) {
  return {
    daily: usdInput(data.daily_spend_cap_credits),
    monthly: usdInput(data.monthly_spend_cap_credits),
    thresholds: data.alert_thresholds_pct.join(", "),
    channels: data.alert_channels,
    emails: (data.alert_targets.extra_emails ?? []).join(", "),
    targets: targetsOf(data.alert_targets),
  };
}

export function SettingsBillingControls({
  org,
  swarms,
}: {
  org: string;
  swarms: Swarms;
}) {
  const api = useApi();
  const [resource, retry] = useResource(`billing:controls:${org}`, (signal) =>
    api.billingControls(org, signal)
  );
  return (
    <FormSection title={t.spend} description={t.spendDescription}>
      <BillingResource resource={resource} retry={retry}>
        {(data) => (
          <EditableData data={data}>
            {(shown) => <ControlsForm data={shown} org={org} swarms={swarms} />}
          </EditableData>
        )}
      </BillingResource>
    </FormSection>
  );
}

function ControlsForm({
  data,
  org,
  swarms,
}: {
  data: BillingControls;
  org: string;
  swarms: Swarms;
}) {
  const api = useApi();
  const write = useWrite();
  const [saved, setSaved] = useState(data);
  const [draft, setDraft] = useState(() => controlsDraft(data));
  const [invalid, setInvalid] = useState<string>();
  const set = (patch: Partial<typeof draft>) => {
    setInvalid(undefined);
    setDraft((current) => ({ ...current, ...patch }));
  };

  const save = () => {
    const daily = parseUsd(draft.daily, 6);
    const monthly = parseUsd(draft.monthly, 6);
    if (daily === undefined || daily === 0 || monthly === undefined || monthly === 0) {
      setInvalid(t.capInvalid);
      return;
    }
    const percentages = draft.thresholds.split(/[,，]/).map((value) => value.trim());
    if (
      percentages.length > 10 ||
      percentages.some(
        (value) => !/^\d+$/.test(value) || Number(value) < 1 || Number(value) > 100
      )
    ) {
      setInvalid(t.thresholdsInvalid);
      return;
    }
    const emails = draft.emails.trim() ? draft.emails.trim().split(/[,，\s]+/) : [];
    if (
      emails.length > 50 ||
      emails.some(
        (email) => email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)
      )
    ) {
      setInvalid(t.emailsInvalid);
      return;
    }

    const patch: BillingControlsUpdate = {};
    const thresholds = [...new Set(percentages.map(Number))].toSorted((a, b) => a - b);
    if (daily !== saved.daily_spend_cap_credits) patch.daily_spend_cap_credits = daily;
    if (monthly !== saved.monthly_spend_cap_credits)
      patch.monthly_spend_cap_credits = monthly;
    if (thresholds.join(",") !== saved.alert_thresholds_pct.join(","))
      patch.alert_thresholds_pct = thresholds;
    const alertChannels = Object.fromEntries(
      Object.entries(draft.channels).filter(
        ([key, value]) =>
          value !== saved.alert_channels[key as keyof BillingControls["alert_channels"]]
      )
    );
    if (Object.keys(alertChannels).length) patch.alert_channels = alertChannels;

    const alertTargets: NonNullable<BillingControlsUpdate["alert_targets"]> = {};
    if (emails.join(",") !== (saved.alert_targets.extra_emails ?? []).join(","))
      alertTargets.extra_emails = emails;
    const initialTargets = targetsOf(saved.alert_targets);
    for (const channel of billingChatChannels) {
      const { project, connect, chat } = draft.targets[channel];
      const key = chatKey(channel);
      const changed =
        JSON.stringify(draft.targets[channel]) !==
        JSON.stringify(initialTargets[channel]);
      const enabling = !saved.alert_channels[channel];
      if (
        draft.channels[channel] &&
        (changed || enabling) &&
        (!project || !connect || !chat)
      ) {
        setInvalid(t.chooseTarget);
        return;
      }
      if (project !== (saved.alert_targets[`${channel}_project_id`] ?? ""))
        alertTargets[`${channel}_project_id`] = project || null;
      if (connect !== (saved.alert_targets[`${channel}_connect_id`] ?? ""))
        alertTargets[`${channel}_connect_id`] = connect || null;
      if (chat !== (saved.alert_targets[key] ?? "")) alertTargets[key] = chat || null;
    }
    if (Object.keys(alertTargets).length) patch.alert_targets = alertTargets;

    setInvalid(undefined);
    if (!Object.keys(patch).length) {
      setDraft(controlsDraft(saved));
      return;
    }
    write.run(
      () => api.updateBillingControls(org, patch),
      (updated) => {
        setSaved(updated);
        setDraft(controlsDraft(updated));
      }
    );
  };

  return (
    <>
      <div className="bft-billing-fields">
        <div className="bft-form">
          <Spent
            title={t.dailyUsed}
            used={saved.daily_used_credits}
            cap={saved.daily_spend_cap_credits}
          />
          <TextField
            label={t.dailyCap}
            value={draft.daily}
            onChange={(daily) => set({ daily })}
            hint={t.capHint}
            inputMode="decimal"
            disabled={write.busy}
          />
        </div>
        <div className="bft-form">
          <Spent
            title={t.monthlyUsed}
            used={saved.monthly_used_credits}
            cap={saved.monthly_spend_cap_credits}
          />
          <TextField
            label={t.monthlyCap}
            value={draft.monthly}
            onChange={(monthly) => set({ monthly })}
            hint={t.capHint}
            inputMode="decimal"
            disabled={write.busy}
          />
        </div>
      </div>
      <TextField
        label={t.thresholds}
        value={draft.thresholds}
        onChange={(thresholds) => set({ thresholds })}
        hint={t.thresholdsHint}
        disabled={write.busy}
      />
      <FormSection title={t.channels} level={3}>
        <Toggle
          label={t.email}
          size="sm"
          checked={draft.channels.email}
          disabled={write.busy}
          onChange={(event) =>
            set({ channels: { ...draft.channels, email: event.target.checked } })
          }
        />
        {draft.channels.email ? (
          <TextField
            label={t.extraEmails}
            value={draft.emails}
            onChange={(emails) => set({ emails })}
            hint={t.emailsHint}
            disabled={write.busy}
          />
        ) : null}
        {billingChatChannels.map((channel) => (
          <div className="bft-form" key={channel}>
            <Toggle
              label={t[channel]}
              size="sm"
              checked={draft.channels[channel]}
              disabled={write.busy}
              onChange={(event) =>
                set({
                  channels: { ...draft.channels, [channel]: event.target.checked },
                })
              }
            />
            {draft.channels[channel] ? (
              <ChatTarget
                org={org}
                swarms={swarms}
                channel={channel}
                target={draft.targets[channel]}
                onChange={(target) =>
                  set({ targets: { ...draft.targets, [channel]: target } })
                }
                disabled={write.busy}
              />
            ) : null}
          </div>
        ))}
      </FormSection>
      <FormActions write={invalid ? { ...write, error: invalid } : write}>
        <SaveButton
          busy={write.busy}
          disabled={JSON.stringify(draft) === JSON.stringify(controlsDraft(saved))}
          onPress={save}
          label={t.saveControls}
        />
      </FormActions>
      <FormSection title={t.alertHistory} level={3}>
        {saved.recent_alerts.length ? (
          <BillingTable
            label={t.alertHistory}
            columns={[t.eventTime, t.alertKind, t.channel, t.status, t.details]}
          >
            {saved.recent_alerts.map((row) => (
              <tr key={row.id}>
                <td>{formatDateTime(Date.parse(row.inserted_at))}</td>
                <td>{alertLabel(row.alert_kind, row.threshold_pct)}</td>
                <td>
                  {row.channel in channelLabels
                    ? channelLabels[row.channel as keyof typeof channelLabels]
                    : row.channel}
                </td>
                <td>
                  <BillingStatus status={row.status} />
                </td>
                <td>{row.error ?? t.noValue}</td>
              </tr>
            ))}
          </BillingTable>
        ) : (
          <p className="bft-form-section-note">{t.noAlerts}</p>
        )}
      </FormSection>
    </>
  );
}

const channelLabels = {
  email: t.email,
  slack: t.slack,
  feishu: t.feishu,
  lark: t.lark,
};

function alertLabel(kind: string, pct: number | null) {
  if (kind === "auto_topup_failed") return t.alertAutoFailed;
  const label = kind.startsWith("daily_")
    ? t.alertDay
    : kind.startsWith("monthly_")
      ? t.alertMonth
      : kind;
  return pct ? `${label} (${pct}%)` : label;
}

function Spent({
  title,
  used,
  cap,
}: {
  title: string;
  used: number;
  cap: number | null;
}) {
  return (
    <div className="bft-billing-spent">
      <p className="bft-field-label">{title}</p>
      <p className="bft-billing-card-name">
        {usdCredits(used)}{" "}
        <span className="bft-form-section-note">
          / {cap === null ? t.noCap : usdCredits(cap)}
        </span>
      </p>
      {cap === null ? null : (
        <div
          aria-hidden="true"
          className="bft-meter"
          style={{ ["--bft-meter" as string]: `${Math.min(100, (used / cap) * 100)}%` }}
        />
      )}
    </div>
  );
}

function ChatTarget({
  org,
  swarms,
  channel,
  target,
  onChange,
  disabled,
}: {
  org: string;
  swarms: Swarms;
  channel: BillingChatChannel;
  target: Target;
  onChange: (value: Target) => void;
  disabled: boolean;
}) {
  const api = useApi();
  const [bots] = useResource(`billing:bots:${org}:${target.project}`, (signal) =>
    target.project
      ? api.meetings(org, target.project, signal).then((data) => data.connects)
      : Promise.resolve([])
  );
  const [channels] = useResource(
    `billing:channels:${org}:${channel}:${target.project}:${target.connect}`,
    (signal) =>
      target.project && target.connect
        ? api.dailyBriefChannels(
            org,
            {
              project_id: target.project,
              provider: channel,
              connect_id: target.connect,
            },
            signal
          )
        : Promise.resolve({ channels: [], complete: true })
  );
  const matchingBots =
    bots.state === "ready"
      ? bots.data.filter((bot) => bot.provider === channel && bot.state === "connected")
      : [];
  const matchingChannels = channels.state === "ready" ? channels.data.channels : [];

  return (
    <fieldset className="bft-billing-fields bft-billing-target" aria-label={t[channel]}>
      <BillingPicker
        label={t.notifySwarm}
        value={target.project}
        disabled={disabled}
        options={swarms.map((swarm) => ({ id: swarm.id, label: swarm.name }))}
        onChange={(project) => onChange({ project, connect: "", chat: "" })}
      />
      <BillingPicker
        label={t.notifyBot}
        value={target.connect}
        disabled={disabled || !target.project || bots.state === "loading"}
        options={matchingBots.map((bot) => ({
          id: bot.connect_id,
          label: bot.app_name ?? bot.bot_username ?? bot.connect_id,
          ...(bot.workspace_name ? { detail: bot.workspace_name } : {}),
        }))}
        allowId={bots.state === "error" ? targetIdPattern : undefined}
        onChange={(connect) => onChange({ ...target, connect, chat: "" })}
      />
      <BillingPicker
        label={t.notifyTarget}
        value={target.chat}
        disabled={disabled || !target.connect || channels.state === "loading"}
        options={matchingChannels.map((chat) => ({
          id: chat.id,
          label: chat.name,
          detail: chat.id,
        }))}
        allowId={targetIdPattern}
        onChange={(chat) => onChange({ ...target, chat })}
      />
    </fieldset>
  );
}
