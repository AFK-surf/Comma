import type {
  PersonalImSendAudit,
  PersonalImSettings,
  PersonalImTrustedTarget,
} from "@comma/core-client";
import { useCall } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Badge } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { PluginDetailSection } from "@comma/ui/components/plugins";
import { Toggle } from "@comma/ui/components/toggle";
import { useCallback, useEffect, useState } from "react";

type PersonalImProvider = "feishu" | "lark" | "slack";

function formatAuditTime(iso: string, locale: string): string {
  const date = new Date(iso);
  if (!Number.isFinite(date.getTime())) return iso;
  return new Intl.DateTimeFormat(locale === "zh-CN" ? "zh-CN" : "en-US", {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  }).format(date);
}

function isHiddenError(error: unknown): boolean {
  const code = (error as { code?: unknown } | null)?.code;
  if (code === "forbidden" || code === "not_found") return true;
  const status = (error as { status?: unknown } | null)?.status;
  if (status === 403 || status === 404) return true;
  const message = error instanceof Error ? error.message.toLowerCase() : "";
  return message.includes("forbidden") || message.includes("not_found");
}

/**
 * Sole-owner personal IM settings (3A attribution suffix, 1A trusted target
 * allowlist, immutable send audit log, and 2A credential isolation note).
 * Mounted on installed Feishu and Lark plugin detail pages. Hides silently
 * on 403/404 (non-sole-owner or multi-member Workspace) and shows a retryable
 * error state on transient failures.
 */
