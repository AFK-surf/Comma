import { useCall, useTopic } from "@comma/core-client";
import type {
  CreatedTeamWorkspace,
  TeamWorkspaceInvitation,
  WorkspaceSummary,
} from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { Badge } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { CallIcon, CheckIcon, ChevronRightSmallIcon } from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  SubmenuTrigger,
  menuCompactClasses,
} from "@comma/ui/components/menu";
import { toast } from "@comma/ui/components/toast";
import { motionDuration } from "@comma/ui/tokens";
import { Tooltip } from "@comma/ui/components/tooltip";
import { appKeybindingKeycaps } from "@comma/ui/components/settings-shortcut";
import { cx } from "@comma/ui/components/utils";
import {
  LeftRailItemControl,
  leftRailNavClassName,
} from "@comma/ui/components/left-rail";
import { useLocation, useNavigate, useRouter } from "@tanstack/react-router";
import { Button as AriaButton } from "react-aria-components";
import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type ReactElement,
  type RefObject,
} from "react";
import { AppIcon, type AppIconName } from "../icons";
import { useProductInboxSnapshot } from "../../product-inbox";
import {
  inboxHasUnread,
  useInboxDeletedMarks,
  useInboxUnreadMarks,
} from "../inbox/inboxDeletion";
import {
  useInboxRequestRows,
  useRefreshRequestsOnReturn,
  useRequestArrivalToasts,
} from "../inbox/TaskRequestInbox";
import {
  useActiveWorkspace,
  usePeopleEnabled,
  useSelectWorkspace,
  useWorkspaces,
} from "../activeWorkspace";
import { useCommaAuth } from "../auth-context";
import { useCommaClientSettings } from "../commaClientSettings";
import { UserAvatar } from "../UserAvatar";
import { useProfileAvatarUrl } from "../useProfileAvatarUrl";
import { useCommaSettingsOverlay } from "../settingsOverlay";
import { useAppShortcutBinding } from "../shortcuts/commaAppShortcuts";
import type { AppShortcutId } from "../shortcuts/appShortcutRegistry";
import { useTaskReviewSeenMarks } from "../tasks/taskReviewAttention";
import { useCommaSidebar } from "./SidebarContext";
import { reconcileSidebarNavOrder, type SidebarNavItemId } from "./sidebarNavOrder";
import { useSidebarNavReorder } from "./useSidebarNavReorder";
import { useHomeTabUnread } from "./CommaCenterStatusContext";
import { useOnboardingAhead } from "../onboarding/useOnboardingAhead";
import { useDesktopCall } from "../voice/DesktopCall";
import { CreateTeamWorkspaceDialog } from "./CreateTeamWorkspaceDialog";

type SidebarItem = {
  icon: AppIconName;
  id: SidebarNavItemId;
  /** Its keyboard shortcut; Apps and People have none yet. */
  shortcutId?:
    | "go-comma-assistant"
    | "go-inbox"
    | "go-drive"
    | "go-tasks"
    | "go-plugins";
  to: "/" | "/inbox" | "/people" | "/drive" | "/tasks" | "/apps" | "/plugins";
};

const sidebarItems: Record<SidebarNavItemId, SidebarItem> = {
  home: { icon: "home", id: "home", shortcutId: "go-comma-assistant", to: "/" },
  inbox: { icon: "inbox", id: "inbox", shortcutId: "go-inbox", to: "/inbox" },
  people: { icon: "people", id: "people", to: "/people" },
  drive: { icon: "drive", id: "drive", shortcutId: "go-drive", to: "/drive" },
  tasks: { icon: "tasks", id: "tasks", shortcutId: "go-tasks", to: "/tasks" },
  apps: { icon: "apps", id: "apps", to: "/apps" },
  plugins: { icon: "plugins", id: "plugins", shortcutId: "go-plugins", to: "/plugins" },
};

/**
 * The icon rail: primary navigation on top, Settings pinned to the foot. The
 * navigation items reorder by pointer drag; the order is a client setting, so
 * it follows the reader across launches.
 */
