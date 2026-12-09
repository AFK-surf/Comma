import { LocalComputeLoginEntry } from "./LocalComputeLoginEntry";
import { PluginNotices } from "./plugins/pluginInstall";
import { useCommaMessages } from "@comma/i18n/react";
import {
  Outlet,
  useMatches,
  useNavigate,
  useRouterState,
} from "@tanstack/react-router";
import { getNativeBridge, type NativeInfo } from "@comma/native-bridge";
import {
  ChatPanelVideoPictureInPictureProvider,
  ChatPanelVideoSurfaceProvider,
} from "@comma/ui/components/chat-panel";
import {
  OverlayBoundaryProvider,
  OverlayPortalProvider,
} from "@comma/ui/components/portal";
import { Toaster } from "@comma/ui/components/toast";
import {
  Suspense,
  useCallback,
  lazy,
  useContext,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { scrubLegacyRendererAuthMetadata } from "../apiBaseUrl";
import { AutomaticUpdates } from "./AutomaticUpdates";
import { NativeInfoContext } from "./nativeInfoContext";
import { DesktopAppPromptHost, needsDesktopApp } from "./DesktopAppPrompt";
import { AppSettingsRoute } from "./AppSettingsRoute";
import { CommaAuthGate, useCommaAuth } from "./AuthGate";
import { useCommaWindowTransparencyTarget } from "./commaAppearance";
import { finishHiddenSurfaceMotion } from "./commaSurfaceMotion";
import { useSelectionAsideWhilePaused } from "./commaSurfacePause";
import { WindowBar } from "./WindowBar";
import { MiniAppFrameKeeper } from "./apps/MiniAppFrame";
import { ChatConsumerBoundary, ChatSessionProvider } from "./chat/ChatProvider";
import { RouterIdentityProvider } from "./router-identity/RouterIdentityProvider";
import { HomeConversationTargetBootstrap } from "./chat/HomeConversationTargetBootstrap";
import { HomeRoute } from "./RouteScreens";
import { RecommendationMockDebugSettingsRoute } from "../devtools/recommendation-mock/RecommendationMockDebugSettingsRoute";
import { ChatSidebar } from "./chat-sidebar/ChatSidebar";
import {
  ChatSidebarProvider,
  useChatSidebarActions,
  useChatSidebarOpen,
} from "./chat-sidebar/ChatSidebarContext";
import { CommaSidebarPanel } from "./sidebar/SidebarPanel";
import { CommaSidebarProvider, useCommaSidebar } from "./sidebar/SidebarContext";
import {
  CommaSettingsOverlayProvider,
  useCommaSettingsOverlay,
} from "./settingsOverlay";
import {
  chatSidebarMaxWidthForFrame,
  commaDefaultPrimaryContentMinWidth,
  commaSidebarRailWidth,
  railFitsFrame,
} from "./shellGeometry";
import { isHomePath, showsProductRouteOutlet } from "./productShellPaths";
import { useFloatingLayoutEnabled } from "./home/floatingLayoutPreference";
import { FloatingRouterChatHost } from "./router-floating/FloatingRouterChat";
import { RouterChatFloatingProvider } from "./router-floating/RouterChatFloatingContext";
import { NotificationsPopover } from "./notifications/NotificationsPopover";
import { NotificationsPopoverProvider } from "./notifications/NotificationsPopoverContext";
import {
  isWindowResizing,
  subscribeWindowResizing,
  useWindowResizingFlag,
} from "./shellResizeSettle";
import { SidebarChrome } from "./sidebar/SidebarChrome";
import {
  CommandPaletteProvider,
  useProvideCommandPaletteFilePreview,
} from "./search/CommandPaletteContext";
import { NewTaskDialogProvider } from "./tasks/station/NewTaskDialogContext";
import { PersonalMeetingJoinProvider } from "./meetings/PersonalMeetingJoinContext";
import {
  CommaCenterStatusOwner,
  CommaCenterStatusProvider,
} from "./sidebar/CommaCenterStatusContext";
import { AppProductShortcutListener } from "./shortcuts/useAppShortcutListener";
import { MeetingRecorderHost } from "./MeetingRecorderHost";
import { UpcomingMeetingReminderHost } from "./meetings/UpcomingMeetingReminderHost";
import { DesktopCallAudio } from "./voice/DesktopCall";
import { NotchTaskSync } from "./tasks/NotchTaskSync";
import { TaskStepsProvider } from "./tasks/taskSteps";
import { InboxFiltersProvider } from "./inbox/filters/InboxFiltersState";
import { MessageNotificationSync } from "./notifications/MessageNotificationSync";
import { AirDropToasts } from "./airdrop/AirDropToasts";
import { NearbyInvites } from "./nearby/NearbyInvites";
import { CommaConnectorRuntimeOwner } from "./useCommaConnectorScope";
import { OnboardingHost } from "./onboarding/OnboardingHost";
import { WebIntroCard } from "./web-intro/WebIntroCard";
import { LegacyActiveWorkspace, useActiveWorkspace } from "./activeWorkspace";
import { LostWorkspaceDialog } from "./LostWorkspaceDialog";
import { ScreenWindowHost } from "./remote-screen/ScreenWindowHost";

declare const COMMA_DEFINED_BUILD_FLAVOR: string | undefined;

export function settingsRouteComponentForBuildFlavor(buildFlavor: string | undefined) {
  return buildFlavor === "dev"
    ? RecommendationMockDebugSettingsRoute
    : AppSettingsRoute;
}

// Vite replaces this value at build time. Prod/staging builds therefore drop
// the Debug wrapper and its mock-only API/UI dependency graph.
const SettingsRouteComponent =
  typeof COMMA_DEFINED_BUILD_FLAVOR !== "undefined" &&
  COMMA_DEFINED_BUILD_FLAVOR === "dev"
    ? RecommendationMockDebugSettingsRoute
    : AppSettingsRoute;

const CommaNavTraceRoot = import.meta.env.DEV
  ? lazy(() =>
      import("../devtools/CommaNavTraceRoot").then((module) => ({
        default: module.CommaNavTraceRoot,
      }))
    )
  : null;

const DevLayoutInspector = import.meta.env.DEV
  ? lazy(() =>
      import("@comma/layout-inspector").then((module) => ({
        default: module.LayoutInspector,
      }))
    )
  : null;

// Root layout: resolve native info once and expose it. The route hierarchy
// decides workbench vs the authenticated product session. Settings is a
// location of that session, not a competing layout.
export function CommaRootLayout() {
  const nativeInfo = useNativeInfo();

  useEffect(() => {
    scrubLegacyRendererAuthMetadata();
  }, []);

  return (
    <NativeInfoContext.Provider value={nativeInfo}>
      <AutomaticUpdates />
      <Outlet />
      {/* Toasts are renderer-local: one stack per window, anchored to this
          window's own bottom-right corner. A sibling of the shell rather than a
          child of it, so `position: fixed` resolves against the viewport and no
          `overflow: hidden` ancestor can clip the card or its shadow. */}
      <Toaster />
      <DesktopAppPromptHost />
      {CommaNavTraceRoot ? (
        <Suspense fallback={null}>
          <CommaNavTraceRoot />
        </Suspense>
      ) : null}
      {DevLayoutInspector ? (
        <Suspense fallback={null}>
          <DevLayoutInspector />
        </Suspense>
      ) : null}
    </NativeInfoContext.Provider>
  );
}

// Pathless authenticated session: one AuthGate, one chat-session owner, one
// Outlet. The Outlet always renders the product route host; Settings is a
// location inside that host, never a sibling match that tears an
// already-committed Home down (that remounts Home and flashes the empty
// Home starter).
export function CommaAuthenticatedLayout() {
  return (
    <CommaAuthGate localManagementEntry={<LocalComputeLoginEntry />}>
      <CommaAuthenticatedSession />
    </CommaAuthGate>
  );
}

function CommaAuthenticatedSession() {
  const { isGuest = false, productLease, sessionSignal } = useCommaAuth();

  return (
    <ChatSessionProvider productLease={productLease} sessionSignal={sessionSignal}>
      <RouterIdentityProvider>
        <LegacyActiveWorkspace />
        {/* Outside the palette, which offers New Task beside its other commands. */}
        <NewTaskDialogProvider>
          <PersonalMeetingJoinProvider>
            <CommandPaletteProvider>
              <CommaCenterStatusProvider>
                <TaskStepsProvider>
                  <InboxFiltersProvider>
                    {/* Someone nearby asked to connect, over AirDrop. */}
                    {isGuest ? null : <NearbyInvites />}
                    <Outlet />
                  </InboxFiltersProvider>
                </TaskStepsProvider>
              </CommaCenterStatusProvider>
            </CommandPaletteProvider>
          </PersonalMeetingJoinProvider>
        </NewTaskDialogProvider>
        <LostWorkspaceDialog />
      </RouterIdentityProvider>
    </ChatSessionProvider>
  );
}

/**
 * The session's owners: one set, in the window that shows the product. A
 * window that shows one app (`AppWindowRoute`) runs none of them: each would
 * follow the running Tasks' Workers again, drive the Notch and the Connector
 * a second time, and hide the Notch when it closes.
 */
function CommaProductSessionOwners() {
  const { isGuest = false } = useCommaAuth();
  const floatingLayoutEnabled = useFloatingLayoutEnabled();

  return (
    <>
      <PluginNotices />
      {/* A guest Session has only its Router chat: no Connector or Tasks
          owners. */}
      {isGuest ? null : <CommaConnectorRuntimeOwner />}
      <ChatConsumerBoundary>
        {isGuest ? null : <NotchTaskSync />}
        <HomeConversationTargetBootstrap
          standDownOnHome={isGuest || !floatingLayoutEnabled}
        />
        <CommaCenterStatusOwner />
      </ChatConsumerBoundary>
    </>
  );
}

const productSessionOwners = <CommaProductSessionOwners />;
const productSessionLayout = <CommaProductSessionLayout />;

// Product session host: the window bar, the icon rail and the content panel.
// Every product location — Settings included — is a surface inside that
// panel. Once Home has been mounted it stays in one React slot while another
// location shows, hidden with `content-visibility: hidden`: the browser keeps
// its layout, scroll and container sizes but skips its style, layout and
// paint, so another page's frames do not pay for it, and showing it again
// restyles only what changed. `visibility` and `inert` are inherited, so
// toggling them restyled every Home element on each page switch. Skipped
// content takes no focus or pointer; the paused marker tells chat image
// observers not to drop preview leases and holds Home's loops paused until it
// shows again (commaSurfacePause.css), and a selection in Home waits outside
// it (commaSurfacePause.ts). Product portals render into the host
// below, outside every chat-consumer boundary.
export function CommaProductLayout() {
  // State, not a ref: an overlay mounted in the host's own commit, such as
  // Settings opened by a `/#/settings` link, finds no host on its first render
  // and renders nothing. The host arriving changes the portal context, which
  // renders every overlay again, memoized ones included. The session layout
  // is one constant element, so the rest of the app does not render for it.
  const [productPortalHost, setProductPortalHost] = useState<HTMLDivElement | null>(
    null
  );
  const getProductPortalHost = useCallback(
    () => productPortalHost,
    [productPortalHost]
  );
  const { isGuest = false, userId } = useCommaAuth();

  return (
    <>
      {productSessionOwners}
      <OverlayPortalProvider getContainer={getProductPortalHost}>
        <div className="h-screen min-h-0 w-full">
          <div data-comma-product-portal-host="" ref={setProductPortalHost} />
          {productSessionLayout}
          {/* First-launch introduction: route-independent, beside the shell and
              outside its content containment, one per signed-in account. The
              desktop app shows the onboarding; the web shows WebIntroCard inside
              CommaProductFrame so it steps clear of the left icon rail. A guest
              Session has only its Router chat, so it has none. */}
          {userId && !isGuest && !needsDesktopApp() ? (
            <OnboardingHost key={userId} userId={userId} />
          ) : null}
        </div>
      </OverlayPortalProvider>
    </>
  );
}

function CommaProductSessionLayout() {
  const nativeInfo = useContext(NativeInfoContext);
  const accountKey = useProductAccountKey();

  return (
    <ChatSidebarProvider>
      {/* Apps that chat cards run stay running across page switches, for this session. */}
      <MiniAppFrameKeeper account={accountKey}>
        <CommaProductLayoutFrame nativeInfo={nativeInfo} />
      </MiniAppFrameKeeper>
      {/* Screens shown in windows of their own, rendered from here into those windows. */}
      <ScreenWindowHost key={accountKey} />
    </ChatSidebarProvider>
  );
}

// The widest content minimum any matched route declares. Only the rail's fit
// and the Chat Sidebar's ceiling depend on it, so each reads it where it is
// used: a page switch that changes it re-renders those two and restyles the
// sidebar, not the whole frame and every element under the shell root.
function usePrimaryContentMinWidth() {
  return useMatches({
    select: (matches) =>
      matches.reduce(
        (minimum, match) =>
          Math.max(
            minimum,
            match.staticData.commaPrimaryContentMinWidth ??
              commaDefaultPrimaryContentMinWidth
          ),
        commaDefaultPrimaryContentMinWidth
      ),
  });
}

function CommaProductLayoutFrame({ nativeInfo }: { nativeInfo: NativeInfo }) {
  // Held as state so the rail-fit observer attaches once the shell exists.
  const [shellElement, setShellElement] = useState<HTMLElement | null>(null);
  // The shell tints the window over its material, by the window transparency.
  const { ref: windowTransparencyRef } = useCommaWindowTransparencyTarget();
  const shellRef = useCallback(
    (element: HTMLElement | null) => {
      setShellElement(element);
      windowTransparencyRef(element);
    },
    [windowTransparencyRef]
  );

  return (
    <main
      className="comma-app-shell flex h-screen min-h-0 w-full min-w-0 bg-window pb-(--comma-window-gutter) pr-(--comma-window-gutter) text-primary"
      data-os={nativeInfo.os}
      data-platform={nativeInfo.platform}
      ref={shellRef}
    >
      <CommaSettingsOverlayProvider>
        <CommaRailFitProvider shellElement={shellElement}>
          <CommaProductFrame />
        </CommaRailFitProvider>
      </CommaSettingsOverlayProvider>
    </main>
  );
}

// Feeds the rail its geometry veto. Lives between the shell and the frame so
// the Chat Sidebar and route subscriptions re-render only this wrapper and the
// rail provider; the frame below is the same element and is not re-rendered.
function CommaRailFitProvider({
  children,
  shellElement,
}: {
  children: ReactNode;
  shellElement: HTMLElement | null;
}) {
  const chatSidebarOpen = useChatSidebarOpen();
  const primaryContentMinWidth = usePrimaryContentMinWidth();
  const railFits = useRailFits({
    chatSidebarOpen,
    primaryContentMinWidth,
    shellElement,
  });

  return (
    <CommaSidebarProvider chatSidebarOpen={chatSidebarOpen} railFits={railFits}>
      {children}
    </CommaSidebarProvider>
  );
}

// Whether the shell's content box (the window frame) holds the rail beside the
// route and an open Chat Sidebar. Observed per frame like the sidebar ceiling,
// but only the boolean reaches React: a resize within one answer re-renders
// nothing.
function useRailFits({
  chatSidebarOpen,
  primaryContentMinWidth,
  shellElement,
}: {
  chatSidebarOpen: boolean;
  primaryContentMinWidth: number;
  shellElement: HTMLElement | null;
}) {
  const [fits, setFits] = useState(true);
  useLayoutEffect(() => {
    if (!shellElement) return undefined;
    const observer = new ResizeObserver(([entry]) => {
      setFits(
        railFitsFrame({
          chatSidebarOpen,
          frameWidth: entry?.contentRect.width ?? 0,
          primaryContentMinWidth,
        })
      );
    });
    observer.observe(shellElement);
    return () => observer.disconnect();
  }, [chatSidebarOpen, primaryContentMinWidth, shellElement]);
  return fits;
}

// The window frame stacks the window bar over a row of the icon rail and the
// content panel. The bar spans the whole frame, so the traffic lights, history
// and search hint never move with anything the row does. Chat consumers sit
// inside keyed boundaries, so a product-lease generation bump remounts them
// without touching the shell chrome around them.
function CommaProductFrame() {
  // Held as state, not a ref: the Chat Sidebar's slot measures this element in
  // a layout effect, and React attaches an ancestor's ref only after its
  // descendants' layout effects have run.
  const [frameElement, setFrameElement] = useState<HTMLDivElement | null>(null);
  const { isGuest = false, userId } = useCommaAuth();
  const floatingLayoutEnabled = useFloatingLayoutEnabled();
  const floatingRouterEnabled = !isGuest && floatingLayoutEnabled;
  const notificationsPopoverEnabled = !isGuest && floatingLayoutEnabled;
  useWindowResizingFlag();
  useProvideCommandPaletteFilePreview(useChatSidebarActions().openFilePreview);

  return (
    <RouterChatFloatingProvider enabled={floatingRouterEnabled}>
      <NotificationsPopoverProvider enabled={notificationsPopoverEnabled}>
        <MessageNotificationSync />
        {/* A guest Session has only its Router chat: no AirDrop owner.
          AirDrop toasts sit inside RouterChatFloatingProvider so accepting an
          AirDrop offer into Comma automatically opens the floating Router. */}
        {isGuest ? null : (
          <ChatConsumerBoundary>
            <AirDropToasts />
          </ChatConsumerBoundary>
        )}
        <div
          className="comma-window-frame relative flex min-h-0 w-full min-w-0 flex-col bg-window"
          ref={setFrameElement}
        >
          <AppProductShortcutListener />
          <ChatConsumerBoundary>
            <WindowBar />
          </ChatConsumerBoundary>
          <div className="comma-window-body flex min-h-0 min-w-0 flex-1">
            <CommaSidebarPanel>
              <SidebarChrome />
            </CommaSidebarPanel>
            <CommaContent
              floatingRouterEnabled={floatingRouterEnabled}
              frameElement={frameElement}
            />
          </div>
          {notificationsPopoverEnabled ? (
            <ChatConsumerBoundary>
              <NotificationsPopover />
            </ChatConsumerBoundary>
          ) : null}
          {userId && !isGuest && needsDesktopApp() ? (
            <WebIntroCard key={userId} userId={userId} />
          ) : null}
        </div>
      </NotificationsPopoverProvider>
    </RouterChatFloatingProvider>
  );
}

function CommaContent({
  floatingRouterEnabled,
  frameElement,
}: {
  floatingRouterEnabled: boolean;
  frameElement: HTMLElement | null;
}) {
  const messages = useCommaMessages();
  const [recorderArea, setRecorderArea] = useState<HTMLDivElement | null>(null);
  const routeOutletRef = useRef<HTMLDivElement | null>(null);
  const setRouteOutlet = useCallback((element: HTMLDivElement | null) => {
    routeOutletRef.current = element;
    setRecorderArea(element);
  }, []);
  const { chatSidebarOpen, collapsed } = useCommaSidebar();
  const navigate = useNavigate();
  const handleConnectApps = useCallback(() => {
    void navigate({ to: "/plugins" });
  }, [navigate]);
  const revealHome = useCallback(() => {
    void navigate({ to: "/" });
  }, [navigate]);
  const pathname = useRouterState({
    select: (state) => state.location.pathname,
  });
  const routeWorkspace = useRouterState({
    select: (state) => {
      const search = state.location.search as { workspace?: unknown };
      return typeof search.workspace === "string" ? search.workspace : undefined;
    },
  });
  const routeDraft = useRouterState({
    select: (state) => {
      const search = state.location.search as { draft?: unknown };
      return typeof search.draft === "string" ? search.draft : undefined;
    },
  });
  // A Raycast link's text says where it was written (`comma://home/compose`, launcherLink.ts in Main).
  const routeDraftEntry = useRouterState({
    select: (state) =>
      (state.location.search as { entry?: unknown }).entry === "raycast"
        ? ("raycast" as const)
        : undefined,
  });
  // Home writes the handed-over text into its composer once, then the URL drops it.
  const takeRouteDraft = useCallback(() => {
    void navigate({
      replace: true,
      search: (search) => ({ ...search, draft: undefined, entry: undefined }),
      to: "/",
    });
  }, [navigate]);
  const accountKey = useProductAccountKey();
  const homeVisible = isHomePath(pathname);
  const { open: settingsOpen } = useCommaSettingsOverlay();
  const { isGuest = false } = useCommaAuth();
  // A guest Session has only Home's Router chat and the app links it opens; other product routes return there.
  const guestRouteBlocked =
    isGuest && showsProductRouteOutlet(pathname) && !pathname.startsWith("/apps/link/");
  const showProductRoute = showsProductRouteOutlet(pathname) && !guestRouteBlocked;
  useEffect(() => {
    if (guestRouteBlocked) void navigate({ replace: true, to: "/" });
  }, [guestRouteBlocked, navigate]);
  // Home is retained once mounted — for the account that mounted it. A
  // signed-in session change drops the previous account's surface, so the
  // next account mounts Home only when it visits it.
  const [homeSurface, setHomeSurface] = useState(() => ({
    accountKey,
    mounted: homeVisible,
    pinnedByRouteWorkspace: routeWorkspace,
    selectedAtPin: undefined as string | undefined,
    workspace: routeWorkspace,
  }));
  // If the user explicitly switches workspaces (e.g. Personal <-> Team) after
  // arriving via an earlier `/?workspace=...` link, drop the pinned workspace
  // override so the floating Router follows the newly selected workspace.
  // Record whichever workspace was already selected when the deep link pinned
  // so an existing selection (e.g. Personal while opening a Team deep link)
  // neither clears the deep link nor oscillates against `?workspace=...`.
  const activeWorkspace = useActiveWorkspace(Boolean(homeSurface.workspace));
  const readySelectedWorkspaceId =
    activeWorkspace?.status === "ready" && activeWorkspace.selected
      ? activeWorkspace.workspace?.id
      : undefined;
  const homeSurfaceRef = useRef<HTMLDivElement | null>(null);
  // A Home hidden mid-transition would keep the main thread at display rate
  // until it shows again (commaSurfaceMotion.ts).
  useEffect(() => {
    if (!homeVisible && homeSurfaceRef.current)
      finishHiddenSurfaceMotion(homeSurfaceRef.current);
  }, [homeVisible]);

  if (
    homeSurface.accountKey !== accountKey ||
    (homeVisible &&
      (!homeSurface.mounted || homeSurface.pinnedByRouteWorkspace !== routeWorkspace))
  ) {
    setHomeSurface({
      accountKey,
      mounted: homeVisible,
      pinnedByRouteWorkspace: routeWorkspace,
      selectedAtPin: undefined,
      workspace: routeWorkspace,
    });
  } else if (homeSurface.workspace && readySelectedWorkspaceId !== undefined) {
    if (homeSurface.selectedAtPin === undefined) {
      setHomeSurface({
        ...homeSurface,
        selectedAtPin: readySelectedWorkspaceId,
      });
    } else if (readySelectedWorkspaceId !== homeSurface.selectedAtPin) {
      setHomeSurface({
        ...homeSurface,
        selectedAtPin: readySelectedWorkspaceId,
        workspace: undefined,
      });
    }
  }
  const homeMounted = homeSurface.mounted;
  useSelectionAsideWhilePaused(homeSurfaceRef, homeMounted && !homeVisible);

  return (
    <section
      aria-label={messages.shell_content()}
      className="comma-content comma-content-split relative flex min-h-0 min-w-0 flex-1"
      data-chat-sidebar-open={chatSidebarOpen ? "true" : "false"}
      data-sidebar-collapsed={collapsed ? "true" : "false"}
    >
      {/* A playing video keeps playing in a floating window, held in the route
          area like the recorder: native browser views paint above the DOM. */}
      <ChatPanelVideoPictureInPictureProvider containment={recorderArea}>
        <div
          className="comma-route-outlet relative flex min-h-0 min-w-0 flex-1 overflow-clip bg-main-panel-bg"
          data-floating-router={floatingRouterEnabled ? "true" : undefined}
          ref={setRouteOutlet}
          data-testid="comma-route-outlet"
        >
          <OverlayBoundaryProvider boundaryRef={routeOutletRef}>
            <ChatConsumerBoundary>
              {homeMounted ? (
                <div
                  aria-hidden={homeVisible ? undefined : true}
                  className="absolute inset-0 flex min-h-0 min-w-0"
                  data-comma-surface-paused={homeVisible ? undefined : "true"}
                  ref={homeSurfaceRef}
                  style={homeVisible ? undefined : { contentVisibility: "hidden" }}
                >
                  <ChatPanelVideoSurfaceProvider
                    reveal={revealHome}
                    visible={homeVisible}
                  >
                    <HomeRoute
                      workspaceId={homeSurface.workspace}
                      onConnectApps={handleConnectApps}
                      onRequestedDraftTaken={
                        floatingRouterEnabled ? undefined : takeRouteDraft
                      }
                      requestedDraft={
                        !floatingRouterEnabled && homeVisible ? routeDraft : undefined
                      }
                      requestedDraftEntry={
                        floatingRouterEnabled ? undefined : routeDraftEntry
                      }
                      surfaceActive={homeVisible}
                    />
                  </ChatPanelVideoSurfaceProvider>
                </div>
              ) : null}
              {showProductRoute ? (
                <div className="relative z-[1] flex min-h-0 min-w-0 flex-1">
                  <Outlet />
                </div>
              ) : null}
              {floatingRouterEnabled ? (
                <FloatingRouterChatHost
                  key={accountKey}
                  onRequestedDraftTaken={takeRouteDraft}
                  requestedDraft={routeDraft}
                  requestedDraftEntry={routeDraftEntry}
                  workspaceId={homeSurface.workspace}
                />
              ) : null}
            </ChatConsumerBoundary>
          </OverlayBoundaryProvider>
          {settingsOpen ? <CommaSettingsSurface /> : null}
        </div>
        {/* Native browser views paint above DOM. Keep client controls in the route
          area; Main still owns capture across projection remounts. */}
        {isGuest ? null : <MeetingRecorderHost containment={recorderArea} />}
        {isGuest ? null : <UpcomingMeetingReminderHost />}
        {isGuest ? null : <DesktopCallAudio containment={recorderArea} />}
        <ChatConsumerBoundary>
          <ChatSidebarSlot
            appSidebarFloor={collapsed ? 0 : commaSidebarRailWidth}
            frameElement={frameElement}
          />
        </ChatConsumerBoundary>
      </ChatPanelVideoPictureInPictureProvider>
    </section>
  );
}

// The signed-in account without the product-lease generation: a same-session
// reconcile bumps the generation and remounts every chat consumer, but
// nothing that is keyed by the account.
function useProductAccountKey() {
  const { productLease } = useCommaAuth();
  return JSON.stringify([
    productLease.audience,
    productLease.authorityInstanceId,
    productLease.sessionId,
  ]);
}

// The settings modal renders beside the keyed chat-consumer boundary, so a
// product-lease generation bump cannot wipe its local state; it re-keys only
// when the signed-in session itself changes.
function CommaSettingsSurface() {
  const accountKey = useProductAccountKey();

  return <SettingsRouteComponent key={accountKey} />;
}

// The Chat Sidebar's ceiling is a pure function of the window frame and the
// route's content minimum. It bounds the sidebar's drag and keyboard resizing,
// which cannot happen while the window itself is being dragged; the rendered
// width follows the frame live in CSS (styles.css pins the sidebar to 100cqw
// minus the route minimum). So the frame width commits once the window
// settles, not once per resized frame: a per-frame commit re-rendered the
// whole sidebar — and the conversation in it — on every frame of every window
// drag. It lives here rather than in `CommaContent` so a page switch that moves
// the minimum does not re-render Home and its conversation.
function ChatSidebarSlot({
  appSidebarFloor,
  frameElement,
}: {
  appSidebarFloor: number;
  frameElement: HTMLElement | null;
}) {
  const frameWidth = useSettledElementWidth(frameElement);
  const primaryContentMinWidth = usePrimaryContentMinWidth();

  return (
    <ChatSidebar
      maxWidth={chatSidebarMaxWidthForFrame({
        appSidebarFloor,
        frameWidth,
        primaryContentMinWidth,
      })}
      primaryContentMinWidth={primaryContentMinWidth}
    />
  );
}

// Border-box width of an element as of the last settled window size (0 until
// measured or where ResizeObserver is unavailable). Resizes outside a window
// drag commit as they happen; a window drag commits once, when it settles —
// before any sidebar drag can anchor on the value.
function useSettledElementWidth(element: HTMLElement | null) {
  const [width, setWidth] = useState(0);
  useLayoutEffect(() => {
    if (!element || typeof ResizeObserver === "undefined") return undefined;
    const read = () => {
      if (!isWindowResizing()) setWidth(element.getBoundingClientRect().width);
    };
    read();
    const observer = new ResizeObserver(read);
    observer.observe(element);
    const unsubscribe = subscribeWindowResizing(read);
    return () => {
      observer.disconnect();
      unsubscribe();
    };
  }, [element]);
  return width;
}

// Bare host for the dev-only runtime workbench: no auth gate, no shell chrome.
export function CommaWorkbenchHost({ children }: { children: ReactNode }) {
  const nativeInfo = useContext(NativeInfoContext);

  return (
    <main
      className="comma-runtime-workbench-host h-screen min-h-0 w-full min-w-0"
      data-os={nativeInfo.os}
      data-platform={nativeInfo.platform}
    >
      {children}
    </main>
  );
}

function useNativeInfo() {
  const [nativeInfo, setNativeInfo] = useState<NativeInfo>(() => {
    const bridge = getNativeBridge();
    return {
      appVersion: "unknown",
      os: bridge.os,
      platform: bridge.platform,
    };
  });

  useEffect(() => {
    let active = true;

    void getNativeBridge()
      .native.info()
      .then((info) => {
        if (active) {
          setNativeInfo(info);
        }
      });

    return () => {
      active = false;
    };
  }, []);

  return nativeInfo;
}
