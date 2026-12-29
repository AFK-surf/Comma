import { Dialog } from "@comma/ui/components/dialog";
import { Button } from "@comma/ui/components/Button";
import { Toggle } from "@comma/ui/components/toggle";
import { useId, useState } from "react";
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
  BillingTime,
  parseCreditInput,
  creditAmount,
  creditInput,
} from "./billingView";
import { messages } from "./messages";
import { useApi, useResource, useStateFor } from "./resource";
import {
  EditableData,
  FieldError,
  FormActions,
  SaveButton,
  TextField,
  useWrite,
} from "./settingsForm";

const t = messages.billing;
type Swarms = readonly { id: string; name: string }[];
type Target = { project: string; connect: string; chat: string };
type Targets = Record<BillingChatChannel, Target>;
/** The field a failed check is about; its message shows there. */
type Invalid = {
  field: "daily" | "monthly" | "thresholds" | "emails" | BillingChatChannel;
  message: string;
};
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
    daily: creditInput(data.daily_spend_cap_credits),
    monthly: creditInput(data.monthly_spend_cap_credits),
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
  const [open, setOpen] = useState(false);
  const [saved, setSaved] = useStateFor<BillingControls | undefined>(
    resource.state === "ready" ? resource.data : undefined,
    undefined
  );
  return (
    <BillingResource resource={resource} retry={retry}>
      {(data) => {
        const current = saved ?? data;
        return (
          <>
            <button
              type="button"
              className="bft-billing-summary"
              onClick={() => setOpen(true)}
            >
              <span>
                <strong>{t.spend}</strong>
                <span>
                  {t.capSummary(
                    current.daily_spend_cap_credits === null
                      ? t.noCap
                      : creditAmount(current.daily_spend_cap_credits),
                    current.monthly_spend_cap_credits === null
                      ? t.noCap
                      : creditAmount(current.monthly_spend_cap_credits)
                  )}
                </span>
              </span>
              <span>{messages.settings.edit}</span>
            </button>
            {open ? (
              <Dialog
                title={t.spend}
                isOpen
                onOpenChange={setOpen}
                showCloseButton
                className="bft-org-billing-dialog"
              >
                <EditableData data={data}>
                  {(shown) => (
                    <ControlsForm
                      data={shown === data ? current : shown}
                      org={org}
                      swarms={swarms}
                      onSave={setSaved}
                    />
                  )}
                </EditableData>
              </Dialog>
            ) : null}
          </>
        );
      }}
    </BillingResource>
  );
}

