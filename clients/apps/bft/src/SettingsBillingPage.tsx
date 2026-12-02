import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Dialog } from "@comma/ui/components/dialog";
import { Toggle } from "@comma/ui/components/toggle";
import { useEffect, useState } from "react";
import type { BillingAutoTopup, BillingOverview } from "./billingApi";
import {
  BillingResource,
  BillingStatus,
  BillingTable,
  creditCount,
  creditsPerCent,
  formatUsd,
  maxTopupCents,
  minTopupCents,
  parseUsd,
  usdCredits,
  usdInput,
} from "./billingView";
import { DialogError } from "./dialogs";
import { showFlash } from "./flash";
import { formatDateTime } from "./format";
import { messages } from "./messages";
import { MetricCards } from "./MetricCards";
import { dataKey, useApi, useResource, useStateFor } from "./resource";
import { SettingsBillingControls } from "./SettingsBillingControls";
import { SettingsBillingAudit } from "./SettingsBillingAudit";
import {
  FormActions,
  FormSection,
  SaveButton,
  SettingsPage,
  TextField,
  useWrite,
} from "./settingsForm";

const t = messages.billing;

export function SettingsBillingPage({
  org,
  swarms,
  redirect = (url) => window.location.assign(url),
}: {
  org: string;
  swarms: readonly { id: string; name: string }[];
  redirect?: (url: string) => void;
}) {
  const api = useApi();
  const [overview, retry] = useResource(`billing:overview:${org}`, (signal) =>
    api.billingOverview(org, signal)
  );
  const [topup, setTopup] = useState(false);

  useEffect(() => {
    const url = new URL(window.location.href);
    const topupResult = url.searchParams.get("topup");
    const cardResult = url.searchParams.get("card");
    const notice =
      topupResult === "success"
        ? t.topupConfirmed
        : topupResult === "cancel"
          ? t.topupCanceled
          : cardResult === "success"
            ? t.cardConfirmed
            : cardResult === "cancel"
              ? t.cardCanceled
              : undefined;
    if (!notice) return;
    showFlash({ kind: "info", text: notice }, url.pathname);
    url.searchParams.delete("topup");
    url.searchParams.delete("card");
    window.history.replaceState(window.history.state, "", url);
  }, []);
  return (
    <SettingsPage
      title={t.title}
      description={t.description}
      resource={{ state: "ready", data: null }}
      onRetry={retry}
      wide
      actions={
        <Button onPress={() => setTopup(true)} size="sm">
          {t.topup}
        </Button>
      }
    >
      {() => (
        <div className="bft-org-billing">
          <BillingResource resource={overview} retry={retry}>
            {(data) => <PaymentOverview data={data} org={org} redirect={redirect} />}
          </BillingResource>
          <SettingsBillingControls org={org} swarms={swarms} />
          <SettingsBillingAudit org={org} swarms={swarms} />
          {topup ? (
            <TopupDialog
              org={org}
              onClose={() => setTopup(false)}
              redirect={redirect}
            />
          ) : null}
        </div>
      )}
    </SettingsPage>
  );
}

