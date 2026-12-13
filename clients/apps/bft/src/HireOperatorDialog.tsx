import { ChoiceList } from "@comma/ui/components/choice-list";
import { Dropdown, SearchSelect } from "@comma/ui/components/dropdown";
import { useId, useState } from "react";
import { messages } from "./messages";
import { MentorSelect } from "./MentorSelect";
import {
  applyTemplate,
  hireFormError,
  hireRequest,
  initialHireForm,
  operatorTemplates,
  parseProbationDays,
  personLabel,
  personMatches,
  probationPresets,
  type HireForm,
  type HireFormError,
  type HireOptions,
  type OperatorTemplate,
} from "./operatorModel";
import { useApi, useResource } from "./resource";
import { projectHref } from "./navSpec";
import { navigate } from "./router";
import {
  FieldError,
  FormDialog,
  TextAreaField,
  TextField,
  useWrite,
} from "./settingsForm";
import { ErrorState, Skeleton } from "./states";

const t = messages.operators;
const customPreset = "custom";
const beatHours = [7, 8, 9, 10, 11];

/**
 * The one-screen hire: role, name and charter, lead, probation, company tools
 * and the work beat. A hire goes straight to the new colleague's badge.
 */
export function HireOperatorDialog({
  org,
  viewerId,
  template,
  onClose,
}: {
  org: string;
  /** The signed-in member: the default lead. */
  viewerId: string;
  /** The role picked before the dialog opened (the empty Swarms page). */
  template?: OperatorTemplate;
  onClose: () => void;
}) {
  const api = useApi();
  const [options, retry] = useResource(`operator-hire-options:${org}`, (signal) =>
    api.operatorHireOptions(org, signal)
  );

  return options.state === "ready" ? (
    <HireForm
      onClose={onClose}
      options={options.data}
      org={org}
      template={template}
      viewerId={viewerId}
    />
  ) : (
    <FormDialog
      description={t.hireBody}
      onClose={onClose}
      onSubmit={() => undefined}
      submitDisabled
      submitLabel={t.hireConfirm}
      title={t.hire}
      write={{
        busy: false,
        error: undefined,
        code: undefined,
        fields: {},
        saved: false,
      }}
    >
      {options.state === "error" ? (
        <ErrorState onRetry={retry} />
      ) : (
        <Skeleton height={120} />
      )}
    </FormDialog>
  );
}