export function PersonalImSettingsSection({
  provider,
  groupId,
}: {
  provider: PersonalImProvider;
  groupId: string | undefined;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const [settings, setSettings] = useState<PersonalImSettings | null>(null);
  const [audits, setAudits] = useState<PersonalImSendAudit[]>([]);
  const [loadState, setLoadState] = useState<"idle" | "ready" | "hidden" | "error">(
    "idle"
  );
  const [reloadNonce, setReloadNonce] = useState(0);
  const [saving, setSaving] = useState(false);
  const [saveError, setSaveError] = useState<string | null>(null);

  const retryLoad = useCallback(() => {
    setReloadNonce((n) => n + 1);
  }, []);

  useEffect(() => {
    if (!groupId) {
      setSettings(null);
      setAudits([]);
      setLoadState("idle");
      return undefined;
    }
    let cancelled = false;
    setSaveError(null);
    void Promise.all([
      call("personalIm.getSettings", { group: groupId }),
      call("personalIm.listAudits", { group: groupId, limit: 20 }).catch(
        () => [] as PersonalImSendAudit[]
      ),
    ])
      .then(([nextSettings, nextAudits]) => {
        if (cancelled) return;
        setSettings(nextSettings);
        setAudits(nextAudits);
        setLoadState("ready");
      })
      .catch((error: unknown) => {
        if (cancelled) return;
        setSettings(null);
        setLoadState(isHiddenError(error) ? "hidden" : "error");
      });
    return () => {
      cancelled = true;
    };
  }, [call, groupId, reloadNonce]);

  if (!groupId || loadState === "hidden" || loadState === "idle") return null;

  if (loadState === "error" || !settings) {
    return (
      <PluginDetailSection title={messages.personal_im_settings_title()}>
        <div className="flex items-center gap-sm px-md" role="alert">
          <span className="text-sm text-error-primary">
            {messages.personal_im_settings_load_failed()}
          </span>
          <Button
            className="h-7 px-lg py-xs"
            hierarchy="tertiary-gray"
            onPress={retryLoad}
            size="sm"
          >
            {messages.common_retry()}
          </Button>
        </div>
      </PluginDetailSection>
    );
  }

  const providerTargets = settings.trustedTargets.filter(
    (target) => target.provider === provider
  );
  const providerAudits = audits.filter((audit) => audit.provider === provider);

  const patchSettings = (patch: {
    attributionSuffixEnabled?: boolean;
    attributionLocale?: "zh_Hans" | "en";
  }) => {
    if (saving) return;
    setSaving(true);
    setSaveError(null);
    void call("personalIm.updateSettings", { group: groupId, ...patch })
      .then((updated) => {
        setSettings(updated);
      })
      .catch(() => {
        setSaveError(messages.personal_im_settings_save_failed());
      })
      .finally(() => setSaving(false));
  };

  const removeTrustedTarget = (target: PersonalImTrustedTarget) => {
    if (saving) return;
    setSaving(true);
    setSaveError(null);
    void call("personalIm.removeTrustedTarget", {
      group: groupId,
      provider: target.provider,
      targetType: target.targetType,
      targetId: target.targetId,
    })
      .then((updated) => {
        setSettings(updated);
      })
      .catch(() => {
        setSaveError(messages.personal_im_settings_save_failed());
      })
      .finally(() => setSaving(false));
  };

  const targetTypeLabel = (targetType: "chat_id" | "open_id") =>
    targetType === "chat_id"
      ? messages.agent_request_personal_im_target_type_chat()
      : messages.agent_request_personal_im_target_type_user();

  const attributionHint = settings.orgPolicyUnavailable
    ? messages.personal_im_settings_attribution_org_unavailable()
    : settings.orgAttributionSuffixForced
      ? messages.personal_im_settings_attribution_org_forced()
      : messages.personal_im_settings_attribution_hint();

  return (
    <PluginDetailSection title={messages.personal_im_settings_title()}>
      <div
        className="flex flex-col gap-lg px-md"
        data-testid="personal-im-settings-section"
      >
        <div className="flex flex-col gap-md rounded-xl bg-secondary p-lg">
          <Toggle
            checked={settings.effectiveAttributionSuffix}
            disabled={saving || settings.orgAttributionSuffixForced}
            hint={attributionHint}
            label={messages.personal_im_settings_attribution_label()}
            onChange={(event) =>
              patchSettings({ attributionSuffixEnabled: event.target.checked })
            }
            size="sm"
          />

          {settings.effectiveAttributionSuffix ? (
            <div className="flex flex-wrap items-center justify-between gap-sm border-t-[0.5px] border-secondary pt-md">
              <span className="text-sm font-medium text-primary">
                {messages.personal_im_settings_locale_label()}
              </span>
              <fieldset className="m-0 flex flex-wrap items-center gap-xs border-0 p-0">
                <Button
                  aria-pressed={settings.attributionLocale === "zh_Hans"}
                  hierarchy={
                    settings.attributionLocale === "zh_Hans"
                      ? "secondary-gray"
                      : "tertiary-gray"
                  }
                  isDisabled={saving}
                  onPress={() => patchSettings({ attributionLocale: "zh_Hans" })}
                  size="xs"
                >
                  {messages.personal_im_settings_locale_zh()}
                </Button>
                <Button
                  aria-pressed={settings.attributionLocale === "en"}
                  hierarchy={
                    settings.attributionLocale === "en"
                      ? "secondary-gray"
                      : "tertiary-gray"
                  }
                  isDisabled={saving}
                  onPress={() => patchSettings({ attributionLocale: "en" })}
                  size="xs"
                >
                  {messages.personal_im_settings_locale_en()}
                </Button>
              </fieldset>
            </div>
          ) : null}
        </div>

        {saveError ? (
          <p className="m-0 text-xs text-error-primary" role="alert">
            {saveError}
          </p>
        ) : null}

        <div className="flex flex-col gap-sm">
          <h4 className="m-0 text-sm font-medium text-primary">
            {messages.personal_im_settings_trusted_title()}
          </h4>
          {providerTargets.length === 0 ? (
            <p className="m-0 text-xs text-tertiary">
              {messages.personal_im_settings_trusted_empty()}
            </p>
          ) : (
            <ul className="m-0 flex list-none flex-col rounded-xl bg-secondary px-lg py-xs">
              {providerTargets.map((target) => (
                <li
                  className="flex items-center justify-between gap-md py-sm text-sm [&+&]:border-t-[0.5px] [&+&]:border-secondary"
                  key={`${target.provider}:${target.targetType}:${target.targetId}`}
                >
                  {target.label ? (
                    <span
                      className="min-w-0 truncate font-medium text-primary"
                      title={`${targetTypeLabel(target.targetType)} (${target.targetId})`}
                    >
                      {target.label}
                    </span>
                  ) : (
                    <code
                      className="min-w-0 truncate font-mono text-xs text-primary"
                      title={targetTypeLabel(target.targetType)}
                    >
                      {target.targetId}
                    </code>
                  )}
                  <Button
                    hierarchy="tertiary-gray"
                    isDisabled={saving}
                    onPress={() => removeTrustedTarget(target)}
                    size="xs"
                  >
                    {messages.personal_im_settings_trusted_remove()}
                  </Button>
                </li>
              ))}
            </ul>
          )}
        </div>

        <div className="flex flex-col gap-sm">
          <h4 className="m-0 text-sm font-medium text-primary">
            {messages.personal_im_settings_audits_title()}
          </h4>
          {providerAudits.length === 0 ? (
            <p className="m-0 text-xs text-tertiary">
              {messages.personal_im_settings_audits_empty()}
            </p>
          ) : (
            <ul className="m-0 flex list-none flex-col rounded-xl bg-secondary px-lg py-xs">
              {providerAudits.map((audit) => {
                const statusBadge =
                  audit.status === "sent"
                    ? {
                        color: "success" as const,
                        label: messages.personal_im_settings_audit_status_sent(),
                      }
                    : audit.status === "declined"
                      ? {
                          color: "gray" as const,
                          label: messages.personal_im_settings_audit_status_declined(),
                        }
                      : {
                          color: "error" as const,
                          label: messages.personal_im_settings_audit_status_failed(),
                        };
                const targetType = targetTypeLabel(audit.targetType);
                return (
                  <li
                    className="flex items-center justify-between gap-md py-sm text-xs [&+&]:border-t-[0.5px] [&+&]:border-secondary"
                    key={audit.id}
                    title={`${targetType} (${audit.targetId})`}
                  >
                    <div className="flex min-w-0 items-center gap-xs">
                      <Badge color={statusBadge.color} size="xs">
                        {statusBadge.label}
                      </Badge>
                      <span className="shrink-0 text-secondary">{targetType}</span>
                      <code className="min-w-0 truncate font-mono text-tertiary">
                        {audit.targetId}
                      </code>
                      {audit.approvalMode === "allowlist" ? (
                        <Badge color="gray" size="xs">
                          {messages.personal_im_settings_audit_mode_allowlist()}
                        </Badge>
                      ) : null}
                    </div>
                    <span className="shrink-0 tabular-nums text-tertiary">
                      {formatAuditTime(audit.insertedAt, locale)}
                    </span>
                  </li>
                );
              })}
            </ul>
          )}
        </div>
      </div>
    </PluginDetailSection>
  );
}