export function SidebarChrome() {
  const messages = useCommaMessages();
  const { collapsed } = useCommaSidebar();
  const { settings, update } = useCommaClientSettings();
  const inboxUnread = useInboxTabUnread();
  const { isGuest = false } = useCommaAuth();
  const storedOrder = settings.sidebarNavOrder;
  const peopleEnabled = usePeopleEnabled(!isGuest);
  // A guest Session has only Home's Router chat; People stays hidden until enabled in Debug.
  const settledOrder = useMemo(
    () =>
      isGuest
        ? ["home"]
        : reconcileSidebarNavOrder(storedOrder).filter(
            (id) => peopleEnabled || id !== "people"
          ),
    [isGuest, peopleEnabled, storedOrder]
  );
  // The drop shows its order at once; the setting owner acknowledges after a
  // round trip on Electron, and the rows must not snap back in between.
  const [committedOrder, setCommittedOrder] = useState<readonly string[] | null>(null);
  const order = committedOrder ?? settledOrder;
  const commitOrder = useCallback(
    (nextOrder: readonly string[]) => {
      setCommittedOrder(nextOrder);
      void update({ sidebarNavOrder: [...nextOrder] })
        .catch(() => {
          // The owner restored its last snapshot; the rows follow it below.
        })
        .finally(() => setCommittedOrder(null));
    },
    [update]
  );
  const { dragging, listRef, registerRow, rowProps } = useSidebarNavReorder({
    onOrderChange: commitOrder,
    order,
    suspended: collapsed || isGuest,
  });
  // Creating a Team Workspace starts from the workspace switcher, or from the account menu while there is no switcher
  // (one workspace and no invitation). A guest has neither.
  const [creatingTeam, setCreatingTeam] = useState(false);
  // The switcher says whether it shows; it keeps the subscriptions it always had, in their order.
  const [switcherShown, setSwitcherShown] = useState(false);
  // Read when it is created, so a page switch does not render the whole rail again.
  const router = useRouter();
  const openCreateTeam = useCallback(() => setCreatingTeam(true), []);
  const teamCreated = useCallback(
    (created: CreatedTeamWorkspace) => {
      // The core already works in the new workspace: a page of the one before goes Home.
      if (isWorkspaceDetailPath(router.state.location.pathname))
        void router.navigate({ to: "/" });
      toast.success(
        messages.workspace_create_done({
          name: created.workspace.orgName ?? created.organization.name,
        })
      );
    },
    [messages, router]
  );

  return (
    <div className="comma-sidebar-body flex min-h-0 flex-1 flex-col items-center justify-between pt-sm">
      <div className="flex w-full flex-col items-center gap-xs">
        {!isGuest ? (
          <SidebarWorkspaceSwitcher
            onCreateTeam={openCreateTeam}
            onShownChange={setSwitcherShown}
          />
        ) : null}
        <nav
          aria-label={messages.nav_primary()}
          className={cx("comma-sidebar-nav", leftRailNavClassName)}
          ref={listRef}
        >
          {order.map((id) => {
            const item = sidebarItems[id as SidebarNavItemId];
            return (
              <div
                className="comma-sidebar-nav-row"
                data-nav-id={id}
                data-testid="comma-sidebar-nav-row"
                key={id}
                ref={(element) => registerRow(id, element)}
                {...rowProps(id)}
              >
                {item.id === "home" ? (
                  <HomeSidebarNavLink item={item} tooltipDisabled={dragging} />
                ) : (
                  <SidebarNavLink
                    badge={item.id === "inbox" && inboxUnread}
                    item={item}
                    tooltipDisabled={dragging}
                  />
                )}
              </div>
            );
          })}
        </nav>
      </div>
      <SidebarSettingsItem
        {...(!isGuest && !switcherShown ? { onCreateTeam: openCreateTeam } : {})}
      />
      {creatingTeam ? (
        <CreateTeamWorkspaceDialog
          onClose={() => setCreatingTeam(false)}
          onCreated={teamCreated}
        />
      ) : null}
    </div>
  );
}

function workspaceInitials(workspace: WorkspaceSummary): string {
  const source = (workspace.orgName || workspace.name || "W").trim();
  const parts = source.split(/\s+/).filter(Boolean);
  if (parts.length >= 2) {
    return `${parts[0]![0] ?? ""}${parts[1]![0] ?? ""}`.toUpperCase();
  }
  return source.slice(0, 2).toUpperCase();
}

function isWorkspaceDetailPath(pathname: string): boolean {
  return (
    pathname.startsWith("/tasks/") ||
    pathname.startsWith("/chat/") ||
    pathname.startsWith("/apps/") ||
    pathname.startsWith("/drive/")
  );
}

