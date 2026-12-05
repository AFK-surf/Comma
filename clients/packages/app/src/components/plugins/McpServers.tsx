import { useCall, useTopic, type McpServer } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown } from "@comma/ui/components/dropdown";
import { CubeIcon } from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { PluginDetailSection, PluginListItem } from "@comma/ui/components/plugins";
import { toast } from "@comma/ui/components/toast";
import { useState } from "react";
import { openNativePlatformExternalUrl } from "../../nativePlatformActions";

/** What a search on the Plugins page finds this section by. */
export const MCP_SERVER_KEYWORDS = ["MCP", "server", "custom", "服务器", "自定义"];

/**
 * The MCP servers this workspace connected by address (the core's `mcpServers`),
 * however they were added, and the way to add one. A sign-in opens in the browser;
 * the core follows it and the row turns connected by itself.
 */
export function McpServers({
  workspace,
  searchQuery = "",
}: {
  workspace: string;
  searchQuery?: string;
}) {
  const call = useCall();
  const messages = useCommaMessages();
  const { value } = useTopic({ topic: "mcpServers", workspace });
  const [adding, setAdding] = useState(false);
  const [pending, setPending] = useState<string>();

  const connect = (server: McpServer) => {
    setPending(server.id);
    void call("mcpServer.connect", { workspace, server: server.id })
      .then(async (answer) => {
        if (answer.authorizationUrl)
          await openNativePlatformExternalUrl(answer.authorizationUrl);
      })
      .catch(() =>
        toast.error(messages.plugins_mcp_reconnect_failed({ name: server.name }))
      )
      .finally(() => setPending(undefined));
  };

  const remove = (server: McpServer) => {
    setPending(server.id);
    void call("mcpServer.remove", { workspace, server: server.id })
      .catch(() =>
        toast.error(messages.plugins_mcp_remove_failed({ name: server.name }))
      )
      .finally(() => setPending(undefined));
  };

  const status = (server: McpServer) => {
    switch (server.status) {
      case "connected":
        return messages.plugins_mcp_status_connected({ count: server.tools });
      case "needs_authorization":
        return messages.team_settings_mcp_needs_authorization();
      case "failed":
        return messages.team_settings_mcp_failed();
    }
  };

  const normalizedQuery = searchQuery.trim().toLocaleLowerCase();
  const filteredServers = (value?.servers ?? []).filter((server) => {
    if (!normalizedQuery) return true;
    return `${server.name} ${server.url} ${status(server)}`
      .toLocaleLowerCase()
      .includes(normalizedQuery);
  });

  return (
    <PluginDetailSection
      title={messages.plugins_mcp_servers()}
      action={
        <Button
          className="h-7 px-lg py-xs"
          hierarchy="secondary-gray"
          onPress={() => setAdding(true)}
          size="sm"
        >
          {messages.plugins_mcp_add()}
        </Button>
      }
    >
      {value?.error === "load_failed" && !value.servers ? (
        <output className="mx-md block rounded-lg bg-secondary px-md py-sm text-sm text-secondary">
          {messages.plugins_mcp_load_failed()}
        </output>
      ) : null}
      {filteredServers.length ? (
        <ul className="m-0 flex list-none flex-col gap-xs p-0">
          {filteredServers.map((server) => (
            <li key={server.id}>
              <PluginListItem
                plugin={{
                  icon: <CubeIcon className="text-fg-tertiary" />,
                  id: server.id,
                  name: server.name,
                  summary: status(server),
                }}
                trailingContent={
                  <span className="flex shrink-0 items-center gap-xs">
                    {server.status === "connected" ? null : (
                      <Button
                        className="h-7 px-lg py-xs"
                        hierarchy="secondary-gray"
                        isDisabled={pending !== undefined}
                        onPress={() => connect(server)}
                        size="sm"
                      >
                        {server.status === "needs_authorization"
                          ? messages.plugins_mcp_sign_in()
                          : messages.plugins_mcp_reconnect()}
                      </Button>
                    )}
                    <Button
                      aria-label={messages.plugins_mcp_disconnect_named({
                        name: server.name,
                      })}
                      className="h-7 px-lg py-xs"
                      hierarchy="tertiary-gray"
                      isDisabled={pending !== undefined}
                      onPress={() => remove(server)}
                      size="sm"
                    >
                      {messages.team_settings_mcp_disconnect()}
                    </Button>
                  </span>
                }
              />
            </li>
          ))}
        </ul>
      ) : value?.servers ? (
        <output className="block px-md py-3xl text-center text-sm text-quaternary">
          {value.servers.length > 0
            ? messages.plugins_mcp_no_results()
            : messages.plugins_mcp_empty()}
        </output>
      ) : null}
      {adding ? (
        <AddMcpServerDialog onClose={() => setAdding(false)} workspace={workspace} />
      ) : null}
    </PluginDetailSection>
  );
}

