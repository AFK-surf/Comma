import { coreErrorMessage } from "@comma/core/request-failure";
import {
  useCall,
  useTopic,
  type PluginFailureReason,
  type PluginInstallOrigin,
  type PluginNotice,
} from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { toast } from "@comma/ui/components/toast";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  openNativePlatformExternalUrl,
  openNativePlatformExternalUrlFromUserAction,
} from "../../nativePlatformActions";
import { PluginCredentialsDialog } from "./PluginCredentialsDialog";

export type { PluginInstallOrigin };

type Target = { pluginId: string; workspaceId: string; origin?: PluginInstallOrigin };

/**
 * Installs, reconnects and stops plugins through the client core, which owns
 * each one from the request to the browser authorization it may need: it goes
 * on whichever window started it closes. A window opens the authorization page
 * the core answers with.
 */
export function usePluginInstall() {
  const call = useCall();
  const messages = useCommaMessages();
  const latest = useRef(new Map<string, number>());
  const run = useCallback(
    async (
      target: Pick<Target, "pluginId" | "workspaceId">,
      start: () => Promise<
        { authorizationUrl?: string; authorizationState?: string } | undefined
      >,
      failureMessage: () => string
    ) => {
      const key = `${target.workspaceId}:${target.pluginId}`;
      const seq = (latest.current.get(key) ?? 0) + 1;
      latest.current.set(key, seq);
      let startFailed = false;
      let authorizationState: string | undefined;
      try {
        await openNativePlatformExternalUrlFromUserAction(
          async () => {
            try {
              const answer = await start();
              authorizationState = answer?.authorizationState;
              return answer?.authorizationUrl;
            } catch (error) {
              startFailed = true;
              throw error;
            }
          },
          { optional: true }
        );
      } catch {
        // A failure is said by the core's notices (PluginNotices); a cancel says nothing.
        if (startFailed) return;
        if (authorizationState) {
          void call("plugin.cancel", {
            plugin: target.pluginId,
            workspace: target.workspaceId,
            state: authorizationState,
          }).catch(() => undefined);
        }
        if (latest.current.get(key) === seq) {
          toast.error(failureMessage);
        }
      }
    },
    [call]
  );
  return useMemo(
    () => ({
      install: ({ pluginId, workspaceId, origin }: Target) =>
        run(
          { pluginId, workspaceId },
          () =>
            call("plugin.install", {
              plugin: pluginId,
              workspace: workspaceId,
              ...(origin ? { origin } : {}),
            }),
          () =>
            origin === "onboarding"
              ? messages.plugins_install_failed_app()
              : messages.plugins_install_failed()
        ),
      reauthorize: ({
        pluginId,
        workspaceId,
        connectionId,
        bindingId,
        mode,
        accountId,
      }: Target & {
        connectionId: string;
        bindingId?: string;
        mode?: "add" | "repair";
        accountId?: string;
      }) =>
        run(
          { pluginId, workspaceId },
          () =>
            call("plugin.reauthorize", {
              connection: connectionId,
              ...(bindingId ? { bindingId } : {}),
              ...(mode ? { mode } : {}),
              ...(accountId ? { accountId } : {}),
              plugin: pluginId,
              workspace: workspaceId,
            }),
          () => messages.plugins_reauthorize_failed()
        ),
      cancel: ({ pluginId, workspaceId }: Target) => {
        const key = `${workspaceId}:${pluginId}`;
        latest.current.set(key, (latest.current.get(key) ?? 0) + 1);
        void call("plugin.cancel", { plugin: pluginId, workspace: workspaceId }).catch(
          () => undefined
        );
      },
    }),
    [call, messages, run]
  );
}

type Messages = ReturnType<typeof useCommaMessages>;

/** Why an install or reconnect failed, in the reader's words. */
function reasonDescription(
  reason: PluginFailureReason | undefined,
  messages: Messages
) {
  switch (reason) {
    case "busy":
      return messages.plugins_error_busy();
    case "not_configured":
      return messages.plugins_error_not_configured();
    case "forbidden":
      return messages.plugins_error_forbidden();
    case "not_found":
      return messages.plugins_error_not_found();
    case "unavailable":
      return messages.plugins_error_unavailable();
    case "credential_rejected":
      return messages.plugins_credentials_rejected();
    default:
      return messages.plugins_error_generic();
  }
}

