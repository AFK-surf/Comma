import { useCommaMessages } from "@comma/i18n/react";
import { Badge } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { Collapse, CollapseContent } from "@comma/ui/components/collapse";
import { LoaderIcon, MoreHorizontalIcon } from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import {
  PluginArtwork,
  PluginDetailSection,
  type PluginDefinition,
} from "@comma/ui/components/plugins";
import { useState } from "react";
import type {
  Plugin as CommaPlugin,
  PluginAccountConfirmation as CommaPluginAccountConfirmation,
} from "@comma/core-client";
import { PluginBrandArtwork } from "./PluginBrandArtwork";
import type {
  PluginConnectionSource,
  PluginPersonalSources as PersonalSourcesState,
} from "./usePluginPersonalSources";

// A Composio toolkit is a product of its own inside the plugin, such as Gmail in
// Google Workspace. A managed OAuth source reads the plugin's own product.
const toolkitNames: Readonly<Record<string, string>> = {
  gmail: "Gmail",
  googlecalendar: "Google Calendar",
  googledrive: "Google Drive",
  outlook: "Outlook",
  slack: "Slack",
};

export type PersonalSourceReauthorizeOptions = {
  mode?: "add" | "repair";
  accountId?: string;
};

/** A 28px row action whose hit area reaches 42px without changing the row. */
const rowActionClassName =
  "relative h-7 px-lg py-xs after:absolute after:inset-x-0 after:-inset-y-md";

// An MCP OAuth grant lets the plugin's MCP tools act. Comma does not read your
// work through it, so it is not a personal source.
const isMcpGrant = (source: PluginConnectionSource) =>
  source.kind === "native_mcp_oauth";

export function PluginPersonalSources({
  plugin,
  personalSources,
  reauthorizingConnectionId,
  onReauthorize,
}: {
  plugin: Pick<CommaPlugin, "name" | "brand">;
  personalSources: PersonalSourcesState;
  reauthorizingConnectionId: string | undefined;
  onReauthorize: (
    connectionId: string,
    bindingId?: string,
    options?: PersonalSourceReauthorizeOptions
  ) => void;
}) {
  const messages = useCommaMessages();
  const { error, retry } = personalSources;
  const sources = personalSources.sources?.filter((source) => !isMcpGrant(source));

  // The section appears with its first read, never as an empty heading.
  if (!sources?.length && !error) return null;

  const isConnectedAccountsOnly =
    sources !== undefined &&
    sources.length > 0 &&
    sources.every((source) => source.kind === "oauth_code_paste");

  return (
    <PluginDetailSection
      title={
        isConnectedAccountsOnly
          ? messages.plugins_connected_accounts()
          : messages.plugins_personal_sources()
      }
    >
      <p className="m-0 px-md text-pretty text-sm text-quaternary">
        {isConnectedAccountsOnly
          ? messages.plugins_connected_accounts_description()
          : messages.plugins_personal_sources_description()}
      </p>
      {error ? (
        <div className="flex items-center gap-sm px-md" role="alert">
          <span className="text-sm text-error-primary">{error}</span>
          <Button
            className="h-7 px-lg py-xs"
            hierarchy="tertiary-gray"
            onPress={retry}
            size="medium"
          >
            {messages.common_retry()}
          </Button>
        </div>
      ) : null}
      {sources?.length ? (
        <ul className="m-0 flex list-none flex-col gap-md p-0">
          {sources.map((source) => (
            <PersonalSourceRow
              key={source.bindingId ?? source.connectionId}
              name={sourceName(source, plugin.name)}
              onReauthorize={onReauthorize}
              personalSources={personalSources}
              pluginBrand={plugin.brand}
              reauthorizing={
                reauthorizingConnectionId === source.connectionId ||
                (source.bindingId !== undefined &&
                  reauthorizingConnectionId === source.bindingId)
              }
              source={source}
            />
          ))}
        </ul>
      ) : null}
    </PluginDetailSection>
  );
}

/** Puts each MCP grant's reconnect action on the MCPs it authorizes. */
export function withMcpGrants(
  definition: PluginDefinition,
  {
    pluginName,
    personalSources,
    reauthorizingConnectionId,
    onReauthorize,
  }: {
    pluginName: string;
    personalSources: PersonalSourcesState;
    reauthorizingConnectionId: string | undefined;
    onReauthorize: (connectionId: string) => void;
  }
): PluginDefinition {
  const grants = (personalSources.sources ?? []).filter(isMcpGrant);
  if (!definition.mcps || grants.length === 0) return definition;
  return {
    ...definition,
    mcps: definition.mcps.map((resource) => {
      const grant = grants.find((source) => source.mcpIds?.includes(resource.id));
      if (!grant) return resource;
      return {
        ...resource,
        trailingContent: (
          <McpGrantReconnect
            disabled={personalSources.pending !== undefined}
            name={sourceName(grant, pluginName)}
            onPress={() => onReauthorize(grant.connectionId)}
            reconnecting={reauthorizingConnectionId === grant.connectionId}
          />
        ),
      };
    }),
  };
}