function PaymentOverview({
  data,
  org,
  redirect,
}: {
  data: BillingOverview;
  org: string;
  redirect: (url: string) => void;
}) {
  const api = useApi();
  const payment = useWrite();
  const [savedAuto, setSavedAuto] = useStateFor<BillingAutoTopup | undefined>(
    data.auto_topup,
    undefined
  );
  const config = savedAuto ?? data.auto_topup;
  const card = data.payment_method;

  return (
    <>
      <div className="bft-billing-balance">
        <MetricCards
          cards={(
            [
              [t.balance, data.remaining_credits],
              [t.expiring, data.expiring_credits],
              [t.prepaid, data.prepaid_credits],
            ] as const
          ).map(([label, credits]) => ({
            label,
            value: usdCredits(credits),
            detail: creditCount(credits),
          }))}
        />
      </div>
      <FormSection title={t.paymentMethod}>
        <div className="bft-billing-row bft-billing-payment">
          <div>
            <p
              className="bft-billing-card-name"
              data-has-brand={card.has_payment_method && Boolean(card.brand)}
            >
              {card.has_payment_method
                ? [card.brand, card.last4 ? `•••• ${card.last4}` : null]
                    .filter(Boolean)
                    .join(" ") || t.cardOnFile
                : t.noCard}
            </p>
          </div>
          <Button
            hierarchy="secondary-gray"
            isDisabled={payment.busy}
            onPress={() =>
              payment.run(
                () =>
                  card.has_payment_method
                    ? api.teamsBillingPortal(org)
                    : api.billingSetupCheckout(org),
                ({ url }) => redirect(url)
              )
            }
            size="sm"
          >
            {card.has_payment_method ? t.manageCard : t.addCard}
          </Button>
        </div>
        <DialogError message={payment.error} />
      </FormSection>
      <AutoTopup
        config={config}
        hasCard={card.has_payment_method}
        key={dataKey(data.auto_topup)}
        onSave={setSavedAuto}
        org={org}
      />
      <FormSection title={t.topupHistory} level={3}>
        {data.recent_auto_topups.length ? (
          <BillingTable
            label={t.topupHistory}
            columns={[t.eventTime, t.amount, t.status, t.details]}
          >
            {data.recent_auto_topups.map((row) => (
              <tr key={row.id}>
                <td>{formatDateTime(Date.parse(row.inserted_at))}</td>
                <td>{usdCredits(row.amount_credits)}</td>
                <td>
                  <BillingStatus status={row.status} />
                </td>
                <td>{row.failure_code ?? t.noValue}</td>
              </tr>
            ))}
          </BillingTable>
        ) : (
          <p className="bft-form-section-note">{t.noTopups}</p>
        )}
      </FormSection>
    </>
  );
}

function TopupDialog({
  org,
  onClose,
  redirect,
}: {
  org: string;
  onClose: () => void;
  redirect: (url: string) => void;
}) {
  const api = useApi();
  const write = useWrite();
  const [amount, setAmount] = useState("");
  const [saveCard, setSaveCard] = useState(false);
  const cents = parseUsd(amount, 2);
  const valid =
    typeof cents === "number" && cents >= minTopupCents && cents <= maxTopupCents;

  return (
    <Dialog
      title={t.topup}
      description={t.topupDescription}
      isOpen
      isDismissable={!write.busy}
      onOpenChange={(open) => {
        if (!open && !write.busy) onClose();
      }}
      actions={[
        {
          label: messages.common.cancel,
          hierarchy: "secondary-gray",
          onPress: onClose,
          disabled: write.busy,
        },
        {
          label: write.busy ? messages.common.working : t.checkout,
          hierarchy: "primary",
          disabled: write.busy || !valid,
          onPress: () => {
            if (valid) {
              write.run(
                () =>
                  api.billingTopupCheckout(org, {
                    amount_cents: cents,
                    save_card: saveCard,
                  }),
                ({ url }) => redirect(url)
              );
            }
          },
        },
      ]}
    >
      <div className="bft-form">
        <TextField
          label={t.amount}
          value={amount}
          onChange={setAmount}
          inputMode="decimal"
          disabled={write.busy}
          hint={t.topupRange}
          error={amount && !valid ? t.topupRange : undefined}
        />
        <div className="bft-billing-actions">
          {[25, 50, 100, 250].map((dollars) => (
            <Button
              key={dollars}
              aria-pressed={amount === String(dollars)}
              hierarchy="secondary-gray"
              onPress={() => setAmount(String(dollars))}
              isDisabled={write.busy}
              size="xs"
            >
              {formatUsd(dollars)}
            </Button>
          ))}
        </div>
        <Checkbox
          checked={saveCard}
          disabled={write.busy}
          label={t.saveCard}
          onChange={(event) => setSaveCard(event.target.checked)}
        />
        <DialogError message={write.error} />
      </div>
    </Dialog>
  );
}

