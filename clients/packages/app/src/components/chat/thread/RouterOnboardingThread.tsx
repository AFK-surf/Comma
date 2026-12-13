import { type OnboardingTaskCard, useCall, useTopic } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import type {
  RecommendationDocumentPart,
  RecommendationEnvelope,
  RecommendationSource,
} from "@comma/recommendation-contract";
import { ChevronRightSmallIcon } from "@comma/ui/components/icons";
import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
} from "react";
import { LinkProviderIcon } from "../../links/linkPreviewCards";
import { useOnboardingOpen } from "../../onboarding/onboardingPresence";
import { PluginBrandArtwork } from "../../plugins/PluginBrandArtwork";
import { usePluginInstall } from "../../plugins/pluginInstall";
import { parseRenderableRecommendationCard } from "../../recommendations/briefingShared";
import { MessageAvatar } from "./rows/MessageAvatar";

export interface RouterOnboardingProps {
  assistantName?: string | undefined;
  onOpenPlugins?: (() => void) | undefined;
  onSendPrompt: (prompt: string) => void;
  userName?: string | undefined;
  workspaceId: string;
}

interface RecommendedTaskRow {
  id: string;
  title: string;
  subtitle?: string | undefined;
  prompt: string;
  source?: RecommendationSource | undefined;
  brand: string;
}

function enterStyle(delayMs: number): CSSProperties {
  return { "--comma-ob-delay": `${delayMs}ms` } as CSSProperties;
}

function plainTextFromParts(parts: readonly RecommendationDocumentPart[]): string {
  return parts
    .map((part) => {
      if (part.kind === "markdown") return part.text;
      if (part.kind === "inline-link") return part.link.objective ?? part.link.label;
      return part.task.label;
    })
    .join("")
    .replace(/\s+/g, " ")
    .trim();
}

function resolveRecommendationSource(
  sources: readonly RecommendationSource[],
  id: string | undefined
): RecommendationSource | undefined {
  if (!id) return undefined;
  return sources.find((s) => s.connectionId === id || s.appId === id);
}

function extractRecommendedTasks(
  envelope: RecommendationEnvelope | null | undefined
): RecommendedTaskRow[] {
  const cards = envelope?.snapshot?.cards;
  if (!cards || cards.length === 0) return [];
  const sources = envelope?.settings.sources ?? [];
  const rows: RecommendedTaskRow[] = [];
  const seen = new Set<string>();

  for (const rawCard of cards) {
    const card = parseRenderableRecommendationCard(rawCard);
    if (!card) continue;
    const cardSource =
      card.sourceIds.length === 1
        ? resolveRecommendationSource(sources, card.sourceIds[0])
        : undefined;

    for (const item of card.items) {
      if (
        item.action.type !== "send_to_comma" &&
        item.action.type !== "open_task_form"
      ) {
        continue;
      }
      const prompt = item.action.prompt.trim();
      if (!prompt) continue;

      let title = "";
      let itemSource: RecommendationSource | undefined = cardSource;
      let contextLabel: string | undefined;

      if (card.template === "media-list@1") {
        const mediaItem = item as { title: string; description?: string | undefined };
        title = mediaItem.title.trim();
        contextLabel = mediaItem.description?.trim() || undefined;
      } else {
        const textItem = item as { parts: readonly RecommendationDocumentPart[] };
        const linkPart = textItem.parts.find(
          (p): p is Extract<RecommendationDocumentPart, { kind: "inline-link" }> =>
            p.kind === "inline-link"
        );
        if (linkPart) {
          itemSource =
            resolveRecommendationSource(sources, linkPart.link.sourceId) ?? itemSource;
          title = (linkPart.link.objective ?? linkPart.link.label).trim();
          const originSub =
            linkPart.link.origin?.channel ??
            linkPart.link.origin?.subject ??
            linkPart.link.origin?.author;
          if (originSub && originSub.toLowerCase() !== title.toLowerCase()) {
            contextLabel = originSub;
          }
        }
        if (!title) {
          title = plainTextFromParts(textItem.parts);
        }
      }

      if (!title) continue;
      const key = `${card.id}:${item.id}`;
      if (seen.has(key)) continue;
      seen.add(key);

      const appName = itemSource?.appName;
      const subtitle =
        appName && contextLabel
          ? `${appName} — ${contextLabel}`
          : appName || contextLabel || card.title;

      rows.push({
        id: key,
        title,
        subtitle,
        prompt,
        source: itemSource,
        brand: itemSource?.appId ?? "comma",
      });
    }
  }
  return rows;
}

