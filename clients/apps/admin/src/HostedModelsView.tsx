import { Badge } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { InputField } from "@comma/ui/components/input";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { messages } from "@comma/i18n";
import type { HostedModelPreview } from "./adminApi";
import { confirmationBusy } from "./adminModel";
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
import {
  hostedCatalogMatches,
  hostedFamilies,
  hostedFamilyModels,
  hostedModelPlanKeys,
  hostedModelPlanLabel,
  hostedPolicyChanged,
  hostedPolicySavable,
  hostedPolicySummary,
  type HostedModelsModel,
  type HostedPolicyEditor,
  type OrganizationHostedModelsModel,
} from "./HostedModelsModel";

/** The Hosted models page: one policy per plan, edited, previewed, then saved after review. */
export function HostedModelsView({
  model,
  embedded = false,
}: {
  model: HostedModelsModel;
  embedded?: boolean;
}) {
  const run = useAdminCommand();
  const { error, notice, overview, selected } = useAdminState(model.state);
  const editors = useAdminState(model.editors);
  const busy = useAdminState(model.confirmation.state, confirmationBusy);
  const editor = editors[selected];

  const content = (
    <>
      {error ? (
        <AdminState
          message={error}
          onAction={() => run(model.reload)}
          title={messages.admin_hosted_load_failed()}
          tone="error"
        />
      ) : null}
      {notice ? (
        <AdminNotice message={notice} onDismiss={() => run(model.dismissNotice)} />
      ) : null}
      {!overview && !error ? (
        <AdminState title={messages.admin_loading_models()} />
      ) : null}
      {overview ? (
        <div className="admin-page-sections">
          <AdminSection title={messages.admin_hosted_plans()}>
            <div className="admin-row">
              <div className="admin-row-end">
                {hostedModelPlanKeys.map((key) => (
                  <Button
                    hierarchy={key === selected ? "primary" : "secondary-gray"}
                    isDisabled={busy}
                    key={key}
                    onPress={() => run(model.select(key))}
                    size="medium"
                  >
                    {hostedModelPlanLabel(key)}
                  </Button>
                ))}
              </div>
            </div>
          </AdminSection>
          {editor ? (
            <HostedPolicyEditorView busy={busy} editor={editor} key={selected} />
          ) : null}
        </div>
      ) : null}
    </>
  );
  return (
    <section
      aria-label={messages.admin_section_hosted_models()}
      className={
        embedded ? "admin-page-sections" : "admin-workspace admin-settings-page"
      }
    >
      {!embedded ? (
        <>
          <AdminPageHeader
            actions={
              <Button
                hierarchy="secondary-gray"
                isDisabled={busy}
                onPress={() => run(model.reload)}
                size="medium"
              >
                {messages.admin_reload()}
              </Button>
            }
            description={messages.admin_hosted_description()}
            title={messages.admin_section_hosted_models()}
          />
          <ScrollArea
            className="admin-page-scroll"
            contentClassName="admin-page-scroll-content"
            edgeEffect="none"
            orientation="vertical"
            scrollbarVisibility="hover"
          >
            {content}
          </ScrollArea>
        </>
      ) : (
        content
      )}
      {editor ? (
        <HostedPolicySaveBar
          busy={busy}
          editor={editor}
          onSave={() => run(model.review)}
        />
      ) : null}
      <AdminConfirmationDialog confirmation={model.confirmation} />
    </section>
  );
}

/** The save bar of one editor: enabled when the draft changed and its preview has no save error. */
export function HostedPolicySaveBar({
  busy,
  editor,
  onSave,
}: {
  busy: boolean;
  editor: HostedPolicyEditor;
  onSave: () => void;
}) {
  const run = useAdminCommand();
  const state = useAdminState(editor.state);
  return (
    <AdminSaveBar
      canSave={hostedPolicyChanged(state) && hostedPolicySavable(state)}
      changes={hostedPolicyChanged(state) ? 1 : 0}
      disabled={busy}
      onDiscard={() => run(editor.discard)}
      onSave={onSave}
      saveLabel={messages.admin_hosted_save()}
    />
  );
}