function ControlsForm({
  data,
  org,
  swarms,
  onSave,
}: {
  data: BillingControls;
  onSave: (data: BillingControls) => void;
  org: string;
  swarms: Swarms;
}) {
  const api = useApi();
  const write = useWrite();
  const headingId = useId();
  const [saved, setSaved] = useState(data);
  const [draft, setDraft] = useState(() => controlsDraft(data));
  const [invalid, setInvalid] = useState<Invalid>();
  // Saved chat targets show as one line until the admin opens them.
  const [opened, setOpened] = useState<readonly BillingChatChannel[]>([]);
  const set = (patch: Partial<typeof draft>) => {
    setInvalid(undefined);
    setDraft((current) => ({ ...current, ...patch }));
  };
  const errorFor = (field: Invalid["field"]) =>
    invalid?.field === field ? invalid.message : undefined;
  // Alert thresholds are percentages of a cap: with no cap they do nothing.
  const hasCap = draft.daily.trim() !== "" || draft.monthly.trim() !== "";
  const dirty = JSON.stringify(draft) !== JSON.stringify(controlsDraft(saved));

  const save = () => {
    const daily = parseCreditInput(draft.daily);
    if (daily === undefined || daily === 0) {
      setInvalid({ field: "daily", message: t.capInvalid });
      return;
    }
    const monthly = parseCreditInput(draft.monthly);
    if (monthly === undefined || monthly === 0) {
      setInvalid({ field: "monthly", message: t.capInvalid });
      return;
    }
    const percentages = draft.thresholds.split(/[,，]/).map((value) => value.trim());
    if (
      hasCap &&
      (percentages.length > 10 ||
        percentages.some(
          (value) => !/^\d+$/.test(value) || Number(value) < 1 || Number(value) > 100
        ))
    ) {
      setInvalid({ field: "thresholds", message: t.thresholdsInvalid });
      return;
    }
    const emails = draft.emails.trim() ? draft.emails.trim().split(/[,，\s]+/) : [];
    if (
      emails.length > 50 ||
      emails.some(
        (email) => email.length > 254 || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)
      )
    ) {
      setInvalid({ field: "emails", message: t.emailsInvalid });
      return;
    }

    const patch: BillingControlsUpdate = {};
    if (daily !== saved.daily_spend_cap_credits) patch.daily_spend_cap_credits = daily;
    if (monthly !== saved.monthly_spend_cap_credits)
      patch.monthly_spend_cap_credits = monthly;
    if (hasCap) {
      const thresholds = [...new Set(percentages.map(Number))].toSorted(
        (a, b) => a - b
      );
      if (thresholds.join(",") !== saved.alert_thresholds_pct.join(","))
        patch.alert_thresholds_pct = thresholds;
    }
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
        setInvalid({ field: channel, message: t.chooseTarget });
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
        onSave(updated);
        setDraft(controlsDraft(updated));
        setOpened([]);
      }
    );
  };

  return (
    <>
      <div className="bft-billing-caps">
        <Cap
          title={t.dailyUsed}
          used={saved.daily_used_credits}
          cap={saved.daily_spend_cap_credits}
          label={t.dailyCap}
          value={draft.daily}
          onChange={(daily) => set({ daily })}
          error={errorFor("daily")}
          disabled={write.busy}
        />
        <Cap
          title={t.monthlyUsed}
          used={saved.monthly_used_credits}
          cap={saved.monthly_spend_cap_credits}
          label={t.monthlyCap}
          value={draft.monthly}
          onChange={(monthly) => set({ monthly })}
          error={errorFor("monthly")}
          disabled={write.busy}
        />
        {hasCap ? (
          <TextField
            label={t.thresholds}
            value={draft.thresholds}
            onChange={(thresholds) => set({ thresholds })}
            placeholder="50, 80, 100"
            error={errorFor("thresholds")}
            disabled={write.busy}
          />
        ) : null}
      </div>
      <section aria-labelledby={headingId} className="bft-billing-group">
        <h3 className="bft-billing-subhead" id={headingId}>
          {t.channels}
        </h3>
        <ul className="bft-list bft-billing-channels">
          <li>
            <Toggle
              aria-label={t.email}
              label={t.email}
              hint={t.emailRecipients}
              size="sm"
              checked={draft.channels.email}
              disabled={write.busy}
              onChange={(event) =>
                set({ channels: { ...draft.channels, email: event.target.checked } })
              }
            />
            {draft.channels.email ? (
              <div className="bft-billing-nested">
                <TextField
                  label={t.extraEmails}
                  value={draft.emails}
                  onChange={(emails) => set({ emails })}
                  placeholder="name@example.com"
                  error={errorFor("emails")}
                  disabled={write.busy}
                />
              </div>
            ) : (
              <FieldError message={errorFor("emails")} />
            )}
          </li>
          {billingChatChannels.map((channel) => (
            <ChatChannel
              key={channel}
              org={org}
              swarms={swarms}
              channel={channel}
              enabled={draft.channels[channel]}
              target={draft.targets[channel]}
              // A newly enabled or edited target needs all three picks.
              saved={
                saved.alert_channels[channel] &&
                JSON.stringify(draft.targets[channel]) ===
                  JSON.stringify(targetsOf(saved.alert_targets)[channel])
              }
              opened={opened.includes(channel)}
              onToggle={(on) => set({ channels: { ...draft.channels, [channel]: on } })}
              onOpen={(open) =>
                setOpened((current) =>
                  open
                    ? [...current, channel]
                    : current.filter((other) => other !== channel)
                )
              }
              onChange={(target) =>
                set({ targets: { ...draft.targets, [channel]: target } })
              }
              error={errorFor(channel)}
              disabled={write.busy}
            />
          ))}
        </ul>
      </section>
      {dirty || write.busy || write.saved || write.error ? (
        <FormActions write={write}>
          <SaveButton busy={write.busy} disabled={!dirty} onPress={save} />
        </FormActions>
      ) : null}
      {saved.recent_alerts.length ? (
        <BillingTable
          label={t.alertHistory}
          columns={[
            { label: t.eventTime, className: "bft-billing-time" },
            t.alertKind,
            { label: t.channel, className: "bft-billing-spare" },
            t.status,
          ]}
        >
          {saved.recent_alerts.map((row) => (
            <tr key={row.id}>
              <td className="bft-billing-time">
                <BillingTime iso={row.inserted_at} />
              </td>
              <td>{alertLabel(row.alert_kind, row.threshold_pct)}</td>
              <td className="bft-billing-spare">
                {row.channel in channelLabels
                  ? channelLabels[row.channel as keyof typeof channelLabels]
                  : row.channel}
              </td>
              <td>
                <BillingStatus status={row.status} reason={row.error} />
              </td>
            </tr>
          ))}
        </BillingTable>
      ) : null}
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
  if (kind === "daily_cap_exceeded") return t.alertDayCap;
  if (kind === "monthly_cap_exceeded") return t.alertMonthCap;
  if (kind === "daily_threshold" && pct) return t.alertDayAt(pct);
  if (kind === "monthly_threshold" && pct) return t.alertMonthAt(pct);
  return kind;
}

