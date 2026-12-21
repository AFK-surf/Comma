import type { BadgeColor } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import {
  ArrowLeftIcon,
  ArrowUpRightIcon,
  ChevronRightSmallIcon,
  SearchIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import type {
  AdminOrganization,
  AdminOrganizationDetail,
  AdminTeamWorkspacesVisibility,
} from "./adminApi";
import { confirmationBusy, confirmationOpen } from "./adminModel";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import {
  AdminConfirmationDialog,
  AdminDrawer,
  AdminNotice,
  AdminPageHeader,
  AdminRow,
  AdminSection,
  AdminState,
  CopyableId,
  DetailList,
  StatusBadge,
  StatusText,
  displayText,
  formatIso,
  humanizeStatus,
} from "./adminUi";
import { AuditLogPanel } from "./AuditLogView";
import { OrganizationSandboxesSection } from "./OrganizationSandboxesSection";
import { OrganizationHostedModelsSection } from "./HostedModelsView";
import {
  blockedReasonLabel,
  formatCreditsUsd,
  formatCount,
  formatMonth,
  formatUtcDate,
  grantPlan,
  maxGrantMonths,
  maxGrantSeats,
  monthsLabel,
  seatsLabel,
  organizationPageSize,
  type GrantForm,
  type OrganizationDetailModel,
  type OrganizationsList,
  type OrganizationsModel,
} from "./OrganizationsModel";
import { messages } from "@comma/i18n";

export function OrganizationsView({ model }: { model: OrganizationsModel }) {
  const run = useAdminCommand();
  const { list, page, searchDraft, searchFilter } = useAdminState(model.state);

  if (page) return <OrganizationPage model={page} />;

  return (
    <section
      aria-label={messages.admin_section_organizations()}
      className="admin-workspace"
      data-testid="admin-organizations"
    >
      <AdminPageHeader
        description={messages.admin_orgs_description()}
        title={messages.admin_section_organizations()}
      />

      <div className="admin-table-card">
        <div className="admin-table-card-header">
          <form
            aria-label={messages.admin_orgs_filter()}
            className="admin-filter-form"
            onSubmit={(event) => {
              event.preventDefault();
              run(model.submitFilter);
            }}
          >
            <InputField
              aria-label={messages.admin_orgs_filter()}
              className="admin-filter-input admin-org-filter-input"
              fieldSize="sm"
              leadingIcon={<SearchIcon />}
              onChange={(event) => run(model.setSearchDraft(event.target.value))}
              placeholder={messages.admin_orgs_filter_placeholder()}
              type="search"
              value={searchDraft}
            />
            {searchFilter ? (
              <Button
                hierarchy="link-gray"
                onPress={() => run(model.clearFilter)}
                size="medium"
              >
                {messages.admin_clear()}
              </Button>
            ) : null}
          </form>
          <Button
            hierarchy="secondary-gray"
            onPress={() => run(model.reload)}
            size="medium"
          >
            {messages.admin_refresh()}
          </Button>
        </div>

        <OrganizationsContent
          filtered={Boolean(searchFilter)}
          onLoadMore={() => run(model.loadMore)}
          onRetry={() => run(model.reload)}
          onSelect={(orgId) => run(model.openOrganization(orgId))}
          state={list}
        />
      </div>
    </section>
  );
}

function OrganizationsContent({
  filtered,
  onLoadMore,
  onRetry,
  onSelect,
  state,
}: {
  filtered: boolean;
  onLoadMore: () => void;
  onRetry: () => void;
  onSelect: (id: string) => void;
  state: OrganizationsList;
}) {
  if (state.status === "loading") {
    return <AdminState title={messages.admin_orgs_loading()} />;
  }
  if (state.status === "error") {
    return (
      <AdminState
        message={state.message}
        onAction={onRetry}
        title={messages.admin_orgs_load_failed()}
        tone="error"
      />
    );
  }
  if (state.organizations.length === 0) {
    return (
      <AdminState
        {...(filtered ? { message: messages.admin_orgs_none_matching() } : {})}
        title={messages.admin_orgs_none()}
      />
    );
  }

  return (
    <>
      <ScrollArea
        className="admin-table-scroll"
        contentClassName="admin-table-content"
        edgeEffect="none"
        orientation="both"
        scrollbarVisibility="hover"
        viewportClassName="admin-table-viewport"
      >
        <table
          aria-label={messages.admin_section_organizations()}
          className="admin-data-table"
        >
          <thead>
            <tr>
              <th scope="col">{messages.admin_orgs_column_org()}</th>
              <th scope="col">{messages.admin_column_status()}</th>
              <th scope="col">{messages.admin_orgs_column_billing()}</th>
              <th scope="col">{messages.admin_orgs_column_team_workspaces()}</th>
              <th className="admin-numeric-cell" scope="col">
                {messages.admin_orgs_column_members()}
              </th>
              <th className="admin-numeric-cell" scope="col">
                {messages.admin_orgs_column_pool()}
              </th>
              <th
                aria-label={messages.admin_orgs_column_open()}
                className="admin-org-chevron-cell"
                scope="col"
              />
            </tr>
          </thead>
          <tbody>
            {state.organizations.map((organization) => (
              <OrganizationRow
                key={organization.id}
                onSelect={onSelect}
                organization={organization}
              />
            ))}
          </tbody>
        </table>
      </ScrollArea>

      {state.hasMore ||
      state.loadMoreError ||
      state.organizations.length >= organizationPageSize ? (
        <div className="admin-table-footer">
          <p>
            {state.loadMoreError ? (
              <span role="alert">{state.loadMoreError}</span>
            ) : (
              messages.admin_orgs_count({ count: state.organizations.length })
            )}
          </p>
          {state.hasMore ? (
            <Button
              hierarchy="secondary-gray"
              isDisabled={state.loadingMore}
              onPress={onLoadMore}
              size="medium"
            >
              {state.loadingMore
                ? messages.admin_loading()
                : messages.admin_load_more()}
            </Button>
          ) : null}
        </div>
      ) : null}
    </>
  );
}

function OrganizationRow({
  onSelect,
  organization,
}: {
  onSelect: (id: string) => void;
  organization: AdminOrganization;
}) {
  const { billing, counts, pool } = organization;
  return (
    <tr className="admin-row-link" onClick={() => onSelect(organization.id)}>
      <th scope="row">
        <button
          aria-label={messages.admin_open_named({ name: organization.name })}
          className="admin-primary-cell"
          onClick={(event) => {
            event.stopPropagation();
            onSelect(organization.id);
          }}
          type="button"
        >
          <strong>{displayText(organization.name)}</strong>
          <span>{organization.slug}</span>
        </button>
      </th>
      <td>
        <StatusBadge status={organization.status} />
      </td>
      <td>
        <div className="admin-org-badges">
          <BillingModeText
            accountError={billing.account_error}
            mode={billing.mode}
            unavailable={billing.billing_unavailable}
          />
        </div>
      </td>
      <td>
        <VisibilityText visibility={organization.team_workspaces_visibility} />
      </td>
      <td className="admin-numeric-cell admin-org-stack">
        <span className="admin-tabular-value">{formatCount(counts.members)}</span>
        <span className="admin-muted-text">
          {messages.admin_orgs_bindings_summary({
            active: formatCount(counts.active_bindings),
            pending: formatCount(counts.pending_bindings),
          })}
        </span>
      </td>
      <td className="admin-numeric-cell admin-org-stack">
        {pool?.exists ? (
          <>
            <span className="admin-tabular-value">
              {formatCreditsUsd(pool.remaining_credits)}
            </span>
            <span className="admin-muted-text">
              {messages.admin_orgs_pool_of({
                granted: formatCreditsUsd(pool.granted_credits),
              })}
            </span>
          </>
        ) : (
          <span className="admin-muted-text">—</span>
        )}
      </td>
      <td className="admin-org-chevron-cell admin-row-trailing">
        <ChevronRightSmallIcon aria-hidden="true" />
      </td>
    </tr>
  );
}

/** One Organization: identity, Team Workspace visibility, billing and its shared pool, Admin grants, and activity. */
function OrganizationPage({ model }: { model: OrganizationDetailModel }) {
  const run = useAdminCommand();
  const { activity, grant, notice, record } = useAdminState(model.state);
  // The review replaces the form while it is open: Cancel or Escape returns to the form as it was.
  const reviewing = useAdminState(model.confirmation.state, confirmationOpen);

  return (
    <section
      aria-label={messages.admin_org_region()}
      className="admin-workspace admin-user-page admin-settings-page"
      data-testid="admin-organization-page"
    >
      <div className="admin-user-back">
        <Button
          hierarchy="link-gray"
          iconLeading={<ArrowLeftIcon />}
          onPress={() => run(model.back)}
          size="medium"
        >
          {messages.admin_section_organizations()}
        </Button>
      </div>

      {/* Outside the record, so a failed refresh after a command does not hide what the command did. */}
      {notice ? (
        <AdminNotice
          message={notice.message}
          onDismiss={() => run(model.dismissNotice)}
          tone={notice.tone}
        />
      ) : null}

      {record.status === "loading" ? (
        <AdminState title={messages.admin_org_loading()} />
      ) : record.status === "error" ? (
        <AdminState
          message={record.message}
          onAction={() => run(model.reload)}
          title={messages.admin_org_load_failed()}
          tone="error"
        />
      ) : (
        <ScrollArea
          className="admin-page-scroll"
          contentClassName="admin-page-scroll-content"
          edgeEffect="none"
          orientation="vertical"
          scrollbarVisibility="hover"
        >
          <OrganizationHeader detail={record.detail} model={model} />

          <div className="admin-page-sections">
            <IdentitySection detail={record.detail} />
            <VisibilitySection visibility={record.detail.team_workspaces_visibility} />
            <BillingSection detail={record.detail} />
            <GrantBatchesSection detail={record.detail} model={model} />
            <PoolWindowsSection detail={record.detail} />
            <OrganizationSandboxesSection
              model={model.sandboxes}
              poolRemaining={
                record.detail.pool?.exists
                  ? record.detail.pool.remaining_credits
                  : undefined
              }
            />
            <OrganizationHostedModelsSection model={model.hostedModels} />
            {activity ? (
              <AuditLogPanel
                model={activity}
                title={messages.admin_org_activity_title()}
              />
            ) : null}
          </div>
        </ScrollArea>
      )}

      {grant && !reviewing && record.status === "ready" ? (
        <GrantDrawer detail={record.detail} form={grant} model={model} />
      ) : null}
      <AdminConfirmationDialog confirmation={model.confirmation} />
    </section>
  );
}

function OrganizationHeader({
  detail,
  model,
}: {
  detail: AdminOrganizationDetail;
  model: OrganizationDetailModel;
}) {
  const run = useAdminCommand();
  const { organization } = detail;
  const eligibility = detail.monthly_pool_grant_eligibility;
  return (
    <header className="admin-page-title-row">
      <div className="admin-page-title-copy">
        <h1>{organization.name}</h1>
        <p className="admin-page-title-meta">
          <span>{organization.slug}</span>
          <StatusBadge status={organization.status} />
          <span>
            {messages.admin_created_at({ time: formatIso(organization.inserted_at) })}
          </span>
        </p>
      </div>
      <div className="admin-page-title-actions">
        {organization.salix_tenant_id ? (
          <Button
            hierarchy="secondary-gray"
            onPress={() => run(model.openCmft)}
            size="medium"
          >
            {messages.admin_org_open_cmft()}
          </Button>
        ) : null}
        {consoleUrl(organization.cft_console_url) ? (
          <a
            className="admin-org-external-link"
            href={consoleUrl(organization.cft_console_url)}
            rel="noreferrer"
            target="_blank"
          >
            <span>{messages.admin_org_open_console()}</span>
            <ArrowUpRightIcon aria-hidden="true" />
          </a>
        ) : null}
        <Button
          isDisabled={!eligibility.allowed}
          onPress={() => run(model.openGrant)}
          size="medium"
        >
          {messages.admin_org_grant_action()}
        </Button>
      </div>
    </header>
  );
}

function IdentitySection({ detail }: { detail: AdminOrganizationDetail }) {
  const { counts, organization } = detail;
  return (
    <AdminSection title={messages.admin_org_identity()}>
      <DetailList
        items={[
          {
            label: messages.admin_org_id(),
            value: <CopyableId value={organization.id} />,
          },
          {
            label: messages.admin_org_salix_tenant(),
            value: <CopyableId value={organization.salix_tenant_id} />,
          },
          {
            label: messages.admin_org_cft_billing_account(),
            value: <CopyableId value={organization.billing_account_id} />,
          },
          {
            label: messages.admin_org_updated(),
            value: formatIso(organization.updated_at),
          },
        ]}
      />
      <div className="admin-org-counts">
        <Count label={messages.admin_org_members()} value={counts.members} />
        <Count
          label={messages.admin_org_active_bindings()}
          value={counts.active_bindings}
        />
        <Count
          label={messages.admin_org_pending_bindings()}
          value={counts.pending_bindings}
        />
        <Count label={messages.admin_org_swarms()} value={counts.swarms} />
      </div>
    </AdminSection>
  );
}

function Count({ label, value }: { label: string; value: number | undefined }) {
  return (
    <div className="admin-org-count">
      <span>{label}</span>
      <strong className="admin-tabular-value">
        {value === undefined ? "—" : formatCount(value)}
      </strong>
    </div>
  );
}

function VisibilitySection({
  visibility,
}: {
  visibility: AdminTeamWorkspacesVisibility;
}) {
  return (
    <AdminSection title={messages.admin_org_team_workspaces()}>
      <AdminRow
        description={messages.admin_org_visibility_managed()}
        title={messages.admin_org_visibility()}
      >
        <VisibilityText visibility={visibility} />
      </AdminRow>
    </AdminSection>
  );
}

function BillingSection({ detail }: { detail: AdminOrganizationDetail }) {
  const { billing, pool } = detail;
  const coverage = billing.coverage;
  const eligibility = detail.monthly_pool_grant_eligibility;
  return (
    <>
      {billing.billing_unavailable ? (
        <AdminNotice message={messages.admin_org_billing_unavailable()} tone="error" />
      ) : null}
      {billing.account_error ? (
        <AdminNotice
          message={messages.admin_org_account_error({ code: billing.account_error })}
          tone="error"
        />
      ) : null}
      <AdminSection title={messages.admin_org_billing()}>
        <AdminRow
          description={billingModeDescription(billing.mode)}
          title={messages.admin_org_billing_mode()}
        >
          <BillingModeText
            accountError={undefined}
            mode={billing.mode}
            unavailable={billing.billing_unavailable}
          />
        </AdminRow>
        <AdminRow title={messages.admin_org_billing_account()}>
          <CopyableId value={billing.org_billing_account_id} />
        </AdminRow>
        {coverage ? (
          <AdminRow
            {...(coverage.managed
              ? {
                  description: messages.admin_org_coverage_detail({
                    expires: formatIso(coverage.expires_at),
                    seats: coverage.purchased_seats ?? 0,
                  }),
                }
              : {})}
            title={messages.admin_org_coverage()}
          >
            <StatusText color={coverage.active ? "success" : "gray"}>
              {coverage.managed
                ? coverage.active
                  ? messages.admin_org_coverage_active()
                  : messages.admin_org_coverage_inactive()
                : messages.admin_org_coverage_unmanaged()}
            </StatusText>
          </AdminRow>
        ) : null}
      </AdminSection>

      <AdminSection title={messages.admin_org_pool()}>
        {pool?.exists ? (
          <>
            <div className="admin-org-pool">
              <div className="admin-org-pool-figure">
                <span>{messages.admin_org_pool_remaining()}</span>
                <strong className="admin-tabular-value">
                  {formatCreditsUsd(pool.remaining_credits)}
                </strong>
                <small>
                  {pool.period_start
                    ? messages.admin_org_pool_period({
                        // The period ends at UTC midnight, exclusive: show its last day.
                        end: formatUtcDate(pool.period_end, { lastDay: true }),
                        start: formatUtcDate(pool.period_start),
                      })
                    : messages.admin_org_pool_no_window()}
                </small>
              </div>
              <DetailList
                items={[
                  {
                    label: messages.admin_org_pool_granted(),
                    value: formatCreditsUsd(pool.granted_credits),
                  },
                  {
                    label: messages.admin_org_pool_used(),
                    value: formatCreditsUsd(pool.used_credits),
                  },
                  {
                    label: messages.admin_org_pool_window_used(),
                    value: formatCreditsUsd(pool.window_used_credits),
                  },
                  {
                    label: messages.admin_org_pool_per_seat(),
                    value: formatCreditsUsd(pool.credits_per_seat),
                  },
                ]}
              />
            </div>
          </>
        ) : billing.billing_unavailable || !pool ? (
          <BillingUnreadRow />
        ) : (
          <AdminRow
            description={messages.admin_org_pool_none_body({
              price: formatCreditsUsd(pool.credits_per_seat),
            })}
            title={messages.admin_org_pool_none()}
          />
        )}
        <AdminRow
          description={
            eligibility.allowed
              ? messages.admin_org_grant_allowed()
              : blockedReasonLabel(eligibility.blocked_reason)
          }
          title={messages.admin_org_grant_eligibility()}
        >
          <StatusText color={eligibility.allowed ? "success" : "warning"}>
            {eligibility.allowed
              ? messages.admin_org_grant_open()
              : messages.admin_org_grant_blocked()}
          </StatusText>
        </AdminRow>
      </AdminSection>
    </>
  );
}

function GrantBatchesSection({
  detail,
  model,
}: {
  detail: AdminOrganizationDetail;
  model: OrganizationDetailModel;
}) {
  const run = useAdminCommand();
  const batches = detail.pool_grant_batches;
  return (
    <AdminSection title={messages.admin_org_batches()}>
      {detail.billing.billing_unavailable ? (
        <BillingUnreadRow />
      ) : batches.length === 0 ? (
        <AdminRow
          description={messages.admin_org_batches_none_body()}
          title={messages.admin_org_batches_none()}
        />
      ) : (
        batches.map((batch) => (
          <AdminRow
            description={
              <span className="admin-org-batch-copy">
                <span>
                  {messages.admin_org_batch_summary({
                    months: monthsLabel(batch.months_count),
                    seats: seatsLabel(batch.seats),
                  })}
                </span>
                <span>{statusCountsLabel(batch.status_counts)}</span>
                {batch.audit ? (
                  <span>
                    {messages.admin_org_batch_audit({
                      email: displayText(batch.audit.actor_email),
                      time: formatIso(batch.audit.issued_at),
                    })}
                  </span>
                ) : null}
                {batch.audit?.reason ? (
                  <q className="admin-org-batch-reason">{batch.audit.reason}</q>
                ) : null}
              </span>
            }
            key={batch.command_id}
            title={messages.admin_org_month_range({
              first: formatMonth(batch.first_month),
              last: formatMonth(batch.last_month),
            })}
          >
            {batch.audit ? <StatusBadge status={batch.audit.outcome} /> : null}
            {batch.voidable_months_count > 0 ? (
              <Button
                hierarchy="secondary-gray"
                onPress={() => run(model.reviewVoid(batch.command_id))}
                size="medium"
              >
                {messages.admin_org_void_action({ count: batch.voidable_months_count })}
              </Button>
            ) : null}
          </AdminRow>
        ))
      )}
    </AdminSection>
  );
}

function PoolWindowsSection({ detail }: { detail: AdminOrganizationDetail }) {
  const windows = detail.pool_windows;
  return (
    <AdminSection title={messages.admin_org_windows()}>
      {detail.billing.billing_unavailable ? (
        <BillingUnreadRow />
      ) : windows.length === 0 ? (
        <AdminRow title={messages.admin_org_windows_none()} />
      ) : (
        windows.map((window) => (
          <div className="admin-org-window" key={window.id}>
            <p className="admin-org-window-month">{formatMonth(window.period_start)}</p>
            <div className="admin-org-window-allocations">
              {window.allocations.length === 0 ? (
                <span className="admin-muted-text">
                  {messages.admin_org_window_empty()}
                </span>
              ) : (
                window.allocations.map((allocation) => (
                  <div className="admin-org-allocation" key={allocation.id}>
                    <StatusBadge status={allocation.status} />
                    <span className="admin-muted-text">
                      {allocation.target_seats
                        ? messages.admin_org_allocation_seats({
                            provider: humanizeStatus(allocation.provider),
                            seats: seatsLabel(allocation.target_seats),
                          })
                        : humanizeStatus(allocation.provider)}
                    </span>
                    {allocation.voidable ? (
                      <StatusText color="warning">
                        {messages.admin_org_voidable()}
                      </StatusText>
                    ) : null}
                    <strong className="admin-tabular-value">
                      {formatCreditsUsd(allocation.delta_credits)}
                    </strong>
                  </div>
                ))
              )}
            </div>
          </div>
        ))
      )}
    </AdminSection>
  );
}

function GrantDrawer({
  detail,
  form,
  model,
}: {
  detail: AdminOrganizationDetail;
  form: GrantForm;
  model: OrganizationDetailModel;
}) {
  const run = useAdminCommand();
  const busy = useAdminState(model.confirmation.state, confirmationBusy);
  const currentMonth = useAdminState(model.state, (state) => state.currentMonth);
  const result = grantPlan(form.draft, detail, currentMonth);
  const errors = result.ok ? {} : result.errors;
  const creditsPerSeat = result.ok ? result.plan.creditsPerSeat : result.creditsPerSeat;
  const set = (change: Partial<GrantForm["draft"]>) => run(model.setGrant(change));

  return (
    <AdminDrawer
      eyebrow={detail.organization.name}
      isDismissable={!busy}
      onClose={() => run(model.closeGrant)}
      title={messages.admin_org_grant_title()}
    >
      <form
        className="admin-command-form"
        onSubmit={(event) => {
          event.preventDefault();
          run(model.reviewGrant);
        }}
      >
        <p className="admin-command-explainer">
          {messages.admin_org_grant_explainer()}
        </p>
        <InputField
          {...shownError(form.draft.seats, errors.seats)}
          className="w-full"
          hint={messages.admin_org_grant_seats_hint({
            max: formatCount(maxGrantSeats),
          })}
          inputMode="numeric"
          label={messages.admin_org_grant_seats()}
          onChange={(event) => set({ seats: event.target.value })}
          required
          value={form.draft.seats}
        />
        <div className="admin-form-grid">
          <InputField
            {...shownError(form.draft.startMonth, errors.startMonth)}
            className="w-full"
            hint={messages.admin_org_grant_start_hint()}
            label={messages.admin_org_grant_start()}
            onChange={(event) => set({ startMonth: event.target.value })}
            placeholder="YYYY-MM"
            required
            value={form.draft.startMonth}
          />
          <InputField
            {...shownError(form.draft.months, errors.months)}
            className="w-full"
            hint={messages.admin_org_grant_months_hint({ max: maxGrantMonths })}
            inputMode="numeric"
            label={messages.admin_org_grant_months()}
            onChange={(event) => set({ months: event.target.value })}
            required
            value={form.draft.months}
          />
        </div>

        <section
          aria-label={messages.admin_org_grant_preview()}
          className="admin-org-preview"
        >
          <p className="admin-org-preview-title">
            {messages.admin_org_grant_preview()}
          </p>
          <DetailList
            items={[
              {
                label: messages.admin_org_pool_per_seat(),
                value: formatCreditsUsd(creditsPerSeat),
              },
              {
                label: messages.admin_org_grant_each_month(),
                value: result.ok ? formatCreditsUsd(result.plan.creditsPerMonth) : "—",
              },
              {
                label: messages.admin_org_grant_period(),
                value: result.ok
                  ? messages.admin_org_month_range({
                      first: formatMonth(result.plan.startMonth),
                      last: formatMonth(result.plan.lastMonth),
                    })
                  : "—",
              },
              {
                label: messages.admin_org_grant_total(),
                value: result.ok ? formatCreditsUsd(result.plan.totalCredits) : "—",
              },
            ]}
          />
          <p className="admin-org-preview-note">{messages.admin_org_grant_rules()}</p>
          {result.ok ? (
            <div className="admin-org-phrase">
              <span>{messages.admin_org_grant_phrase()}</span>
              <code>{result.plan.confirmation}</code>
            </div>
          ) : null}
        </section>

        <div className="admin-command-actions">
          <Button
            hierarchy="secondary-gray"
            isDisabled={busy}
            onPress={() => run(model.closeGrant)}
          >
            {messages.admin_cancel()}
          </Button>
          <Button isDisabled={!result.ok} type="submit">
            {messages.admin_org_grant_review()}
          </Button>
        </div>
      </form>
    </AdminDrawer>
  );
}

/** A field's error, once the operator has typed something into it. */
function shownError(value: string, error: string | undefined) {
  return value.trim() && error ? { errorMessage: error } : {};
}

/** Billing could not be read: the figures are unknown, which is not the same as none. */
function BillingUnreadRow() {
  return (
    <AdminRow
      description={messages.admin_org_billing_unread_body()}
      title={messages.admin_org_billing_unread()}
    />
  );
}

/** The CFT Console link, only as a web address. */
function consoleUrl(value: string | null | undefined): string | undefined {
  if (!value) return undefined;
  try {
    const url = new URL(value);
    return url.protocol === "https:" || url.protocol === "http:" ? url.href : undefined;
  } catch {
    return undefined;
  }
}

function BillingModeText({
  accountError,
  mode,
  unavailable,
}: {
  accountError: string | null | undefined;
  mode: string | null;
  unavailable: boolean;
}) {
  if (unavailable)
    return (
      <StatusText color="error">{messages.admin_org_mode_unavailable()}</StatusText>
    );
  return (
    <>
      <StatusText color={billingModeColor(mode)}>{billingModeLabel(mode)}</StatusText>
      {accountError ? (
        <StatusText color="error">{messages.admin_org_mode_account_error()}</StatusText>
      ) : null}
    </>
  );
}

function VisibilityText({ visibility }: { visibility: AdminTeamWorkspacesVisibility }) {
  switch (visibility.source) {
    case "global":
      return (
        <StatusText color="success">
          {messages.admin_org_visibility_global()}
        </StatusText>
      );
    case "org_allowlisted":
      return (
        <StatusText color="blue">
          {messages.admin_org_visibility_allowlisted()}
        </StatusText>
      );
    case "hidden":
      return (
        <StatusText color="gray">{messages.admin_org_visibility_hidden()}</StatusText>
      );
    default:
      return (
        <StatusText color={visibility.enabled ? "success" : "gray"}>
          {humanizeStatus(visibility.source)}
        </StatusText>
      );
  }
}

export function billingModeLabel(mode: string | null): string {
  switch (mode) {
    case "paid_seats":
      return messages.admin_org_mode_paid_seats();
    case "legacy_unlimited":
      return messages.admin_org_mode_legacy_unlimited();
    case "team_pool":
      return messages.admin_org_mode_team_pool();
    case "self_serve":
      return messages.admin_org_mode_self_serve();
    case "subscription_required":
      return messages.admin_org_mode_subscription_required();
    case "unmanaged":
      return messages.admin_org_mode_unmanaged();
    default:
      return mode ? humanizeStatus(mode) : "—";
  }
}

function billingModeDescription(mode: string | null): string | undefined {
  switch (mode) {
    case "paid_seats":
      return messages.admin_org_mode_paid_seats_body();
    case "legacy_unlimited":
      return messages.admin_org_mode_legacy_unlimited_body();
    case "team_pool":
      return messages.admin_org_mode_team_pool_body();
    case "self_serve":
      return messages.admin_org_mode_self_serve_body();
    case "subscription_required":
      return messages.admin_org_mode_subscription_required_body();
    case "unmanaged":
      return messages.admin_org_mode_unmanaged_body();
    default:
      return undefined;
  }
}

function billingModeColor(mode: string | null): BadgeColor {
  switch (mode) {
    case "paid_seats":
      return "success";
    case "team_pool":
      return "blue";
    case "legacy_unlimited":
      return "purple";
    case "subscription_required":
      return "warning";
    default:
      return "gray";
  }
}

function statusCountsLabel(counts: Readonly<Record<string, number>>): string {
  return Object.entries(counts)
    .filter(([, count]) => count > 0)
    .map(([status, count]) =>
      messages.admin_org_status_count({ count, status: humanizeStatus(status) })
    )
    .join(", ");
}