function HireForm({
  org,
  options,
  viewerId,
  template,
  onClose,
}: {
  org: string;
  options: HireOptions;
  viewerId: string;
  template: OperatorTemplate | undefined;
  onClose: () => void;
}) {
  const api = useApi();
  const write = useWrite();
  const ids = { template: useId(), probation: useId(), plugins: useId() };
  const [form, setForm] = useState<HireForm>(() =>
    initialHireForm(
      options.members.some((member) => member.id === viewerId) ? viewerId : "",
      template
    )
  );
  const [customDays, setCustomDays] = useState<string | null>(null);
  const [error, setError] = useState<HireFormError | null>(null);
  const set = (change: Partial<HireForm>) =>
    setForm((current) => ({ ...current, ...change }));
  const lead = options.members.find((member) => member.id === form.leadUserId);

  const submit = () => {
    const found = hireFormError(form);
    setError(found);
    if (found) return;
    write.run(
      () => api.hireOperator(org, hireRequest(form)),
      (reply) => navigate(reply.href)
    );
  };

  const fieldError = (field: HireFormError, server?: string) =>
    error === field ? t.errors[field] : server;

  return (
    <FormDialog
      description={t.hireBody}
      onClose={() => {
        if (!write.busy) onClose();
      }}
      onSubmit={submit}
      submitDisabled={!options.can_create}
      submitLabel={t.hireConfirm}
      title={t.hire}
      wide
      write={write}
    >
      {options.can_create ? null : (
        <p className="bft-quiet bft-quiet-inline" role="alert">
          {t.cannotHire}
        </p>
      )}
      <div className="bft-form-field">
        <p className="bft-field-label" id={ids.template}>
          {t.templateLabel}
        </p>
        <ChoiceList
          disabled={write.busy}
          labelledBy={ids.template}
          name="bft-operator-template"
          onChange={([next]) => {
            const picked = operatorTemplates.find((candidate) => candidate === next);
            if (picked) setForm((current) => applyTemplate(current, picked));
          }}
          options={operatorTemplates.map((option) => ({
            id: option,
            label: t.templates[option].title,
            description: `${t.templates[option].description} · ${t.templates[option].persona}`,
          }))}
          value={[form.template]}
        />
      </div>
      <TextField
        disabled={write.busy}
        error={fieldError("name", write.fields.name)}
        label={t.nameLabel}
        onChange={(name) => set({ name })}
        value={form.name}
      />
      <TextAreaField
        disabled={write.busy}
        hint={t.charterHint}
        label={t.charterLabel}
        onChange={(charter) => set({ charter })}
        rows={4}
        value={form.charter}
      />
      <FieldError message={fieldError("charter", write.fields.charter)} />
      <SearchSelect
        className="bft-form-field"
        disabled={write.busy}
        display={lead ? personLabel(lead) : t.leadPick}
        emptyText={t.leadNone}
        items={(query) =>
          options.members
            .filter((member) => personMatches(member, query))
            .map((member) => ({
              id: member.id,
              label: member.name ?? member.email,
              detail: member.email,
            }))
        }
        label={t.leadLabel}
        muted={!lead}
        onChange={(leadUserId) =>
          // A lead does not mentor the same colleague too.
          setForm((current) => ({
            ...current,
            leadUserId,
            mentorUserId:
              current.mentorUserId === leadUserId ? null : current.mentorUserId,
          }))
        }
        searchPlaceholder={t.leadSearch}
        value={form.leadUserId}
      />
      {options.members_complete ? null : (
        <p className="bft-quiet">{t.leadListPartial}</p>
      )}
      <FieldError message={fieldError("lead", write.fields.lead_user_id)} />
      <MentorSelect
        disabled={write.busy}
        error={write.fields.mentor_user_id ? t.errors.mentor : undefined}
        hint={t.mentorHint}
        label={t.mentorOptionalLabel}
        leadId={form.leadUserId}
        members={options.members}
        onChange={(id) => set({ mentorUserId: id || null })}
        value={form.mentorUserId ?? ""}
      />
      <div className="bft-form-field">
        <p className="bft-field-label" id={ids.probation}>
          {t.probationLabel}
        </p>
        <ChoiceList
          disabled={write.busy}
          labelledBy={ids.probation}
          name="bft-operator-probation"
          onChange={([next]) => {
            if (next === customPreset) {
              setCustomDays(String(form.probationDays));
            } else if (next !== undefined) {
              setCustomDays(null);
              set({ probationDays: Number(next) });
            }
          }}
          options={[
            ...probationPresets.map((days) => ({
              id: String(days),
              label: t.probationPresets[String(days)] ?? String(days),
            })),
            { id: customPreset, label: t.probationCustom },
          ]}
          value={[customDays === null ? String(form.probationDays) : customPreset]}
        />
        {customDays !== null ? (
          <TextField
            disabled={write.busy}
            inputMode="numeric"
            label={t.daysLabel}
            onChange={(text) => {
              setCustomDays(text);
              set({ probationDays: parseProbationDays(text) ?? -1 });
            }}
            value={customDays}
          />
        ) : null}
        <p className="bft-quiet bft-quiet-inline">{t.probationHint}</p>
        <FieldError message={fieldError("probation", write.fields.probation_days)} />
      </div>
      {options.plugins.length > 0 ? (
        <div className="bft-form-field">
          <p className="bft-field-label" id={ids.plugins}>
            {t.pluginsLabel}
          </p>
          <ChoiceList
            disabled={write.busy}
            labelledBy={ids.plugins}
            multiple
            name="bft-operator-plugins"
            onChange={(pluginIds) => set({ pluginIds })}
            options={options.plugins.map((plugin) => ({
              id: plugin.plugin_id,
              label: plugin.name ?? plugin.plugin_id,
              ...(plugin.description ? { description: plugin.description } : {}),
            }))}
            value={form.pluginIds}
          />
        </div>
      ) : null}
      {options.can_assign_department && options.departments.length > 0 ? (
        <Dropdown
          className="bft-form-field"
          disabled={write.busy}
          items={[
            { id: "", label: t.noDepartment },
            ...options.departments.map((dept) => ({ id: dept.id, label: dept.name })),
          ]}
          label={t.departmentLabel}
          onChange={(id) => set({ departmentId: id || null })}
          size="sm"
          value={form.departmentId ?? ""}
        />
      ) : null}
      {options.handover_sources.length > 0 ? (
        <div className="bft-form-field">
          <Dropdown
            disabled={write.busy}
            items={[
              { id: "", label: t.takeOverNone },
              ...options.handover_sources.map((source) => ({
                id: source.id,
                label: source.name,
              })),
            ]}
            label={t.takeOverLabel}
            onChange={(id) => set({ handoverFrom: id || null })}
            size="sm"
            value={form.handoverFrom ?? ""}
          />
          <p className="bft-quiet bft-quiet-inline">
            {t.takeOverHint}{" "}
            {form.handoverFrom ? (
              <a
                className="bft-link"
                href={projectHref(org, form.handoverFrom)}
                rel="noreferrer"
                target="_blank"
              >
                {t.takeOverView}
              </a>
            ) : null}
          </p>
        </div>
      ) : null}
      <details className="bft-form-field">
        <summary>{t.beatLabel}</summary>
        <p className="bft-quiet bft-quiet-inline">
          {t.beatSummary(form.beatHour, form.timezone)}
        </p>
        <Dropdown
          className="bft-form-field"
          disabled={write.busy}
          items={beatHours.map((hour) => ({ id: String(hour), label: `${hour}:00` }))}
          label={t.beatHour}
          onChange={(hour) => set({ beatHour: Number(hour) })}
          size="sm"
          value={String(form.beatHour)}
        />
        <TextField
          disabled={write.busy}
          error={write.fields.timezone}
          label={t.timezoneLabel}
          onChange={(timezone) => set({ timezone })}
          value={form.timezone}
        />
      </details>
    </FormDialog>
  );
}