function McpGrantReconnect({
  name,
  disabled,
  reconnecting,
  onPress,
}: {
  name: string;
  disabled: boolean;
  reconnecting: boolean;
  onPress: () => void;
}) {
  const messages = useCommaMessages();
  return (
    <Button
      aria-label={messages.plugins_reconnect_named({ name })}
      // The negative margin keeps the MCP row's height with or without it.
      className={`-my-xxs ${rowActionClassName}`}
      hierarchy="tertiary-gray"
      iconLeading={reconnecting ? <LoaderIcon className="animate-spin" /> : undefined}
      isDisabled={disabled || reconnecting}
      onPress={onPress}
      size="medium"
    >
      {messages.plugins_reconnect()}
    </Button>
  );
}

function PersonalSourceRow({
  source,
  name,
  pluginBrand,
  personalSources,
  reauthorizing,
  onReauthorize,
}: {
  source: PluginConnectionSource;
  name: string;
  pluginBrand: string | null | undefined;
  personalSources: PersonalSourcesState;
  reauthorizing: boolean;
  onReauthorize: (
    connectionId: string,
    bindingId?: string,
    options?: PersonalSourceReauthorizeOptions
  ) => void;
}) {
  const messages = useCommaMessages();
  const { confirmation, pending, prepare, confirm, remove, cancel } = personalSources;
  const isReady = source.state === "ready";
  const needsAuthorization = source.state === "needs_authorization";
  // The grant exists but lacks a scope the plugin needs now, or was revoked.
  const needsReauthorization = source.state === "needs_reauthorization";
  const activeConfirmation =
    confirmation?.toolkit === source.toolkit ? confirmation : undefined;
  const connectedAccounts =
    source.kind === "composio" && source.accounts && source.accounts.length > 0
      ? source.accounts
      : undefined;
  const connectedIds = new Set(connectedAccounts?.map((account) => account.id) ?? []);
  const candidates =
    source.kind === "composio"
      ? source.candidates.filter(
          (candidate) =>
            candidate.id !== source.selectedAccountId && !connectedIds.has(candidate.id)
        )
      : [];
  // Each connected account to choose sits with Reconnect. Beside already-connected
  // accounts on multi-account sources it adds rather than switching. An account ID
  // means nothing to its owner: its ending appears only to tell accounts apart.
  const candidateLabel = (accountId: string) => {
    const suffix = accountId.slice(-4);
    if (connectedAccounts)
      return messages.plugins_personal_source_add_existing({ suffix });
    if (source.state === "ready")
      return messages.plugins_personal_source_switch_account({ suffix });
    return candidates.length > 1
      ? messages.plugins_personal_source_check_account_ending({ suffix })
      : messages.plugins_personal_source_check_account();
  };

  const showSubtitle = !(connectedAccounts && isReady);

  return (
    <li className="grid grid-cols-[auto_minmax(0,1fr)_auto] items-center gap-x-md rounded-xl px-md py-sm">
      <PluginArtwork
        icon={
          <PluginBrandArtwork
            brand={source.kind === "composio" ? source.toolkit : pluginBrand}
            name={name}
          />
        }
        size="sm"
      />
      <span className="flex min-w-0 flex-col gap-xxs text-sm">
        <span className="truncate font-medium text-primary">{name}</span>
        {showSubtitle ? (
          <span className="text-pretty text-quaternary">
            {sourceSubtitle(source, messages)}
          </span>
        ) : null}
      </span>
      <div className="flex items-center gap-xs">
        {candidates.map((candidate) => (
          <Button
            className="h-7 px-lg py-xs"
            hierarchy="secondary-gray"
            iconLeading={
              pending?.type === "prepare" && pending.accountId === candidate.id ? (
                <LoaderIcon className="animate-spin" />
              ) : undefined
            }
            isDisabled={pending !== undefined}
            key={candidate.id}
            onPress={() =>
              void prepare(source, candidate.id, connectedAccounts ? "add" : undefined)
            }
            size="medium"
          >
            {candidateLabel(candidate.id)}
          </Button>
        ))}
        {connectedAccounts ? (
          <Button
            aria-label={messages.plugins_add_account_named({ name })}
            className="h-7 px-lg py-xs"
            hierarchy="tertiary-gray"
            iconLeading={
              reauthorizing ? <LoaderIcon className="animate-spin" /> : undefined
            }
            isDisabled={pending !== undefined || reauthorizing}
            onPress={() => {
              cancel();
              onReauthorize(source.connectionId, undefined, { mode: "add" });
            }}
            size="medium"
          >
            {messages.plugins_add_account()}
          </Button>
        ) : (
          <Button
            aria-label={
              needsAuthorization
                ? messages.plugins_connect_named({ name })
                : isReady
                  ? messages.plugins_reauthorize_named({ name })
                  : messages.plugins_reconnect_named({ name })
            }
            className={rowActionClassName}
            hierarchy={
              needsAuthorization || needsReauthorization
                ? "secondary-gray"
                : "tertiary-gray"
            }
            iconLeading={
              reauthorizing ? <LoaderIcon className="animate-spin" /> : undefined
            }
            isDisabled={pending !== undefined || reauthorizing}
            onPress={() => {
              cancel();
              onReauthorize(source.connectionId, source.bindingId);
            }}
            size="medium"
          >
            {needsAuthorization
              ? messages.plugins_connect()
              : isReady
                ? messages.plugins_reauthorize()
                : messages.plugins_reconnect()}
          </Button>
        )}
      </div>
      {connectedAccounts ? (
        <ul className="col-span-2 col-start-2 m-0 mt-xxs flex list-none flex-col p-0">
          {connectedAccounts.map((account) => {
            const label =
              account.label?.trim() ||
              messages.plugins_personal_source_account_ending({
                suffix: account.id.slice(-4),
              });
            const accountNeedsReauth = account.state === "needs_reauthorization";
            const removing =
              pending?.type === "remove" && pending.accountId === account.id;
            const repairAccount = () => {
              cancel();
              onReauthorize(source.connectionId, undefined, {
                mode: "repair",
                accountId: account.id,
              });
            };
            return (
              <li
                className="flex items-center justify-between gap-md py-sm text-sm [&+&]:border-t-[0.5px] [&+&]:border-secondary"
                key={account.id}
              >
                <span className="flex min-w-0 flex-wrap items-baseline gap-x-md gap-y-xxs">
                  <span className="truncate text-quaternary">{label}</span>
                  {accountNeedsReauth ? (
                    <span className="text-pretty text-xs text-error-primary">
                      {messages.plugins_personal_source_needs_reauthorization()}
                    </span>
                  ) : null}
                </span>
                <div className="flex shrink-0 items-center gap-xs">
                  {accountNeedsReauth ? (
                    <Button
                      aria-label={messages.plugins_reconnect_named({ name: label })}
                      className="h-7 px-lg py-xs"
                      hierarchy="secondary-gray"
                      isDisabled={pending !== undefined || reauthorizing}
                      onPress={repairAccount}
                      size="medium"
                    >
                      {messages.plugins_reconnect()}
                    </Button>
                  ) : null}
                  <MenuTrigger>
                    <Button
                      aria-label={messages.plugins_station_more({ name: label })}
                      className="h-7 w-7"
                      hierarchy="tertiary-gray"
                      iconLeading={
                        removing ? (
                          <LoaderIcon className="animate-spin" />
                        ) : (
                          <MoreHorizontalIcon />
                        )
                      }
                      iconOnly
                      isDisabled={pending !== undefined || reauthorizing}
                      size="small"
                    />
                    <MenuPopover placement="bottom end">
                      <Menu>
                        {accountNeedsReauth ? null : (
                          <MenuItem id="reconnect" onAction={repairAccount}>
                            {messages.plugins_reconnect()}
                          </MenuItem>
                        )}
                        <MenuItem
                          id="remove"
                          onAction={() => void remove(source, account.id)}
                          tone="destructive"
                        >
                          {messages.plugins_remove_account()}
                        </MenuItem>
                      </Menu>
                    </MenuPopover>
                  </MenuTrigger>
                </div>
              </li>
            );
          })}
        </ul>
      ) : null}
      {source.account &&
      (source.account.name ||
        source.account.openId ||
        source.account.verificationMethod ||
        source.account.workspaceName) ? (
        <div
          className="col-span-2 col-start-2 mt-xxs flex flex-wrap items-center gap-x-sm gap-y-xxs text-xs"
          data-testid="plugin-source-account-identity"
          title={source.account.openId ?? undefined}
        >
          {source.account.name ? (
            <span className="font-medium text-secondary">{source.account.name}</span>
          ) : source.account.openId ? (
            <code className="font-mono text-tertiary">{source.account.openId}</code>
          ) : null}
          {source.account.workspaceName ? (
            <span className="text-tertiary">{source.account.workspaceName}</span>
          ) : null}
          {source.account.verificationMethod === "device_directory_email" ? (
            <Badge color="success" size="xs">
              {messages.plugins_personal_source_account_verified()}
            </Badge>
          ) : source.account.verificationMethod === "browser_oauth" ? (
            <>
              <Badge color="warning" size="xs">
                {messages.plugins_personal_source_account_browser_login()}
              </Badge>
              {source.account.name && source.account.openId ? (
                <code className="font-mono text-tertiary">{source.account.openId}</code>
              ) : null}
            </>
          ) : null}
        </div>
      ) : null}
      {source.kind === "composio" ? (
        <div className="col-span-2 col-start-2">
          <ConfirmationPanel
            confirmation={activeConfirmation}
            confirming={pending?.type === "confirm"}
            disabled={pending !== undefined}
            onCancel={cancel}
            onConfirm={() => void confirm()}
          />
        </div>
      ) : null}
    </li>
  );
}

