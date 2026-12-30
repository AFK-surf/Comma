import type {
  AgentBrowserControlRequest,
  AgentLocationRequest,
  AgentOAuthRequest,
  AgentPhoneRequest,
  AgentPluginRequest,
  AgentRequest,
  AgentTaskCreateRequest,
  SessionBrowserBinding,
} from "@comma/core-client";
import { useCall, useTopic } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { InputField } from "@comma/ui/components/input";
import {
  normalizeProviderBrandName,
  resolveProviderBrandLogo,
} from "@comma/ui/components/provider-brand-logos";
import {
  ArrowUpRightIcon,
  ClockIcon,
  CopyIcon,
  EyeIcon,
  GlobeIcon,
  LoadingCircleIcon,
  MapPinIcon,
  PhoneDynamicIslandIcon,
  ReloadIcon,
  SignInKeyIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { uiClock } from "@comma/ui/clock";
import {
  createContext,
  memo,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import { openNativePlatformExternalUrl } from "../../../nativePlatformActions";
import { location as devicePosition } from "../../apps/miniAppDevices";
import { authorizeSystemLocation } from "../../location/locationSharing";
import { PluginBrandArtwork } from "../../plugins/PluginBrandArtwork";
import { usePluginInstall } from "../../plugins/pluginInstall";
import { PluginScanDialog } from "../../plugins/PluginScanDialog";
import { useActiveWorkspaceId } from "../../activeWorkspace";
import { NewStationTaskDialog } from "../../tasks/station/NewStationTaskDialog";
import {
  AgentCard,
  AgentCardFoot,
  AgentCardHead,
  AgentCardMorphProvider,
  AgentReceipt,
} from "../agent-card/AgentCard";
import { AgentBrowserPanel } from "../conversation/browser/AgentBrowserPanel";
import {
  agentBrowserId,
  consumeAgentBrowserOrigin,
  recordAgentBrowserOrigin,
  type AgentBrowserPlace,
} from "../conversation/browser/agentBrowserPlace";

/** Live cloud browser surface context so a pending `browser_control` request can render inline in chat. */
export interface InlineAgentBrowserContext {
  workspaceId: string;
  binding: SessionBrowserBinding;
  place: AgentBrowserPlace;
  canDock: boolean;
  /** The single pending `browser_control` request id allowed to render inline (newest matching). */
  activeRequestId?: string | undefined;
  /** Live newly arrived request ids that should play an ontological entrance animation. */
  animateEntranceIds?: ReadonlySet<string> | undefined;
  /** Whether the inline card is collapsed by the user via header/details toggle. */
  collapsed?: boolean | undefined;
  /** Expands a collapsed inline card back into chat. */
  onExpandInline?: (() => void) | undefined;
  onRefresh: () => void;
  onPlace: (place: AgentBrowserPlace) => void;
}

/**
 * Isolated context for cloud browser request cards so browser state changes or
 * polling updates never invalidate `AgentRequestCardsContext` or re-render
 * unrelated request cards (OAuth, location, plugin, etc.).
 */
export interface AgentBrowserRequestContextValue {
  onOpenBrowser?:
    | ((browser: { agentId: string; sessionId: string }) => void)
    | undefined;
  browserOpen?: boolean | undefined;
  inlineBrowser?: InlineAgentBrowserContext | undefined;
}

export const AgentBrowserRequestContext = createContext<
  AgentBrowserRequestContextValue | undefined
>(undefined);

/** The account names the cards show for the providers an Agent connects; others show their id, capitalized. */
const PROVIDER_NAMES: Record<string, string> = {
  github: "GitHub",
  google: "Google",
  linear: "Linear",
  notion: "Notion",
  slack: "Slack",
  feishu: "Feishu",
  lark: "Lark",
};

export function providerName(provider: string): string {
  return (
    PROVIDER_NAMES[provider] ?? provider.charAt(0).toUpperCase() + provider.slice(1)
  );
}

/** The time left before `expiresAt`, in seconds, counting down once a second while there is some. */
function useSecondsLeft(expiresAt: number | null, pending: boolean): number | null {
  const left = () =>
    expiresAt === null
      ? null
      : Math.max(0, Math.ceil((expiresAt - uiClock.now()) / 1000));
  const [seconds, setSeconds] = useState(left);
  useEffect(() => {
    setSeconds(left());
    if (!pending || expiresAt === null) return;
    const stop = uiClock.every(1000, () => {
      const next = left();
      setSeconds(next);
      if (next === 0) stop();
    });
    return stop;
    // `left` reads only `expiresAt`.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [expiresAt, pending]);
  return seconds;
}

const clock = (seconds: number) =>
  `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;

/** What the card calls a request: a secret by what the Agent says it is, an account by its provider. */
function requestTitle(
  request: AgentOAuthRequest,
  messages: ReturnType<typeof useCommaMessages>
) {
  if (request.oauth.provider === "cli")
    return messages.agent_request_login_title({ name: request.oauth.alias });
  if (request.oauth.provider !== "secret")
    return messages.agent_request_connect_title({
      name: providerName(request.oauth.provider),
    });
  return messages.agent_request_fill_title({
    name: request.oauth.label ?? request.oauth.alias,
  });
}

function browserSiteLabel(url: string | null): string | null {
  if (!url) return null;
  try {
    const parsed = new URL(url);
    return parsed.host || null;
  } catch {
    return null;
  }
}

/** Localized title of any pending AgentRequest, shared between the card and the composer dock. */
export function agentRequestTitle(
  request: AgentRequest,
  messages: ReturnType<typeof useCommaMessages>
): string {
  switch (request.type) {
    case "oauth_authorization":
      return requestTitle(request, messages);
    case "location":
      return messages.agent_request_location_title();
    case "computer_use_start":
      return messages.agent_request_phone_title({
        phone: request.phone.title || request.phone.target,
      });
    case "plugin_install":
      return messages.agent_request_plugin_title({ name: request.plugin.name });
    case "task_create":
      return request.taskCreate.title || messages.agent_request_task_create_title();
    case "browser_control": {
      const site = browserSiteLabel(request.browser.url);
      return site
        ? messages.agent_request_browser_title_site({ site })
        : messages.agent_request_browser_title();
    }
  }
}

/** The brands of the command-line tools people log in to most; others show a plain mark. */
const CLI_BRANDS: Record<string, string> = {
  gh: "github",
  lark: "lark",
  "lark-cli": "lark",
};

function requestMark(request: AgentOAuthRequest) {
  const { provider, alias } = request.oauth;
  // A secret is named for its service (didi): its alias picks the logo when there is one.
  if (provider === "secret") {
    const brand = normalizeProviderBrandName(alias);
    return resolveProviderBrandLogo(brand) ? (
      <PluginBrandArtwork brand={brand} name={alias} />
    ) : (
      <SignInKeyIcon />
    );
  }
  if (provider === "cli") {
    const brand = CLI_BRANDS[alias];
    return brand ? <PluginBrandArtwork brand={brand} name={alias} /> : <GlobeIcon />;
  }
  return <PluginBrandArtwork brand={provider} name={providerName(provider)} />;
}

/** A field whose value stays hidden until the person asks to see it. */
function SecretField({
  label,
  placeholder,
  value,
  onChange,
  onEnter,
  disabled,
}: {
  label: string;
  placeholder?: string;
  value: string;
  onChange: (value: string) => void;
  onEnter: () => void;
  disabled: boolean;
}) {
  const messages = useCommaMessages();
  const [shown, setShown] = useState(false);
  return (
    <InputField
      aria-label={label}
      autoComplete="off"
      className="w-full"
      disabled={disabled}
      fieldSize="sm"
      label={label}
      onChange={(event) => onChange(event.target.value)}
      onKeyDown={(event) => {
        if (event.key === "Enter") onEnter();
      }}
      placeholder={placeholder}
      trailingIcon={
        <button
          aria-label={messages.agent_request_show_value()}
          aria-pressed={shown}
          className="comma-agent-card-reveal"
          onClick={() => setShown(!shown)}
          type="button"
        >
          <EyeIcon aria-hidden="true" />
        </button>
      }
      type={shown ? "text" : "password"}
      value={value}
    />
  );
}

/**
 * The card while it asks the person to fill something in. What they type stays in this component until they send it
 * to the server, and is not kept after: the card closes into a receipt (a secret) or goes on to the page (an app).
 */
function RequestInputCard({
  request,
  input,
  groupId,
  conversationId,
}: {
  request: AgentOAuthRequest;
  input: Extract<
    NonNullable<AgentOAuthRequest["oauth"]["input"]>,
    { kind: "secret" | "app" | "paste" }
  >;
  groupId: string;
  conversationId: string;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const titleId = useId();
  const [value, setValue] = useState("");
  const [clientId, setClientId] = useState("");
  const fields = input.kind === "secret" ? (input.fields ?? []) : [];
  const [fieldValues, setFieldValues] = useState<Record<string, string>>({});
  const fieldValue = (name: string) => fieldValues[name] ?? "";
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState<"forbidden" | "other" | null>(null);
  const isApp = input.kind === "app";
  const isPaste = input.kind === "paste";
  const [sent, setSent] = useState(false);
  const ready =
    fields.length > 0
      ? fields.every(
          (field) => field.optional || fieldValue(field.name).trim() !== ""
        ) && fields.some((field) => fieldValue(field.name).trim() !== "")
      : value.trim() !== "" && (!isApp || clientId.trim() !== "");
  const send = () => {
    if (!ready || busy) return;
    setBusy(true);
    setFailure(null);
    void call("agentRequests.fill", {
      group: groupId,
      conversation: conversationId,
      request: request.id,
      values:
        fields.length > 0
          ? {
              fields: Object.fromEntries(
                fields.map((field) => [field.name, fieldValue(field.name)])
              ),
            }
          : isApp
            ? { client_id: clientId.trim(), client_secret: value.trim() }
            : { value },
    })
      .then(() => {
        setValue("");
        setFieldValues({});
        if (isPaste) setSent(true);
      })
      .catch((error: unknown) =>
        setFailure(
          (error as { code?: string }).code === "forbidden" ? "forbidden" : "other"
        )
      )
      .finally(() => setBusy(false));
  };
  const decline = () => {
    setBusy(true);
    setFailure(null);
    void call("agentRequests.decline", {
      group: groupId,
      conversation: conversationId,
      request: request.id,
    })
      .catch(() => setFailure("other"))
      .finally(() => setBusy(false));
  };
  const name = input.kind === "secret" ? (input.label ?? request.oauth.alias) : null;

  return (
    <AgentCard state="input" testId="agent-request-card" titleId={titleId}>
      <AgentCardHead
        mark={requestMark(request)}
        reason={request.oauth.reason}
        title={requestTitle(request, messages)}
        titleId={titleId}
      />
      <div className="comma-agent-card-fields">
        {isApp ? (
          <InputField
            aria-label={messages.agent_request_app_id()}
            autoComplete="off"
            className="w-full"
            disabled={busy}
            fieldSize="sm"
            label={messages.agent_request_app_id()}
            onChange={(event) => setClientId(event.target.value)}
            value={clientId}
          />
        ) : null}
        {fields.map((field) =>
          field.secret ? (
            <SecretField
              disabled={busy}
              key={field.name}
              label={field.label}
              onChange={(next) =>
                setFieldValues((all) => ({ ...all, [field.name]: next }))
              }
              onEnter={send}
              value={fieldValue(field.name)}
              {...(field.optional
                ? { placeholder: messages.agent_request_optional() }
                : {})}
            />
          ) : (
            <InputField
              aria-label={field.label}
              autoComplete="off"
              className="w-full"
              disabled={busy}
              fieldSize="sm"
              key={field.name}
              label={field.label}
              onChange={(event) =>
                setFieldValues((all) => ({ ...all, [field.name]: event.target.value }))
              }
              onKeyDown={(event) => {
                if (event.key === "Enter") send();
              }}
              value={fieldValue(field.name)}
              {...(field.optional
                ? { placeholder: messages.agent_request_optional() }
                : {})}
            />
          )
        )}
        {fields.length > 0 ? null : isPaste ? (
          <InputField
            aria-label={messages.agent_request_login_code()}
            autoComplete="off"
            className="w-full"
            disabled={busy || sent}
            fieldSize="sm"
            label={messages.agent_request_login_code()}
            onChange={(event) => setValue(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") send();
            }}
            placeholder={messages.agent_request_login_code_placeholder()}
            value={value}
          />
        ) : (
          <SecretField
            disabled={busy}
            label={isApp ? messages.agent_request_app_secret() : (name ?? "")}
            onChange={setValue}
            onEnter={send}
            value={value}
            {...(isApp
              ? {}
              : { placeholder: messages.agent_request_paste({ name: name ?? "" }) })}
          />
        )}
        {isPaste && request.oauth.authorizationUrl ? (
          <a
            className="comma-agent-card-link"
            href={request.oauth.authorizationUrl}
            onClick={(event) => {
              event.preventDefault();
              void openNativePlatformExternalUrl(
                request.oauth.authorizationUrl as string
              );
            }}
          >
            {messages.agent_request_login_open()}
            <ArrowUpRightIcon aria-hidden="true" />
          </a>
        ) : null}
        {"helpUrl" in input && input.helpUrl ? (
          <a
            className="comma-agent-card-link"
            href={input.helpUrl}
            onClick={(event) => {
              event.preventDefault();
              void openNativePlatformExternalUrl(input.helpUrl as string);
            }}
          >
            {isApp
              ? messages.agent_request_app_help({
                  name: providerName(request.oauth.provider),
                })
              : messages.agent_request_value_help()}
            <ArrowUpRightIcon aria-hidden="true" />
          </a>
        ) : null}
      </div>
      {input.kind === "app" && input.redirectUri ? (
        <dl className="comma-agent-card-detail">
          <dt>{messages.agent_request_redirect_url()}</dt>
          <dd>{input.redirectUri}</dd>
        </dl>
      ) : null}
      <output className="comma-agent-card-note">
        {failure === "forbidden"
          ? isApp
            ? messages.agent_request_owner_only()
            : messages.agent_request_not_yours()
          : failure === "other"
            ? messages.agent_request_fill_failed()
            : isPaste
              ? messages.agent_request_browser_hint()
              : messages.agent_request_fill_hint()}
      </output>
      <AgentCardFoot
        lead={
          sent ? (
            <output className="comma-agent-card-status">
              <LoadingCircleIcon
                aria-hidden="true"
                className="motion-safe:animate-spin"
              />
              {messages.agent_request_login_checking()}
            </output>
          ) : null
        }
        actions={
          <>
            <Button
              hierarchy="secondary-gray"
              isDisabled={busy}
              onPress={decline}
              size="small"
            >
              {messages.agent_request_decline()}
            </Button>
            <Button
              hierarchy="primary"
              isDisabled={!ready || busy || sent}
              onPress={send}
              size="small"
            >
              {isPaste
                ? messages.agent_request_login_submit()
                : isApp
                  ? messages.agent_request_next()
                  : messages.agent_request_save()}
            </Button>
          </>
        }
      />
    </AgentCard>
  );
}

/**
 * An Agent's request to the person, as a card in the conversation (the Agent cards' shell). The server decides how it
 * ends; the card shows what it says, so every device shows the same ending. Connecting an account opens the
 * provider's page in the browser; the provider's verified answer ends the request, and the card becomes its receipt.
 */
export const AgentRequestCard = memo(function AgentRequestCard({
  request,
  groupId,
  conversationId,
  workspaceId,
  onOpenBrowser,
  browserOpen,
  inlineBrowser,
}: {
  request: AgentRequest;
  groupId: string;
  conversationId: string;
  workspaceId?: string | undefined;
  onOpenBrowser?:
    | ((browser: { agentId: string; sessionId: string }) => void)
    | undefined;
  browserOpen?: boolean | undefined;
  inlineBrowser?: InlineAgentBrowserContext | undefined;
}) {
  return (
    <AgentCardMorphProvider>
      {request.type === "location" ? (
        <LocationRequestCard
          conversationId={conversationId}
          groupId={groupId}
          request={request}
        />
      ) : request.type === "plugin_install" ? (
        <PluginRequestCard
          conversationId={conversationId}
          groupId={groupId}
          request={request}
        />
      ) : request.type === "task_create" ? (
        <TaskCreateRequestCard
          conversationId={conversationId}
          groupId={groupId}
          request={request}
          workspaceId={workspaceId}
        />
      ) : request.type === "computer_use_start" ? (
        <PhoneRequestCard
          conversationId={conversationId}
          groupId={groupId}
          request={request}
        />
      ) : request.type === "browser_control" ? (
        <BrowserControlRequestCard
          browserOpen={browserOpen}
          inlineBrowser={inlineBrowser}
          onOpenBrowser={onOpenBrowser}
          request={request}
        />
      ) : (
        <AccountRequestCard
          conversationId={conversationId}
          groupId={groupId}
          request={request}
        />
      )}
    </AgentCardMorphProvider>
  );
});

function BrowserControlRequestCard({
  request,
  onOpenBrowser: propOnOpenBrowser,
  browserOpen: propBrowserOpen,
  inlineBrowser: propInlineBrowser,
}: {
  request: AgentBrowserControlRequest;
  onOpenBrowser?:
    | ((browser: { agentId: string; sessionId: string }) => void)
    | undefined;
  browserOpen?: boolean | undefined;
  inlineBrowser?: InlineAgentBrowserContext | undefined;
}) {
  const browserContext = useContext(AgentBrowserRequestContext);
  const onOpenBrowser = propOnOpenBrowser ?? browserContext?.onOpenBrowser;
  const browserOpen = propBrowserOpen ?? browserContext?.browserOpen ?? false;
  const inlineBrowser = propInlineBrowser ?? browserContext?.inlineBrowser;
  const messages = useCommaMessages();
  const titleId = useId();
  const panelId = useId();
  const inlineElRef = useRef<HTMLDivElement | null>(null);
  const activeAnim = useRef<Animation | null>(null);
  const site = browserSiteLabel(request.browser.url);
  const about = site
    ? messages.agent_request_browser_title_site({ site })
    : messages.agent_request_browser_title();
  const pending = request.status === "pending";
  const matchesInline = Boolean(
    pending &&
    inlineBrowser &&
    inlineBrowser.binding.agent_id === request.browser.agentId &&
    inlineBrowser.binding.session_id === request.browser.sessionId &&
    (inlineBrowser.activeRequestId === undefined ||
      inlineBrowser.activeRequestId === request.id)
  );
  const inlineKey =
    matchesInline && inlineBrowser
      ? agentBrowserId(inlineBrowser.workspaceId, inlineBrowser.binding)
      : undefined;
  const showInline = Boolean(
    matchesInline && inlineBrowser?.place === "closed" && !inlineBrowser.collapsed
  );
  const shouldAnimateEntrance = Boolean(
    inlineBrowser?.animateEntranceIds?.has(request.id)
  );

  // Ontological-only entrance: either an isotropic FLIP return from a floating
  // window, or a crisp compositor entrance when the request arrives live.
  // Epistemic renders (initial load, chat switch, history scroll) stay silent.
  useLayoutEffect(() => {
    if (!showInline || !inlineKey || !inlineElRef.current) return;
    const node = inlineElRef.current;
    const origin = consumeAgentBrowserOrigin(inlineKey);
    const reduced =
      document.documentElement.dataset.commaReducedMotion === "true" ||
      (typeof matchMedia === "function" &&
        matchMedia("(prefers-reduced-motion: reduce)").matches);
    if (reduced || typeof node.animate !== "function") return;
    if (!origin && !shouldAnimateEntrance) return;
    activeAnim.current?.cancel();
    let anim: Animation;
    if (origin) {
      const target = node.getBoundingClientRect();
      if (target.width <= 0 || target.height <= 0) return;
      const dx = origin.left - target.left;
      const dy = origin.top - target.top;
      const scale = Math.max(0.5, Math.min(1.6, origin.width / target.width));
      node.style.transformOrigin = "top left";
      anim = node.animate(
        [
          {
            transform: `translate(${dx}px, ${dy}px) scale(${scale})`,
            opacity: 0.92,
          },
          { transform: "translate(0px, 0px) scale(1)", opacity: 1 },
        ],
        {
          duration: 240,
          easing: "cubic-bezier(0.32, 0.72, 0, 1)",
        }
      );
    } else {
      node.style.transformOrigin = "top center";
      anim = node.animate(
        [
          { opacity: 0, transform: "translateY(10px) scale(0.96)" },
          { opacity: 1, transform: "translateY(0px) scale(1)" },
        ],
        {
          duration: 220,
          easing: "cubic-bezier(0.22, 1, 0.36, 1)",
        }
      );
    }
    activeAnim.current = anim;
    const cleanup = () => {
      if (activeAnim.current === anim) {
        activeAnim.current = null;
        node.style.removeProperty("transform-origin");
      }
    };
    void anim.finished.then(cleanup, cleanup);
    return () => {
      if (activeAnim.current === anim) {
        anim.cancel();
        activeAnim.current = null;
        node.style.removeProperty("transform-origin");
      }
    };
  }, [inlineKey, shouldAnimateEntrance, showInline]);

  if (!pending) {
    if (request.status === "completed" && request.outcome === "returned") {
      return (
        <AgentReceipt
          about={about}
          label={about}
          outcome={messages.agent_request_browser_returned()}
          testId="agent-request-receipt"
        />
      );
    }
    return (
      <AgentReceipt
        about={about}
        icon={
          request.status === "expired" ? (
            <ClockIcon aria-hidden="true" />
          ) : (
            <XIcon aria-hidden="true" />
          )
        }
        label={about}
        muted
        outcome={
          request.status === "expired"
            ? messages.agent_request_expired()
            : request.outcome === "closed"
              ? messages.agent_request_browser_closed()
              : messages.agent_request_failed()
        }
        testId="agent-request-receipt"
      />
    );
  }
  if (showInline && inlineBrowser) {
    const handleInlinePlace = (next: AgentBrowserPlace) => {
      if (next === "floating" && inlineKey && inlineElRef.current) {
        recordAgentBrowserOrigin(
          inlineKey,
          inlineElRef.current.getBoundingClientRect()
        );
      }
      inlineBrowser.onPlace(next);
    };
    return (
      <div
        className="comma-agent-browser-inline"
        data-testid="agent-browser-inline-card"
        ref={inlineElRef}
      >
        <AgentBrowserPanel
          binding={inlineBrowser.binding}
          canDock={inlineBrowser.canDock}
          id={panelId}
          onPlace={handleInlinePlace}
          onRefresh={inlineBrowser.onRefresh}
          place="inline"
          workspaceId={inlineBrowser.workspaceId}
        />
      </div>
    );
  }
  const subtitle =
    request.browser.title && request.browser.title !== site
      ? request.browser.title
      : messages.agent_request_browser_body();
  return (
    <AgentCard state="pending" testId="agent-request-card" titleId={titleId}>
      <AgentCardHead
        mark={<GlobeIcon />}
        reason={subtitle}
        title={about}
        titleId={titleId}
      />
      <AgentCardFoot
        actions={
          <Button
            hierarchy="primary"
            iconLeading={<GlobeIcon />}
            isDisabled={!onOpenBrowser}
            onPress={() => {
              if (
                matchesInline &&
                inlineBrowser &&
                (inlineBrowser.place !== "closed" || inlineBrowser.collapsed)
              ) {
                if (inlineKey && inlineBrowser.place === "floating") {
                  const floatingEl = document.querySelector<HTMLElement>(
                    "[data-agent-browser-floating]"
                  );
                  if (floatingEl) {
                    recordAgentBrowserOrigin(
                      inlineKey,
                      floatingEl.getBoundingClientRect()
                    );
                  }
                }
                inlineBrowser.onPlace("closed");
                inlineBrowser.onExpandInline?.();
                return;
              }
              onOpenBrowser?.({
                agentId: request.browser.agentId,
                sessionId: request.browser.sessionId,
              });
            }}
            size="small"
          >
            {browserOpen
              ? messages.agent_request_browser_focus()
              : messages.agent_request_browser_open()}
          </Button>
        }
        lead={
          site ? (
            <span className="truncate text-text-xs text-tertiary">{site}</span>
          ) : null
        }
      />
    </AgentCard>
  );
}

/**
 * A request for this device's position. Sharing asks the system first, sends the position once, and the card becomes
 * the receipt the server answers with; the receipt never shows the coordinates.
 */
function LocationRequestCard({
  request,
  groupId,
  conversationId,
}: {
  request: AgentLocationRequest;
  groupId: string;
  conversationId: string;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const titleId = useId();
  const pending = request.status === "pending";
  const seconds = useSecondsLeft(request.expiresAt, pending);
  const [busy, setBusy] = useState<"locating" | "declining" | null>(null);
  const [note, setNote] = useState<
    "denied" | "unavailable" | "failed" | "decline_failed" | null
  >(null);
  const title = messages.agent_request_location_title();

  const expired = request.status === "expired" || (pending && seconds === 0);
  if (!pending || expired) {
    if (request.status === "completed" && request.outcome === "shared")
      return (
        <AgentReceipt
          about={title}
          label={title}
          outcome={messages.agent_request_location_shared()}
        />
      );
    if (request.status === "completed" && request.outcome === "declined")
      return (
        <AgentReceipt
          about={title}
          icon={<XIcon aria-hidden="true" />}
          label={title}
          muted
          outcome={messages.agent_request_location_declined()}
          testId="agent-request-receipt"
        />
      );
    if (expired)
      return (
        <AgentReceipt
          about={title}
          icon={<ClockIcon aria-hidden="true" />}
          label={title}
          muted
          note={messages.agent_request_location_expired_note()}
          outcome={messages.agent_request_expired()}
          testId="agent-request-receipt"
        />
      );
    return (
      <AgentReceipt
        about={title}
        icon={<ReloadIcon aria-hidden="true" />}
        label={title}
        muted
        outcome={
          request.status === "cancelled"
            ? messages.agent_request_cancelled()
            : messages.agent_request_failed()
        }
        testId="agent-request-receipt"
      />
    );
  }

  const where = { group: groupId, conversation: conversationId, request: request.id };
  // "Always" also turns on Settings › Share location: later messages carry the position without a card.
  const share = (always: boolean) => {
    setBusy("locating");
    setNote(null);
    void authorizeSystemLocation()
      .then((system) =>
        system === "denied"
          ? ({ ok: false, code: "denied", message: "" } as const)
          : devicePosition()
      )
      .then((position) => {
        if (!position.ok) {
          setNote(position.code === "denied" ? "denied" : "unavailable");
          return;
        }
        const { latitude, longitude, accuracy, at } = position.value as {
          latitude: number;
          longitude: number;
          accuracy: number;
          at: string;
        };
        return call("agentRequests.shareLocation", {
          ...where,
          latitude,
          longitude,
          accuracy,
        })
          .then(async () => {
            if (!always) return;
            await call("locationSharing.set", { enabled: true });
            // The next message carries this reading before the window's follow reports one.
            await call("locationSharing.report", {
              position: { latitude, longitude, accuracy, readAt: Date.parse(at) },
            });
          })
          .catch(() => setNote("failed"));
      })
      .finally(() => setBusy(null));
  };
  const decline = () => {
    setBusy("declining");
    setNote(null);
    void call("agentRequests.decline", where)
      .catch(() => setNote("decline_failed"))
      .finally(() => setBusy(null));
  };
  const soon = seconds !== null && seconds <= 30;

  return (
    <AgentCard state="pending" testId="agent-request-card" titleId={titleId}>
      <AgentCardHead
        mark={<MapPinIcon />}
        reason={request.location.reason}
        title={title}
        titleId={titleId}
      />
      <output className="comma-agent-card-note">
        {note === "denied"
          ? messages.agent_request_location_denied()
          : note === "unavailable"
            ? messages.agent_request_location_unavailable()
            : note === "failed"
              ? messages.agent_request_location_failed()
              : note === "decline_failed"
                ? messages.agent_request_decline_failed()
                : ""}
      </output>
      <AgentCardFoot
        actions={
          <>
            <Button
              hierarchy="tertiary-gray"
              isDisabled={busy !== null}
              onPress={decline}
              size="small"
            >
              {messages.agent_request_decline()}
            </Button>
            <Button
              hierarchy="secondary-gray"
              isDisabled={busy !== null}
              onPress={() => share(false)}
              size="small"
            >
              {messages.agent_request_location_share_once()}
            </Button>
            <Button
              hierarchy="primary"
              isDisabled={busy !== null}
              onPress={() => share(true)}
              size="small"
            >
              {messages.agent_request_location_share_always()}
            </Button>
          </>
        }
        lead={
          busy === "locating" ? (
            <output className="comma-agent-card-status">
              <LoadingCircleIcon
                aria-hidden="true"
                className="motion-safe:animate-spin"
              />
              {messages.agent_request_location_locating()}
            </output>
          ) : seconds !== null ? (
            <span
              className="comma-agent-card-time"
              data-soon={soon ? "" : undefined}
              role="timer"
            >
              {soon
                ? messages.agent_request_expires_soon({ time: clock(seconds) })
                : messages.agent_request_expires_in({ time: clock(seconds) })}
            </span>
          ) : null
        }
      />
    </AgentCard>
  );
}

/** A request to connect an account or fill in a credential. */
function AccountRequestCard({
  request,
  groupId,
  conversationId,
}: {
  request: AgentOAuthRequest;
  groupId: string;
  conversationId: string;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const titleId = useId();
  const name = providerName(request.oauth.provider);
  const pending = request.status === "pending";
  const seconds = useSecondsLeft(request.expiresAt, pending);
  // The page was opened here: the card waits for the browser.
  const [opened, setOpened] = useState(false);
  const [declining, setDeclining] = useState(false);
  const [declineFailed, setDeclineFailed] = useState(false);

  // A deadline that passed ends the request, though the server settles it only when it is next read.
  const expired = request.status === "expired" || (pending && seconds === 0);
  if (!pending || expired) {
    const about = requestTitle(request, messages);
    if (request.status === "completed" && request.outcome === "connected")
      return (
        <AgentReceipt
          about={about}
          label={about}
          note={request.oauth.account}
          outcome={
            request.oauth.provider === "secret"
              ? messages.agent_request_saved()
              : request.oauth.provider === "cli"
                ? messages.agent_request_logged_in()
                : messages.agent_request_connected({ name })
          }
          testId="agent-request-receipt"
        />
      );
    if (request.status === "completed" && request.outcome === "declined")
      return (
        <AgentReceipt
          about={about}
          icon={<XIcon aria-hidden="true" />}
          label={about}
          muted
          outcome={messages.agent_request_declined({ name })}
          testId="agent-request-receipt"
        />
      );
    if (expired)
      return (
        <AgentReceipt
          about={about}
          icon={<ClockIcon aria-hidden="true" />}
          label={about}
          muted
          note={messages.agent_request_expired_note()}
          outcome={messages.agent_request_expired()}
          testId="agent-request-receipt"
        />
      );
    return (
      <AgentReceipt
        about={about}
        icon={<ReloadIcon aria-hidden="true" />}
        label={about}
        muted
        outcome={
          request.status === "cancelled"
            ? messages.agent_request_cancelled()
            : messages.agent_request_failed()
        }
        testId="agent-request-receipt"
      />
    );
  }

  const input = request.oauth.input;
  if (input && input.kind !== "device" && input.kind !== "open")
    return (
      <RequestInputCard
        conversationId={conversationId}
        groupId={groupId}
        input={input}
        request={request}
      />
    );

  const url = request.oauth.authorizationUrl;
  const authorize = () => {
    if (!url) return;
    if (input?.kind === "device") void navigator.clipboard?.writeText(input.code);
    setOpened(true);
    void openNativePlatformExternalUrl(url).catch(() => setOpened(false));
  };
  const decline = () => {
    setDeclining(true);
    setDeclineFailed(false);
    void call("agentRequests.decline", {
      group: groupId,
      conversation: conversationId,
      request: request.id,
    })
      .catch(() => setDeclineFailed(true))
      .finally(() => setDeclining(false));
  };
  const soon = seconds !== null && seconds <= 30;
  // A secret with no input on the card is filled in on Comma's own form, not authorized at a provider.
  const form = request.oauth.provider === "secret";
  const account =
    request.oauth.alias !== request.oauth.provider ? request.oauth.alias : null;

  return (
    <AgentCard
      state={opened ? "browser" : "pending"}
      testId="agent-request-card"
      titleId={titleId}
    >
      <AgentCardHead
        mark={requestMark(request)}
        reason={request.oauth.reason}
        title={requestTitle(request, messages)}
        titleId={titleId}
      />
      {input?.kind === "device" ? (
        <div className="comma-agent-card-code">{input.code}</div>
      ) : null}
      {request.oauth.provider !== "cli" &&
      (account || request.oauth.scopes.length > 0) ? (
        <dl className="comma-agent-card-detail">
          {account ? (
            <>
              <dt>{messages.agent_request_account()}</dt>
              <dd>{account}</dd>
            </>
          ) : null}
          {request.oauth.scopes.length > 0 ? (
            <>
              <dt>{messages.agent_request_access()}</dt>
              <dd>{request.oauth.scopes.join(", ")}</dd>
            </>
          ) : null}
        </dl>
      ) : null}
      <output className="comma-agent-card-note">
        {declineFailed
          ? messages.agent_request_decline_failed()
          : opened
            ? ""
            : form
              ? messages.agent_request_form_hint()
              : messages.agent_request_browser_hint()}
      </output>
      <AgentCardFoot
        actions={
          <>
            <Button
              hierarchy="secondary-gray"
              isDisabled={declining}
              onPress={decline}
              size="small"
            >
              {messages.agent_request_decline()}
            </Button>
            <Button
              hierarchy={opened ? "secondary-gray" : "primary"}
              {...(input?.kind === "device" && !opened
                ? { iconLeading: <CopyIcon /> }
                : { iconTrailing: <ArrowUpRightIcon /> })}
              isDisabled={!url}
              onPress={authorize}
              size="small"
            >
              {opened
                ? messages.agent_request_reopen()
                : input?.kind === "device"
                  ? messages.agent_request_login_copy_open()
                  : form
                    ? messages.agent_request_open_form()
                    : messages.agent_request_authorize()}
            </Button>
          </>
        }
        lead={
          opened ? (
            <output className="comma-agent-card-status">
              <LoadingCircleIcon
                aria-hidden="true"
                className="motion-safe:animate-spin"
              />
              {form
                ? messages.agent_request_waiting_form()
                : messages.agent_request_waiting_browser()}
            </output>
          ) : seconds !== null ? (
            <span
              className="comma-agent-card-time"
              data-soon={soon ? "" : undefined}
              role="timer"
            >
              {soon
                ? messages.agent_request_expires_soon({ time: clock(seconds) })
                : messages.agent_request_expires_in({ time: clock(seconds) })}
            </span>
          ) : null
        }
      />
    </AgentCard>
  );
}

/**
 * An Agent asks to use a person's phone in this conversation. Only the owner of the computer the phone is on can
 * answer; the server refuses anyone else, and the card says so.
 */
function PhoneRequestCard({
  request,
  groupId,
  conversationId,
}: {
  request: AgentPhoneRequest;
  groupId: string;
  conversationId: string;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const titleId = useId();
  const pending = request.status === "pending";
  const seconds = useSecondsLeft(request.expiresAt, pending);
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState<"forbidden" | "other" | null>(null);
  const phone = request.phone.title || request.phone.target;
  const about = messages.agent_request_phone_title({ phone });
  // (the same card asks for a computer's iOS Simulator: env.screen)
  const simulator = request.phone.target.startsWith("simulator:");
  const expired = request.status === "expired" || (pending && seconds === 0);
  if (!pending || expired) {
    if (request.status === "completed" && request.outcome === "allowed")
      return (
        <AgentReceipt
          about={about}
          label={about}
          outcome={messages.agent_request_phone_allowed()}
          testId="agent-request-receipt"
        />
      );
    return (
      <AgentReceipt
        about={about}
        icon={expired ? <ClockIcon aria-hidden="true" /> : <XIcon aria-hidden="true" />}
        label={about}
        muted
        outcome={
          expired
            ? messages.agent_request_expired()
            : request.outcome === "denied"
              ? messages.agent_request_phone_denied()
              : messages.agent_request_failed()
        }
        testId="agent-request-receipt"
      />
    );
  }
  const decide = (approved: boolean) => {
    setBusy(true);
    setFailure(null);
    void call("agentRequests.decide", {
      group: groupId,
      conversation: conversationId,
      request: request.id,
      approved,
    })
      .catch((error: unknown) =>
        setFailure(
          (error as { code?: string }).code === "forbidden" ? "forbidden" : "other"
        )
      )
      .finally(() => setBusy(false));
  };
  const soon = seconds !== null && seconds <= 30;
  return (
    <AgentCard state="pending" testId="agent-request-card" titleId={titleId}>
      <AgentCardHead
        mark={<PhoneDynamicIslandIcon />}
        reason={
          simulator
            ? messages.agent_request_simulator_body()
            : messages.agent_request_phone_body()
        }
        title={about}
        titleId={titleId}
      />
      <output className="comma-agent-card-note">
        {failure === "forbidden"
          ? simulator
            ? messages.agent_request_simulator_owner_only()
            : messages.agent_request_phone_owner_only()
          : failure === "other"
            ? messages.agent_request_phone_failed()
            : simulator
              ? messages.agent_request_simulator_hint()
              : messages.agent_request_phone_hint()}
      </output>
      <AgentCardFoot
        actions={
          <>
            <Button
              hierarchy="secondary-gray"
              isDisabled={busy}
              onPress={() => decide(false)}
              size="small"
            >
              {messages.agent_request_phone_deny()}
            </Button>
            <Button
              hierarchy="primary"
              isDisabled={busy}
              onPress={() => decide(true)}
              size="small"
            >
              {messages.agent_request_phone_allow()}
            </Button>
          </>
        }
        lead={
          seconds !== null ? (
            <span
              className="comma-agent-card-time"
              data-soon={soon ? "" : undefined}
              role="timer"
            >
              {soon
                ? messages.agent_request_expires_soon({ time: clock(seconds) })
                : messages.agent_request_expires_in({ time: clock(seconds) })}
            </span>
          ) : null
        }
      />
    </AgentCard>
  );
}

/**
 * A Router asks to install a plugin. Adding it is the Plugins page's install (its browser authorization, key dialog or
 * scan included); the server ends the request once the plugin is installed, by this card or anywhere else.
 */
function PluginRequestCard({
  request,
  groupId,
  conversationId,
}: {
  request: AgentPluginRequest;
  groupId: string;
  conversationId: string;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const installation = usePluginInstall();
  const titleId = useId();
  const { id: pluginId, name, workspace } = request.plugin;
  const pending = request.status === "pending";
  const seconds = useSecondsLeft(request.expiresAt, pending);
  // A scan outlives the request: a new Lark/Feishu install is installed (which ends the request) before the member's
  // own sign-in, its second code, so the card follows the plugin until the scan is over.
  const [scanning, setScanning] = useState(false);
  const { value: catalog } = useTopic(
    pending || scanning ? { topic: "plugins", workspace } : null
  );
  const row =
    catalog?.status === "ready" && catalog.workspace === workspace
      ? catalog.plugins.find((plugin) => plugin.id === pluginId)
      : undefined;
  const activity = row?.activity ?? "idle";
  const scan = activity === "scanning" ? row?.scan : undefined;
  if (scanning !== (scan !== undefined)) setScanning(scan !== undefined);
  const [declining, setDeclining] = useState(false);
  const [declineFailed, setDeclineFailed] = useState(false);
  const title = messages.agent_request_plugin_title({ name });
  const mark = (
    <PluginBrandArtwork
      brand={request.plugin.brand ?? row?.brand ?? pluginId}
      name={name}
    />
  );

  // An install by a scan (Lark, Feishu) shows its code until the member confirms.
  const scanDialog = scan ? (
    <PluginScanDialog
      name={name}
      onCancel={() => installation.cancel({ pluginId, workspaceId: workspace })}
      step={scan.step}
      url={scan.url}
    />
  ) : null;

  const expired = request.status === "expired" || (pending && seconds === 0);
  if (!pending || expired)
    return (
      <>
        <PluginRequestReceipt
          expired={expired}
          name={name}
          request={request}
          title={title}
        />
        {scanDialog}
      </>
    );

  // As on the Plugins page, an authorization waiting on the browser can be started again.
  const browser = activity === "authorizing";
  const busy = (activity !== "idle" && !browser) || declining;
  const add = () => void installation.install({ pluginId, workspaceId: workspace });
  const decline = () => {
    setDeclining(true);
    setDeclineFailed(false);
    void call("agentRequests.decline", {
      group: groupId,
      conversation: conversationId,
      request: request.id,
    })
      .catch(() => setDeclineFailed(true))
      .finally(() => setDeclining(false));
  };
  const soon = seconds !== null && seconds <= 30;

  return (
    <AgentCard
      state={browser ? "browser" : "pending"}
      testId="agent-request-card"
      titleId={titleId}
    >
      <AgentCardHead
        mark={mark}
        reason={request.plugin.reason}
        title={title}
        titleId={titleId}
      />
      <output className="comma-agent-card-note">
        {declineFailed ? messages.agent_request_decline_failed() : ""}
      </output>
      <AgentCardFoot
        actions={
          <>
            <Button
              hierarchy="secondary-gray"
              isDisabled={declining}
              onPress={decline}
              size="small"
            >
              {messages.agent_request_decline()}
            </Button>
            <Button
              hierarchy={browser ? "secondary-gray" : "primary"}
              isDisabled={busy}
              onPress={add}
              size="small"
            >
              {browser
                ? messages.agent_request_reopen()
                : messages.plugins_add_to_comma()}
            </Button>
          </>
        }
        lead={
          activity === "authorizing" || activity === "verifying" ? (
            <output className="comma-agent-card-status">
              <LoadingCircleIcon
                aria-hidden="true"
                className="motion-safe:animate-spin"
              />
              {messages.agent_request_waiting_browser()}
            </output>
          ) : activity === "installing" || activity === "scanning" ? (
            <output className="comma-agent-card-status">
              <LoadingCircleIcon
                aria-hidden="true"
                className="motion-safe:animate-spin"
              />
              {messages.agent_request_plugin_installing()}
            </output>
          ) : seconds !== null ? (
            <span
              className="comma-agent-card-time"
              data-soon={soon ? "" : undefined}
              role="timer"
            >
              {soon
                ? messages.agent_request_expires_soon({ time: clock(seconds) })
                : messages.agent_request_expires_in({ time: clock(seconds) })}
            </span>
          ) : null
        }
      />
      {scanDialog}
    </AgentCard>
  );
}

/** How a Router's plugin install request ended. */
function PluginRequestReceipt({
  request,
  name,
  title,
  expired,
}: {
  request: AgentPluginRequest;
  name: string;
  title: string;
  expired: boolean;
}) {
  const messages = useCommaMessages();
  if (request.status === "completed" && request.outcome === "installed")
    return (
      <AgentReceipt
        about={title}
        label={title}
        outcome={messages.agent_request_plugin_installed({ name })}
        testId="agent-request-receipt"
      />
    );
  if (request.status === "completed" && request.outcome === "declined")
    return (
      <AgentReceipt
        about={title}
        icon={<XIcon aria-hidden="true" />}
        label={title}
        muted
        outcome={messages.agent_request_plugin_declined({ name })}
        testId="agent-request-receipt"
      />
    );
  if (expired)
    return (
      <AgentReceipt
        about={title}
        icon={<ClockIcon aria-hidden="true" />}
        label={title}
        muted
        note={messages.agent_request_plugin_expired_note()}
        outcome={messages.agent_request_expired()}
        testId="agent-request-receipt"
      />
    );
  return (
    <AgentReceipt
      about={title}
      icon={<ReloadIcon aria-hidden="true" />}
      label={title}
      muted
      outcome={
        request.status === "cancelled"
          ? messages.agent_request_cancelled()
          : messages.agent_request_failed()
      }
      testId="agent-request-receipt"
    />
  );
}

/** A Router's New task parameter card: lets the person pick place/recipient, kind, and model, then creates it. */
function TaskCreateRequestCard({
  request,
  groupId,
  conversationId,
  workspaceId,
}: {
  request: AgentTaskCreateRequest;
  groupId: string;
  conversationId: string;
  workspaceId?: string | undefined;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const activeWorkspaceId = useActiveWorkspaceId();
  const workspace = workspaceId ?? activeWorkspaceId ?? "";
  const titleId = useId();
  const pending = request.status === "pending";
  const seconds = useSecondsLeft(request.expiresAt, pending);
  const [cancelling, setCancelling] = useState(false);
  const [cancelFailed, setCancelFailed] = useState(false);

  const expired = request.status === "expired" || (pending && seconds === 0);
  if (!pending || expired) {
    return <TaskCreateRequestReceipt expired={expired} request={request} />;
  }

  // The person asked for this card: cancelling it ends the request as declined. Its time runs out unshown, as a
  // chosen action's does, rather than counting down as a permission's does.
  const cancel = () => {
    setCancelling(true);
    setCancelFailed(false);
    void call("agentRequests.decline", {
      group: groupId,
      conversation: conversationId,
      request: request.id,
    })
      .catch(() => setCancelFailed(true))
      .finally(() => setCancelling(false));
  };

  return (
    <NewStationTaskDialog
      agentCard={{
        titleId,
        requestId: request.id,
        cancelling,
        cancelError: cancelFailed
          ? messages.agent_request_task_create_cancel_failed()
          : undefined,
        onCancel: cancel,
        onCompleted: async (result) => {
          await call("agentRequests.completeTaskCreate", {
            group: groupId,
            conversation: conversationId,
            request: request.id,
            kind: result.kind,
            ...(result.conversationId ? { conversationId: result.conversationId } : {}),
            ...(result.groupId ? { groupId: result.groupId } : {}),
            ...(result.requestId ? { requestId: result.requestId } : {}),
            ...(result.targetLabel ? { targetLabel: result.targetLabel } : {}),
            ...(result.modelLabel ? { modelLabel: result.modelLabel } : {}),
          });
        },
      }}
      initialText={request.taskCreate.prompt}
      onClose={() => {}}
      workspace={workspace}
    />
  );
}

/** How a Router's New task card ended. */
function TaskCreateRequestReceipt({
  request,
  expired,
}: {
  request: AgentTaskCreateRequest;
  expired: boolean;
}) {
  const messages = useCommaMessages();
  const about =
    request.taskCreate.title ||
    request.taskCreate.prompt ||
    messages.agent_request_task_create_title();

  if (request.status === "completed" && request.outcome === "created") {
    const result = request.taskCreate.result;
    const outcome =
      result?.kind === "request"
        ? messages.agent_request_task_create_request_sent()
        : result?.kind === "together"
          ? messages.agent_request_task_create_together_started()
          : messages.agent_request_task_create_created();
    const note = [result?.targetLabel, result?.modelLabel]
      .filter((part): part is string => Boolean(part))
      .join(" / ");
    return (
      <AgentReceipt
        about={about}
        label={about}
        note={note || undefined}
        outcome={outcome}
        testId="agent-request-receipt"
      />
    );
  }

  if (request.status === "completed" && request.outcome === "declined") {
    return (
      <AgentReceipt
        about={about}
        icon={<XIcon aria-hidden="true" />}
        label={about}
        muted
        outcome={messages.agent_request_task_create_cancelled()}
        testId="agent-request-receipt"
      />
    );
  }

  if (expired) {
    return (
      <AgentReceipt
        about={about}
        icon={<ClockIcon aria-hidden="true" />}
        label={about}
        muted
        note={messages.agent_request_task_create_expired_note()}
        outcome={messages.agent_request_expired()}
        testId="agent-request-receipt"
      />
    );
  }

  return (
    <AgentReceipt
      about={about}
      icon={<ReloadIcon aria-hidden="true" />}
      label={about}
      muted
      outcome={
        request.status === "cancelled"
          ? messages.agent_request_cancelled()
          : messages.agent_request_failed()
      }
      testId="agent-request-receipt"
    />
  );
}
