import { Button } from "@comma/ui/components/Button";
import { InputField } from "@comma/ui/components/input";
import { useId } from "react";
import { confirmationBusy } from "./adminModel";
import { useAdminCommand, useAdminState } from "./adminRuntime";
import {
  AdminConfirmationDialog,
  AdminNotice,
  AdminRow,
  CopyableId,
  StatusBadge,
  formatIso,
} from "./adminUi";
import { formatCount, formatCreditsUsd } from "./OrganizationsModel";
import {
  workspaceAlwaysOnForm,
  workspaceMonthlyExposure,
  type WorkspaceAlwaysOnModel,
} from "./WorkspaceAlwaysOnModel";
import { messages } from "@comma/i18n";

/** The personal Workspace's always-on sandbox seats and active leases (WorkspaceAlwaysOnModel.ts). */
export function WorkspaceAlwaysOnSection({ model }: { model: WorkspaceAlwaysOnModel }) {
  const run = useAdminCommand();
  const state = useAdminState(model.state);
  const busy = useAdminState(model.confirmation.state, confirmationBusy);
  const { editing, limit, loadError, notice, view } = state;
  const form = workspaceAlwaysOnForm(state, busy);
  const titleId = useId();

  if (!view && !loadError) return null;

  return (
    <section aria-labelledby={titleId} className="admin-row-group">
      <AdminRow
        description={
          view
            ? messages.admin_org_sandboxes_in_use_value({
                limit: formatCount(view.always_on_limit),
                occupied: formatCount(view.occupied),
              })
            : undefined
        }
        title={messages.admin_org_sandboxes_seats()}
        titleId={titleId}
      >
        {view && !editing ? (
          <>
            <span className="admin-row-value admin-tabular-value">
              {formatCount(view.always_on_limit)}
            </span>
            <Button
              aria-label={messages.admin_org_sandboxes_change_seats()}
              hierarchy="secondary-gray"
              onPress={() => run(model.edit)}
              size="medium"
            >
              {messages.admin_change()}
            </Button>
          </>
        ) : null}
      </AdminRow>

      {notice ? (
        <AdminNotice
          message={notice.message}
          onDismiss={() => run(model.dismissNotice)}
          tone={notice.tone}
        />
      ) : null}
      {loadError ? <AdminNotice message={loadError} tone="error" /> : null}

      {view && editing ? (
        <form
          aria-label={messages.admin_org_sandboxes_seats()}
          className="admin-row admin-row-form"
          onSubmit={(event) => {
            event.preventDefault();
            run(model.review);
          }}
        >
          <div className="admin-org-sandboxes-field">
            <InputField
              aria-label={messages.admin_org_sandboxes_seats()}
              className="w-full"
              disabled={busy}
              {...(form.valid
                ? {}
                : {
                    errorMessage: messages.admin_org_sandboxes_limit_invalid({
                      max: formatCount(form.max),
                      min: formatCount(0),
                    }),
                  })}
              hint={messages.admin_org_sandboxes_seats_hint({
                max: formatCount(form.max),
              })}
              inputMode="numeric"
              maxLength={4}
              onChange={(event) => run(model.setLimit(event.target.value))}
              value={limit}
            />
            {form.limit != null ? (
              <output className="admin-org-sandboxes-preview">
                {messages.admin_org_sandboxes_preview({
                  exposure: formatCreditsUsd(
                    workspaceMonthlyExposure(form.limit, view)
                  ),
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
            <Button isDisabled={!form.canReview} size="medium" type="submit">
              {messages.admin_org_sandboxes_review()}
            </Button>
          </div>
        </form>
      ) : null}

      {view && view.workloads.length > 0 ? (
        <div className="admin-org-sandboxes-list">
          <p className="admin-org-sandboxes-list-title">
            {messages.admin_org_sandboxes_running()}
          </p>
          <ul
            aria-label={messages.admin_org_sandboxes_running()}
            className="admin-org-sandboxes-rows"
          >
            {view.workloads.map((sandbox) => (
              <li key={sandbox.workload_id}>
                <AdminRow
                  description={
                    <span className="admin-org-batch-copy">
                      <span className="admin-org-badges">
                        <span>{sandboxKindLabel(sandbox.kind)}</span>
                        <StatusBadge status={sandbox.state} />
                      </span>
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
              </li>
            ))}
          </ul>
        </div>
      ) : null}

      <AdminConfirmationDialog confirmation={model.confirmation} />
    </section>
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
