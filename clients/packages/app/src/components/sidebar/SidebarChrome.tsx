import { useCall, useTopic } from "@comma/core-client";
import {
  getWorkspaceCapabilities,
  workspaceLabel,
  type CreatedTeamWorkspace,
  type TeamWorkspaceInvitation,
  type WorkspaceSummary,
} from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { Avatar } from "@comma/ui/components/avatar";
import { Dialog } from "@comma/ui/components/dialog";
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
import {
  blue,
  blueLight,
  cyan,
  fuchsia,
  green,
  indigo,
  motionDuration,
  orangeDark,
  pink,
  purple,
  rose,
  teal,
  violet,
} from "@comma/ui/tokens";
import { Tooltip } from "@comma/ui/components/tooltip";
import { appKeybindingKeycaps } from "@comma/ui/components/settings-shortcut";
import { cx } from "@comma/ui/components/utils";
import {
  LeftRailItemControl,
  leftRailNavClassName,
} from "@comma/ui/components/left-rail";
import { useLocation, useNavigate, useRouter } from "@tanstack/react-router";
import { Header, MenuSection } from "react-aria-components";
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
import { useAvatarUrl, useProfileAvatarUrl } from "../useProfileAvatarUrl";
import { useCommaSettingsOverlay } from "../settingsOverlay";
import { useAppShortcutBinding } from "../shortcuts/commaAppShortcuts";
import type { AppShortcutId } from "../shortcuts/appShortcutRegistry";
import { useTaskReviewSeenMarks } from "../tasks/taskReviewAttention";
import { teamCategoryIds } from "../team-settings/teamSettingsPrimitives";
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
  // Creating a Team Workspace starts from the account menu's workspace list; a guest has none.
  const [creatingTeam, setCreatingTeam] = useState(false);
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
      <SidebarAccountMenu {...(!isGuest ? { onCreateTeam: openCreateTeam } : {})} />
      {creatingTeam ? (
        <CreateTeamWorkspaceDialog
          onClose={() => setCreatingTeam(false)}
          onCreated={teamCreated}
        />
      ) : null}
    </div>
  );
}

// The colours a team workspace without an icon takes by its name, as Linear's do: saturated, under white initials.
const workspaceTints = [
  blue[500],
  indigo[500],
  violet[500],
  purple[500],
  fuchsia[500],
  pink[500],
  rose[500],
  orangeDark[500],
  green[600],
  teal[600],
  cyan[600],
  blueLight[600],
] as const;

// A face in a menu row is 20 px, its row's icon slot sized to it, so the label sits the row's own gap away.
const menuFaceClasses = "[&>img]:size-5 [&>span]:size-5";
const menuFaceRowClasses = "[&_[data-slot=menu-item-icon]]:size-5";

/** The same colour for the same name on every device. */
function workspaceTint(name: string): string {
  let hash = 0;
  for (const char of name) hash = (Math.imul(hash, 31) + char.codePointAt(0)!) >>> 0;
  return workspaceTints[hash % workspaceTints.length]!;
}

/**
 * A workspace's face: the person's own avatar for their personal workspace; a team's on a rounded square, its icon
 * where it has one (Settings › Team Workspace › General), else its initials in white on a colour taken from its name.
 */
function WorkspaceAvatar({
  workspace,
  size,
}: {
  workspace: WorkspaceSummary | null;
  /** `compact`: in a menu row (20 px); `sm`: on the rail. */
  size: "compact" | "sm";
}) {
  const auth = useCommaAuth();
  const avatarUrl = useProfileAvatarUrl(auth.avatarRevision);
  const team = workspace?.kind === "team" ? workspace : null;
  const iconUrl = useAvatarUrl(
    team?.orgIconHash
      ? { source: "org-icon", workspace: team.id, revision: team.orgIconHash }
      : undefined
  );
  if (workspace && workspace.kind !== "standard") {
    const name = workspace.orgName || workspace.name;
    return (
      <Avatar
        alt={name}
        name={name}
        shape="square"
        size={size === "compact" ? "xs" : "sm"}
        {...(size === "compact" ? { className: menuFaceClasses } : {})}
        {...(iconUrl ? { src: iconUrl } : {})}
        {...(team ? { tint: workspaceTint(name) } : {})}
      />
    );
  }
  return (
    <UserAvatar
      displayName={auth.userDisplayName}
      email={auth.userEmail}
      size={size}
      {...(avatarUrl ? { avatarUrl } : {})}
    />
  );
}