/**
 * Why a member's own Feishu or Lark sign-in was refused, by the server's code
 * (`SalixWeb.OAuthFlow`), in words that say who fixes it and how. Any other
 * message is the server's own words.
 */
function memberSignInDescription(message: string, messages: Messages) {
  switch (message) {
    case "member_not_in_directory":
      return messages.plugins_member_sign_in_not_in_directory();
    case "directory_unavailable":
      return messages.plugins_member_sign_in_directory_unavailable();
    case "member_email_missing":
      return messages.plugins_member_sign_in_email_missing();
    case "not_app_owner":
      return messages.plugins_member_sign_in_not_yours();
  }
  return message.endsWith(" organization app is not configured")
    ? messages.plugins_member_sign_in_no_organization_app()
    : message;
}

const reauthorizedConnectionNames: Readonly<Record<string, string>> = {
  "gmail-composio": "Gmail",
  "googlecalendar-composio": "Google Calendar",
  "googledrive-composio": "Google Drive",
  "outlook-composio": "Outlook",
  "slack-composio": "Slack",
};

function sayNotice(notice: PluginNotice, messages: Messages) {
  const app = notice.origin === "onboarding";
  switch (notice.kind) {
    case "configure":
      return;
    case "authorize":
      if (notice.url) {
        void openNativePlatformExternalUrl(notice.url).catch(() => {
          toast.error(() =>
            app
              ? messages.plugins_install_failed_app()
              : messages.plugins_install_failed()
          );
        });
      }
      return;
    case "reauthorized": {
      const name = notice.connection
        ? reauthorizedConnectionNames[notice.connection]
        : undefined;
      toast.success(() =>
        name
          ? messages.plugins_reauthorized_named({ name })
          : messages.plugins_reauthorized()
      );
      return;
    }
    case "not_personal":
      toast.error(() => messages.plugins_personal_source_not_personal());
      return;
    case "install_timed_out":
      toast.error(() =>
        app
          ? messages.plugins_install_request_timed_out_app()
          : messages.plugins_install_request_timed_out()
      );
      return;
    case "authorization_timed_out":
      toast.error(() =>
        app
          ? messages.plugins_install_authorization_timed_out_app()
          : messages.plugins_install_authorization_timed_out()
      );
      return;
    case "install_failed":
      toast.error(
        () =>
          app
            ? messages.plugins_install_failed_app()
            : messages.plugins_install_failed(),
        {
          description: () => reasonDescription(notice.reason, messages),
        }
      );
      return;
    case "reauthorize_failed":
      toast.error(() => messages.plugins_reauthorize_failed(), {
        description: () => reasonDescription(notice.reason, messages),
      });
      return;
    case "scan_failed": {
      const { message } = notice;
      toast.error(
        () =>
          notice.scanStep === "member"
            ? notice.scan === "denied"
              ? messages.plugins_scan_member_denied()
              : notice.scan === "expired"
                ? messages.plugins_scan_member_expired()
                : messages.plugins_scan_member_failed()
            : notice.scan === "denied"
              ? messages.plugins_scan_denied()
              : notice.scan === "expired"
                ? messages.plugins_scan_expired()
                : messages.plugins_scan_failed(),
        message
          ? {
              description: () =>
                notice.scanStep === "member"
                  ? memberSignInDescription(message, messages)
                  : message,
            }
          : notice.reason
            ? { description: () => reasonDescription(notice.reason, messages) }
            : {}
      );
      return;
    }
    case "uninstall_failed":
      toast.error(() => messages.plugins_uninstall_failed(), {
        description: () => coreErrorMessage(notice.failure),
      });
  }
}

/**
 * Says what went wrong with an install the person started, once: the window
 * that claims the core's notice says it (or opens the authorization page its
 * next step needs). A window that gets the focus back
 * from the browser has the core check an authorization under way at once.
 * Mount it once per window that has a toast stack.
 */