function AutoTopup({
  config,
  hasCard,
  org,
  onSave,
}: {
  config: BillingAutoTopup;
  hasCard: boolean;
  org: string;
  onSave: (settings: BillingAutoTopup) => void;
}) {
  const api = useApi();
  const write = useWrite();
  const [enabled, setEnabled] = useState(config.enabled);
  const [threshold, setThreshold] = useState(usdInput(config.threshold_credits));
  const [amount, setAmount] = useState(usdInput(config.amount_credits));
  const [cap, setCap] = useState(usdInput(config.monthly_cap_credits));
  const [invalid, setInvalid] = useState(false);
  const save = (turnOn: boolean) => {
    const thresholdCredits = parseUsd(threshold, 6);
    const amountCents = parseUsd(amount, 2);
    const capCredits = parseUsd(cap, 6);
    const amountCredits =
      typeof amountCents === "number" ? amountCents * creditsPerCent : null;
    const max = maxTopupCents * creditsPerCent;
    if (
      thresholdCredits === undefined ||
      amountCents === undefined ||
      capCredits === undefined ||
      (thresholdCredits !== null && thresholdCredits > max) ||
      (amountCents !== null &&
        (amountCents < minTopupCents || amountCents > maxTopupCents)) ||
      (capCredits !== null && (capCredits < 1 || capCredits > max)) ||
      (capCredits !== null && amountCredits !== null && amountCredits > capCredits) ||
      (turnOn &&
        (!hasCard ||
          thresholdCredits === null ||
          amountCredits === null ||
          capCredits === null))
    ) {
      setInvalid(true);
      return;
    }
    setInvalid(false);
    write.run(
      () =>
        api.updateBillingAutoTopup(org, {
          enabled: turnOn,
          threshold_credits: thresholdCredits,
          amount_credits: amountCredits,
          monthly_cap_credits: capCredits,
        }),
      (updated) => {
        setEnabled(updated.enabled);
        onSave(updated);
      }
    );
  };

  return (
    <FormSection title={t.autoTopup} description={t.autoDescription}>
      {config.paused_reason ? (
        <div className="bft-billing-row bft-quiet-row">
          <div className="bft-notice">
            <output>{t.autoPaused}</output>
            <p className="bft-form-section-note">{config.paused_reason}</p>
          </div>
          <Button
            hierarchy="secondary-gray"
            isDisabled={!hasCard || write.busy}
            onPress={() => save(true)}
            size="sm"
          >
            {t.resume}
          </Button>
        </div>
      ) : null}
      <Toggle
        checked={enabled}
        disabled={!hasCard || write.busy}
        label={t.autoEnabled}
        onChange={(event) => setEnabled(event.target.checked)}
        size="sm"
      />
      {!hasCard ? <p className="bft-form-section-note">{t.autoNeedsCard}</p> : null}
      <div className="bft-billing-fields">
        <TextField
          label={t.autoThreshold}
          value={threshold}
          onChange={setThreshold}
          inputMode="decimal"
          disabled={write.busy}
        />
        <TextField
          label={t.autoAmount}
          value={amount}
          onChange={setAmount}
          inputMode="decimal"
          disabled={write.busy}
        />
        <TextField
          label={t.autoCap}
          value={cap}
          onChange={setCap}
          inputMode="decimal"
          disabled={write.busy}
        />
      </div>
      <FormActions write={invalid ? { ...write, error: t.autoInvalid } : write}>
        <SaveButton
          busy={write.busy}
          disabled={
            (!hasCard && enabled) ||
            (enabled === config.enabled &&
              threshold === usdInput(config.threshold_credits) &&
              amount === usdInput(config.amount_credits) &&
              cap === usdInput(config.monthly_cap_credits))
          }
          onPress={() => save(enabled)}
          label={t.saveAuto}
        />
      </FormActions>
    </FormSection>
  );
}
