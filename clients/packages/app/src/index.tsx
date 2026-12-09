import { installFullscreenWindowRegions } from "@comma/ui/components/window-regions/fullscreenWindowRegions";
import { installMiniAppRunLinkClicks, openMiniAppRunLink } from "./miniAppRunLink";
import {
  RouterProvider,
  createHashHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { Suspense, lazy, useEffect, useMemo, useState } from "react";
import { useCommaClientSettings } from "./components/commaClientSettings";
import { readFloatingLayoutEnabled } from "./components/home/floatingLayoutPreference";
import { captureCommaPageView } from "./analytics/client";
import {
  CommaAuthenticatedLayout,
  CommaProductLayout,
  CommaRootLayout,
  CommaWorkbenchHost,
} from "./components/AppLayout";
import {
  CommaAppearanceProvider,
  CommaReducedMotionRootSync,
} from "./components/commaAppearance";
import { CommaAppShortcutsProvider } from "./components/shortcuts/commaAppShortcuts";
import { ConversationRoute } from "./components/chat/conversation/ConversationRoute";
import { DriveRoute } from "./components/drive/DriveRoute";
import { InboxNoSelection, InboxWorkspace } from "./components/inbox/InboxRoute";
import { InboxRequestPane } from "./components/inbox/TaskRequestInbox";
import { InboxInvitationPane } from "./components/people/Invitations";
import { PluginsRoute } from "./components/plugins/PluginsRoute";
import {
  commaDefaultPrimaryContentMinWidth,
  commaDriveSpaceRailWidth,
  commaHomeContentMinWidth,
  commaInboxConversationRailWidth,
} from "./components/shellGeometry";
import { TasksRoute } from "./components/tasks/TasksRoute";
import { PeopleRoute } from "./components/people/PeopleRoute";
import { validateTasksSearch } from "./components/tasks/tasksSearch";
import { AppsRoute } from "./components/apps/AppsRoute";
import { AppLinkRoute } from "./components/apps/AppLinkRoute";
import { AppWindowRoute } from "./components/apps/AppWindowRoute";
import { CollaborationMiniAppRoute } from "./components/apps/CollaborationMiniAppRoute";
import { DocumentWindowRoute } from "./components/chat-sidebar/DocumentWindowRoute";
import {
  documentWindowSearch,
  documentWindowTarget,
} from "./components/chat-sidebar/documentWindow";
import { adoptMiniAppLinkLocation } from "./miniAppLink";
import { adoptImClaimLinkLocation } from "./imClaimLink";
import { ImClaimRoute } from "./components/im-claim/ImClaimRoute";

export { CommaAnalyticsLifecycle } from "./analytics/CommaAnalyticsLifecycle";
export { miniAppLinkTokenFromLocation } from "./miniAppLink";
export { adoptImClaimLinkLocation, imClaimTokenFromLocation } from "./imClaimLink";
export {
  startCommaAnalytics,
  reportCommaClientError,
  captureCommaRecordingTranscriptionFailed,
} from "./analytics/client";

declare module "@tanstack/router-core" {
  interface StaticDataRouteOption {
    commaPrimaryContentMinWidth?: number;
  }
}

export {
  apiBaseUrlStorageKey,
  defaultApiBaseUrl,
  storeCommaApiBaseUrl,
} from "./apiBaseUrl";
export type { CommaApiSessionTransport } from "./session/controller";
export {
  commaLogoUrl,
  getActiveCommaConfig,
  getCommaConfig,
  parseCommaChannel,
  parseCommaChannelStrict,
  type CommaChannel,
  type CommaConfig,
} from "@comma/config";
export { CommaSidebarPanel } from "./components/sidebar/SidebarPanel";
export {
  CommaSidebarProvider,
  useCommaSidebar,
  type CommaSidebarContextValue,
} from "./components/sidebar/SidebarContext";
export {
  CommaAuthGate,
  useCommaAuth,
  type CommaAuthContextValue,
} from "./components/AuthGate";
export {
  CommaSessionHostProvider,
  useSessionHostController,
  useSessionLifecycleSnapshot,
  type SessionAuthenticatorController,
  type SessionHostController,
  type SessionLifecycleController,
  type SessionLoginChallenge,
} from "./session/react";
export {
  CommaClientSettingsI18nProvider,
  CommaElectronClientSettingsProvider,
  CommaWebClientSettingsProvider,
  commaClientSettingsStorageKey,
  readWebCommaClientSettings,
  useCommaClientSettings,
  useCommaClientSettingsPending,
} from "./components/commaClientSettings";
export { readLegacyCommaClientSettings } from "./components/readLegacyCommaClientSettings";
export { createCoreSessionHostController } from "./session/core-session-host-controller";
export {
  productInboxErrorMessage,
  productInboxUnavailableResult,
} from "./product-inbox/messages";
export {
  useProductInboxProjection,
  useProductInboxSnapshot,
  type ProductInboxRefresh,
} from "./product-inbox/react";
export { BrowserInspectionComposer } from "./components/chat-sidebar/BrowserInspectionComposer";
export { OnboardingWindowApp } from "./components/onboarding/window/OnboardingWindowApp";
// Re-exported so an Electron renderer can declare, at its entry point, whether
// its window has a toast surface at all. Only CommaApp and OnboardingWindowApp
// mount a <Toaster />.
export { setToastsEnabled } from "@comma/ui/components/toast";
export { CommaAppearanceProvider, CommaReducedMotionRootSync };

const rootRoute = createRootRoute({
  component: CommaRootLayout,
});

// Pathless authenticated session: AuthGate and the stable chat-session owner
// stay mounted. The only child is the product shell — Settings is a location
// inside that shell's content panel, not a sibling match that unmounts Home.
// It renders beside the keyed chat-consumer boundary so a generation bump
// cannot wipe its local state.
const authedRoute = createRoute({
  getParentRoute: () => rootRoute,
  id: "_authed",
  component: CommaAuthenticatedLayout,
});

// Pathless product session: the window bar, icon rail and content panel.
// Home is retained (hidden) underneath every later location once it has been
// mounted; a direct Settings entry does not fabricate a hidden Home.
const shellRoute = createRoute({
  getParentRoute: () => authedRoute,
  id: "_shell",
  component: CommaProductLayout,
});

const indexRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "/",
  component: () => null,
  validateSearch: (
    search: Record<string, unknown>
  ): {
    draft?: string | undefined;
    entry?: "raycast" | undefined;
    router?: "expanded" | "open" | undefined;
    workspace?: string | undefined;
  } => ({
    // Text another page hands to Home's composer, such as "Try in Chat".
    draft: typeof search.draft === "string" ? search.draft : undefined,
    // Where that text was written when not in this app: a Raycast link (`comma://home/compose`).
    entry: search.entry === "raycast" ? "raycast" : undefined,
    // Main passes `router=expanded` when recreating/navigating the window from a notification click.
    router:
      search.router === "expanded" || search.router === "open"
        ? search.router
        : undefined,
    workspace: typeof search.workspace === "string" ? search.workspace : undefined,
  }),
  staticData: {
    commaPrimaryContentMinWidth: commaHomeContentMinWidth,
  },
});

const inboxRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "inbox",
  component: InboxWorkspace,
  staticData: {
    commaPrimaryContentMinWidth: commaInboxConversationRailWidth,
  },
});

const inboxIndexRoute = createRoute({
  getParentRoute: () => inboxRoute,
  path: "/",
  component: InboxNoSelection,
});

const conversationRoute = createRoute({
  getParentRoute: () => inboxRoute,
  path: "$workspaceId/$groupId/$conversationId",
  component: ConversationRoute,
  staticData: {
    commaPrimaryContentMinWidth:
      commaInboxConversationRailWidth + commaDefaultPrimaryContentMinWidth,
  },
});

const inboxRequestRoute = createRoute({
  getParentRoute: () => inboxRoute,
  path: "request/$requestId",
  component: InboxRequestPane,
  staticData: {
    commaPrimaryContentMinWidth:
      commaInboxConversationRailWidth + commaDefaultPrimaryContentMinWidth,
  },
});

const inboxInvitationRoute = createRoute({
  getParentRoute: () => inboxRoute,
  path: "invitation/$invitationId",
  component: InboxInvitationPane,
  staticData: {
    commaPrimaryContentMinWidth:
      commaInboxConversationRailWidth + commaDefaultPrimaryContentMinWidth,
  },
});

const inboxRouteTree = inboxRoute.addChildren({
  inboxIndexRoute,
  inboxRequestRoute,
  inboxInvitationRoute,
  conversationRoute,
});

const driveRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "drive",
  component: DriveRoute,
  validateSearch: (
    search: Record<string, unknown>
  ): { space?: string; path?: string; reveal?: string } => ({
    ...(typeof search["space"] === "string" && search["space"]
      ? { space: search["space"] }
      : {}),
    ...(typeof search["path"] === "string" && search["path"]
      ? { path: search["path"] }
      : {}),
    ...(typeof search["reveal"] === "string" && search["reveal"]
      ? { reveal: search["reveal"] }
      : {}),
  }),
  staticData: {
    // The space rail is fixed, so the file list beside it is what a widening
    // sidebar would otherwise eat into.
    commaPrimaryContentMinWidth:
      commaDriveSpaceRailWidth + commaDefaultPrimaryContentMinWidth,
  },
});

const tasksRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "tasks",
  component: TasksRoute,
  validateSearch: validateTasksSearch,
});