function ConfirmationPanel({
  confirmation,
  confirming,
  disabled,
  onConfirm,
  onCancel,
}: {
  confirmation: CommaPluginAccountConfirmation | undefined;
  confirming: boolean;
  disabled: boolean;
  onConfirm: () => void;
  onCancel: () => void;
}) {
  const messages = useCommaMessages();
  // The account stays on screen while the panel closes.
  const [shown, setShown] = useState(confirmation);
  if (confirmation && confirmation !== shown) setShown(confirmation);

  return (
    <Collapse open={confirmation !== undefined}>
      <CollapseContent className="pt-sm">
        {shown ? (
          // Buttons keep radius-md inside padding-md, so the panel is 2xl.
          <div className="flex flex-col gap-md rounded-2xl bg-secondary p-md">
            <p className="m-0 text-pretty text-sm text-primary">
              {messages.plugins_personal_source_confirmation_note({
                identity: shown.identity,
              })}
            </p>
            <div className="flex gap-sm">
              <Button
                className="h-7 px-lg py-xs"
                hierarchy="primary"
                iconLeading={
                  confirming ? <LoaderIcon className="animate-spin" /> : undefined
                }
                isDisabled={disabled}
                onPress={onConfirm}
                size="medium"
              >
                {messages.plugins_personal_source_confirm()}
              </Button>
              <Button
                className="h-7 px-lg py-xs"
                hierarchy="tertiary-gray"
                isDisabled={disabled}
                onPress={onCancel}
                size="medium"
              >
                {messages.plugins_personal_source_cancel()}
              </Button>
            </div>
          </div>
        ) : null}
      </CollapseContent>
    </Collapse>
  );
}

