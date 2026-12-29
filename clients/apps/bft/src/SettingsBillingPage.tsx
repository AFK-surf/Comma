import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Dialog } from "@comma/ui/components/dialog";
import { useEffect, useId, useState, type ReactNode } from "react";
import type { BftBillingPolicy } from "./api";
import type {
  BillingAutoTopup,
  BillingAutoTopupSaved,
  BillingOverview,
} from "./billingApi";
import {
  BillingResource,
  BillingStatus,
  BillingTable,
  BillingTime,
  cardName,
  creditsPerCent,
  maxTopupCents,
  minTopupCents,
  parseCreditInput,
  parseTopupCents,
  reasonText,
  creditAmount,
  creditNumber,
  creditInput,
  usdCredits,
} from "./billingView";
import { ConfirmDialog, DialogError } from "./dialogs";
import { showFlash, type FlashMessage } from "./flash";
import { messages } from "./messages";
import { dataKey, useApi, useResource, useStateFor } from "./resource";
import { SettingsBillingControls } from "./SettingsBillingControls";
import { SettingsBillingAudit } from "./SettingsBillingAudit";
import { FormSection, SettingsPage, TextField, useWrite } from "./settingsForm";

const t = messages.billing;
/** The automatic top-up section; its notices show at its top. */
const autoSection = "auto-topup";
const maxCredits = maxTopupCents * creditsPerCent;