export function PluginNotices() {
  const messages = useCommaMessages();
  const call = useCall();
  const { value } = useTopic({ topic: "pluginNotices" });
  const { value: session } = useTopic({ topic: "session" });
  const sessionId = session?.phase === "signed_in" ? session.sessionId : undefined;
  const sessionRef = useRef(sessionId);
  sessionRef.current = sessionId;
  type Credentials = NonNullable<PluginNotice["configuration"]> & {
    id: number;
    sessionId: string;
    pending: boolean;
    error?: string;
  };
  const [credentials, setCredentials] = useState<Credentials>();
  const active = useRef<Credentials | undefined>(undefined);
  const showCredentials = useCallback((next: Credentials | undefined) => {
    active.current = next;
    setCredentials(next);
  }, []);
  const claimed = useRef(new Set<number>());

  useEffect(() => {
    if (active.current?.sessionId !== sessionId) showCredentials(undefined);
    return () => {
      active.current = undefined;
    };
  }, [sessionId, showCredentials]);

  useEffect(() => {
    if (!sessionId) return;
    for (const notice of value?.notices ?? []) {
      if (claimed.current.has(notice.id)) continue;
      claimed.current.add(notice.id);
      void call("plugin.notice.claim", { id: notice.id })
        .then((mine) => {
          if (!mine || sessionRef.current !== sessionId) return;
          if (notice.kind === "configure" && notice.configuration && sessionId) {
            showCredentials({
              ...notice.configuration,
              id: notice.id,
              sessionId,
              pending: false,
              ...(notice.configuration.setup.error
                ? { error: notice.configuration.setup.error }
                : {}),
            });
          } else {
            sayNotice(notice, messages);
          }
        })
        .catch(() => undefined);
    }
  }, [call, messages, value, sessionId, showCredentials]);

  useEffect(() => {
    const check = () =>
      void call("plugin.authorization.check", {}).catch(() => undefined);
    window.addEventListener("focus", check);
    return () => window.removeEventListener("focus", check);
  }, [call]);

  if (!credentials || credentials.sessionId !== sessionId) return null;

  const dialogKey =
    credentials.setup.format === "oauth_code"
      ? `${credentials.workspace}:${credentials.plugin.id}:${credentials.operation ?? "install"}`
      : String(credentials.id);

  return (
    <PluginCredentialsDialog
      key={dialogKey}
      plugin={credentials.plugin}
      configuration={credentials.setup}
      {...(credentials.operation ? { operation: credentials.operation } : {})}
      pending={credentials.pending}
      {...(credentials.error ? { error: credentials.error } : {})}
      onClose={() => {
        const wasShow = credentials.setup.format === "show";
        showCredentials(undefined);
        if (wasShow) void call("plugin.authorization.check", {}).catch(() => undefined);
      }}
      onSubmit={(configValues) => {
        if (
          active.current !== credentials ||
          sessionRef.current !== credentials.sessionId
        )
          return;
        showCredentials({ ...credentials, pending: true });
        const request =
          credentials.operation === "reauthorize"
            ? call("plugin.reauthorize", {
                workspace: credentials.workspace,
                plugin: credentials.plugin.id,
                ...(credentials.connectionId
                  ? { connection: credentials.connectionId }
                  : {}),
                ...(credentials.bindingId ? { bindingId: credentials.bindingId } : {}),
                ...(credentials.setup.attemptId
                  ? { attemptId: credentials.setup.attemptId }
                  : {}),
                configValues,
              })
            : call("plugin.install", {
                workspace: credentials.workspace,
                plugin: credentials.plugin.id,
                ...(credentials.setup.attemptId
                  ? { attemptId: credentials.setup.attemptId }
                  : {}),
                configValues,
              });
        void request
          .then((answer) => {
            if (
              active.current?.id !== credentials.id ||
              sessionRef.current !== credentials.sessionId
            )
              return;
            if (answer.failure)
              showCredentials({
                ...credentials,
                pending: false,
                error: answer.message ?? reasonDescription(answer.failure, messages),
              });
            else showCredentials(undefined);
          })
          .catch(() => {
            if (
              active.current?.id === credentials.id &&
              sessionRef.current === credentials.sessionId
            )
              showCredentials({
                ...credentials,
                pending: false,
                error: messages.plugins_error_generic(),
              });
          });
      }}
    />
  );
}