/** One policy's controls: its mode, the preset, its models and families, its default, and the preview. */
export function HostedPolicyEditorView({
  busy,
  editor,
}: {
  busy: boolean;
  editor: HostedPolicyEditor;
}) {
  const run = useAdminCommand();
  const state = useAdminState(editor.state);
  const { draft, preview, previewError, query } = state;
  const allowlist = draft.mode === "allowlist" ? draft : undefined;
  const matches = hostedCatalogMatches(state);
  const families = hostedFamilies(state);

  return (
    <>
      <AdminSection title={messages.admin_hosted_mode()}>
        <AdminRow
          description={
            allowlist
              ? messages.admin_hosted_mode_allowlist_hint()
              : messages.admin_hosted_mode_unrestricted_hint()
          }
          title={
            allowlist
              ? messages.admin_hosted_mode_allowlist()
              : messages.admin_hosted_unrestricted()
          }
        >
          <Button
            hierarchy="secondary-gray"
            isDisabled={busy}
            onPress={() =>
              run(editor.setMode(allowlist ? "unrestricted" : "allowlist"))
            }
            size="medium"
          >
            {allowlist
              ? messages.admin_hosted_make_unrestricted()
              : messages.admin_hosted_make_allowlist()}
          </Button>
          <Button
            hierarchy="secondary-gray"
            isDisabled={busy}
            onPress={() => run(editor.applyPreset)}
            size="medium"
          >
            {messages.admin_hosted_apply_preset()}
          </Button>
        </AdminRow>
      </AdminSection>

      {allowlist ? (
        <>
          <AdminSection title={messages.admin_hosted_effective()}>
            {previewError ? <AdminRow title={previewError} /> : null}
            {!preview && !previewError ? (
              <AdminRow title={messages.admin_hosted_previewing()} />
            ) : null}
            {preview ? (
              <HostedPreviewRows
                busy={busy}
                defaultModel={allowlist.default_model}
                onDefault={(id) => run(editor.setDefault(id))}
                onRemove={(id) => run(editor.toggleModel(id))}
                preview={preview}
              />
            ) : null}
            {allowlist.families.map((family) => (
              <AdminRow
                description={hostedFamilyModels(state.catalog, family)
                  .map((model) => model.id)
                  .join(", ")}
                key={`${family.vendor}/${family.family}`}
                title={messages.admin_hosted_family_named({
                  name: `${family.vendor} · ${family.family}`,
                })}
              >
                <Button
                  hierarchy="secondary-gray"
                  isDisabled={busy}
                  onPress={() => run(editor.toggleFamily(family))}
                  size="medium"
                >
                  {messages.admin_hosted_remove()}
                </Button>
              </AdminRow>
            ))}
          </AdminSection>

          <AdminSection title={messages.admin_hosted_catalog()}>
            <div className="admin-row admin-row-form">
              <InputField
                className="w-full"
                hint={messages.admin_hosted_search_hint()}
                label={messages.admin_hosted_search()}
                maxLength={100}
                onChange={(event) => run(editor.setQuery(event.target.value))}
                placeholder="deepseek"
                value={query}
              />
            </div>
            {matches.map((model) => (
              <AdminRow
                description={[
                  model.name,
                  model.family,
                  model.platform_served
                    ? messages.admin_hosted_platform_served()
                    : messages.admin_hosted_not_served(),
                ]
                  .filter(Boolean)
                  .join(" · ")}
                key={model.id}
                title={<code>{model.id}</code>}
              >
                <Checkbox
                  aria-label={model.id}
                  checked={allowlist.models.includes(model.id)}
                  disabled={busy}
                  onChange={() => run(editor.toggleModel(model.id))}
                />
              </AdminRow>
            ))}
            {families.map((family) => {
              const members = hostedFamilyModels(state.catalog, family);
              const included = allowlist.families.some(
                (entry) =>
                  entry.vendor === family.vendor && entry.family === family.family
              );
              return (
                <AdminRow
                  description={messages.admin_hosted_family_members({
                    models: members.map((model) => model.id).join(", "),
                  })}
                  key={`family:${family.vendor}/${family.family}`}
                  title={messages.admin_hosted_family_named({
                    name: `${family.vendor} · ${family.family}`,
                  })}
                >
                  <Checkbox
                    aria-label={`${family.vendor} ${family.family}`}
                    checked={included}
                    disabled={busy}
                    onChange={() => run(editor.toggleFamily(family))}
                  />
                </AdminRow>
              );
            })}
          </AdminSection>
        </>
      ) : null}
    </>
  );
}