type Notice = Omit<FlashMessage, "section">;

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
  const [overview, retry, refresh] = useResource(`billing:overview:${org}`, (signal) =>
    api.billingOverview(org, signal)
  );
  const [topup, setTopup] = useState(false);
  const [cardReturn] = useState(() =>
    new URLSearchParams(window.location.search).has("card")
  );
  const topupAvailable =
    overview.state === "ready" && overview.data.topup_available === true;

  useEffect(() => {
    const url = new URL(window.location.href);
    const topupResult = url.searchParams.get("topup");
    const cardResult = url.searchParams.get("card");
    const notice: FlashMessage | undefined =
      topupResult === "success"
        ? { kind: "info", text: t.topupConfirmed }
        : topupResult === "cancel"
          ? { kind: "info", text: t.topupCanceled }
          : cardResult === "success"
            ? { kind: "info", text: t.cardConfirmed, section: autoSection }
            : cardResult === "cancel"
              ? { kind: "info", text: t.cardCanceled, section: autoSection }
              : undefined;
    if (!notice) return;
    showFlash(notice, url.pathname);
    url.searchParams.delete("topup");
    url.searchParams.delete("card");
    window.history.replaceState(window.history.state, "", url);
  }, []);
  return (
    <SettingsPage
      title={t.title}
      description={null}
      resource={{ state: "ready", data: null }}
      onRetry={retry}
      wide
      actions={
        topupAvailable ? (
          <Button onPress={() => setTopup(true)} size="medium">
            {t.topup}
          </Button>
        ) : undefined
      }
    >
      {() => (
        <div className="bft-org-billing">
          <BillingResource resource={overview} retry={retry}>
            {(data) => (
              <PaymentOverview
                data={data}
                cardReturn={cardReturn}
                org={org}
                redirect={redirect}
                refresh={refresh}
              >
                <SettingsBillingControls org={org} swarms={swarms} />
              </PaymentOverview>
            )}
          </BillingResource>
          {overview.state === "ready" ? null : (
            <SettingsBillingControls org={org} swarms={swarms} />
          )}
          <SettingsBillingAudit org={org} swarms={swarms} />
          {topup && topupAvailable ? (
            <TopupDialog
              org={org}
              // Saving a card here replaces the one automatic top-ups charge.
              offerSaveCard={
                overview.state === "ready" &&
                !overview.data.payment_method.has_payment_method
              }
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
  cardReturn,
  children,
  org,
  redirect,
  refresh,
}: {
  data: BillingOverview;
  cardReturn: boolean;
  children: ReactNode;
  org: string;
  redirect: (url: string) => void;
  refresh: () => void;
}) {
  const api = useApi();
  const [general] = useResource(`settings:general:${org}`, (signal) =>
    api.settingsGeneral(org, signal)
  );
  const portal = useWrite();
  const [savedAuto, setSavedAuto] = useStateFor<BillingAutoTopup | undefined>(
    data.auto_topup,
    undefined
  );
  // Outlives the section, which starts over when the refreshed overview arrives.
  const [notice, setNotice] = useState<Notice>();
  const headingId = useId();
  const [details, setDetails] = useState(cardReturn);
  const balance = data.remaining_credits;
  const topupAvailable = data.topup_available === true;
  const config = savedAuto ?? data.auto_topup;
  const settings = general.state === "ready" ? general.data : undefined;
  const seats =
    settings?.billing_policy?.purchased_seats ?? settings?.billing?.licensed_seats;
  const billing = settings?.billing;
  const hasPortal =
    billing != null && (billing.has_stripe_customer ?? billing.provider !== "m2square");
  const paymentSummary = [
    seats === undefined ? undefined : t.seatCount(seats),
    topupAvailable && config.enabled ? t.autoEnabled : t.autoDisabled,
  ]
    .filter(Boolean)
    .join(" · ");

  return (
    <>
      <section aria-labelledby={headingId} className="bft-billing-balance">
        <h2 className="bft-billing-balance-label" id={headingId}>
          {t.balance}
        </h2>
        <p className="bft-billing-balance-value" title={usdCredits(balance)}>
          {creditNumber(balance)}{" "}
          <span className="bft-billing-balance-unit">credits</span>
        </p>
        {data.expiring_credits > 0 || data.prepaid_credits > 0 ? (
          <>
            <div className="bft-billing-pool-track" aria-hidden="true">
              <span
                style={{
                  width: `${(data.expiring_credits * 100) / (data.expiring_credits + data.prepaid_credits)}%`,
                }}
              />
            </div>
            <div className="bft-billing-pool-labels">
              {data.expiring_credits > 0 ? (
                <span>{t.balanceExpiring(creditAmount(data.expiring_credits))}</span>
              ) : null}
              {data.prepaid_credits > 0 ? (
                <span>{t.balancePrepaid(creditAmount(data.prepaid_credits))}</span>
              ) : null}
            </div>
          </>
        ) : null}
      </section>
      {children}
      {data.topup_available === undefined ? null : (
        <button
          type="button"
          className="bft-billing-summary"
          onClick={() => setDetails(true)}
        >
          <span>
            <strong>{t.paymentDetails}</strong>
            <span>{paymentSummary}</span>
          </span>
          <span>{t.viewDetails}</span>
        </button>
      )}
      {details ? (
        <Dialog
          title={t.paymentDetails}
          isOpen
          onOpenChange={setDetails}
          showCloseButton
          className="bft-org-billing-dialog"
        >
          {topupAvailable ? (
            <AutoTopup
              balance={balance}
              card={data.payment_method}
              config={config}
              history={data.recent_auto_topups}
              key={dataKey(data.auto_topup)}
              notice={notice}
              onEdit={() => setNotice(undefined)}
              onSave={({ triggered_topup: started, ...savedSettings }) => {
                setSavedAuto(savedSettings);
                setNotice(startedNotice(started));
                // A save below the threshold charged the card: show the new balance and row.
                if (started) refresh();
              }}
              org={org}
              redirect={redirect}
            />
          ) : (
            <TopupUnavailablePolicySection
              policy={settings?.billing_policy}
              ready={settings !== undefined}
            />
          )}
          {hasPortal && !(topupAvailable && data.payment_method.has_payment_method) ? (
            <div className="bft-form">
              <Button
                hierarchy="secondary-gray"
                isDisabled={portal.busy}
                onPress={() =>
                  portal.run(
                    () => api.teamsBillingPortal(org),
                    ({ url }) => redirect(url)
                  )
                }
                size="medium"
              >
                {t.invoices}
              </Button>
              <DialogError message={portal.error} />
            </div>
          ) : null}
        </Dialog>
      ) : null}
    </>
  );
}

function TopupUnavailablePolicySection({
  policy,
  ready,
}: {
  policy: BftBillingPolicy | undefined;
  ready: boolean;
}) {
  if (!ready) return null;
  if (policy?.billing_tier === "self_serve") {
    return <SelfServeSubscriptionSummary policy={policy} />;
  }
  return (
    <FormSection
      description={t.topupUnavailableDescription}
      id={autoSection}
      title={t.topupUnavailableTitle}
    >
      {null}
    </FormSection>
  );
}

function SelfServeSubscriptionSummary({ policy }: { policy: BftBillingPolicy }) {
  const hasActiveSubscription =
    !policy.billing_unavailable &&
    policy.can_manage_seats !== false &&
    (policy.subscription_status === "active" ||
      policy.subscription_status === "trialing");
  const hasSeats = (policy.purchased_seats ?? 0) > 0;

  return (
    <FormSection
      description={
        hasActiveSubscription && hasSeats ? t.selfServeDescription : undefined
      }
      id={autoSection}
      title={t.selfServeTitle}
    >
      {policy.billing_unavailable ? (
        <p className="bft-form-section-note">{t.selfServeUnavailable}</p>
      ) : policy.can_manage_seats === false ? (
        <p className="bft-form-section-note">{t.selfServeUnlaunched}</p>
      ) : (
        <>
          {!hasActiveSubscription && !hasSeats ? (
            <p className="bft-form-section-note">{t.selfServeUnsubscribed}</p>
          ) : (
            <p className="bft-form-section-note">
              {t.selfServeSeatSummary(
                policy.occupied_seats ?? 0,
                policy.purchased_seats ?? 0,
                policy.remaining_seats
              )}
            </p>
          )}
          {policy.subscription_status ? (
            <p className="bft-form-section-note">
              {t.selfServeSubscriptionStatus(policy.subscription_status)}
            </p>
          ) : null}
          {policy.pending_target != null ? (
            <p className="bft-form-section-note">
              {t.selfServePendingTarget(policy.pending_target)}
            </p>
          ) : null}
        </>
      )}
    </FormSection>
  );
}

function TopupDialog({
  org,
  offerSaveCard,
  onClose,
  redirect,
}: {
  org: string;
  offerSaveCard: boolean;
  onClose: () => void;
  redirect: (url: string) => void;
}) {
  const api = useApi();
  const write = useWrite();
  const [amount, setAmount] = useState("100000");
  const [saveCard, setSaveCard] = useState(false);
  const cents = parseTopupCents(amount);
  const valid =
    typeof cents === "number" && cents >= minTopupCents && cents <= maxTopupCents;

  return (
    <Dialog
      title={t.topup}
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
                    save_card: offerSaveCard && saveCard,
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
          label={t.amountCredits}
          value={amount}
          onChange={setAmount}
          inputMode="decimal"
          disabled={write.busy}
          hint={
            valid ? t.checkoutTotal(usdCredits(cents * creditsPerCent)) : t.topupRange
          }
          error={amount && !valid ? t.topupRange : undefined}
        />
        <div className="bft-billing-presets">
          {[25000, 50000, 100000, 250000].map((credits) => (
            <Button
              key={credits}
              hierarchy="secondary-gray"
              onPress={() => setAmount(String(credits))}
              isDisabled={write.busy}
              size="small"
            >
              {creditAmount(credits * 1000)}
            </Button>
          ))}
        </div>
        {offerSaveCard ? (
          <Checkbox
            checked={saveCard}
            disabled={write.busy}
            label={t.saveCard}
            onChange={(event) => setSaveCard(event.target.checked)}
          />
        ) : null}
        <DialogError message={write.error} />
      </div>
    </Dialog>
  );
}

function startedNotice(
  job: BillingAutoTopupSaved["triggered_topup"]
): Notice | undefined {
  if (!job) return undefined;
  const amount = usdCredits(job.amount_credits);
  if (job.status === "succeeded") return { kind: "info", text: t.autoCharged(amount) };
  if (job.status === "pending" || job.status === "processing")
    return { kind: "info", text: t.autoChargeStarted(amount) };
  if (job.status === "failed")
    return { kind: "error", text: t.autoChargeFailed(amount) };
  return { kind: "info", text: t.autoChargeSkipped(reasonText(job.failure_code)) };
}

const thisMonth = (iso: string) =>
  iso.slice(0, 7) === new Date().toISOString().slice(0, 7);

/**
 * Whether saving enabled settings charges the card at once, as the server
 * decides it: below the threshold, nothing in flight, and the month's
 * successful top-ups leave room for one more.
 */
function chargesNow(
  balance: number,
  history: BillingOverview["recent_auto_topups"],
  rule: { threshold: number; amount: number; cap: number }
) {
  if (balance >= rule.threshold) return false;
  if (history.some((row) => row.status === "pending" || row.status === "processing"))
    return false;
  const spent = history
    .filter((row) => row.status === "succeeded" && thisMonth(row.inserted_at))
    .reduce((sum, row) => sum + row.amount_credits, 0);
  return spent + rule.amount <= rule.cap;
}

/** "When the balance falls below $50, add $100, up to $500 a month." */
function ruleText(config: BillingAutoTopup) {
  const {
    threshold_credits: below,
    amount_credits: add,
    monthly_cap_credits: cap,
  } = config;
  return below === null || add === null || cap === null
    ? undefined
    : t.autoRule(creditAmount(below), creditAmount(add), creditAmount(cap));
}

function AutoTopup({
  balance,
  card,
  config,
  history,
  notice,
  org,
  onEdit,
  onSave,
  redirect,
}: {
  balance: number;
  card: BillingOverview["payment_method"];
  config: BillingAutoTopup;
  history: BillingOverview["recent_auto_topups"];
  /** What the last save did to the card. */
  notice: Notice | undefined;
  org: string;
  onEdit: () => void;
  onSave: (saved: BillingAutoTopupSaved) => void;
  redirect: (url: string) => void;
}) {
  const api = useApi();
  const portal = useWrite();
  const setup = useWrite();
  const [open, setOpen] = useState<"card" | "settings" | null>(null);
  const hasCard = card.has_payment_method;
  const on = config.enabled;
  const rule = ruleText(config);
  const paused = on ? undefined : config.paused_reason;

  return (
    <FormSection
      id={autoSection}
      title={t.autoTopup}
      action={
        <Button
          hierarchy="secondary-gray"
          // No card: turning on asks for one first instead of failing the save.
          onPress={() => {
            onEdit();
            setOpen(on || hasCard ? "settings" : "card");
          }}
          size="medium"
        >
          {on ? messages.settings.edit : t.turnOn}
        </Button>
      }
    >
      {notice ? (
        <output
          className="bft-notice bft-billing-result"
          data-kind={notice.kind}
          role={notice.kind === "error" ? "alert" : "status"}
        >
          {notice.text}
        </output>
      ) : null}
      {paused ? <p className="bft-notice">{t.autoPaused(reasonText(paused))}</p> : null}
      {(on || paused) && rule ? (
        <p className={on ? "bft-billing-rule" : "bft-form-section-note"}>{rule}</p>
      ) : (
        <p className="bft-form-section-note">{t.autoOff}</p>
      )}
      {hasCard ? (
        <p className="bft-billing-card">
          <span>{cardName(card)}</span>
          <Button
            hierarchy="link-color"
            isDisabled={portal.busy}
            onPress={() =>
              portal.run(
                () => api.teamsBillingPortal(org),
                ({ url }) => redirect(url)
              )
            }
            size="medium"
          >
            {t.managePayment}
          </Button>
        </p>
      ) : null}
      <DialogError message={portal.error} />
      {history.length ? (
        <BillingTable
          label={t.topupHistory}
          columns={[
            { label: t.eventTime, className: "bft-billing-time" },
            t.status,
            { label: t.amount, className: "bft-billing-num" },
          ]}
        >
          {history.map((row) => (
            <tr key={row.id}>
              <td className="bft-billing-time">
                <BillingTime iso={row.inserted_at} />
              </td>
              <td>
                <BillingStatus status={row.status} reason={row.failure_code} />
              </td>
              <td className="bft-billing-num">{creditAmount(row.amount_credits)}</td>
            </tr>
          ))}
        </BillingTable>
      ) : null}
      {open === "card" ? (
        <ConfirmDialog
          title={t.cardRequired}
          description={t.cardRequiredDescription}
          confirmLabel={t.continueToStripe}
          busy={setup.busy}
          error={setup.error}
          onClose={() => {
            setup.reset();
            setOpen(null);
          }}
          onConfirm={() =>
            setup.run(
              () => api.billingSetupCheckout(org),
              ({ url }) => redirect(url)
            )
          }
        />
      ) : null}
      {open === "settings" ? (
        <AutoTopupDialog
          balance={balance}
          config={config}
          hasCard={hasCard}
          history={history}
          onClose={() => setOpen(null)}
          onSave={(saved) => {
            setOpen(null);
            onSave(saved);
          }}
          org={org}
        />
      ) : null}
    </FormSection>
  );
}

/**
 * The rule's three amounts. Turning on (or saving while on) below the
 * threshold charges the card at once, so the primary button says so.
 */
function AutoTopupDialog({
  balance,
  config,
  hasCard,
  history,
  onClose,
  onSave,
  org,
}: {
  balance: number;
  config: BillingAutoTopup;
  hasCard: boolean;
  history: BillingOverview["recent_auto_topups"];
  onClose: () => void;
  onSave: (saved: BillingAutoTopupSaved) => void;
  org: string;
}) {
  const api = useApi();
  const write = useWrite();
  const turningOn = !config.enabled;
  const [threshold, setThreshold] = useState(creditInput(config.threshold_credits));
  const [amount, setAmount] = useState(creditInput(config.amount_credits));
  const [cap, setCap] = useState(creditInput(config.monthly_cap_credits));

  const thresholdCredits = parseCreditInput(threshold);
  const amountCents = parseTopupCents(amount);
  const capCredits = parseCreditInput(cap);
  const amountCredits =
    typeof amountCents === "number" ? amountCents * creditsPerCent : undefined;
  const thresholdError =
    thresholdCredits === undefined ||
    (thresholdCredits !== null && thresholdCredits > maxCredits)
      ? t.autoThresholdInvalid
      : undefined;
  const amountError =
    amountCents === undefined ||
    (amountCents !== null &&
      (amountCents < minTopupCents || amountCents > maxTopupCents))
      ? t.topupRange
      : undefined;
  const capError =
    capCredits === undefined ||
    (capCredits !== null &&
      (capCredits < 1 ||
        capCredits > maxCredits ||
        (amountCredits !== undefined && amountCredits > capCredits)))
      ? t.autoCapInvalid
      : undefined;
  const complete =
    typeof thresholdCredits === "number" &&
    typeof amountCredits === "number" &&
    typeof capCredits === "number" &&
    !thresholdError &&
    !amountError &&
    !capError;
  const changed =
    threshold !== creditInput(config.threshold_credits) ||
    amount !== creditInput(config.amount_credits) ||
    cap !== creditInput(config.monthly_cap_credits);
  const charge =
    complete &&
    hasCard &&
    chargesNow(balance, history, {
      threshold: thresholdCredits,
      amount: amountCredits,
      cap: capCredits,
    })
      ? usdCredits(amountCredits)
      : null;

  const save = (enabled: boolean, values: BillingAutoTopup) =>
    write.run(
      () =>
        api.updateBillingAutoTopup(org, {
          enabled,
          threshold_credits: values.threshold_credits,
          amount_credits: values.amount_credits,
          monthly_cap_credits: values.monthly_cap_credits,
        }),
      onSave
    );
  const label = write.busy
    ? messages.common.working
    : turningOn
      ? charge
        ? t.turnOnAndCharge(charge)
        : t.turnOn
      : charge
        ? t.saveAndCharge(charge)
        : messages.settings.save;

  return (
    <Dialog
      title={turningOn ? t.turnOnTitle : t.editTitle}
      isOpen
      isDismissable={!write.busy}
      onOpenChange={(isOpen) => {
        if (!isOpen && !write.busy) onClose();
      }}
      actions={[
        ...(turningOn
          ? []
          : [
              {
                label: t.turnOff,
                hierarchy: "tertiary-gray" as const,
                shortcut: false as const,
                disabled: write.busy,
                // Off keeps the saved amounts, not unsaved edits.
                onPress: () => save(false, config),
              },
            ]),
        {
          label: messages.common.cancel,
          hierarchy: "secondary-gray",
          onPress: onClose,
          disabled: write.busy,
        },
        {
          label,
          hierarchy: "primary",
          disabled: write.busy || !complete || (!turningOn && !changed),
          onPress: () => {
            if (complete)
              save(true, {
                ...config,
                threshold_credits: thresholdCredits,
                amount_credits: amountCredits,
                monthly_cap_credits: capCredits,
              });
          },
        },
      ]}
    >
      <div className="bft-form">
        <TextField
          label={t.autoThreshold}
          value={threshold}
          onChange={setThreshold}
          inputMode="decimal"
          disabled={write.busy}
          error={thresholdError}
        />
        <TextField
          label={t.autoAmount}
          value={amount}
          onChange={setAmount}
          inputMode="decimal"
          disabled={write.busy}
          error={amountError}
        />
        <TextField
          label={t.autoCap}
          value={cap}
          onChange={setCap}
          inputMode="decimal"
          disabled={write.busy}
          error={capError}
        />
        <DialogError message={write.error} />
      </div>
    </Dialog>
  );
}
