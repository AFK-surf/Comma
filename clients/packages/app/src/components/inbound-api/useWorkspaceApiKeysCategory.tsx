import { CoreError, useCall } from "@comma/core-client";
import type {
  CreatedWorkspaceApiKey,
  WorkspaceApiKey,
  WorkspaceApiKeyDraft,
} from "@comma/core/contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { InputField } from "@comma/ui/components/input";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import { useEffect, useRef, useState } from "react";
import { nativePlatformClipboard } from "../../nativePlatformActions";

const maxKeys = 20;
const expiryDays = { month: 30, quarter: 90, year: 365 } as const;

type Panel =
  | { kind: "create" }
  | { kind: "reveal"; record: CreatedWorkspaceApiKey }
  | { kind: "detail" | "revoke"; record: WorkspaceApiKey };

export function useWorkspaceApiKeysCategory(
  workspace: string | undefined,
  enabled: boolean,
  sessionSignal: AbortSignal,
  showRouterLink: boolean,
  openCategory: (id: string) => void
): SettingsCategoryDefinition {
  const m = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const scope = enabled ? workspace : undefined;
  const controller = useRef<AbortController | null>(null);
  const writePending = useRef(false);
  const [loadedScope, setLoadedScope] = useState<{
    workspace: string;
    session: AbortSignal;
  }>();
  const [records, setRecords] = useState<WorkspaceApiKey[]>();
  const [loadError, setLoadError] = useState(false);
  const [writeError, setWriteError] = useState<"request" | "expiry">();
  const [busy, setBusy] = useState(false);
  const [panel, setPanel] = useState<Panel>();
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    setLoadedScope(scope ? { workspace: scope, session: sessionSignal } : undefined);
    setRecords(undefined);
    setPanel(undefined);
    setLoadError(false);
    setWriteError(undefined);
    setBusy(false);
    writePending.current = false;
    if (!scope || sessionSignal.aborted) return;
    const lease = new AbortController();
    controller.current = lease;
    const signal = AbortSignal.any([lease.signal, sessionSignal]);
    void call("workspaceApiKeys.list", { workspace: scope }, signal).then(
      (keys) => {
        if (!signal.aborted) setRecords(keys);
      },
      () => {
        if (!signal.aborted) setLoadError(true);
      }
    );
    return () => lease.abort();
  }, [scope, sessionSignal, call, attempt]);

  const current =
    loadedScope?.workspace === scope &&
    loadedScope?.session === sessionSignal &&
    !sessionSignal.aborted;
  const keys = current ? records : undefined;
  const shownPanel = current ? panel : undefined;
  const atLimit = keys !== undefined && keys.length >= maxKeys;
  const close = () => {
    if (!writePending.current) {
      setPanel(undefined);
      setWriteError(undefined);
    }
  };

  const mutate = async (operation: (signal: AbortSignal) => Promise<void>) => {
    const lease = controller.current;
    if (!lease || lease.signal.aborted || sessionSignal.aborted || writePending.current)
      return;
    const signal = AbortSignal.any([lease.signal, sessionSignal]);
    writePending.current = true;
    setBusy(true);
    setWriteError(undefined);
    try {
      await operation(signal);
    } catch (error) {
      if (signal.aborted) return;
      if (error instanceof CoreError && error.code === "invalid_expiry") {
        setWriteError("expiry");
        return;
      }
      setWriteError("request");
      if (scope) {
        try {
          const latest = await call(
            "workspaceApiKeys.list",
            { workspace: scope },
            signal
          );
          if (!signal.aborted) {
            setRecords(latest);
            if (latest.length >= maxKeys && panel?.kind === "create") {
              setPanel(undefined);
            }
          }
        } catch {
          // Keep the last known list and the mutation failure visible.
        }
      }
    } finally {
      if (!signal.aborted) {
        writePending.current = false;
        setBusy(false);
      }
    }
  };

  const create = (draft: WorkspaceApiKeyDraft) => {
    if (!scope || !keys || atLimit) return;
    void mutate(async (signal) => {
      const result = await call(
        "workspaceApiKeys.create",
        { workspace: scope, ...draft },
        signal
      );
      if (signal.aborted) return;
      const { key, ...record } = result;
      setRecords((previous) => [record, ...(previous ?? [])]);
      setPanel({ kind: "reveal", record: { ...record, key } });
    });
  };

  const revoke = (keyId: string) => {
    if (!scope) return;
    void mutate(async (signal) => {
      await call("workspaceApiKeys.delete", { workspace: scope, keyId }, signal);
      if (signal.aborted) return;
      setRecords((previous) => previous?.filter((record) => record.key_id !== keyId));
      setPanel(undefined);
    });
  };

  const date = (seconds: number | null) =>
    seconds === null
      ? m.settings_external_api_never()
      : new Date(seconds * 1000).toLocaleDateString(locale, { dateStyle: "medium" });

  return {
    id: "external-api-keys",
    icon: "inbound-api",
    label: m.settings_external_api(),
    title: m.settings_external_api(),
    keywords: ["API", "key", "salix", "密钥"],
    sections: [
      {
        id: "external-api-keys.keys",
        title: m.settings_external_api(),
        items: [
          {
            id: "external-api-keys.keys.list",
            title: m.settings_external_api(),
            description: m.settings_external_api_billing(),
          },
        ],
      },
    ],
    content: (
      <div className="@container flex min-w-0 flex-col gap-4 p-4">
        <div className="grid gap-1">
          <h2 className="text-lg font-semibold">{m.settings_external_api()}</h2>
          <p className="text-sm text-secondary">{m.settings_external_api_billing()}</p>
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <Button
            isDisabled={!keys || atLimit || busy}
            onPress={() => setPanel({ kind: "create" })}
          >
            {m.settings_external_api_create()}
          </Button>
          {atLimit ? (
            <span className="text-sm text-secondary">
              {m.settings_external_api_limit()}
            </span>
          ) : null}
        </div>
        {current && loadError ? (
          <div className="flex flex-wrap items-center gap-2">
            <p role="alert">{m.settings_external_api_load_error()}</p>
            <Button
              hierarchy="secondary-gray"
              onPress={() => setAttempt((value) => value + 1)}
            >
              {m.common_retry()}
            </Button>
          </div>
        ) : !keys ? (
          <output>{m.settings_external_api_loading()}</output>
        ) : keys.length === 0 ? (
          <p className="text-sm text-secondary">{m.settings_external_api_empty()}</p>
        ) : (
          <ul
            aria-label={m.settings_external_api()}
            className="divide-y divide-border-secondary"
          >
            {keys.map((record) => (
              <li
                className="grid min-w-0 grid-cols-2 items-start gap-x-3 gap-y-1 py-3 @lg:grid-cols-[minmax(0,1fr)_auto_auto_auto]"
                key={record.key_id}
              >
                <span className="min-w-0 break-words text-sm font-medium">
                  {record.name}
                </span>
                <code className="min-w-0 break-all text-xs text-secondary">
                  {record.prefix}
                </code>
                <span className="text-xs text-secondary">
                  {m.settings_external_api_last_used({
                    date: date(record.last_used_at),
                  })}
                </span>
                <div className="flex flex-wrap items-center justify-end gap-1">
                  <Button
                    hierarchy="tertiary-gray"
                    size="small"
                    onPress={() => setPanel({ kind: "detail", record })}
                  >
                    {m.settings_external_api_details()}
                  </Button>
                  <Button
                    hierarchy="tertiary-gray"
                    size="small"
                    isDisabled={busy}
                    onPress={() => setPanel({ kind: "revoke", record })}
                  >
                    {m.settings_external_api_revoke()}
                  </Button>
                </div>
              </li>
            ))}
          </ul>
        )}
        {showRouterLink ? (
          <details className="text-sm">
            <summary>{m.settings_external_api_router()}</summary>
            <p className="my-2 text-secondary">
              {m.settings_external_api_router_description()}
            </p>
            <Button
              hierarchy="secondary-gray"
              onPress={() => openCategory("inbound-api")}
            >
              {m.settings_inbound_api()}
            </Button>
          </details>
        ) : null}
      </div>
    ),
    overlay:
      shownPanel?.kind === "create" ? (
        <CreateKeyDialog
          busy={busy}
          error={writeError}
          onExpiryChange={() => {
            if (writeError === "expiry") setWriteError(undefined);
          }}
          onClose={close}
          onCreate={create}
        />
      ) : shownPanel?.kind === "reveal" ? (
        <RevealKeyDialog record={shownPanel.record} onClose={close} />
      ) : shownPanel ? (
        <Dialog
          key={shownPanel.kind}
          isOpen
          isDismissable={!busy}
          title={
            shownPanel.kind === "revoke"
              ? m.settings_external_api_revoke()
              : m.settings_external_api_details()
          }
          onOpenChange={(open) => {
            if (!open) close();
          }}
          actions={
            shownPanel.kind === "revoke"
              ? [
                  {
                    label: m.settings_profile_cancel(),
                    hierarchy: "secondary-gray",
                    disabled: busy,
                    onPress: close,
                  },
                  {
                    label: m.settings_external_api_confirm_revoke(),
                    hierarchy: "destructive",
                    pending: busy,
                    onPress: () => revoke(shownPanel.record.key_id),
                  },
                ]
              : [{ label: m.settings_inbound_api_done(), onPress: close }]
          }
        >
          <div className="grid min-w-0 gap-2 text-sm">
            {shownPanel.kind === "revoke" ? (
              <p>{m.settings_external_api_revoke_warning()}</p>
            ) : null}
            <strong className="break-words">{shownPanel.record.name}</strong>
            <code className="break-all">{shownPanel.record.prefix}</code>
            {shownPanel.kind === "detail" ? (
              <dl className="grid gap-2">
                <div>
                  <dt>{m.settings_external_api_created_at()}</dt>
                  <dd>{date(shownPanel.record.created_at)}</dd>
                </div>
                <div>
                  <dt>{m.settings_external_api_expiry()}</dt>
                  <dd>
                    {shownPanel.record.expires_at === null
                      ? m.settings_external_api_no_expiry()
                      : date(shownPanel.record.expires_at)}
                  </dd>
                </div>
              </dl>
            ) : null}
            {writeError ? (
              <p role="alert">{m.settings_external_api_write_error()}</p>
            ) : null}
          </div>
        </Dialog>
      ) : undefined,
  };
}