function HostedPreviewRows({
  busy,
  defaultModel,
  onDefault,
  onRemove,
  preview,
}: {
  busy: boolean;
  defaultModel: string;
  onDefault: (id: string) => void;
  onRemove: (id: string) => void;
  preview: HostedModelPreview;
}) {
  return (
    <>
      {preview.errors.map((error, index) => (
        <AdminRow
          description={JSON.stringify(
            Object.fromEntries(Object.entries(error).filter(([key]) => key !== "code"))
          )}
          key={`error-${index}`}
          title={
            <Badge color="error" size="sm">
              {String(error["code"])}
            </Badge>
          }
        />
      ))}
      {preview.models.map((model) => {
        const unpriced = model.routes.filter(
          (route) => route.missing_components.length
        );
        return (
          <AdminRow
            description={[
              model.name,
              model.routes.length
                ? model.routes
                    .map(
                      (route) =>
                        `${route.provider}/${route.sku}` +
                        (route.missing_components.length
                          ? ` (${messages.admin_hosted_missing_price({
                              components: route.missing_components.join(", "),
                            })})`
                          : "")
                    )
                    .join(", ")
                : messages.admin_hosted_not_served(),
            ]
              .filter(Boolean)
              .join(" · ")}
            key={model.id}
            title={
              <span className="admin-inline">
                <code>{model.id}</code>{" "}
                {model.id === defaultModel ? (
                  <Badge color="brand" size="sm">
                    {messages.admin_hosted_default()}
                  </Badge>
                ) : null}{" "}
                <Badge
                  color={!model.served ? "gray" : unpriced.length ? "error" : "success"}
                  size="sm"
                >
                  {!model.served
                    ? messages.admin_hosted_not_served()
                    : unpriced.length
                      ? messages.admin_hosted_unpriced()
                      : messages.admin_hosted_ready()}
                </Badge>
              </span>
            }
          >
            {model.served && model.id !== defaultModel ? (
              <Button
                hierarchy="secondary-gray"
                isDisabled={busy}
                onPress={() => onDefault(model.id)}
                size="medium"
              >
                {messages.admin_hosted_make_default()}
              </Button>
            ) : null}
            {model.listed ? (
              <Button
                hierarchy="secondary-gray"
                isDisabled={busy}
                onPress={() => onRemove(model.id)}
                size="medium"
              >
                {messages.admin_hosted_remove()}
              </Button>
            ) : null}
          </AdminRow>
        );
      })}
    </>
  );
}

/** An Organization's hosted model override on its page: the override, the class default, and what runs now. */
export function OrganizationHostedModelsSection({
  model,
}: {
  model: OrganizationHostedModelsModel;
}) {
  const run = useAdminCommand();
  const { editor, notice, view } = useAdminState(model.state);
  const busy = useAdminState(model.confirmation.state, confirmationBusy);

  return (
    <>
      {notice ? (
        <AdminNotice
          message={notice.message}
          onDismiss={() => run(model.dismissNotice)}
          tone={notice.tone}
        />
      ) : null}
      <AdminSection
        action={
          view.status === "ready" && !editor ? (
            <span className="admin-inline">
              <Button
                hierarchy="secondary-gray"
                isDisabled={busy}
                onPress={() => run(model.edit)}
                size="medium"
              >
                {view.organization.override
                  ? messages.admin_hosted_edit_override()
                  : messages.admin_hosted_set_override()}
              </Button>
              {view.organization.override ? (
                <Button
                  hierarchy="secondary-gray"
                  isDisabled={busy}
                  onPress={() => run(model.reviewRemove)}
                  size="medium"
                >
                  {messages.admin_hosted_remove_override()}
                </Button>
              ) : null}
            </span>
          ) : undefined
        }
        title={messages.admin_hosted_org_title()}
      >
        {view.status === "loading" ? (
          <AdminRow title={messages.admin_loading_models()} />
        ) : view.status === "error" ? (
          <AdminRow
            description={view.message}
            title={messages.admin_hosted_load_failed()}
          >
            <Button
              hierarchy="secondary-gray"
              onPress={() => run(model.reload)}
              size="medium"
            >
              {messages.admin_reload()}
            </Button>
          </AdminRow>
        ) : (
          <>
            <AdminRow
              description={hostedPolicySummary(view.organization.override?.policy)}
              title={messages.admin_hosted_org_override()}
            />
            <AdminRow
              description={hostedPolicySummary(view.organization.default.policy)}
              title={messages.admin_hosted_org_default({
                key: view.organization.default.key,
              })}
            />
            <AdminRow
              description={
                view.organization.effective.error ??
                hostedPolicySummary(view.organization.effective.policy)
              }
              title={messages.admin_hosted_org_effective()}
            />
          </>
        )}
      </AdminSection>
      {editor ? (
        <>
          <HostedPolicyEditorView busy={busy} editor={editor} />
          <AdminSection title={messages.admin_hosted_org_override()}>
            <AdminRow title={messages.admin_hosted_org_save_hint()}>
              <Button
                hierarchy="secondary-gray"
                isDisabled={busy}
                onPress={() => run(model.cancelEdit)}
                size="medium"
              >
                {messages.admin_hosted_cancel()}
              </Button>
              <OrganizationHostedSaveButton
                busy={busy}
                editor={editor}
                onSave={() => run(model.review)}
              />
            </AdminRow>
          </AdminSection>
        </>
      ) : null}
      <AdminConfirmationDialog confirmation={model.confirmation} />
    </>
  );
}

function OrganizationHostedSaveButton({
  busy,
  editor,
  onSave,
}: {
  busy: boolean;
  editor: HostedPolicyEditor;
  onSave: () => void;
}) {
  const state = useAdminState(editor.state);
  return (
    <Button
      hierarchy="primary"
      isDisabled={busy || !hostedPolicyChanged(state) || !hostedPolicySavable(state)}
      onPress={onSave}
      size="medium"
    >
      {messages.admin_hosted_save()}
    </Button>
  );
}
