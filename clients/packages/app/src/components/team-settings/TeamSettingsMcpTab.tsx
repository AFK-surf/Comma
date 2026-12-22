import {
  useCall,
  useTopic,
  type McpServer,
  type OrganizationMcpServer,
} from "@comma/core-client";
import { settingsCompactButtonClassName } from "@comma/ui/components/settings-panel";
import type { BadgeColor } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import {
  CubeIcon,
  MoreHorizontalIcon,
  PlusSmallIcon,
} from "@comma/ui/components/icons";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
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

/** The address's host, for a row; the whole address where it does not parse. */
function hostOf(url: string): string {
  try {
    return new URL(url).host || url;
  } catch {
    return url;
  }
}

const cubeIcon = <CubeIcon className="text-fg-tertiary" />;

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
  // One operation at a time per row; the other rows stay live.
  const [pending, setPending] = useState<ReadonlyMap<string, Operation>>(
    () => new Map()
  );
  const pendingRequests = useRef(new Map<string, symbol>());
  const [failure, setFailure] = useState<{ id: string; message: string }>();
  useEffect(() => {
    setDialog(undefined);
    setFailure(undefined);
  }, [active, workspace]);
  useEffect(() => {
    pendingRequests.current = new Map();
    setPending(new Map());
  }, [workspace]);

  const base = {
    compact: true,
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
    const requests = pendingRequests.current;
    if (requests.has(itemId)) return;
    const request = Symbol();
    requests.set(itemId, request);
    setPending((current) => new Map(current).set(itemId, operation));
    setFailure((current) => (current?.id === itemId ? undefined : current));
    void call(operation, { workspace, server: server.id })
      .then(async (answer) => {
        if (answer?.authorizationUrl)
          await openNativePlatformExternalUrl(answer.authorizationUrl);
      })
      .catch((reason: unknown) => {
        // A request of a workspace no longer shown answers into nothing.
        if (pendingRequests.current.get(itemId) !== request) return;
        setFailure({
          id: itemId,
          message: forbidden(reason) ? m.plugins_error_forbidden() : fallback,
        });
      })
      .finally(() => {
        if (pendingRequests.current.get(itemId) !== request) return;
        pendingRequests.current.delete(itemId);
        setPending((current) => {
          const next = new Map(current);
          next.delete(itemId);
          return next;
        });
      });
  };

  const rowError = (id: string) =>
    failure?.id === id ? { errorMessage: failure.message } : {};
  const busyStatus = (operation: Operation) => ({
    label:
      operation === "mcpServer.remove"
        ? m.team_settings_mcp_disconnecting()
        : m.plugins_mcp_connecting(),
    color: "gray" as const,
    loading: true,
  });
  const count = (n: number) => formatCount(locale, n);
  const closeDialog = () =>
    setDialog((current) => (current === dialog ? undefined : current));
  const organization = value?.organizationServers;
  const servers = value?.servers;
  const loading = servers == null && !value?.error;
  const unavailable = servers == null && !!value?.error;
  const orgItems: SettingsPanelItem[] = (organization ?? []).map((server) => {
    const id = `team.mcp.org.${server.id}`;
    const busy = pending.get(id);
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
      icon: cubeIcon,
      ...(server.url ? { description: hostOf(server.url) } : {}),
      density: "dense",
      statusPlacement: "title",
      status: busy
        ? busyStatus(busy)
        : server.bound
          ? { label: m.team_settings_mcp_enabled(), color: "success" }
          : { label: m.team_settings_mcp_not_enabled(), color: "gray" },
      ...rowError(id),
      ...(canManage
        ? {
            ...(canEnable
              ? {
                  controlLeading: (
                    <Button
                      className={settingsCompactButtonClassName}
                      hierarchy="secondary-gray"
                      size="medium"
                      isDisabled={!!busy}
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
              disabled: !!busy,
              items: [
                ...(remote
                  ? [
                      {
                        id: "edit",
                        label: m.team_settings_mcp_edit(),
                        onPress: () => setDialog({ kind: "edit", server }),
                      },
                    ]
                  : []),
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
                disabled: !!busy,
                onPress: enable,
              },
            }
          : {}),
    };
  });
  const connectionItems: SettingsPanelItem[] = (servers ?? []).map((server) => {
    const id = `team.mcp.connection.${server.id}`;
    const busy = pending.get(id);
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
    return {
      id,
      title: server.name,
      icon: cubeIcon,
      density: "dense",
      // The tool count says something only once the server answers.
      ...(server.status === "connected"
        ? { description: m.team_settings_mcp_tools({ count: count(server.tools) }) }
        : {}),
      statusPlacement: "title",
      status: busy ? busyStatus(busy) : serverStatus(m, server.status),
      ...rowError(id),
      ...(server.status === "connected"
        ? {}
        : {
            controlLeading: (
              <Button
                className={settingsCompactButtonClassName}
                hierarchy="secondary-gray"
                size="medium"
                isDisabled={!!busy}
                onPress={reconnect}
              >
                {server.status === "needs_authorization"
                  ? m.plugins_mcp_sign_in()
                  : m.plugins_mcp_reconnect()}
              </Button>
            ),
          }),
      control: {
        type: "menu",
        icon: <MoreHorizontalIcon />,
        label: m.team_settings_mcp_connection_actions({ name: server.name }),
        disabled: !!busy,
        items: [
          {
            id: "disconnect",
            label: m.team_settings_mcp_disconnect(),
            onPress: disconnect,
          },
        ],
      },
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
  // One row for the whole page until the first read lands, or why it did not.
  const sections: SettingsPanelSection[] =
    loading || unavailable
      ? [
          {
            id: "team.mcp.state",
            title: "",
            items: [
              loading
                ? {
                    id: "team.mcp.loading",
                    title: m.team_settings_mcp_loading(),
                    status: { label: m.common_loading(), color: "gray", loading: true },
                  }
                : retry,
            ],
          },
        ]
      : [
          ...(organization
            ? [
                {
                  id: "team.mcp.organization",
                  title: m.team_settings_mcp_organization(),
                  ...(canManage
                    ? {
                        titleAction: (
                          <Button
                            hierarchy="secondary-gray"
                            className={settingsCompactButtonClassName}
                            iconLeading={<PlusSmallIcon />}
                            size="medium"
                            onPress={() => setDialog({ kind: "add" })}
                          >
                            {m.team_settings_mcp_add_server()}
                          </Button>
                        ),
                      }
                    : { description: m.team_settings_mcp_organization_read_only() }),
                  items: orgItems.length
                    ? orgItems
                    : [
                        {
                          id: "team.mcp.org-state",
                          title: m.team_settings_mcp_organization_empty(),
                        },
                      ],
                },
              ]
            : []),
          {
            id: "team.mcp.workspace",
            title: m.team_settings_mcp_workspace(),
            items: [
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
              submitLabel: m.team_settings_mcp_add(),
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
            pendingLabel={m.team_settings_mcp_saving()}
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
            connections={dialog.server.bound_groups_count}
            count={count(dialog.server.bound_groups_count)}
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
  count,
  onClose,
  onDelete,
  errorMessage,
}: {
  m: Messages;
  name: string;
  connections: number;
  count: string;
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
          label: m.team_settings_mcp_delete_confirm(),
          hierarchy: "destructive",
          disabled: pending,
          onPress: remove,
        },
      ]}
    >
      <div className="flex w-full flex-col gap-sm" aria-busy={pending}>
        <p className="m-0 break-words text-sm text-secondary">
          {connections === 0
            ? m.team_settings_mcp_delete_unused({ name })
            : connections === 1
              ? m.team_settings_mcp_delete_used_one({ name })
              : m.team_settings_mcp_delete_used({ name, count })}
        </p>
        {failure ? (
          <p className="m-0 text-sm text-error-primary" role="alert">
            {failure}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}