export function AddMcpServerDialog({
  onClose,
  workspace,
  organization,
}: {
  onClose(): void;
  workspace: string;
  organization?: {
    title: string;
    description: string;
    submitLabel: string;
    errorMessage(reason: unknown): string | undefined;
  };
}) {
  const call = useCall();
  const messages = useCommaMessages();
  const failure = (reason: unknown) => {
    const custom = organization?.errorMessage(reason);
    if (custom) return custom;
    switch ((reason as { code?: unknown } | null)?.code) {
      case "invalid_mcp_url":
        return messages.plugins_mcp_error_invalid_url();
      case "mcp_server_exists":
        return messages.plugins_mcp_error_exists();
      case "mcp_server_unreachable":
        return messages.plugins_mcp_error_unreachable();
      case "mcp_server_authorization_unavailable":
        return messages.plugins_mcp_error_authorization_unavailable();
      default:
        return messages.plugins_mcp_error_other();
    }
  };

  return (
    <McpServerFormDialog
      title={organization?.title ?? messages.plugins_mcp_add()}
      description={organization?.description ?? messages.plugins_mcp_add_description()}
      submitLabel={organization?.submitLabel ?? messages.plugins_mcp_connect()}
      pendingLabel={messages.plugins_mcp_connecting()}
      onClose={onClose}
      onSave={async ({ name, url }) => {
        const answer = await call("mcpServer.add", {
          workspace,
          url,
          ...(name ? { name } : {}),
        });
        if (answer.authorizationUrl)
          await openNativePlatformExternalUrl(answer.authorizationUrl);
      }}
      errorMessage={failure}
    />
  );
}

type McpServerFields = { name: string; url: string; transport: string };

export function McpServerFormDialog({
  title,
  description,
  initial,
  nameLabel,
  transportLabel,
  submitLabel,
  pendingLabel,
  onClose,
  onSave,
  errorMessage,
}: {
  title: string;
  description?: string;
  initial?: McpServerFields;
  nameLabel?: string;
  transportLabel?: string;
  submitLabel: string;
  pendingLabel: string;
  onClose(): void;
  onSave(fields: McpServerFields): Promise<unknown>;
  errorMessage(reason: unknown): string;
}) {
  const messages = useCommaMessages();
  const [url, setUrl] = useState(initial?.url ?? "");
  const [name, setName] = useState(initial?.name ?? "");
  const [transport, setTransport] = useState(initial?.transport ?? "");
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string>();

  const submit = () => {
    setPending(true);
    setError(undefined);
    void onSave({ url: url.trim(), name: name.trim(), transport })
      .then(onClose)
      .catch((reason: unknown) => {
        setError(errorMessage(reason));
        setPending(false);
      });
  };

  return (
    <Dialog
      isOpen
      isDismissable={!pending}
      onOpenChange={(open) => {
        if (!open && !pending) onClose();
      }}
      title={title}
      {...(description ? { description } : {})}
      actions={[
        {
          label: messages.plugins_personal_source_cancel(),
          hierarchy: "secondary-gray",
          disabled: pending,
          onPress: onClose,
        },
        {
          label: pending ? pendingLabel : submitLabel,
          hierarchy: "primary",
          disabled:
            pending ||
            url.trim() === "" ||
            (initial !== undefined && name.trim() === ""),
          onPress: submit,
        },
      ]}
    >
      <div className="flex w-full flex-col gap-md" aria-busy={pending}>
        <InputField
          autoComplete="off"
          className="w-full"
          disabled={pending}
          label={messages.plugins_mcp_url()}
          onChange={(event) => setUrl(event.target.value)}
          placeholder="https://example.com/mcp"
          type="url"
          value={url}
        />
        <InputField
          autoComplete="off"
          className="w-full"
          disabled={pending}
          label={nameLabel ?? messages.plugins_mcp_name()}
          onChange={(event) => setName(event.target.value)}
          value={name}
        />
        {transportLabel ? (
          <Dropdown
            ariaLabel={transportLabel}
            label={transportLabel}
            className="w-full"
            disabled={pending}
            value={transport}
            onChange={setTransport}
            items={[
              { id: "streamable-http", label: "Streamable HTTP" },
              { id: "sse", label: "SSE" },
            ]}
          />
        ) : null}
        {error ? (
          <p className="m-0 text-sm text-error-primary" role="alert">
            {error}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}