function CreateKeyDialog({
  busy,
  error,
  onClose,
  onCreate,
  onExpiryChange,
}: {
  busy: boolean;
  error: "request" | "expiry" | undefined;
  onExpiryChange: () => void;
  onClose: () => void;
  onCreate: (draft: WorkspaceApiKeyDraft) => void;
}) {
  const m = useCommaMessages();
  const [name, setName] = useState("");
  const [expiry, setExpiry] = useState<"never" | "custom" | keyof typeof expiryDays>(
    "never"
  );
  const [custom, setCustom] = useState("");
  const [invalidExpiry, setInvalidExpiry] = useState(false);
  const trimmed = name.trim();
  const nameLength = Array.from(new Intl.Segmenter().segment(trimmed)).length;
  function submit() {
    setInvalidExpiry(false);
    if (expiry === "custom") {
      const seconds = Math.floor(Date.parse(custom) / 1000);
      if (!Number.isFinite(seconds)) {
        setInvalidExpiry(true);
        return;
      }
      onCreate({ name: trimmed, expires_at: seconds });
    } else if (expiry === "never") {
      onCreate({ name: trimmed });
    } else {
      onCreate({
        name: trimmed,
        expires_in_days: expiryDays[expiry],
      });
    }
  }

  return (
    <Dialog
      isOpen
      isDismissable={!busy}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={m.settings_external_api_create()}
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          disabled: busy,
          onPress: onClose,
        },
        {
          label: m.settings_external_api_create(),
          hierarchy: "primary",
          disabled: nameLength === 0 || nameLength > 80,
          pending: busy,
          onPress: submit,
        },
      ]}
    >
      <div className="grid min-w-0 gap-2 text-sm">
        <InputField
          className="w-full"
          label={m.settings_external_api_name()}
          value={name}
          onChange={(event) => setName(event.target.value)}
          disabled={busy}
          {...(nameLength > 80
            ? { errorMessage: m.settings_external_api_name_error() }
            : {})}
        />
        <label className="grid gap-1">
          {m.settings_external_api_expiry()}
          <select
            className="min-w-0 rounded-md border border-border-secondary bg-primary p-2 text-primary"
            disabled={busy}
            value={expiry}
            onChange={(event) => {
              setExpiry(event.target.value as typeof expiry);
              setInvalidExpiry(false);
              onExpiryChange();
            }}
          >
            <option value="never">{m.settings_external_api_no_expiry()}</option>
            <option value="month">{m.settings_external_api_month()}</option>
            <option value="quarter">{m.settings_external_api_quarter()}</option>
            <option value="year">{m.settings_external_api_year()}</option>
            <option value="custom">{m.settings_external_api_custom()}</option>
          </select>
        </label>
        {expiry === "custom" ? (
          <label className="grid gap-1">
            {m.settings_external_api_custom()}
            <input
              className="min-w-0 rounded-md border border-border-secondary bg-primary p-2 text-primary"
              disabled={busy}
              type="datetime-local"
              value={custom}
              onChange={(event) => {
                setCustom(event.target.value);
                setInvalidExpiry(false);
                onExpiryChange();
              }}
            />
          </label>
        ) : null}
        {invalidExpiry || error === "expiry" ? (
          <p role="alert">{m.settings_external_api_expiry_error()}</p>
        ) : null}
        {error === "request" ? (
          <p role="alert">{m.settings_external_api_write_error()}</p>
        ) : null}
      </div>
    </Dialog>
  );
}