/** Spend so far against a cap, then the cap itself; blank means no cap. */
function Cap({
  title,
  used,
  cap,
  label,
  value,
  onChange,
  error,
  disabled,
}: {
  title: string;
  used: number;
  cap: number | null;
  label: string;
  value: string;
  onChange: (value: string) => void;
  error: string | undefined;
  disabled: boolean;
}) {
  const reached = cap !== null && used >= cap;
  return (
    <div className="bft-billing-spent">
      <div className="bft-billing-spent-usage">
        <div className="bft-billing-spent-head">
          <p className="bft-field-label">{title}</p>
          <p className="bft-billing-spent-value">
            {reached ? (
              <span className="bft-status" data-tone="warn">
                {t.capReached}
              </span>
            ) : null}
            {creditAmount(used)}
          </p>
        </div>
        {cap === null ? null : (
          <div
            aria-hidden="true"
            className="bft-meter"
            data-tone={reached ? "warn" : undefined}
            style={{
              ["--bft-meter" as string]: `${Math.min(100, (used / cap) * 100)}%`,
            }}
          />
        )}
      </div>
      <TextField
        label={label}
        placeholder={t.noCap}
        value={value}
        onChange={onChange}
        inputMode="decimal"
        error={error}
        disabled={disabled}
      />
    </div>
  );
}

/**
 * One chat channel's switch. A saved target reads as its channel name with
 * Edit; a new or opened one asks for the Agent Swarm, bot, and channel, and an
 * opened one that is still unchanged closes again with Cancel.
 */
function ChatChannel({
  org,
  swarms,
  channel,
  enabled,
  target,
  saved,
  opened,
  onToggle,
  onOpen,
  onChange,
  error,
  disabled,
}: {
  org: string;
  swarms: Swarms;
  channel: BillingChatChannel;
  enabled: boolean;
  target: Target;
  /** The switch was on when saved and the target is unchanged. */
  saved: boolean;
  opened: boolean;
  onToggle: (on: boolean) => void;
  onOpen: (open: boolean) => void;
  onChange: (value: Target) => void;
  error: string | undefined;
  disabled: boolean;
}) {
  const api = useApi();
  // A switched-off channel reads nothing.
  const readProject = enabled ? target.project : "";
  const readConnect = enabled ? target.connect : "";
  const [bots] = useResource(`billing:bots:${org}:${readProject}`, (signal) =>
    readProject
      ? api.meetings(org, readProject, signal).then((data) => data.connects)
      : Promise.resolve([])
  );
  const [channels] = useResource(
    `billing:channels:${org}:${channel}:${readProject}:${readConnect}`,
    (signal) =>
      readProject && readConnect
        ? api.dailyBriefChannels(
            org,
            { project_id: readProject, provider: channel, connect_id: readConnect },
            signal
          )
        : Promise.resolve({ channels: [], complete: true })
  );
  const matchingBots =
    bots.state === "ready"
      ? bots.data.filter((bot) => bot.provider === channel && bot.state === "connected")
      : [];
  const matchingChannels = channels.state === "ready" ? channels.data.channels : [];
  // A saved bot that is gone needs a new pick, not a calm summary.
  const botGone =
    bots.state === "ready" &&
    !matchingBots.some((bot) => bot.connect_id === target.connect);
  const collapsed = enabled && saved && !opened && !botGone;
  const closable = enabled && saved && opened && !botGone;
  const chatName =
    matchingChannels.find((chat) => chat.id === target.chat)?.name ?? target.chat;

  return (
    <li>
      <div className="bft-billing-channel">
        <Toggle
          aria-label={t[channel]}
          label={t[channel]}
          {...(collapsed ? { hint: chatName } : {})}
          size="sm"
          checked={enabled}
          disabled={disabled}
          onChange={(event) => onToggle(event.target.checked)}
        />
        {collapsed || closable ? (
          <Button
            aria-label={`${collapsed ? messages.settings.edit : messages.common.cancel} ${t[channel]}`}
            hierarchy="link-color"
            isDisabled={disabled}
            onPress={() => onOpen(collapsed)}
            size="medium"
          >
            {collapsed ? messages.settings.edit : messages.common.cancel}
          </Button>
        ) : null}
      </div>
      {enabled && !collapsed ? (
        <fieldset
          className="bft-billing-fields bft-billing-target bft-billing-nested"
          aria-label={t[channel]}
        >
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
      ) : null}
      <FieldError message={error} />
    </li>
  );
}