function sourceSubtitle(
  source: PluginConnectionSource,
  messages: ReturnType<typeof useCommaMessages>
): string {
  // Its account is the row's name; the line under it says what the account has.
  if (source.kind === "oauth_code_paste" && source.state === "ready") {
    const parts: string[] = [];
    const ccu = source.metadata?.ccuBalance;
    if (typeof ccu === "number" && Number.isFinite(ccu)) {
      const formatted = new Intl.NumberFormat(undefined, {
        maximumFractionDigits: 2,
      }).format(ccu);
      parts.push(messages.plugins_colab_cu_balance({ balance: formatted }));
    }
    const activeVms = source.metadata?.activeVmCount;
    if (typeof activeVms === "number" && activeVms > 0) {
      parts.push(
        activeVms === 1
          ? messages.plugins_colab_active_vms_one({ count: activeVms })
          : messages.plugins_colab_active_vms_other({ count: activeVms })
      );
    }
    if (parts.length > 0) return parts.join(" · ");
  }
  if (source.state === "ready") {
    if (source.kind === "composio" && source.accounts && source.accounts.length > 0) {
      return messages.plugins_personal_source_ready();
    }
    const labels = source.accountLabels
      ?.map((label) => label.trim())
      .filter((label) => label.length > 0);
    if (labels && labels.length > 0) {
      return `${messages.plugins_personal_source_ready()} · ${labels.join(", ")}`;
    }
    return messages.plugins_personal_source_ready();
  }
  if (source.state === "needs_confirmation")
    return messages.plugins_personal_source_needs_confirmation();
  if (source.state === "needs_reauthorization") {
    return source.missingScopes?.length
      ? messages.plugins_personal_source_missing_scopes({
          scopes: source.missingScopes.join(", "),
        })
      : messages.plugins_personal_source_needs_reauthorization();
  }
  return messages.plugins_personal_source_needs_authorization();
}

function sourceName(source: PluginConnectionSource, pluginName: string) {
  switch (source.kind) {
    case "composio":
      return toolkitNames[source.toolkit] ?? pluginName;
    case "native_mcp_oauth":
      return `${pluginName} MCP`;
    // The page is already the plugin's: its Google account tells the row apart.
    case "oauth_code_paste":
      return source.selectedAccountId ?? pluginName;
    case "managed_oauth":
    case "im_connect":
      return pluginName;
  }
}