/**
 * Task-first, proactive empty state inside the Web & Desktop Router chat.
 * Uses live `plugins` catalog state so OAuth completion immediately unblocks
 * rows without waiting for an `onboardingTasks` refetch. Once any platform is
 * connected, triggers a past-7-days scan via `recommendations` and lists
 * recommended tasks with their platform logos for one-click task creation.
 */
export function RouterOnboardingThread({
  assistantName,
  fallback,
  onOpenPlugins,
  onSendPrompt,
  userName,
  workspaceId,
}: RouterOnboardingProps & { fallback: ReactNode }) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const onboardingOpen = useOnboardingOpen();
  const timezone = useMemo(() => Intl.DateTimeFormat().resolvedOptions().timeZone, []);
  const call = useCall?.();
  const { value: onboardingTasks } = useTopic({
    topic: "onboardingTasks",
    workspace: workspaceId,
    locale,
  });
  const { value: pluginsCatalog } = useTopic({
    topic: "plugins",
    workspace: workspaceId,
  });
  const { value: recommendations } = useTopic(
    workspaceId && !onboardingOpen
      ? {
          topic: "recommendations",
          workspace: workspaceId,
          timezone,
          locale,
        }
      : null
  );
  const { cancel: cancelInstall, install } = usePluginInstall();

  const [pendingTaskId, setPendingTaskId] = useState<string | null>(null);
  const [pendingPluginId, setPendingPluginId] = useState<string | null>(null);
  const [postAuthScanning, setPostAuthScanning] = useState(false);
  const sentTaskRef = useRef<string | null>(null);
  const startedRecommendationsForRef = useRef<string | null>(null);
  const prevInstalledCountRef = useRef<number | null>(null);

  // Reset per-workspace transient state whenever the active workspace changes.
  useEffect(() => {
    setPendingTaskId(null);
    setPendingPluginId(null);
    setPostAuthScanning(false);
    sentTaskRef.current = null;
    startedRecommendationsForRef.current = null;
    prevInstalledCountRef.current = null;
  }, [workspaceId]);

  const readyData =
    onboardingTasks && onboardingTasks.tasks.length > 0 ? onboardingTasks : undefined;

  const pluginsReady =
    pluginsCatalog != null &&
    pluginsCatalog.status === "ready" &&
    Array.isArray(pluginsCatalog.plugins);

  const liveInstalledIds = useMemo(() => {
    const ids = new Set<string>();
    if (pluginsReady && pluginsCatalog) {
      for (const plugin of pluginsCatalog.plugins) {
        if (plugin.installed) ids.add(plugin.id);
      }
    }
    return ids;
  }, [pluginsCatalog, pluginsReady]);

  const isPluginInstalled = useCallback(
    (req: { id: string; installed: boolean }) =>
      liveInstalledIds.has(req.id) || (!pluginsReady && req.installed),
    [liveInstalledIds, pluginsReady]
  );

  const connectedPlugins = useMemo(() => {
    const byId = new Map<string, { id: string; name: string; brand: string }>();
    if (pluginsReady && pluginsCatalog) {
      for (const plugin of pluginsCatalog.plugins) {
        if (plugin.installed) {
          byId.set(plugin.id, {
            id: plugin.id,
            name: plugin.name,
            brand: plugin.brand ?? plugin.id,
          });
        }
      }
    }
    if (readyData) {
      for (const task of readyData.tasks) {
        for (const req of task.requiredPlugins) {
          if (isPluginInstalled(req) && !byId.has(req.id)) {
            byId.set(req.id, { id: req.id, name: req.name, brand: req.brand });
          }
        }
      }
    }
    return [...byId.values()];
  }, [isPluginInstalled, pluginsCatalog, pluginsReady, readyData]);

  const hasConnectedPlugin = connectedPlugins.length > 0;

  const recommendedTasks = useMemo(
    () => extractRecommendedTasks(recommendations?.envelope),
    [recommendations?.envelope]
  );

  const recommendationsActive =
    recommendations != null &&
    typeof recommendations === "object" &&
    "envelope" in recommendations;

  const isScanning =
    hasConnectedPlugin &&
    recommendedTasks.length === 0 &&
    (postAuthScanning ||
      recommendations?.discovering === true ||
      recommendations?.refreshing === true ||
      recommendations?.envelope?.state === "refreshing");

  // Track installed plugin count from the initial mount (even when 0) so connecting
  // the very first platform reliably flips `postAuthScanning` and kicks off a scan.
  useEffect(() => {
    if (!workspaceId || onboardingOpen) return;
    const prev = prevInstalledCountRef.current;
    prevInstalledCountRef.current = connectedPlugins.length;
    if (!hasConnectedPlugin || !call) return;

    const newlyConnected = prev !== null && connectedPlugins.length > prev;
    if (startedRecommendationsForRef.current !== workspaceId) {
      startedRecommendationsForRef.current = workspaceId;
      if (newlyConnected) setPostAuthScanning(true);
      void call("recommendations.start", {
        workspace: workspaceId,
        timezone,
      }).catch(() => undefined);
    } else if (newlyConnected) {
      setPostAuthScanning(true);
      void call("recommendations.refresh", {
        workspace: workspaceId,
      }).catch(() => undefined);
    }
  }, [
    call,
    connectedPlugins.length,
    hasConnectedPlugin,
    onboardingOpen,
    timezone,
    workspaceId,
  ]);

  // Clear local postAuthScanning flag once a snapshot or terminal state arrives.
  useEffect(() => {
    if (!postAuthScanning) return;
    if (recommendedTasks.length > 0) {
      setPostAuthScanning(false);
      return;
    }
    const state = recommendations?.envelope?.state;
    if (
      !recommendations?.discovering &&
      !recommendations?.refreshing &&
      (state === "fresh" || state === "error")
    ) {
      setPostAuthScanning(false);
    }
  }, [
    postAuthScanning,
    recommendedTasks.length,
    recommendations?.discovering,
    recommendations?.envelope?.state,
    recommendations?.refreshing,
  ]);

  // When a task card's OAuth completes (observed via live `plugins` catalog or `onboardingTasks`):
  // - If `recommendations` is wired, stay in-chat and trigger/show the past-7-days
  //   recommended tasks with platform logos once ready;
  // - Otherwise (recommendations topic unavailable), send the chosen task's prompt directly.
  useEffect(() => {
    if (!readyData || !pendingTaskId) return;
    const task = readyData.tasks.find((t) => t.id === pendingTaskId);
    if (!task) return;
    const stillMissing = task.requiredPlugins.some((p) => !isPluginInstalled(p));
    if (!stillMissing && sentTaskRef.current !== task.id) {
      setPendingTaskId(null);
      setPendingPluginId(null);
      if (recommendationsActive) {
        if (recommendedTasks.length === 0) {
          setPostAuthScanning(true);
          if (
            call &&
            workspaceId &&
            startedRecommendationsForRef.current !== workspaceId
          ) {
            startedRecommendationsForRef.current = workspaceId;
            void call("recommendations.start", {
              workspace: workspaceId,
              timezone,
            }).catch(() => undefined);
          }
        }
        return;
      }
      sentTaskRef.current = task.id;
      onSendPrompt(task.prompt);
    }
  }, [
    call,
    isPluginInstalled,
    onSendPrompt,
    pendingTaskId,
    readyData,
    recommendationsActive,
    recommendedTasks.length,
    timezone,
    workspaceId,
  ]);

  const handleSelectTask = useCallback(
    async (task: OnboardingTaskCard) => {
      const missing = task.requiredPlugins.find((p) => !isPluginInstalled(p));
      if (!missing) {
        onSendPrompt(task.prompt);
        return;
      }
      setPendingTaskId(task.id);
      setPendingPluginId(missing.id);
      try {
        await install({
          origin: "onboarding",
          pluginId: missing.id,
          workspaceId,
        });
      } catch {
        setPendingTaskId(null);
        setPendingPluginId(null);
      }
    },
    [install, isPluginInstalled, onSendPrompt, workspaceId]
  );

  const handleCancelAuth = useCallback(() => {
    if (pendingPluginId) {
      cancelInstall({ pluginId: pendingPluginId, workspaceId });
    }
    setPendingTaskId(null);
    setPendingPluginId(null);
  }, [cancelInstall, pendingPluginId, workspaceId]);

  if (!readyData && recommendedTasks.length === 0) {
    return <>{fallback}</>;
  }

  const speaker = assistantName?.trim() || "Comma";
  const trimmedUser = userName?.trim();
  const isComputer = readyData?.source === "computer";
  const showingRecommendations = recommendedTasks.length > 0;

  const introLines = showingRecommendations
    ? [
        messages.router_onboarding_weekly_found(),
        messages.router_onboarding_weekly_pick(),
      ]
    : isComputer
      ? [
          readyData.deviceName
            ? messages.router_onboarding_computer({ device: readyData.deviceName })
            : messages.router_onboarding_computer_generic(),
          messages.router_onboarding_computer_pick(),
        ]
      : [
          trimmedUser
            ? messages.router_onboarding_greeting_named({
                assistant: speaker,
                user: trimmedUser,
              })
            : messages.router_onboarding_greeting({ assistant: speaker }),
          messages.router_onboarding_value(),
          messages.router_onboarding_pick(),
        ];

  const cardDelayMs = introLines.length * 130 + 60;

  return (
    <div
      className="comma-router-onboarding"
      data-onboarding-hold={onboardingOpen ? "true" : undefined}
      data-testid="router-onboarding"
    >
      <div className="comma-router-onboarding__thread">
        <div
          className="comma-router-onboarding__speaker comma-router-onboarding__enter"
          style={enterStyle(0)}
        >
          {speaker}
        </div>
        <div className="comma-router-onboarding__bubbles">
          <div
            className="comma-router-onboarding__avatar comma-router-onboarding__enter"
            style={enterStyle(40)}
          >
            <MessageAvatar actorRole="router" displayName={speaker} />
          </div>
          <div className="comma-router-onboarding__bubble-stack">
            {introLines.map((line, index) => (
              <div
                className="comma-router-onboarding__bubble comma-router-onboarding__enter"
                data-last={index === introLines.length - 1 ? "true" : undefined}
                key={index}
                style={enterStyle(index * 130)}
              >
                {line}
              </div>
            ))}
          </div>
        </div>
      </div>

      {isScanning ? (
        <div
          className="comma-router-onboarding__scanning comma-router-onboarding__enter"
          data-testid="router-onboarding-scanning"
          style={enterStyle(Math.max(180, cardDelayMs - 50))}
        >
          <span aria-hidden="true" className="comma-router-onboarding__scanning-logos">
            {connectedPlugins.slice(0, 4).map((plugin) => (
              <span className="comma-router-onboarding__scanning-logo" key={plugin.id}>
                <PluginBrandArtwork brand={plugin.brand} name={plugin.name} />
              </span>
            ))}
          </span>
          <span className="comma-router-onboarding__scanning-text comma-shiny-text">
            {messages.router_onboarding_weekly_scanning()}
          </span>
        </div>
      ) : null}

      <div
        className="comma-router-onboarding__card-group comma-router-onboarding__enter"
        style={enterStyle(cardDelayMs)}
      >
        {showingRecommendations ? (
          <ul
            className="comma-router-onboarding__cards"
            data-testid="router-onboarding-recommendations"
          >
            {recommendedTasks.map((item) => (
              <li className="comma-router-onboarding__card" key={item.id}>
                <button
                  className="comma-router-onboarding__card-button"
                  onClick={() => onSendPrompt(item.prompt)}
                  type="button"
                >
                  <span
                    aria-hidden="true"
                    className="comma-router-onboarding__card-icon"
                  >
                    {item.source ? (
                      <LinkProviderIcon source={item.source} />
                    ) : item.brand === "comma" ? (
                      <MessageAvatar actorRole="router" displayName={speaker} />
                    ) : (
                      <PluginBrandArtwork brand={item.brand} name={item.title} />
                    )}
                  </span>
                  <span className="comma-router-onboarding__card-body">
                    <span className="comma-router-onboarding__card-title">
                      {item.title}
                    </span>
                    {item.subtitle ? (
                      <span className="comma-router-onboarding__card-reason">
                        {item.subtitle}
                      </span>
                    ) : null}
                  </span>
                  <span className="comma-router-onboarding__action" data-ready="true">
                    {messages.router_onboarding_create_task()}
                  </span>
                </button>
              </li>
            ))}
          </ul>
        ) : readyData ? (
          <ul className="comma-router-onboarding__cards">
            {readyData.tasks.map((task) => {
              const missing = task.requiredPlugins.find((p) => !isPluginInstalled(p));
              const isAuthorizing = pendingTaskId === task.id;
              const serviceLabel = missing
                ? missing.name
                : task.requiredPlugins.map((p) => p.name).join(" & ");
              const actionLabel =
                task.requiredPlugins.length === 0
                  ? messages.router_onboarding_no_app()
                  : missing
                    ? messages.router_onboarding_requires({ service: missing.name })
                    : messages.router_onboarding_ready({ service: serviceLabel });
              const subtitle =
                task.reason ||
                (task.requiredPlugins.length > 0 && !missing
                  ? serviceLabel
                  : undefined);

              const rowMain = (
                <>
                  <span
                    aria-hidden="true"
                    className="comma-router-onboarding__card-icon"
                  >
                    {task.brand === "comma" ? (
                      <MessageAvatar actorRole="router" displayName={speaker} />
                    ) : (
                      <PluginBrandArtwork brand={task.brand} name={task.title} />
                    )}
                  </span>
                  <span className="comma-router-onboarding__card-body">
                    <span className="comma-router-onboarding__card-title">
                      {task.title}
                    </span>
                    {subtitle ? (
                      <span className="comma-router-onboarding__card-reason">
                        {subtitle}
                      </span>
                    ) : null}
                  </span>
                </>
              );

              return (
                <li
                  className="comma-router-onboarding__card"
                  data-authorizing={isAuthorizing ? "true" : undefined}
                  key={task.id}
                >
                  {isAuthorizing && missing ? (
                    <div className="comma-router-onboarding__card-row">
                      <div className="comma-router-onboarding__card-head">
                        {rowMain}
                        <button
                          className="comma-router-onboarding__cancel-button"
                          onClick={handleCancelAuth}
                          type="button"
                        >
                          {messages.router_onboarding_cancel()}
                        </button>
                      </div>
                      <div className="comma-router-onboarding__auth-bar">
                        <span className="comma-router-onboarding__auth-note">
                          {messages.router_onboarding_authorizing({
                            service: missing.name,
                          })}
                        </span>
                      </div>
                    </div>
                  ) : (
                    <button
                      className="comma-router-onboarding__card-button"
                      onClick={() => void handleSelectTask(task)}
                      type="button"
                    >
                      {rowMain}
                      <span
                        className="comma-router-onboarding__action"
                        data-ready={missing ? undefined : "true"}
                      >
                        {actionLabel}
                      </span>
                    </button>
                  )}
                </li>
              );
            })}
          </ul>
        ) : null}

        {onOpenPlugins ? (
          <div className="comma-router-onboarding__footer">
            <button
              className="comma-router-onboarding__footer-button"
              onClick={onOpenPlugins}
              type="button"
            >
              <span>
                {hasConnectedPlugin
                  ? messages.router_onboarding_manage_apps()
                  : messages.router_onboarding_connect_other()}
              </span>
              <ChevronRightSmallIcon
                aria-hidden="true"
                className="comma-router-onboarding__footer-chevron"
              />
            </button>
          </div>
        ) : null}
      </div>
    </div>
  );
}
