import { Button } from "@comma/ui/components/Button";
import { InputField } from "@comma/ui/components/input";
import type { AdminOrganizationSandbox, AdminOrganizationSandboxes } from "./adminApi";
import { confirmationBusy } from "./adminModel";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import {
  AdminConfirmationDialog,
  AdminNotice,
  AdminRow,
  AdminSection,
  CopyableId,
  DetailList,
  StatusBadge,
  formatIso,
} from "./adminUi";
import {
  monthlyExposure,
  sandboxLimitForm,
  type OrganizationSandboxesModel,
  type SandboxLimitDraft,
} from "./OrganizationSandboxesModel";
import { formatCount, formatCreditsUsd } from "./OrganizationsModel";
import { messages } from "@comma/i18n";

/**
 * The Organization's sandboxes (OrganizationSandboxesModel.ts): always-on seats and what they may cost, the live
 * sandbox limit, and the sandboxes holding a seat with an emergency release. No Task content.
 */
export function OrganizationSandboxesSection({
  model,
  poolRemaining,
}: {
  model: OrganizationSandboxesModel;
  /** The pool credits left this month; undefined when the Organization has no pool or billing is unread. */
  poolRemaining: number | undefined;
}) {
  const run = useAdminCommand();
  const { draft, notice, view } = useAdminState(model.state);

  return (
    <>
      {notice ? (
        <AdminNotice
          message={notice.message}
          onDismiss={() => run(model.dismissNotice)}
          tone={notice.tone}
        />
      ) : null}
      <AdminSection title={messages.admin_org_sandboxes()}>
        {view.status === "loading" ? (
          <AdminRow title={messages.admin_org_sandboxes_loading()} />
        ) : view.status === "error" ? (
          <AdminRow
            description={view.message}
            title={messages.admin_org_sandboxes_load_failed()}
          >
            <Button
              hierarchy="secondary-gray"
              onPress={() => run(model.reload)}
              size="medium"
            >
              {messages.admin_retry()}
            </Button>
          </AdminRow>
        ) : (
          <SandboxesBody
            draft={draft}
            model={model}
            poolRemaining={poolRemaining}
            sandboxes={view.sandboxes}
          />
        )}
      </AdminSection>
      <AdminConfirmationDialog confirmation={model.confirmation} />
    </>
  );
}

function SandboxesBody({
  draft,
  model,
  poolRemaining,
  sandboxes,
}: {
  draft: SandboxLimitDraft | undefined;
  model: OrganizationSandboxesModel;
  poolRemaining: number | undefined;
  sandboxes: AdminOrganizationSandboxes;
}) {
  const run = useAdminCommand();
  const exposure = monthlyExposure(sandboxes.always_on_limit, sandboxes);
  return (
    <>
      {sandboxes.legacy_unlimited ? (
        <div className="admin-org-sandboxes-callout">
          <div className="cmft-warning-callout" role="note">
            <span aria-hidden="true" className="cmft-callout-dot" />
            <p>{messages.admin_org_sandboxes_legacy()}</p>
          </div>
        </div>
      ) : sandboxes.legacy_unlimited == null ? (
        // Billing did not answer: whether the Swarms need the cutover is unknown, which is not the same as no.
        <p
          className="admin-org-sandboxes-callout admin-org-sandboxes-unknown"
          role="note"
        >
          {messages.admin_org_sandboxes_billing_unknown()}
        </p>
      ) : null}

      <div className="admin-org-pool">
        <div className="admin-org-pool-figure">
          <span>{messages.admin_org_sandboxes_in_use()}</span>
          <strong className="admin-tabular-value">
            {messages.admin_org_sandboxes_in_use_value({
              limit: formatCount(sandboxes.always_on_limit),
              occupied: formatCount(sandboxes.occupied),
            })}
          </strong>
          <small>
            {sandboxes.occupied > sandboxes.always_on_limit
              ? messages.admin_org_sandboxes_over_limit()
              : messages.admin_org_sandboxes_in_use_note()}
          </small>
        </div>
        <DetailList
          items={[
            {
              label: messages.admin_org_sandboxes_exposure(),
              value: formatCreditsUsd(exposure),
            },
            {
              label: messages.admin_org_sandboxes_pool_left(),
              value: formatCreditsUsd(poolRemaining),
            },
            {
              label: messages.admin_org_sandboxes_per_seat(),
              value: messages.admin_org_sandboxes_per_month({
                amount: formatCreditsUsd(sandboxes.estimated_monthly_credits_per_seat),
              }),
            },
          ]}
        />
      </div>

      <LimitRow
        changeLabel={messages.admin_org_sandboxes_change_seats()}
        description={messages.admin_org_sandboxes_seats_body({
          max: formatCount(sandboxes.always_on_max),
        })}
        draft={draft?.kind === "always_on" ? draft : undefined}
        model={model}
        onEdit={() => run(model.editAlwaysOn)}
        sandboxes={sandboxes}
        title={messages.admin_org_sandboxes_seats()}
        value={formatCount(sandboxes.always_on_limit)}
      />
      <LimitRow
        changeLabel={messages.admin_org_sandboxes_change_live_limit()}
        description={messages.admin_org_sandboxes_live_limit_body({
          fallback:
            sandboxes.max_sandboxes_default == null
              ? messages.admin_not_set()
              : formatCount(sandboxes.max_sandboxes_default),
        })}
        draft={draft?.kind === "max_sandboxes" ? draft : undefined}
        model={model}
        onEdit={() => run(model.editMaxSandboxes)}
        sandboxes={sandboxes}
        title={messages.admin_org_sandboxes_live_limit()}
        value={
          sandboxes.max_sandboxes_override == null
            ? messages.admin_sandbox_limit_default()
            : formatCount(sandboxes.max_sandboxes_override)
        }
      />

      <div className="admin-org-sandboxes-list">
        <p className="admin-org-sandboxes-list-title">
          {messages.admin_org_sandboxes_running()}
        </p>
        {sandboxes.workloads.length === 0 ? (
          <p className="admin-org-sandboxes-empty">
            {messages.admin_org_sandboxes_none()}
          </p>
        ) : (
          <ul
            aria-label={messages.admin_org_sandboxes_running()}
            className="admin-org-sandboxes-rows"
          >
            {sandboxes.workloads.map((sandbox) => (
              <li key={sandbox.workload_id}>
                <SandboxRow model={model} sandbox={sandbox} />
              </li>
            ))}
          </ul>
        )}
      </div>
    </>
  );
}

