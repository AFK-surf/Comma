import { uiClock } from "@comma/ui/clock";
import type {
  RecommendationAction,
  RecommendationCard,
  RecommendationEnvelope,
  RecommendationGeneratedCard,
  RecommendationSource,
} from "@comma/recommendation-contract";
import { recommendationGeneratedCardSchema } from "@comma/recommendation-contract";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import {
  GithubProviderLogo,
  GoogleDriveProviderLogo,
  LinearProviderLogo,
  normalizeProviderBrandName,
  SlackProviderLogo,
} from "@comma/ui/components/provider-brand-logos";
import type { ReactNode } from "react";
import { LinkProviderIcon } from "../links/linkPreviewCards";

/** A Routine prompt staged above the composer, with the source it came from. */
export type RecommendationComposerPrompt = {
  /** The connected source behind the prompt, used for the chip's provider mark. */
  source?: RecommendationSource | undefined;
  /** The source page to open beside the chat when the prompt is sent. */
  sourceUrl?: string | undefined;
  text: string;
};

/**
 * What a member's briefing says while it has no snapshot on the Home desk's
 * deck: being generated, finding the member's sources, ready to be made, or
 * waiting for an app to read. Nothing while no envelope was read.
 */
export function RecommendationsNoBriefing({
  discovering,
  envelope,
  isRefreshing,
  onConnectApps,
}: {
  discovering: boolean;
  envelope: RecommendationEnvelope | undefined;
  isRefreshing: boolean;
  onConnectApps?: (() => void) | undefined;
}) {
  const messages = useCommaMessages();
  // A refresh is generating from the moment the member asks for it: the
  // request itself collects the sources before the server reports the run,
  // and the failure copy must not stay on screen through that.
  if (isRefreshing)
    return (
      <RecommendationsEmptyState
        sources={envelope?.settings.sources}
        testId="recommendations-generating"
      >
        <p className="comma-recommendations-empty-copy comma-recommendations-generating comma-shiny-text">
          {messages.recommendations_generating()}
        </p>
      </RecommendationsEmptyState>
    );
  if (!envelope) return null;
  if (discovering)
    return (
      <RecommendationsEmptyState
        sources={envelope.settings.sources}
        testId="recommendations-discovering"
      >
        <p className="comma-recommendations-empty-copy">
          {messages.recommendations_discovering_sources()}
        </p>
      </RecommendationsEmptyState>
    );
  if (envelope.settings.sources.some((source) => source.enabled))
    return (
      <RecommendationsEmptyState
        sources={envelope.settings.sources}
        testId="recommendations-ready"
      >
        <p className="comma-recommendations-empty-copy">
          {envelope.lastError === "renderer_declined"
            ? messages.recommendations_nothing_new()
            : messages.recommendations_ready()}
        </p>
      </RecommendationsEmptyState>
    );
  return (
    <RecommendationsEmptyState
      sources={envelope.settings.sources}
      testId="recommendations-empty"
    >
      <p className="comma-recommendations-empty-copy">
        {messages.recommendations_empty()}
      </p>
      {onConnectApps ? (
        <Button
          className="comma-recommendations-empty-action h-7 px-lg"
          hierarchy="secondary-gray"
          onPress={onConnectApps}
          size="medium"
        >
          {messages.recommendations_connect_apps()}
        </Button>
      ) : null}
    </RecommendationsEmptyState>
  );
}

// Decorative sample of the apps Comma briefs from, shown before any source is
// connected; once sources exist their own marks are shown instead.
const sampleSourceLogos = [
  <LinearProviderLogo key="linear" />,
  <SlackProviderLogo key="slack" />,
  <GithubProviderLogo key="github" />,
  <GoogleDriveProviderLogo key="google-drive" />,
];
const maxEmptyStateSourceLogos = sampleSourceLogos.length;

export function dedupeSourcesByApp(
  sources: readonly RecommendationSource[]
): RecommendationSource[] {
  const seen = new Set<string>();
  const unique: RecommendationSource[] = [];
  for (const source of sources) {
    const normalizedId = source.appId
      ? (normalizeProviderBrandName(source.appId) ??
        source.appId.toLowerCase().replace(/[^a-z0-9]/g, ""))
      : "";
    const normalizedName = (source.appName ?? "")
      .trim()
      .toLowerCase()
      .replace(/\s+/g, " ");
    const key = normalizedId || normalizedName || source.connectionId;
    if (seen.has(key)) continue;
    seen.add(key);
    unique.push(source);
  }
  return unique;
}

function RecommendationsEmptyState({
  children,
  sources,
  testId,
}: {
  children: ReactNode;
  sources: readonly RecommendationSource[] | undefined;
  testId: string;
}) {
  const connectedSources = dedupeSourcesByApp(
    (sources ?? []).filter((source) => source.enabled)
  ).slice(0, maxEmptyStateSourceLogos);
  return (
    <div className="comma-recommendations-empty-state" data-testid={testId}>
      <div aria-hidden="true" className="comma-recommendations-empty-logos">
        {connectedSources.length > 0
          ? connectedSources.map((source) => (
              <LinkProviderIcon key={source.connectionId} source={source} />
            ))
          : sampleSourceLogos}
      </div>
      {children}
    </div>
  );
}

export function parseRenderableRecommendationCard(
  card: RecommendationCard
): RecommendationGeneratedCard | undefined {
  // Keep this check independent from the shared parser: Vite can retain an older
  // optimized workspace dependency while hot-reloading this component.
  if (card.template !== "text-list@1" && card.template !== "media-list@1") {
    return undefined;
  }
  const parsed = recommendationGeneratedCardSchema.safeParse(card);
  if (!parsed.success) return undefined;
  const known = parsed.data;
  if (
    known.items.some((item) => !hasRenderableAction(item)) ||
    ("footerAction" in known &&
      known.footerAction !== undefined &&
      !isRenderableAction(known.footerAction))
  ) {
    return undefined;
  }
  return known;
}

function hasRenderableAction(
  value: unknown
): value is { action: RecommendationAction } {
  if (!value || typeof value !== "object" || !("action" in value)) return false;
  return isRenderableAction(value.action);
}

function isRenderableAction(value: unknown): value is RecommendationAction {
  if (!value || typeof value !== "object") return false;
  if (!("type" in value) || !("label" in value) || !("requiresConfirmation" in value)) {
    return false;
  }
  if (
    typeof value.label !== "string" ||
    value.label.length === 0 ||
    typeof value.requiresConfirmation !== "boolean"
  ) {
    return false;
  }

  if (value.type === "open_url") {
    return "href" in value && typeof value.href === "string";
  }
  if (value.type === "open_task_form" || value.type === "send_to_comma") {
    return "prompt" in value && typeof value.prompt === "string";
  }
  return false;
}

/** The briefing heading, always "<time-of-day greeting>, <name>". */
export function briefingGreeting(
  messages: ReturnType<typeof useCommaMessages>,
  name: string,
  now: Date = new Date(uiClock.now())
): string {
  const hour = now.getHours();
  if (hour < 12) return messages.recommendations_greeting_morning({ name });
  if (hour < 18) return messages.recommendations_greeting_afternoon({ name });
  return messages.recommendations_greeting_evening({ name });
}