function isWorkspaceDetailPath(pathname: string): boolean {
  return (
    pathname.startsWith("/tasks/") ||
    pathname.startsWith("/chat/") ||
    pathname.startsWith("/apps/") ||
    pathname.startsWith("/drive/")
  );
}

const menuSectionHeaderClassName =
  "mx-sm truncate px-md pt-sm pb-xs text-xs font-medium text-quaternary";

/**
 * The account's item at the foot of the rail opens its one menu: Settings (a modal over the current surface, so the
 * route the user is working on stays) and, in a team's workspace, its members; then `Switch workspace` — each
 * workspace of this account under its email, invitations to join others, and under Account the other accounts signed
 * in on this device, creating a workspace and adding an account; then signing out. Its face is the workspace the app
 * works in: the person's avatar in their own, the organization's tile in a team's.
 */
function SidebarAccountMenu({ onCreateTeam }: { onCreateTeam?: () => void }) {
  const messages = useCommaMessages();
  const auth = useCommaAuth();
  const call = useCall();
  const router = useRouter();
  const selectWorkspace = useSelectWorkspace();
  const { open, openSettings } = useCommaSettingsOverlay();
  const iconRef = useRef<HTMLSpanElement>(null);
  const [menuOpen, setMenuOpen] = useState(false);
  const [busyBindingId, setBusyBindingId] = useState<string | null>(null);
  /** The invitation whose details are open, chosen from the menu. */
  const [reviewing, setReviewing] = useState<TeamWorkspaceInvitation | null>(null);
  const personal = messages.workspace_personal_label();
  // A guest Session has only its Router chat: no workspace to switch to, create or be invited to.
  const teamCapable = onCreateTeam !== undefined;
  const active = useActiveWorkspace(teamCapable)?.workspace ?? null;
  const workspacesValue = useWorkspaces(teamCapable);
  const invitationsValue = useTopic(
    teamCapable ? { topic: "teamWorkspaceInvitations" } : null
  ).value;
  const workspaces = teamCapable ? (workspacesValue?.workspaces ?? []) : [];
  const invitations = teamCapable ? (invitationsValue?.invitations ?? []) : [];
  const others = auth.otherAccounts;
  const label = messages.nav_account_menu();
  // Settings' own shortcut, as the person bound it: a chord reads as one run of keys, a sequence key by key.
  const settingsBinding = useAppShortcutBinding("go-settings");
  const settingsKeys = appKeybindingKeycaps(settingsBinding).join(
    settingsBinding?.kind === "sequence" ? " " : ""
  );

  useEffect(() => {
    if (!teamCapable || typeof window === "undefined") return;
    const onFocus = () => {
      void call("teamWorkspaceInvitations.refresh", { minIntervalMs: 30_000 }).catch(
        () => undefined
      );
    };
    window.addEventListener("focus", onFocus);
    return () => window.removeEventListener("focus", onFocus);
  }, [call, teamCapable]);

  const current = teamCapable
    ? (workspaces.find((w) => w.id === active?.id) ?? active ?? workspaces[0] ?? null)
    : null;
  // Inviting and managing is an owner's or an admin's; a member's Members page only lists. A server before roles sends
  // none, and the page itself still decides what it offers.
  const manageMembers =
    current !== null &&
    getWorkspaceCapabilities(current).has("orgSettings") &&
    current.orgRole !== "member";
  // The tooltip names the workspace the app works in once there is more than one to tell apart.
  const tooltip =
    current && (workspaces.length >= 2 || current.kind === "team")
      ? messages.workspace_labeled({
          workspace: workspaceLabel(current, personal),
          text: label,
        })
      : label;

  const handleSelectWorkspace = (target: WorkspaceSummary) => {
    setMenuOpen(false);
    if (target.id === current?.id) return;
    // Read when chosen, so a page switch does not render the menu again.
    const location = router.state.location;
    const detail = isWorkspaceDetailPath(location.pathname);
    if (
      detail ||
      Boolean((location.search as Record<string, unknown> | undefined)?.workspace)
    ) {
      void router.navigate({
        to: detail ? "/" : location.pathname,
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
    let done = false;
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
          if (isWorkspaceDetailPath(router.state.location.pathname)) {
            void router.navigate({ to: "/" });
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
      done = true;
    } catch {
      toast.error(messages.workspace_invitation_failed());
    } finally {
      setBusyBindingId(null);
    }
    // Answered, the details close; a failure keeps them open to try again.
    if (done) setReviewing(null);
  };

  const reviewingBusy = reviewing !== null && busyBindingId === reviewing.bindingId;
  const switcher = teamCapable || others !== undefined;

  return (
    <>
      <MenuTrigger isOpen={menuOpen} onOpenChange={setMenuOpen}>
        <SidebarItemTooltip isDisabled={menuOpen} label={tooltip} triggerRef={iconRef}>
          <LeftRailItemControl
            item={{
              badge: invitations.length > 0,
              className: cx(
                "comma-sidebar-link",
                (open || menuOpen) && "comma-sidebar-link-active"
              ),
              hideLabel: true,
              icon: (
                <span aria-hidden="true" className="flex">
                  <WorkspaceAvatar size="sm" workspace={current} />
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
              onAction={() => openSettings()}
              {...(settingsKeys ? { shortcut: settingsKeys } : {})}
            >
              {messages.nav_settings()}
            </MenuItem>
            {manageMembers ? (
              <MenuItem
                id="manage-members"
                // The modal opens on the team's Members over the page the person is on.
                onAction={() => openSettings(teamCategoryIds.members)}
              >
                {messages.nav_manage_members()}
              </MenuItem>
            ) : null}
            <MenuSeparator />
            {switcher ? (
              <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
                <MenuItem
                  id="switch-workspace"
                  // The rail's invitation dot, again on the row that leads to the invitations.
                  {...(invitations.length > 0
                    ? {
                        note: (
                          <span data-testid="switch-workspace-invitations">
                            <span
                              aria-hidden="true"
                              className="inline-block size-[7.2px] rounded-full bg-utility-brand-400"
                            />
                            <span className="sr-only">
                              {messages.workspace_invitation_section()}
                            </span>
                          </span>
                        ),
                      }
                    : {})}
                  shortcut={<ChevronRightSmallIcon className="size-4" />}
                  textValue={messages.nav_workspace_switcher()}
                >
                  {messages.nav_workspace_switcher()}
                </MenuItem>
                <MenuPopover offset={0} placement="right bottom">
                  <Menu
                    aria-label={messages.nav_workspace_switcher()}
                    className={cx(menuCompactClasses, "min-w-64 max-w-80")}
                    data-testid="sidebar-workspace-switcher"
                  >
                    {teamCapable ? (
                      <MenuSection aria-label={auth.userEmail}>
                        <Header className={menuSectionHeaderClassName}>
                          {auth.userEmail}
                        </Header>
                        {(workspaces.length > 0
                          ? workspaces
                          : current
                            ? [current]
                            : []
                        ).map((ws) => {
                          const wsLabel = workspaceLabel(ws, personal);
                          return (
                            <MenuItem
                              contentClassName={menuFaceRowClasses}
                              icon={<WorkspaceAvatar size="compact" workspace={ws} />}
                              id={`ws-${ws.id}`}
                              key={ws.id}
                              onAction={() => handleSelectWorkspace(ws)}
                              {...(ws.id === current?.id
                                ? { shortcut: <CheckIcon className="size-4" /> }
                                : {})}
                              textValue={wsLabel}
                            >
                              {wsLabel}
                            </MenuItem>
                          );
                        })}
                      </MenuSection>
                    ) : null}
                    {invitations.length > 0 ? (
                      <MenuSection aria-label={messages.workspace_invitation_section()}>
                        <Header className={menuSectionHeaderClassName}>
                          {messages.workspace_invitation_section()}
                        </Header>
                        {invitations.map((inv) => {
                          const title = messages.workspace_invitation_title({
                            orgName: inv.orgName,
                          });
                          const inviter = inv.invitedByName ?? inv.invitedByEmail;
                          return (
                            <MenuItem
                              icon={
                                <Avatar
                                  className={menuFaceClasses}
                                  name={inv.orgName}
                                  shape="square"
                                  size="xs"
                                  tint={workspaceTint(inv.orgName)}
                                />
                              }
                              contentClassName={menuFaceRowClasses}
                              id={`invitation-${inv.bindingId}`}
                              key={`${inv.bindingId}:${inv.bindingVersion}`}
                              onAction={() => {
                                setMenuOpen(false);
                                setReviewing(inv);
                              }}
                              textValue={title}
                            >
                              <span className="flex min-w-0 flex-col">
                                <span className="truncate">{title}</span>
                                {inviter ? (
                                  <span
                                    className="truncate text-xs font-regular text-tertiary"
                                    title={inv.invitedByEmail ?? undefined}
                                  >
                                    {messages.workspace_invitation_invited_by({
                                      inviter,
                                    })}
                                  </span>
                                ) : null}
                              </span>
                            </MenuItem>
                          );
                        })}
                      </MenuSection>
                    ) : null}
                    <MenuSection aria-label={label}>
                      <Header className={menuSectionHeaderClassName}>{label}</Header>
                      {(others?.list ?? []).map((account) => (
                        <MenuItem
                          contentClassName={menuFaceRowClasses}
                          icon={<UserAvatar email={account.email} size="compact" />}
                          id={`account-${account.userId}`}
                          key={account.userId}
                          onAction={() =>
                            void others
                              ?.switchTo(account.userId)
                              .catch(() =>
                                toast.error(messages.settings_switch_account_failed())
                              )
                          }
                          textValue={account.email}
                        >
                          {account.email}
                        </MenuItem>
                      ))}
                      {onCreateTeam ? (
                        <MenuItem
                          id="create-team-workspace"
                          onAction={() => {
                            setMenuOpen(false);
                            onCreateTeam();
                          }}
                        >
                          {messages.workspace_create_team()}
                        </MenuItem>
                      ) : null}
                      {others ? (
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
                      ) : null}
                    </MenuSection>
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
      {reviewing ? (
        <Dialog
          isOpen
          isDismissable={!reviewingBusy}
          onOpenChange={(isOpen) => {
            if (!isOpen) setReviewing(null);
          }}
          title={messages.workspace_invitation_dialog_title()}
          description={messages.workspace_invitation_body({
            orgName: reviewing.orgName,
            email: reviewing.commaEmail,
          })}
          actions={[
            {
              label: messages.workspace_invitation_decline(),
              hierarchy: "secondary-gray",
              disabled: reviewingBusy,
              onPress: () => void handleInvitation(reviewing, "decline"),
            },
            {
              label: messages.workspace_invitation_accept(),
              hierarchy: "primary",
              disabled: reviewingBusy,
              onPress: () => void handleInvitation(reviewing, "accept"),
            },
          ]}
        >
          {reviewing.invitedByName || reviewing.invitedByEmail ? (
            <p className="text-sm text-tertiary">
              {messages.workspace_invitation_invited_by({
                inviter:
                  reviewing.invitedByName && reviewing.invitedByEmail
                    ? `${reviewing.invitedByName} (${reviewing.invitedByEmail})`
                    : (reviewing.invitedByName ?? reviewing.invitedByEmail ?? ""),
              })}
            </p>
          ) : null}
        </Dialog>
      ) : null}
    </>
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
