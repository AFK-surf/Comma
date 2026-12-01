import {
  useCall,
  useTopic,
  type McpServer,
  type OrganizationMcpServer,
} from "@comma/core-client";
import { Badge, type BadgeColor } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { MoreHorizontalIcon } from "@comma/ui/components/icons";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import {
  SettingsControlView,
  type SettingsPanelItem,
  type SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { useEffect, useRef, useState } from "react";
import { openNativePlatformExternalUrl } from "../../nativePlatformActions";
import { AddMcpServerDialog, McpServerFormDialog } from "../plugins/McpServers";
import {
  formatCount,
  teamCategoryIds,
  teamStateSections,
  type Messages,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

function serverStatus(
  m: Messages,
  status: McpServer["status"]
): { label: string; color: BadgeColor } {
  switch (status) {
    case "connected":
      return { label: m.team_settings_mcp_connected(), color: "success" };
    case "needs_authorization":
      return { label: m.team_settings_mcp_needs_authorization(), color: "warning" };
    case "failed":
      return { label: m.team_settings_mcp_failed(), color: "error" };
  }
}

function forbidden(reason: unknown): boolean {
  const error = reason as { status?: unknown; code?: unknown } | null;
  return (
    error?.status === 403 ||
    error?.code === "forbidden" ||
    error?.code === "insufficient_role" ||
    error?.code === "owner_or_admin_required"
  );
}

type Operation = "mcpServer.bind" | "mcpServer.connect" | "mcpServer.remove";
type DefinitionDialog =
  | { kind: "add" }
  | { kind: "edit" | "delete"; server: OrganizationMcpServer };

export function useTeamSettingsMcpTab(
  ctx: TeamSettingsContext,
  active: boolean
): SettingsCategoryDefinition {
  const { m, locale, workspace } = ctx;
  const call = useCall();
  const overview = ctx.value?.overview;
  const role = overview?.general.my_role;
  const canManage = role === "owner" || role === "admin";
  const { value } = useTopic(
    active && overview ? { topic: "mcpServers", workspace } : null
  );
  const [dialog, setDialog] = useState<DefinitionDialog>();
  const [pending, setPending] = useState(false);
  const pendingRequest = useRef<symbol | undefined>(undefined);
  const [failure, setFailure] = useState<{ id: string; message: string }>();
  useEffect(() => {
    setDialog(undefined);
    setFailure(undefined);
  }, [active, workspace]);
  useEffect(() => {
    pendingRequest.current = undefined;
    setPending(false);
  }, [workspace]);

  const base = {
    id: teamCategoryIds.mcp,
    icon: "team-mcp" as const,
    label: m.team_settings_mcp(),
    keywords: ["mcp", "servers", "tools", "服务器", "工具"],
  };
  const state = teamStateSections(ctx, "team.mcp");
  if (!active || state) return { ...base, sections: state ?? [] };

  const run = (
    operation: Operation,
    server: McpServer | OrganizationMcpServer,
    itemId: string,
    fallback: string
  ) => {
    if (pendingRequest.current) return;
    const request = Symbol();
    pendingRequest.current = request;
    setPending(true);
    setFailure(undefined);
    void call(operation, { workspace, server: server.id })
      .then(async (answer) => {
        if (answer?.authorizationUrl)
          await openNativePlatformExternalUrl(answer.authorizationUrl);
      })
      .catch((reason: unknown) => {
        if (pendingRequest.current !== request) return;
        setFailure({
          id: itemId,
          message: forbidden(reason) ? m.plugins_error_forbidden() : fallback,
        });
      })
      .finally(() => {
        if (pendingRequest.current !== request) return;
        pendingRequest.current = undefined;
        setPending(false);
      });
  };

  const rowError = (id: string) =>
    failure?.id === id ? { errorMessage: failure.message } : {};
  const count = (n: number) => formatCount(locale, n);
  const closeDialog = () =>
    setDialog((current) => (current === dialog ? undefined : current));
  const organization = value?.organizationServers;
  const servers = value?.servers;
  const loading = servers == null && !value?.error;
  const unavailable = servers == null && !!value?.error;
  const orgItems: SettingsPanelItem[] = (organization ?? []).map((server) => {
    const id = `team.mcp.org.${server.id}`;
    const remote =
      !!server.url &&
      (server.transport === "streamable-http" || server.transport === "sse");
    const canEnable = remote && !server.bound;
    const enable = () =>
      run(
        "mcpServer.bind",
        server,
        id,
        m.plugins_mcp_reconnect_failed({ name: server.name })
      );
    return {
      id,
      title: server.name,
      ...(server.url ? { description: server.url } : {}),
      density: "dense",
      ...rowError(id),
      ...(canManage
        ? {
            ...(canEnable
              ? {
                  controlLeading: (
                    <Button
                      hierarchy="secondary-gray"
                      size="sm"
                      isDisabled={pending}
                      onPress={enable}
                    >
                      {m.team_settings_mcp_enable()}
                    </Button>
                  ),
                }
              : {}),
            control: {
              type: "menu",
              icon: <MoreHorizontalIcon />,
              label: m.team_settings_mcp_definition_actions({ name: server.name }),
              disabled: pending,
              items: [
                {
                  id: "edit",
                  label: m.settings_system_prompt_edit(),
                  disabled: !remote,
                  onPress: () => setDialog({ kind: "edit", server }),
                },
                {
                  id: "delete",
                  label: m.team_settings_mcp_delete(),
                  tone: "destructive",
                  onPress: () => setDialog({ kind: "delete", server }),
                },
              ],
            },
          }
        : canEnable
          ? {
              control: {
                type: "button",
                label: m.team_settings_mcp_enable(),
                disabled: pending,
                onPress: enable,
              },
            }
          : {}),
    };
  });
  const connectionItems: SettingsPanelItem[] = (servers ?? []).map((server) => {
    const id = `team.mcp.connection.${server.id}`;
    const disconnect = () =>
      run(
        "mcpServer.remove",
        server,
        id,
        m.plugins_mcp_remove_failed({ name: server.name })
      );
    const reconnect = () =>
      run(
        "mcpServer.connect",
        server,
        id,
        m.plugins_mcp_reconnect_failed({ name: server.name })
      );
    const status = serverStatus(m, server.status);
    return {
      id,
      title: server.name,
      density: "dense",
      description: m.team_settings_mcp_tools({ count: count(server.tools) }),
      ...rowError(id),
      ...(server.status === "connected"
        ? {
            status,
            control: {
              type: "button",
              label: m.team_settings_mcp_disconnect(),
              disabled: pending,
              onPress: disconnect,
            },
          }
        : {
            control: {
              type: "custom",
              content: (
                <div className="flex min-w-0 flex-wrap items-center gap-md">
                  <Badge
                    className="border-0 bg-transparent p-0 font-normal text-tertiary"
                    color={status.color}
                    data-slot="settings-status"
                    dot
                    size="sm"
                  >
                    {status.label}
                  </Badge>
                  <div className="flex items-center gap-md">
                    <Button
                      hierarchy="secondary-gray"
                      size="sm"
                      isDisabled={pending}
                      onPress={reconnect}
                    >
                      {server.status === "needs_authorization"
                        ? m.plugins_mcp_sign_in()
                        : m.plugins_mcp_reconnect()}
                    </Button>
                    <SettingsControlView
                      label={server.name}
                      control={{
                        type: "menu",
                        label: m.team_settings_mcp_connection_actions({
                          name: server.name,
                        }),
                        icon: <MoreHorizontalIcon />,
                        disabled: pending,
                        items: [
                          {
                            id: "disconnect",
                            label: m.team_settings_mcp_disconnect(),
                            onPress: disconnect,
                          },
                        ],
                      }}
                    />
                  </div>
                </div>
              ),
            },
          }),
    };
  });

  const retry: SettingsPanelItem = {
    id: "team.mcp.retry",
    title: m.plugins_mcp_load_failed(),
    control: {
      type: "button",
      label: m.common_retry(),
      onPress: () =>
        void call("mcpServers.refresh", { workspace }).catch(() => undefined),
    },
  };
  const sections: SettingsPanelSection[] = [
    {
      id: "team.mcp.organization",
      title: m.team_settings_mcp_organization(),
      ...(canManage && organization
        ? {
            titleAction: (
              <Button
                hierarchy="secondary-gray"
                size="sm"
                isDisabled={pending}
                onPress={() => setDialog({ kind: "add" })}
              >
                {m.team_settings_mcp_add_organization()}
              </Button>
            ),
          }
        : {}),
      items: orgItems.length
        ? orgItems
        : [
            {
              id: "team.mcp.org-state",
              title: loading
                ? m.team_settings_loading()
                : organization
                  ? m.team_settings_mcp_organization_empty()
                  : m.team_settings_unavailable(),
            },
          ],
      ...(organization && !canManage
        ? { description: m.team_settings_mcp_organization_read_only() }
        : {}),
    },
    {
      id: "team.mcp.workspace",
      title: m.team_settings_mcp_workspace(),
      items: loading
        ? [{ id: "team.mcp.loading", title: m.team_settings_loading() }]
        : unavailable
          ? [retry]
          : [
              ...(connectionItems.length
                ? connectionItems
                : [{ id: "team.mcp.none", title: m.team_settings_mcp_none() }]),
              ...(value?.error ? [retry] : []),
            ],
    },
  ];

  let overlay;
  if (canManage && dialog) {
    const definitionError = (reason: unknown) =>
      forbidden(reason) ? m.team_settings_save_forbidden() : undefined;
    switch (dialog.kind) {
      case "add":
        overlay = (
          <AddMcpServerDialog
            key={workspace}
            workspace={workspace}
            onClose={closeDialog}
            organization={{
              title: m.team_settings_mcp_add_organization(),
              description: m.team_settings_mcp_add_organization_description(),
              errorMessage: definitionError,
            }}
          />
        );
        break;
      case "edit":
        overlay = (
          <McpServerFormDialog
            key={`${workspace}:${dialog.server.id}`}
            title={m.team_settings_mcp_edit_organization()}
            description={m.team_settings_mcp_edit_organization_description()}
            initial={{
              name: dialog.server.name,
              url: dialog.server.url ?? "",
              transport: dialog.server.transport ?? "",
            }}
            nameLabel={m.team_settings_name()}
            transportLabel={m.team_settings_mcp_transport()}
            submitLabel={m.settings_profile_save()}
            pendingLabel={m.team_settings_loading()}
            onClose={closeDialog}
            onSave={(fields) =>
              call("mcpServer.editDefinition", {
                workspace,
                server: dialog.server.id,
                ...fields,
              })
            }
            errorMessage={(reason) =>
              definitionError(reason) ?? m.team_settings_save_failed()
            }
          />
        );
        break;
      case "delete":
        overlay = (
          <DeleteOrganizationMcpDialog
            key={`${workspace}:${dialog.server.id}`}
            m={m}
            name={dialog.server.name}
            connections={count(dialog.server.bound_groups_count)}
            onClose={closeDialog}
            onDelete={() =>
              call("mcpServer.removeDefinition", {
                workspace,
                server: dialog.server.id,
              })
            }
            errorMessage={(reason) =>
              definitionError(reason) ?? m.team_settings_mcp_delete_failed()
            }
          />
        );
        break;
    }
  }

  return { ...base, sections, ...(overlay ? { overlay } : {}) };
}

function DeleteOrganizationMcpDialog({
  m,
  name,
  connections,
  onClose,
  onDelete,
  errorMessage,
}: {
  m: Messages;
  name: string;
  connections: string;
  onClose(): void;
  onDelete(): Promise<null>;
  errorMessage(reason: unknown): string;
}) {
  const [pending, setPending] = useState(false);
  const [failure, setFailure] = useState<string>();
  const remove = () => {
    setPending(true);
    setFailure(undefined);
    void onDelete().then(onClose, (reason: unknown) => {
      setFailure(errorMessage(reason));
      setPending(false);
    });
  };

  return (
    <Dialog
      isOpen
      isDismissable={!pending}
      title={m.team_settings_mcp_delete_organization()}
      description={m.team_settings_mcp_delete_organization_description()}
      onOpenChange={(open) => {
        if (!open && !pending) onClose();
      }}
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          disabled: pending,
          onPress: onClose,
        },
        {
          label: m.team_settings_mcp_delete(),
          hierarchy: "destructive",
          disabled: pending,
          onPress: remove,
        },
      ]}
    >
      <div className="flex w-full flex-col gap-sm" aria-busy={pending}>
        <div className="flex flex-col gap-xxs rounded-lg bg-secondary px-lg py-md">
          <p className="m-0 break-words text-sm font-medium text-primary">{name}</p>
          <p className="m-0 text-xs text-tertiary tabular-nums">
            {m.team_settings_mcp_bound_workspaces({ count: connections })}
          </p>
        </div>
        {failure ? (
          <p className="m-0 text-sm text-error-primary" role="alert">
            {failure}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}