function LimitRow({
  changeLabel,
  description,
  draft,
  model,
  onEdit,
  sandboxes,
  title,
  value,
}: {
  changeLabel: string;
  description: string;
  draft: SandboxLimitDraft | undefined;
  model: OrganizationSandboxesModel;
  onEdit: () => void;
  sandboxes: AdminOrganizationSandboxes;
  title: string;
  value: string;
}) {
  const run = useAdminCommand();
  const busy = useAdminState(model.confirmation.state, confirmationBusy);
  if (!draft) {
    return (
      <AdminRow description={description} title={title}>
        <span className="admin-row-value admin-tabular-value">{value}</span>
        <Button
          aria-label={changeLabel}
          hierarchy="secondary-gray"
          onPress={onEdit}
          size="medium"
        >
          {messages.admin_change()}
        </Button>
      </AdminRow>
    );
  }
  const form = sandboxLimitForm(draft, sandboxes);
  const alwaysOn = draft.kind === "always_on";
  return (
    <form
      aria-label={title}
      className="admin-row admin-row-form"
      onSubmit={(event) => {
        event.preventDefault();
        run(model.review);
      }}
    >
      <div className="admin-org-sandboxes-field">
        <InputField
          className="w-full"
          disabled={busy}
          {...(form.valid
            ? {}
            : {
                errorMessage: messages.admin_org_sandboxes_limit_invalid({
                  max: formatCount(form.max),
                  min: formatCount(form.min),
                }),
              })}
          hint={
            alwaysOn
              ? messages.admin_org_sandboxes_seats_hint({ max: formatCount(form.max) })
              : messages.admin_sandbox_limit_hint({ max: String(form.max) })
          }
          inputMode="numeric"
          label={title}
          maxLength={4}
          onChange={(event) => run(model.setDraft(event.target.value))}
          value={draft.value}
        />
        {alwaysOn && form.limit != null ? (
          <output className="admin-org-sandboxes-preview">
            {messages.admin_org_sandboxes_preview({
              exposure: formatCreditsUsd(monthlyExposure(form.limit, sandboxes)),
              seats: formatCount(form.limit),
            })}
          </output>
        ) : null}
      </div>
      <div className="admin-row-end">
        <Button
          hierarchy="secondary-gray"
          isDisabled={busy}
          onPress={() => run(model.cancelEdit)}
          size="medium"
        >
          {messages.admin_cancel()}
        </Button>
        <Button isDisabled={busy || !form.changed} size="medium" type="submit">
          {messages.admin_org_sandboxes_review()}
        </Button>
      </div>
    </form>
  );
}

/** One sandbox holding a seat: its ids, kind, state and lease, never what its Tasks are. */
function SandboxRow({
  model,
  sandbox,
}: {
  model: OrganizationSandboxesModel;
  sandbox: AdminOrganizationSandbox;
}) {
  const run = useAdminCommand();
  return (
    <AdminRow
      description={
        <span className="admin-org-batch-copy">
          <span className="admin-org-badges">
            <span>{sandboxKindLabel(sandbox.kind)}</span>
            <StatusBadge status={sandbox.state} />
          </span>
          {sandbox.group_id ? (
            <span className="admin-org-sandboxes-group">
              <span>{messages.admin_org_sandboxes_group()}</span>
              <CopyableId value={sandbox.group_id} />
            </span>
          ) : null}
          <span className="admin-tabular-value">
            {messages.admin_org_sandboxes_lease({
              tasks: messages.admin_org_sandboxes_tasks({
                count: sandbox.task_count,
                formatted: formatCount(sandbox.task_count),
              }),
              until: formatIso(sandbox.keepalive_until),
            })}
          </span>
        </span>
      }
      title={<CopyableId value={sandbox.workload_id} />}
    >
      <Button
        aria-label={messages.admin_org_sandboxes_release_named({
          id: sandbox.workload_id,
        })}
        hierarchy="secondary-gray"
        onPress={() => run(model.reviewRelease(sandbox.workload_id))}
        size="medium"
      >
        {messages.admin_org_sandboxes_release()}
      </Button>
    </AdminRow>
  );
}

function sandboxKindLabel(kind: string): string {
  switch (kind) {
    case "coding_sandbox":
      return messages.admin_org_sandboxes_kind_isolated();
    case "member_coding_sandbox":
      return messages.admin_org_sandboxes_kind_shared();
    default:
      return kind;
  }
}