// A Task opened from search (`q` + `message`) or from Task Feed (`message` alone).
const taskDetailRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "tasks/$workspaceId/$groupId/$conversationId",
  component: ConversationRoute,
  validateSearch: (
    search: Record<string, unknown>
  ): { message?: string; q?: string } => {
    const message =
      typeof search["message"] === "string" && search["message"]
        ? search["message"]
        : undefined;
    const q = typeof search["q"] === "string" && search["q"] ? search["q"] : undefined;
    return {
      ...(message ? { message } : {}),
      ...(message && q ? { q } : {}),
    };
  },
});

const peopleRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "people",
  component: PeopleRoute,
  staticData: {
    // The people rail is fixed, so the person beside it is what a widening sidebar would otherwise eat into.
    commaPrimaryContentMinWidth:
      commaInboxConversationRailWidth + commaDefaultPrimaryContentMinWidth,
  },
  // `with`: the user ids of a new Task together to start, as a done Task's "same people" hands them over;
  // `together`: a new Task together with no one chosen yet, as the New task window opens it;
  // `person`: one person's page, as Inbox opens someone who joined.
  validateSearch: (
    search: Record<string, unknown>
  ): {
    with?: string | undefined;
    together?: "1" | undefined;
    person?: string | undefined;
  } => ({
    ...(typeof search["person"] === "string" && search["person"]
      ? { person: search["person"] }
      : {}),
    ...(typeof search["with"] === "string" && search["with"]
      ? { with: search["with"] }
      : {}),
    ...(search["together"] === "1" || search["together"] === 1
      ? { together: "1" as const }
      : {}),
  }),
});

const pluginsRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "plugins",
  component: PluginsRoute,
});

// Mini Apps: the Apps gallery, an app's settings over it, an app beside it, and an app link.
const appsRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "apps",
  component: AppsRoute,
});

const appLinkRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "apps/link/$token",
  component: function AppLinkRouteView() {
    const { token } = appLinkRoute.useParams();
    return <AppLinkRoute key={token} token={token} />;
  },
});

// An app's settings are a dialog over the Apps gallery; this address opens them there.
const appSettingsRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "apps/$workspaceId/$appId",
  component: function AppSettingsRouteView() {
    const { workspaceId, appId } = appSettingsRoute.useParams();
    return <AppsRoute settingsFor={{ workspaceId, appId }} />;
  },
});

// A Task card's preview Version of an app; the live Version where absent.
function validateAppVersionSearch(search: Record<string, unknown>): {
  version?: number;
} {
  const version = Number(search["version"]);
  return Number.isSafeInteger(version) && version > 0 ? { version } : {};
}

// An app's address (the link the Router gives): the gallery, with the app opened in the right panel beside it.
const appRunRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "apps/$workspaceId/$appId/run",
  validateSearch: validateAppVersionSearch,
  component: function AppRunRouteView() {
    const { workspaceId, appId } = appRunRoute.useParams();
    const { version } = appRunRoute.useSearch();
    return <AppsRoute openFor={{ workspaceId, appId, version }} />;
  },
});

// An app in its own window (Mac "Open in window"): inside the signed-in session, outside the product shell, so the
// window shows the app alone rather than another Comma.
const appWindowRoute = createRoute({
  getParentRoute: () => authedRoute,
  path: "apps/$workspaceId/$appId/window",
  validateSearch: validateAppVersionSearch,
  component: function AppWindowRouteView() {
    const { workspaceId, appId } = appWindowRoute.useParams();
    const { version } = appWindowRoute.useSearch();
    return (
      <AppWindowRoute
        appId={appId}
        key={`${appId}:${version ?? ""}`}
        version={version}
        workspaceId={workspaceId}
      />
    );
  },
});

// A document in its own window ("Open in window"): inside the signed-in session, outside the product shell, as an
// app's window is.
const documentWindowRoute = createRoute({
  getParentRoute: () => authedRoute,
  path: "documents/window",
  // Its own keys alone, as text: the document the window shows (`documentWindowTarget`).
  validateSearch: documentWindowSearch,
  component: function DocumentWindowRouteView() {
    const target = documentWindowTarget(documentWindowRoute.useSearch());
    return target ? (
      <DocumentWindowRoute
        key={JSON.stringify([target.conversationId, target.fileName])}
        target={target}
      />
    ) : null;
  },
});

// URL for Settings. The product layout renders the Settings surface itself
// (outside the chat-consumer boundary), so this match stays empty.
const settingsRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "settings",
  component: () => null,
});

