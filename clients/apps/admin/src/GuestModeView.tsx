import { Button } from "@comma/ui/components/Button";
import { CopyIcon } from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { Toggle } from "@comma/ui/components/toggle";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import {
  AdminConfirmationDialog,
  AdminNotice,
  AdminPageHeader,
  AdminRow,
  AdminSaveBar,
  AdminSection,
  AdminState,
} from "./adminUi";
import { confirmationBusy } from "./adminModel";
import {
  guestModeForm,
  guestPolicyChanges,
  type GuestModeModel,
} from "./GuestModeModel";
import { messages } from "@comma/i18n";

export function GuestModeView({ model }: { model: GuestModeModel }) {
  const run = useAdminCommand();
  const state = useAdminState(model.state);
  const busy = useAdminState(model.confirmation.state, confirmationBusy);
  const { copiedTenantId, enabled, error, notice, policy } = state;
  const {
    canSave,
    concurrencyError,
    dailyError,
    difficultyError,
    imDailyError,
    imHourlyError,
    imSupported,
    imTrialError,
    imessageBudgetError,
    lifetimeError,
    telegramBudgetError,
    telegramPremiumTrialError,
    telegramTrialError,
    telegramVerifiedBudgetError,
    telegramVerifiedTrialError,
    tenantId,
    tenantMissing,
  } = guestModeForm(state, busy);
  const changes = policy ? guestPolicyChanges(state, policy).length : 0;

  return (
    <section
      aria-label={messages.admin_section_guest()}
      className="admin-workspace admin-settings-page"
    >
      <AdminPageHeader
        title={messages.admin_section_guest()}
        description={messages.admin_guest_description()}
        actions={
          <Button
            hierarchy="secondary-gray"
            size="medium"
            isDisabled={busy}
            onPress={() => run(model.reload)}
          >
            {messages.admin_reload()}
          </Button>
        }
      />
      <ScrollArea
        className="admin-page-scroll"
        contentClassName="admin-page-scroll-content"
        edgeEffect="none"
        orientation="vertical"
        scrollbarVisibility="hover"
      >
        {error ? (
          <AdminState
            message={error}
            onAction={() => run(model.reload)}
            title={messages.admin_guest_load_failed()}
            tone="error"
          />
        ) : null}
        {notice ? (
          <AdminNotice
            message={notice.message}
            onDismiss={() => run(model.dismissNotice)}
            tone={notice.tone}
          />
        ) : null}
        {!policy && !error ? (
          <AdminState title={messages.admin_loading_guest()} />
        ) : null}
        {policy ? (
          <div className="admin-page-sections">
            <AdminSection
              action={
                <Button
                  hierarchy="secondary-gray"
                  isDisabled={busy}
                  onPress={() => run(model.reviewTenant)}
                  size="medium"
                >
                  {messages.admin_guest_create_tenant()}
                </Button>
              }
              title={messages.admin_guest_tenant()}
            >
              <AdminRow
                description={messages.admin_guest_tenant_body()}
                title={messages.admin_salix_tenant_id()}
              >
                {tenantId ? (
                  <>
                    <code className="admin-row-value">{tenantId}</code>
                    <Button
                      hierarchy="tertiary-gray"
                      iconLeading={<CopyIcon />}
                      onPress={() => run(model.copyTenantId)}
                      size="medium"
                    >
                      {copiedTenantId === tenantId
                        ? messages.admin_copied()
                        : messages.admin_copy_tenant_id()}
                    </Button>
                  </>
                ) : (
                  <span className="admin-row-value">
                    {messages.admin_guest_no_tenant()}
                  </span>
                )}
              </AdminRow>
              <AdminRow title={messages.admin_guest_created_today()}>
                <span className="admin-row-value admin-tabular-value">
                  {messages.admin_of_count({
                    limit: policy.daily_creation_limit,
                    used: policy.created_today,
                  })}
                </span>
              </AdminRow>
            </AdminSection>

            <AdminSection
              label={messages.admin_guest_policy()}
              title={messages.admin_policy()}
            >
              <AdminRow
                description={
                  tenantMissing && enabled ? (
                    <span role="alert">{messages.admin_guest_tenant_required()}</span>
                  ) : (
                    messages.admin_guest_enabled_hint()
                  )
                }
                title={messages.admin_guest_mode()}
              >
                <Toggle
                  aria-label={messages.admin_guest_enabled()}
                  checked={enabled}
                  disabled={busy}
                  onChange={(event) => run(model.setEnabled(event.target.checked))}
                  size="sm"
                />
              </AdminRow>
              <AdminRow
                description={messages.admin_guest_daily_hint()}
                title={messages.admin_guest_daily()}
              >
                <InputField
                  aria-label={messages.admin_guest_daily()}
                  className="admin-row-input"
                  inputMode="numeric"
                  onChange={(event) =>
                    run(model.setField("dailyLimit", event.target.value))
                  }
                  type="number"
                  value={state.dailyLimit}
                  {...(dailyError ? { errorMessage: dailyError } : {})}
                />
              </AdminRow>
              <AdminRow
                description={messages.admin_guest_concurrency_hint()}
                title={messages.admin_guest_concurrency()}
              >
                <InputField
                  aria-label={messages.admin_guest_concurrency()}
                  className="admin-row-input"
                  inputMode="numeric"
                  onChange={(event) =>
                    run(model.setField("concurrency", event.target.value))
                  }
                  type="number"
                  value={state.concurrency}
                  {...(concurrencyError ? { errorMessage: concurrencyError } : {})}
                />
              </AdminRow>
              <AdminRow
                description={messages.admin_guest_lifetime_hint()}
                title={messages.admin_guest_lifetime_days()}
              >
                <InputField
                  aria-label={messages.admin_guest_lifetime_days()}
                  className="admin-row-input"
                  inputMode="decimal"
                  onChange={(event) =>
                    run(model.setField("lifetimeDays", event.target.value))
                  }
                  type="number"
                  value={state.lifetimeDays}
                  {...(lifetimeError ? { errorMessage: lifetimeError } : {})}
                />
              </AdminRow>
              <AdminRow
                description={messages.admin_guest_pow_hint()}
                title={messages.admin_guest_pow_bits()}
              >
                <InputField
                  aria-label={messages.admin_guest_pow_bits()}
                  className="admin-row-input"
                  inputMode="numeric"
                  onChange={(event) =>
                    run(model.setField("powDifficulty", event.target.value))
                  }
                  type="number"
                  value={state.powDifficulty}
                  {...(difficultyError ? { errorMessage: difficultyError } : {})}
                />
              </AdminRow>
              <AdminRow
                description={messages.admin_free_note()}
                title={messages.admin_guest_models()}
              >
                <Button
                  hierarchy="secondary-gray"
                  onPress={() => run(model.openFreeRouterModels)}
                  size="medium"
                >
                  {messages.admin_open_free_models()}
                </Button>
              </AdminRow>
            </AdminSection>

            <AdminSection
              label={messages.admin_im_guest_section()}
              title={messages.admin_im_guest_section()}
            >
              {!imSupported ? (
                <AdminRow
                  description={messages.admin_im_guest_upgrade_required()}
                  title={messages.admin_im_guest_enabled()}
                >
                  <span className="admin-row-value">—</span>
                </AdminRow>
              ) : (
                <>
                  <AdminRow
                    description={
                      tenantMissing && state.imEnabled ? (
                        <span role="alert">
                          {messages.admin_guest_tenant_required()}
                        </span>
                      ) : (
                        messages.admin_im_guest_enabled_hint()
                      )
                    }
                    title={messages.admin_im_guest_enabled()}
                  >
                    <Toggle
                      aria-label={messages.admin_im_guest_enabled_aria()}
                      checked={state.imEnabled}
                      disabled={busy}
                      onChange={(event) =>
                        run(model.setBoolean("imEnabled", event.target.checked))
                      }
                      size="sm"
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_imessage_hint()}
                    title={messages.admin_im_guest_imessage()}
                  >
                    <Toggle
                      aria-label={messages.admin_im_guest_imessage()}
                      checked={state.imessageGuestEnabled}
                      disabled={busy}
                      onChange={(event) =>
                        run(
                          model.setBoolean("imessageGuestEnabled", event.target.checked)
                        )
                      }
                      size="sm"
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_telegram_hint()}
                    title={messages.admin_im_guest_telegram()}
                  >
                    <Toggle
                      aria-label={messages.admin_im_guest_telegram()}
                      checked={state.telegramGuestEnabled}
                      disabled={busy}
                      onChange={(event) =>
                        run(
                          model.setBoolean("telegramGuestEnabled", event.target.checked)
                        )
                      }
                      size="sm"
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_pause_existing_hint()}
                    title={messages.admin_im_guest_pause_existing()}
                  >
                    <Toggle
                      aria-label={messages.admin_im_guest_pause_existing()}
                      checked={state.imPauseExistingWhenDisabled}
                      disabled={busy}
                      onChange={(event) =>
                        run(
                          model.setBoolean(
                            "imPauseExistingWhenDisabled",
                            event.target.checked
                          )
                        )
                      }
                      size="sm"
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_tg_require_entry_hint()}
                    title={messages.admin_im_guest_tg_require_entry()}
                  >
                    <Toggle
                      aria-label={messages.admin_im_guest_tg_require_entry()}
                      checked={state.telegramRequireEntryToken}
                      disabled={busy}
                      onChange={(event) =>
                        run(
                          model.setBoolean(
                            "telegramRequireEntryToken",
                            event.target.checked
                          )
                        )
                      }
                      size="sm"
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_daily_limit_hint()}
                    title={messages.admin_im_guest_daily_limit()}
                  >
                    <InputField
                      aria-label={messages.admin_im_guest_daily_limit()}
                      className="admin-row-input"
                      inputMode="numeric"
                      onChange={(event) =>
                        run(model.setField("imDailyLimit", event.target.value))
                      }
                      type="number"
                      value={state.imDailyLimit}
                      {...(imDailyError ? { errorMessage: imDailyError } : {})}
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_hourly_limit_hint()}
                    title={messages.admin_im_guest_hourly_limit()}
                  >
                    <InputField
                      aria-label={messages.admin_im_guest_hourly_limit()}
                      className="admin-row-input"
                      inputMode="numeric"
                      onChange={(event) =>
                        run(model.setField("imHourlyLimit", event.target.value))
                      }
                      type="number"
                      value={state.imHourlyLimit}
                      {...(imHourlyError ? { errorMessage: imHourlyError } : {})}
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_imessage_trial_hint()}
                    title={messages.admin_im_guest_imessage_trial()}
                  >
                    <InputField
                      aria-label={messages.admin_im_guest_imessage_trial()}
                      className="admin-row-input"
                      inputMode="decimal"
                      onChange={(event) =>
                        run(model.setField("imTrialUsd", event.target.value))
                      }
                      type="text"
                      value={state.imTrialUsd}
                      {...(imTrialError ? { errorMessage: imTrialError } : {})}
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_tg_trial_hint()}
                    title={messages.admin_im_guest_tg_trial()}
                  >
                    <InputField
                      aria-label={messages.admin_im_guest_tg_trial()}
                      className="admin-row-input"
                      inputMode="decimal"
                      onChange={(event) =>
                        run(model.setField("telegramTrialUsd", event.target.value))
                      }
                      type="text"
                      value={state.telegramTrialUsd}
                      {...(telegramTrialError
                        ? { errorMessage: telegramTrialError }
                        : {})}
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_tg_verified_trial_hint()}
                    title={messages.admin_im_guest_tg_verified_trial()}
                  >
                    <InputField
                      aria-label={messages.admin_im_guest_tg_verified_trial()}
                      className="admin-row-input"
                      inputMode="decimal"
                      onChange={(event) =>
                        run(
                          model.setField("telegramVerifiedTrialUsd", event.target.value)
                        )
                      }
                      type="text"
                      value={state.telegramVerifiedTrialUsd}
                      {...(telegramVerifiedTrialError
                        ? { errorMessage: telegramVerifiedTrialError }
                        : {})}
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_tg_premium_trial_hint()}
                    title={messages.admin_im_guest_tg_premium_trial()}
                  >
                    <InputField
                      aria-label={messages.admin_im_guest_tg_premium_trial()}
                      className="admin-row-input"
                      inputMode="decimal"
                      onChange={(event) =>
                        run(
                          model.setField("telegramPremiumTrialUsd", event.target.value)
                        )
                      }
                      type="text"
                      value={state.telegramPremiumTrialUsd}
                      {...(telegramPremiumTrialError
                        ? { errorMessage: telegramPremiumTrialError }
                        : {})}
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_imessage_budget_hint()}
                    title={messages.admin_im_guest_imessage_budget()}
                  >
                    <InputField
                      aria-label={messages.admin_im_guest_imessage_budget()}
                      className="admin-row-input"
                      inputMode="decimal"
                      onChange={(event) =>
                        run(
                          model.setField("imessageDailyBudgetUsd", event.target.value)
                        )
                      }
                      type="text"
                      value={state.imessageDailyBudgetUsd}
                      {...(imessageBudgetError
                        ? { errorMessage: imessageBudgetError }
                        : {})}
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_tg_budget_hint()}
                    title={messages.admin_im_guest_tg_budget()}
                  >
                    <InputField
                      aria-label={messages.admin_im_guest_tg_budget()}
                      className="admin-row-input"
                      inputMode="decimal"
                      onChange={(event) =>
                        run(
                          model.setField("telegramDailyBudgetUsd", event.target.value)
                        )
                      }
                      type="text"
                      value={state.telegramDailyBudgetUsd}
                      {...(telegramBudgetError
                        ? { errorMessage: telegramBudgetError }
                        : {})}
                    />
                  </AdminRow>
                  <AdminRow
                    description={messages.admin_im_guest_tg_verified_budget_hint()}
                    title={messages.admin_im_guest_tg_verified_budget()}
                  >
                    <InputField
                      aria-label={messages.admin_im_guest_tg_verified_budget()}
                      className="admin-row-input"
                      inputMode="decimal"
                      onChange={(event) =>
                        run(
                          model.setField(
                            "telegramVerifiedDailyBudgetUsd",
                            event.target.value
                          )
                        )
                      }
                      type="text"
                      value={state.telegramVerifiedDailyBudgetUsd}
                      {...(telegramVerifiedBudgetError
                        ? { errorMessage: telegramVerifiedBudgetError }
                        : {})}
                    />
                  </AdminRow>
                </>
              )}
            </AdminSection>
          </div>
        ) : null}
      </ScrollArea>
      <AdminSaveBar
        canSave={canSave}
        changes={changes}
        disabled={busy}
        onDiscard={() => run(model.discard)}
        onSave={() => run(model.reviewPolicy)}
        saveLabel={messages.admin_save_guest_mode()}
      />
      <AdminConfirmationDialog confirmation={model.confirmation} />
    </section>
  );
}