function SidebarWorkspaceSwitcher({
  onCreateTeam,
  onShownChange,
}: {
  onCreateTeam: () => void;
  /** Told whether the switcher shows (more than one workspace, or an invitation). */
  onShownChange: (shown: boolean) => void;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const navigate = useNavigate();
  const location = useLocation();
  const selectWorkspace = useSelectWorkspace();
  const active = useActiveWorkspace()?.workspace ?? null;
  const workspacesValue = useWorkspaces();
  const invitationsValue = useTopic({ topic: "teamWorkspaceInvitations" }).value;
  const workspaces = workspacesValue?.workspaces ?? [];
  const invitations = invitationsValue?.invitations ?? [];
  const [menuOpen, setMenuOpen] = useState(false);
  const [busyBindingId, setBusyBindingId] = useState<string | null>(null);
  const triggerRef = useRef<HTMLSpanElement>(null);

  useEffect(() => {
    if (typeof window === "undefined") return;
    const onFocus = () => {
      void call("teamWorkspaceInvitations.refresh", { minIntervalMs: 30_000 }).catch(
        () => undefined
      );
    };
    window.addEventListener("focus", onFocus);
    return () => window.removeEventListener("focus", onFocus);
  }, [call]);

  const visible = workspaces.length >= 2 || invitations.length > 0;
  useEffect(() => {
    onShownChange(visible);
  }, [onShownChange, visible]);
  if (!visible) return null;

  const current =
    workspaces.find((w) => w.id === active?.id) ?? active ?? workspaces[0] ?? null;
  const isTeam = current?.kind === "team";
  const currentLabel = isTeam
    ? (current?.orgName ?? current?.name ?? messages.workspace_team_badge())
    : current?.kind === "guest"
      ? current.name || messages.workspace_personal_label()
      : messages.workspace_personal_label();

  const handleSelectWorkspace = (target: WorkspaceSummary) => {
    setMenuOpen(false);
    if (target.id === current?.id) return;
    if (
      isWorkspaceDetailPath(location.pathname) ||
      Boolean((location.search as Record<string, unknown> | undefined)?.workspace)
    ) {
      void navigate({
        to: isWorkspaceDetailPath(location.pathname) ? "/" : location.pathname,
        search: {},
        replace: true,
      });
    }
    selectWorkspace(target.id);
  };

  const handleInvitation = async (
    invitation: TeamWorkspaceInvitation,
    decision: "accept" | "decline"
  ) => {
    setBusyBindingId(invitation.bindingId);
    try {
      if (decision === "accept") {
        const result = await call("teamWorkspaceInvitations.accept", {
          bindingId: invitation.bindingId,
          bindingVersion: invitation.bindingVersion,
        });
        toast.success(
          messages.workspace_invitation_accepted({ orgName: invitation.orgName })
        );
        if (result.workspace?.id) {
          if (isWorkspaceDetailPath(location.pathname)) {
            void navigate({ to: "/" });
          }
          selectWorkspace(result.workspace.id);
        }
      } else {
        await call("teamWorkspaceInvitations.decline", {
          bindingId: invitation.bindingId,
          bindingVersion: invitation.bindingVersion,
        });
        toast.info(messages.workspace_invitation_declined());
      }
    } catch {
      toast.error(messages.workspace_invitation_failed());
    } finally {
      setBusyBindingId(null);
    }
  };

  return (
    <div
      className="mb-xs flex w-full flex-col items-center px-xs"
      data-testid="sidebar-workspace-switcher"
    >
      <MenuTrigger isOpen={menuOpen} onOpenChange={setMenuOpen}>
        <SidebarItemTooltip
          isDisabled={menuOpen}
          label={`${messages.nav_workspace_switcher()}: ${currentLabel}`}
          triggerRef={triggerRef}
        >
          <AriaButton
            aria-label={messages.nav_workspace_switcher()}
            className={cx(
              "relative flex size-9 cursor-default items-center justify-center rounded-lg border text-center outline-none transition-colors",
              isTeam
                ? "border-brand-subtle bg-secondary text-primary"
                : "border-secondary bg-primary text-secondary hover:bg-secondary",
              menuOpen && "ring-1 ring-brand"
            )}
            data-testid="sidebar-workspace-switcher-button"
            data-workspace-kind={isTeam ? "team" : (current?.kind ?? "standard")}
          >
            <span
              className="flex items-center justify-center text-xs font-semibold leading-none tracking-tight text-primary"
              ref={triggerRef}
            >
              {current ? workspaceInitials(current) : "P"}
            </span>
            {invitations.length > 0 ? (
              <span
                aria-hidden="true"
                className="absolute -right-0.5 -top-0.5 size-2 rounded-full bg-brand-solid ring-2 ring-primary"
              />
            ) : null}
          </AriaButton>
        </SidebarItemTooltip>
        <MenuPopover offset={6} placement="right top">
          <div className="flex min-w-64 flex-col rounded-xl border border-secondary bg-primary p-1 shadow-lg">
            <Menu
              aria-label={messages.nav_workspace_switcher()}
              className={cx(
                menuCompactClasses,
                "w-full border-0 bg-transparent p-0 shadow-none"
              )}
            >
              {workspaces.map((ws) => {
                const wsIsTeam = ws.kind === "team";
                const wsLabel = wsIsTeam
                  ? (ws.orgName ?? ws.name)
                  : ws.kind === "guest"
                    ? ws.name || messages.workspace_personal_label()
                    : messages.workspace_personal_label();
                const selected = ws.id === current?.id;
                return (
                  <MenuItem
                    id={`ws-${ws.id}`}
                    key={ws.id}
                    onAction={() => handleSelectWorkspace(ws)}
                    shortcut={
                      selected ? (
                        <CheckIcon className="size-4" />
                      ) : wsIsTeam ? (
                        <Badge color="gray" size="sm">
                          {messages.workspace_team_badge()}
                        </Badge>
                      ) : undefined
                    }
                    textValue={wsLabel}
                  >
                    {wsLabel}
                  </MenuItem>
                );
              })}
              <MenuSeparator />
              <MenuItem
                id="create-team-workspace"
                onAction={() => {
                  setMenuOpen(false);
                  onCreateTeam();
                }}
              >
                {messages.workspace_create_team()}
              </MenuItem>
            </Menu>
            {invitations.length > 0 ? (
              <div
                className="mt-1 border-t border-secondary px-2 py-2"
                data-testid="sidebar-workspace-invitations"
              >
                <p className="mb-1.5 text-xs font-medium text-tertiary">
                  {messages.workspace_invitation_section()}
                </p>
                <div className="flex flex-col gap-2">
                  {invitations.map((inv) => {
                    const busy = busyBindingId === inv.bindingId;
                    return (
                      <div
                        className="flex flex-col gap-1.5 rounded-lg bg-secondary/50 p-2"
                        key={`${inv.bindingId}:${inv.bindingVersion}`}
                      >
                        <div className="text-xs font-medium text-primary">
                          {messages.workspace_invitation_title({
                            orgName: inv.orgName,
                          })}
                        </div>
                        <div className="text-xs text-tertiary">
                          {messages.workspace_invitation_body({
                            orgName: inv.orgName,
                            email: inv.commaEmail,
                          })}
                        </div>
                        {inv.invitedByName || inv.invitedByEmail ? (
                          <div
                            className="truncate text-xs text-tertiary"
                            title={inv.invitedByEmail ?? undefined}
                          >
                            {messages.workspace_invitation_invited_by({
                              inviter:
                                inv.invitedByName && inv.invitedByEmail
                                  ? `${inv.invitedByName} (${inv.invitedByEmail})`
                                  : (inv.invitedByName ?? inv.invitedByEmail ?? ""),
                            })}
                          </div>
                        ) : null}
                        <div className="flex items-center justify-end gap-1.5 pt-0.5">
                          <Button
                            hierarchy="tertiary-gray"
                            isDisabled={busy}
                            onPress={() => void handleInvitation(inv, "decline")}
                            size="xs"
                          >
                            {messages.workspace_invitation_decline()}
                          </Button>
                          <Button
                            hierarchy="primary"
                            isDisabled={busy}
                            onPress={() => void handleInvitation(inv, "accept")}
                            size="xs"
                          >
                            {messages.workspace_invitation_accept()}
                          </Button>
                        </div>
                      </div>
                    );
                  })}
                </div>
              </div>
            ) : null}
          </div>
        </MenuPopover>
      </MenuTrigger>
    </div>
  );
}

// The account's item at the foot of the rail opens its menu: Settings (a modal over the current surface, so the route
// the user is working on stays), the accounts signed in on this device to switch between and adding another, and
// signing out.
function SidebarSettingsItem({ onCreateTeam }: { onCreateTeam?: () => void }) {
  const messages = useCommaMessages();
  const auth = useCommaAuth();
  const avatarUrl = useProfileAvatarUrl(auth.avatarRevision);
  const { open, openSettings } = useCommaSettingsOverlay();
  const iconRef = useRef<HTMLSpanElement>(null);
  const [menuOpen, setMenuOpen] = useState(false);
  const others = auth.otherAccounts;
  const label = messages.nav_account_menu();
  // Settings' own shortcut, as the person bound it: a chord reads as one run of keys, a sequence key by key.
  const settingsBinding = useAppShortcutBinding("go-settings");
  const settingsKeys = appKeybindingKeycaps(settingsBinding).join(
    settingsBinding?.kind === "sequence" ? " " : ""
  );

  return (
    <MenuTrigger isOpen={menuOpen} onOpenChange={setMenuOpen}>
      <SidebarItemTooltip isDisabled={menuOpen} label={label} triggerRef={iconRef}>
        <LeftRailItemControl
          item={{
            className: cx(
              "comma-sidebar-link",
              (open || menuOpen) && "comma-sidebar-link-active"
            ),
            hideLabel: true,
            icon: (
              <span aria-hidden="true" className="flex">
                <UserAvatar
                  displayName={auth.userDisplayName}
                  email={auth.userEmail}
                  size="sm"
                  {...(avatarUrl ? { avatarUrl } : {})}
                />
              </span>
            ),
            iconRef,
            id: "settings",
            label,
            selected: open || menuOpen,
          }}
        />
      </SidebarItemTooltip>
      <MenuPopover placement="right bottom">
        <Menu aria-label={label} className={cx(menuCompactClasses, "min-w-56")}>
          <MenuItem
            id="settings"
            onAction={openSettings}
            {...(settingsKeys ? { shortcut: settingsKeys } : {})}
          >
            {messages.nav_settings()}
          </MenuItem>
          {onCreateTeam ? (
            <MenuItem id="create-team-workspace" onAction={onCreateTeam}>
              {messages.workspace_create_team()}
            </MenuItem>
          ) : null}
          <MenuSeparator />
          {others ? (
            <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
              <MenuItem
                id="switch-account"
                shortcut={<ChevronRightSmallIcon className="size-4" />}
              >
                {messages.nav_switch_account()}
              </MenuItem>
              <MenuPopover offset={0} placement="right bottom">
                <Menu
                  aria-label={messages.nav_switch_account()}
                  className={cx(menuCompactClasses, "min-w-64")}
                  data-testid="sidebar-account-switcher"
                >
                  <MenuItem
                    icon={
                      <UserAvatar
                        displayName={auth.userDisplayName}
                        email={auth.userEmail}
                        size="xs"
                        {...(avatarUrl ? { avatarUrl } : {})}
                      />
                    }
                    id="current-account"
                    shortcut={<CheckIcon className="size-4" />}
                    textValue={auth.userEmail}
                  >
                    {auth.userEmail}
                  </MenuItem>
                  {others.list.map((account) => (
                    <MenuItem
                      icon={<UserAvatar email={account.email} size="xs" />}
                      id={`account-${account.userId}`}
                      key={account.userId}
                      onAction={() =>
                        void others
                          .switchTo(account.userId)
                          .catch(() =>
                            toast.error(messages.settings_switch_account_failed())
                          )
                      }
                      textValue={account.email}
                    >
                      {account.email}
                    </MenuItem>
                  ))}
                  <MenuSeparator />
                  <MenuItem
                    id="add-account"
                    onAction={() =>
                      void others
                        .add()
                        .catch(() =>
                          toast.error(messages.settings_add_account_failed())
                        )
                    }
                  >
                    {messages.nav_add_account()}
                  </MenuItem>
                </Menu>
              </MenuPopover>
            </SubmenuTrigger>
          ) : null}
          <MenuItem id="sign-out" onAction={auth.signOut}>
            {messages.nav_sign_out()}
          </MenuItem>
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}

function HomeSidebarNavLink({
  item,
  tooltipDisabled,
}: {
  item: SidebarItem;
  tooltipDisabled: boolean;
}) {
  const active = useLocation({ select: (location) => location.pathname === "/" });
  const { open: settingsOpen } = useCommaSettingsOverlay();
  const onboardingAhead = useOnboardingAhead();
  const unread = useHomeTabUnread(active && !settingsOpen && !onboardingAhead);
  const inCall = useDesktopCall() !== null;
  return (
    <SidebarNavLink
      badge={unread && !inCall}
      call={inCall}
      item={item}
      tooltipDisabled={tooltipDisabled}
    />
  );
}

function SidebarNavLink({
  badge = false,
  call = false,
  item,
  tooltipDisabled,
}: {
  badge?: boolean;
  /** A call to the Router is up (Home's): a green receiver on the icon. */
  call?: boolean;
  item: SidebarItem;
  tooltipDisabled: boolean;
}) {
  // A link reads only whether it is current, so a page switch re-renders the
  // two links it moves between, not every link in the rail. A press reads the
  // location when it happens.
  const active = useLocation({
    select: (location) =>
      location.pathname === item.to ||
      (item.to !== "/" &&
        item.to !== "/tasks" &&
        location.pathname.startsWith(`${item.to}/`)),
  });
  const router = useRouter();
  const messages = useCommaMessages();
  const navigate = useNavigate();
  const label = {
    home: messages.nav_home(),
    inbox: messages.nav_inbox(),
    people: messages.nav_people(),
    drive: messages.nav_drive(),
    tasks: messages.nav_tasks(),
    apps: messages.nav_apps(),
    plugins: messages.nav_plugins(),
  }[item.id];
  const tooltipLabel = {
    home: messages.nav_go_home(),
    inbox: messages.nav_go_inbox(),
    people: messages.nav_go_people(),
    drive: messages.nav_go_drive(),
    tasks: messages.nav_go_tasks(),
    apps: messages.nav_go_apps(),
    plugins: messages.nav_go_plugins(),
  }[item.id];
  const iconRef = useRef<HTMLSpanElement>(null);

  return (
    <SidebarItemTooltip
      isDisabled={tooltipDisabled}
      label={tooltipLabel}
      {...(item.shortcutId ? { shortcutId: item.shortcutId } : {})}
      triggerRef={iconRef}
    >
      <LeftRailItemControl
        item={{
          badge,
          className: cx("comma-sidebar-link", active && "comma-sidebar-link-active"),
          href: item.to === "/" ? "#/" : `#${item.to}`,
          icon: call ? (
            <span className="relative flex" data-testid="sidebar-home-call">
              <AppIcon
                className="comma-sidebar-icon"
                filled={active}
                name={item.icon}
              />
              <span aria-hidden className="comma-sidebar-call-badge">
                <CallIcon />
              </span>
            </span>
          ) : (
            <AppIcon className="comma-sidebar-icon" filled={active} name={item.icon} />
          ),
          iconRef,
          id: item.to,
          label,
          onPress: () => {
            if (router.state.location.pathname === item.to) return;
            void navigate({ to: item.to });
          },
          selected: active,
        }}
      />
    </SidebarItemTooltip>
  );
}

// The row spans the rail's full width while only its centred icon slot is
// painted, so the bubble anchors on that slot: a row-anchored tooltip would
// open a rail's worth of empty space away from the glyph the pointer is on.
function SidebarItemTooltip({
  children,
  isDisabled = false,
  label,
  shortcutId,
  triggerRef,
}: {
  children: ReactElement;
  isDisabled?: boolean;
  label: string;
  shortcutId?: AppShortcutId;
  triggerRef: RefObject<HTMLSpanElement | null>;
}) {
  const bound = useAppShortcutBinding(shortcutId ?? "go-settings");
  const shortcut = shortcutId ? bound : null;
  return (
    <Tooltip
      content={label}
      isDisabled={isDisabled}
      placement="right"
      triggerRef={triggerRef}
      {...(shortcut ? { shortcut: appKeybindingKeycaps(shortcut) } : {})}
    >
      {children}
    </Tooltip>
  );
}

/**
 * The rail reads the client core's list (the account's: the core keeps one per
 * account), so the Inbox tab can show unread without asking for it again.
 */
function useInboxTabUnread() {
  const items = useProductInboxSnapshot()?.items;
  const deletedMarks = useInboxDeletedMarks();
  const unreadMarks = useInboxUnreadMarks();
  const seenMarks = useTaskReviewSeenMarks();
  // A request waiting for the owner carries the attention dot until answered.
  const waitingRequests = useInboxRequestRows().length;
  useRefreshRequestsOnReturn();
  useRequestArrivalToasts();
  return (
    waitingRequests > 0 ||
    inboxHasUnread(items ?? [], seenMarks, unreadMarks, deletedMarks)
  );
}
