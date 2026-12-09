import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider, useCommaMessages } from "@comma/i18n/react";
import type {
  RecommendationCard,
  RecommendationEnvelope,
} from "@comma/recommendation-contract";
import { render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import {
  briefingGreeting,
  parseRenderableRecommendationCard,
  RecommendationsNoBriefing,
} from "../briefingShared";

function GreetingProbe({ hour, name }: { hour: number; name: string }) {
  const messages = useCommaMessages();
  const date = new Date(2026, 11, 8, hour, 0, 0);
  return <span data-testid="greeting">{briefingGreeting(messages, name, date)}</span>;
}

function makeEnvelope(
  overrides: Partial<RecommendationEnvelope> = {}
): RecommendationEnvelope {
  return {
    settings: {
      autoEnableNewSources: true,
      schedule: { enabled: true, hour: 8, minute: 0, timezone: "UTC" },
      sourceRevision: 1,
      sources: [],
      sourcesCheckedAt: "2026-12-08T00:00:00Z",
    },
    snapshot: null,
    state: "empty",
    ...overrides,
  };
}

describe("briefingShared", () => {
  beforeEach(() => {
    initializeCommaI18n(["en"]);
  });

  it("greets by time of day", () => {
    const { rerender } = render(
      <CommaI18nProvider>
        <GreetingProbe hour={9} name="Ada" />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("greeting")).toHaveTextContent("Good morning, Ada");

    rerender(
      <CommaI18nProvider>
        <GreetingProbe hour={14} name="Ada" />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("greeting")).toHaveTextContent("Good afternoon, Ada");

    rerender(
      <CommaI18nProvider>
        <GreetingProbe hour={20} name="Ada" />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("greeting")).toHaveTextContent("Good evening, Ada");
  });

  it("renders empty, discovering, ready, and generating briefing states", async () => {
    const onConnectApps = vi.fn();
    const { rerender } = render(
      <CommaI18nProvider>
        <RecommendationsNoBriefing
          discovering={false}
          envelope={makeEnvelope()}
          isRefreshing={false}
          onConnectApps={onConnectApps}
        />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("recommendations-empty")).toBeVisible();
    await userEvent.click(screen.getByRole("button", { name: "Connect apps" }));
    expect(onConnectApps).toHaveBeenCalledOnce();

    rerender(
      <CommaI18nProvider>
        <RecommendationsNoBriefing
          discovering
          envelope={makeEnvelope()}
          isRefreshing={false}
        />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("recommendations-discovering")).toBeVisible();

    rerender(
      <CommaI18nProvider>
        <RecommendationsNoBriefing
          discovering={false}
          envelope={makeEnvelope({
            settings: {
              ...makeEnvelope().settings,
              sources: [
                {
                  appId: "linear",
                  appName: "Linear",
                  connectionId: "conn-1",
                  enabled: true,
                  kind: "composio",
                  label: "Linear",
                },
              ],
            },
          })}
          isRefreshing={false}
        />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("recommendations-ready")).toBeVisible();

    rerender(
      <CommaI18nProvider>
        <RecommendationsNoBriefing
          discovering={false}
          envelope={undefined}
          isRefreshing
        />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("recommendations-generating")).toBeVisible();
  });

  it("deduplicates provider logos when multiple accounts share the same app", () => {
    const envelope = makeEnvelope({
      settings: {
        ...makeEnvelope().settings,
        sources: [
          {
            appId: "github",
            appName: "GitHub",
            connectionId: "conn-github",
            enabled: true,
            kind: "composio",
            label: "GitHub",
          },
          {
            appId: "gmail",
            appName: "Gmail",
            connectionId: "conn-gmail-1",
            enabled: true,
            kind: "composio",
            label: "Gmail",
          },
          {
            appId: "gmail",
            appName: "Gmail",
            connectionId: "conn-gmail-2",
            enabled: true,
            kind: "composio",
            label: "Gmail",
          },
          {
            appId: "googlecalendar",
            appName: "Google Calendar",
            connectionId: "conn-cal",
            enabled: true,
            kind: "composio",
            label: "Google Calendar",
          },
        ],
      },
    });
    const { container } = render(
      <CommaI18nProvider>
        <RecommendationsNoBriefing
          discovering={false}
          envelope={envelope}
          isRefreshing
        />
      </CommaI18nProvider>
    );
    const logos = container.querySelector(".comma-recommendations-empty-logos");
    expect(logos?.children).toHaveLength(3);
  });

  it("validates supported recommendation card templates and rejects malformed actions", () => {
    const validItem = {
      action: {
        label: "Review",
        prompt: "Review COMMA-1",
        requiresConfirmation: true as const,
        type: "send_to_comma" as const,
      },
      id: "item-1",
      parts: [{ kind: "markdown" as const, text: "Review COMMA-1" }],
    };
    const valid: RecommendationCard = {
      fallbackText: "Review COMMA-1",
      id: "linear",
      items: [validItem],
      sourceIds: ["conn-1"],
      template: "text-list@1",
      title: "Linear",
    };
    expect(parseRenderableRecommendationCard(valid)).toEqual(valid);

    const unsupported = {
      ...valid,
      template: "unknown@1",
    } as unknown as RecommendationCard;
    expect(parseRenderableRecommendationCard(unsupported)).toBeUndefined();

    const emptyLabel = {
      ...valid,
      items: [
        {
          ...validItem,
          action: { ...validItem.action, label: "" },
        },
      ],
    } as unknown as RecommendationCard;
    expect(parseRenderableRecommendationCard(emptyLabel)).toBeUndefined();
  });
});