const collaborationMiniAppRoute = createRoute({
  getParentRoute: () => shellRoute,
  path: "collaborations/$groupId/$taskId/apps/$appId",
  validateSearch: validateAppVersionSearch,
  component: function CollaborationMiniAppRouteView() {
    const { groupId, taskId, appId } = collaborationMiniAppRoute.useParams();
    const { version } = collaborationMiniAppRoute.useSearch();
    return (
      <CollaborationMiniAppRoute
        appId={appId}
        groupId={groupId}
        key={`${groupId}/${taskId}/${appId}:${version ?? ""}`}
        taskId={taskId}
        version={version}
      />
    );
  },
});

const shellRouteTree = shellRoute.addChildren({
  indexRoute,
  appsRoute,
  appLinkRoute,
  appSettingsRoute,
  appRunRoute,
  collaborationMiniAppRoute,
  inboxRouteTree,
  driveRoute,
  peopleRoute,
  pluginsRoute,
  settingsRoute,
  taskDetailRoute,
  tasksRoute,
});

const authedRouteTree = authedRoute.addChildren({
  appWindowRoute,
  documentWindowRoute,
  shellRouteTree,
});

// IM guest Magic Link claim page: sibling of the authenticated tree so it previews
// valid/invalid links before sign-in and renders a focused mobile-first flow.
const imClaimRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "im-claim/$token",
  component: function ImClaimRouteView() {
    const { token } = imClaimRoute.useParams();
    return <ImClaimRoute key={token} token={token} />;
  },
});

const routeTree = (() => {
  if (import.meta.env.DEV) {
    const RuntimeWorkbenchRoute = lazy(() =>
      import("./devtools/runtime-workbench/RuntimeWorkbenchRoute").then((module) => ({
        default: module.RuntimeWorkbenchRoute,
      }))
    );

    // Dev-only: a sibling of the authenticated tree (not a child), so it
    // renders bare — no auth gate, no product chrome — via CommaWorkbenchHost.
    const runtimeWorkbenchRoute = createRoute({
      getParentRoute: () => rootRoute,
      path: "dev/workbench",
      component: () => (
        <CommaWorkbenchHost>
          <Suspense fallback={null}>
            <RuntimeWorkbenchRoute />
          </Suspense>
        </CommaWorkbenchHost>
      ),
    });

    return rootRoute.addChildren({
      authedRouteTree,
      imClaimRoute,
      runtimeWorkbenchRoute,
    });
  }

  return rootRoute.addChildren({
    authedRouteTree,
    imClaimRoute,
  });
})();

function createCommaRouter() {
  return createRouter({
    routeTree,
    history: createHashHistory(),
    defaultPreload: "intent",
  });
}

type CommaRouter = ReturnType<typeof createCommaRouter>;

declare module "@tanstack/react-router" {
  interface Register {
    router: CommaRouter;
  }
}

export function CommaApp() {
  const { settings } = useCommaClientSettings();
  // The current document owns its hash route, including when served from a preview path.
  const initialUrl = useMemo(
    () => new URL(`/${window.location.hash}`, window.location.href).href,
    []
  );
  const [router] = useState(() => {
    // A page opened at an app link or IM guest claim link continues at its hash route.
    adoptMiniAppLinkLocation(window.location, window.history);
    adoptImClaimLinkLocation(window.location, window.history);
    // Apply the saved view once, only for an ordinary launch. Do not downgrade "people"
    // before workspaces finish loading, because People is always enabled in team workspaces.
    // When the floating layout flag is on, Notifications is a rail popover rather than a
    // launch page, so a legacy saved "inbox" starts on Home (matching Settings › General)
    // while explicit `#/inbox` deep links continue to work.
    const launchView =
      settings.defaultHomeView === "inbox" && readFloatingLayoutEnabled()
        ? "home"
        : settings.defaultHomeView;
    if (["", "#", "#/"].includes(window.location.hash) && launchView !== "home") {
      window.history.replaceState(
        window.history.state,
        "",
        `${window.location.pathname}${window.location.search}#/${launchView}`
      );
    }
    return createCommaRouter();
  });
  useEffect(() => installMiniAppRunLinkClicks(document), []);
  useEffect(() => installFullscreenWindowRegions(document), []);
  useEffect(() => {
    openMiniAppRunLink(initialUrl);
  }, [initialUrl]);
  useEffect(() => router.subscribe("onResolved", captureCommaPageView), [router]);
  // Only the launch reads the saved view: a later settings change renders
  // the two providers that read it, not the router again.
  const routerView = useMemo(() => <RouterProvider router={router} />, [router]);

  return (
    <CommaAppearanceProvider>
      <CommaAppShortcutsProvider>{routerView}</CommaAppShortcutsProvider>
    </CommaAppearanceProvider>
  );
}

export { MeetingRecorderWindowApp } from "./components/MeetingRecorderWindowApp";

export { SitePermissionMenuApp } from "./components/SitePermissionMenuApp";
export { TaskPanelApp } from "./components/tasks/TaskPanelApp";

export { adoptCftLinkReturn } from "./components/tasks/cftPersonalLink";