function RevealKeyDialog({
  record,
  onClose,
}: {
  record: CreatedWorkspaceApiKey;
  onClose: () => void;
}) {
  const m = useCommaMessages();
  const [copy, setCopy] = useState<"copied" | "failed">();
  const copyKey = async () => {
    try {
      await nativePlatformClipboard.writeText(record.key);
      setCopy("copied");
    } catch {
      setCopy("failed");
    }
  };

  return (
    <Dialog
      isOpen
      title={m.settings_external_api_save()}
      description={m.settings_external_api_once()}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      actions={[
        {
          label: m.settings_inbound_api_done(),
          hierarchy: "primary",
          onPress: onClose,
        },
      ]}
    >
      <div className="grid min-w-0 gap-3 text-sm">
        <code className="select-all break-all">{record.key}</code>
        <div className="flex flex-wrap items-center gap-2">
          <Button hierarchy="secondary-gray" onPress={() => void copyKey()}>
            {m.common_copy()}
          </Button>
          <output>
            {copy === "copied"
              ? m.common_copied()
              : copy === "failed"
                ? m.settings_external_api_copy_failed()
                : ""}
          </output>
        </div>
        <p>{m.settings_external_api_quickstart()}</p>
        <dl className="grid min-w-0 gap-2">
          <div>
            <dt>OpenAI</dt>
            <dd>
              <code className="break-all">base_url="{record.base_url}"</code>
            </dd>
          </div>
          <div>
            <dt>Anthropic</dt>
            <dd>
              <code className="break-all">
                base_url="{record.base_url.replace(/\/v1\/?$/, "")}"
              </code>
            </dd>
          </div>
        </dl>
      </div>
    </Dialog>
  );
}
