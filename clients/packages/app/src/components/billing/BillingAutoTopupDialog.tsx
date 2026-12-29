import { useEffect, useState } from "react";
import {
  type BillingAutoTopupSettings,
  type BillingAutoTopupUpdate,
  type BillingPlan,
  useCall,
} from "@comma/core-client";
import {
  DISPLAY_CREDITS_DIVISOR,
  formatDisplayCredits,
} from "@comma/core/billing-display";
import { useCommaI18n, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { InputField } from "@comma/ui/components/input";
import { Toggle } from "@comma/ui/components/toggle";
import { formatPrice } from "./BillingSettings";

function parseCreditField(value: string): number {
  const text = value.trim();
  if (!/^\d+(?:\.\d{1,3})?$/.test(text)) return NaN;
  const [whole, fraction = ""] = text.split(".");
  return Number(whole) * DISPLAY_CREDITS_DIVISOR + Number(fraction.padEnd(3, "0"));
}

export function BillingAutoTopupDialog({
  workspace,
  packs,
  onClose,
  onSave,
  onManagePayment,
  paymentError,
  paymentPending,
}: {
  workspace: string;
  packs: BillingPlan[];
  onClose: () => void;
  onSave: (settings: BillingAutoTopupSettings) => void;
  onManagePayment: () => void;
  paymentError?: string | undefined;
  paymentPending: boolean;
}) {
  const call = useCall();
  const m = useCommaMessages();
  const { locale } = useCommaI18n();
  const [loaded, setLoaded] = useState<BillingAutoTopupSettings>();
  const [enabled, setEnabled] = useState(false);
  const [threshold, setThreshold] = useState("");
  const [cap, setCap] = useState("");
  const [version, setVersion] = useState("");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");
  const [attempt, setAttempt] = useState(0);
  const [loadFailed, setLoadFailed] = useState(false);

  useEffect(() => {
    let current = true;
    void call("billing.getAutoTopup", { workspace }).then(
      (settings) => {
        if (!current) return;
        setLoaded(settings);
        setEnabled(settings.enabled);
        setThreshold(
          settings.threshold_credits === undefined
            ? ""
            : String(settings.threshold_credits / DISPLAY_CREDITS_DIVISOR)
        );
        setCap(
          settings.monthly_cap_credits === undefined
            ? ""
            : String(settings.monthly_cap_credits / DISPLAY_CREDITS_DIVISOR)
        );
        setVersion(settings.pack_version ?? "");
        onSave(settings);
      },
      () => {
        if (current) setLoadFailed(true);
      }
    );
    return () => {
      current = false;
    };
  }, [attempt, call, onSave, workspace]);

  const chosen = packs.find((pack) => pack.package_version === version);
  const thresholdCredits = parseCreditField(threshold);
  const capCredits = parseCreditField(cap);
  const valid =
    !!loaded &&
    (!enabled ||
      (!!chosen &&
        Number.isSafeInteger(thresholdCredits) &&
        Number.isSafeInteger(capCredits) &&
        capCredits >= chosen.grant_credits));

  async function save() {
    if (!valid || saving) return;
    const settings: BillingAutoTopupUpdate = enabled
      ? {
          enabled: true,
          threshold_credits: thresholdCredits,
          pack_version: version,
          monthly_cap_credits: capCredits,
        }
      : { enabled: false };
    setSaving(true);
    setError("");
    try {
      onSave(await call("billing.setAutoTopup", { workspace, settings }));
      onClose();
    } catch (reason) {
      const code = (reason as { code?: unknown } | null)?.code;
      setError(
        code === "default_payment_method_missing" ||
          code === "stripe_customer_not_found"
          ? m.settings_billing_topup_card_required()
          : m.settings_billing_failed()
      );
    } finally {
      setSaving(false);
    }
  }

  return (
    <Dialog
      isOpen
      title={m.settings_billing_auto_topup()}
      description={m.settings_billing_topup_charge_description()}
      isDismissable={!saving}
      onOpenChange={(open) => {
        if (!open && !saving) onClose();
      }}
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          onPress: onClose,
          disabled: saving,
        },
        {
          label: m.settings_profile_save(),
          hierarchy: "primary",
          onPress: () => void save(),
          disabled: !valid,
          pending: saving,
        },
      ]}
    >
      <div className="flex flex-col gap-lg tabular-nums">
        {loaded ? (
          <>
            <Toggle
              label={m.settings_billing_topup_enable()}
              checked={enabled}
              onChange={(event) => setEnabled(event.target.checked)}
              disabled={saving}
            />
            {enabled && (
              <>
                <InputField
                  label={m.settings_billing_topup_threshold()}
                  type="number"
                  value={threshold}
                  onChange={(event) => setThreshold(event.target.value)}
                  disabled={saving}
                />
                <fieldset className="grid grid-cols-2 gap-sm">
                  <legend className="mb-sm text-sm">
                    {m.settings_billing_permanent_packs()}
                  </legend>
                  {packs.map((pack) => (
                    <Button
                      key={pack.plan_key}
                      aria-pressed={version === pack.package_version}
                      hierarchy={
                        version === pack.package_version ? "primary" : "secondary-gray"
                      }
                      disabled={saving}
                      onPress={() => setVersion(pack.package_version)}
                    >
                      <span className="tabular-nums">
                        {formatPrice(pack, locale)} ·{" "}
                        {formatDisplayCredits(pack.grant_credits, locale)}
                      </span>
                    </Button>
                  ))}
                </fieldset>
                <InputField
                  label={m.settings_billing_topup_cap()}
                  type="number"
                  value={cap}
                  onChange={(event) => setCap(event.target.value)}
                  disabled={saving}
                />
                {chosen && capCredits < chosen.grant_credits && (
                  <p className="text-sm text-secondary">
                    {m.settings_billing_topup_cap_hint()}
                  </p>
                )}
                <div className="flex flex-wrap items-center justify-between gap-sm">
                  <span className="text-sm text-secondary">
                    {loaded.payment_method_id
                      ? m.settings_billing_topup_saved_card()
                      : m.settings_billing_topup_default_card()}
                  </span>
                  <Button
                    hierarchy="secondary-gray"
                    disabled={saving || paymentPending}
                    onPress={onManagePayment}
                  >
                    {m.settings_manage()}
                  </Button>
                </div>
              </>
            )}
          </>
        ) : loadFailed ? (
          <Button
            hierarchy="secondary-gray"
            onPress={() => {
              setLoadFailed(false);
              setAttempt(attempt + 1);
            }}
          >
            {m.tasks_archive_retry()}
          </Button>
        ) : (
          <output className="text-sm text-secondary">
            {m.settings_billing_plans_loading()}
          </output>
        )}
        {(loadFailed || error || paymentError) && (
          <p className="text-sm text-error-primary" role="alert">
            {paymentError || error || m.settings_billing_unavailable()}
          </p>
        )}
      </div>
    </Dialog>
  );
}
