import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { useEffect, useState } from "react";
import { BftApiError } from "./api";
import {
  coverageProviders,
  type CoverageChats,
  type CoverageQuery,
} from "./groupCoverageApi";
import { coverageExplanation, coverageValue } from "./GroupCoverageMetric";
import { messages } from "./messages";
import { orgHref } from "./navSpec";
import { useApi, useLastReady, useResource } from "./resource";
import { navigate, useSearch } from "./router";
import { ErrorState, Forbidden } from "./states";

const t = messages.groupCoverage;
const boundaries = ["internal", "external", "unknown"] as const;
const providerName = (provider: string) =>
  messages.project.providers[provider] ?? provider;

export function GroupCoveragePage({
  org,
  canRefresh,
}: {
  org: string;
  canRefresh: boolean;
}) {
  const api = useApi();
  const search = useSearch();
  const params = new URLSearchParams(search);
  const query: CoverageQuery = {
    project: params.get("project"),
    provider: params.get("provider"),
    boundary: params.get("boundary"),
    cursor: params.get("cursor"),
  };
  const path = orgHref(org, "/group-coverage");
  const [resource, retry, reload] = useResource(
    `group-coverage:${org}:${search}`,
    (signal) => api.coverageChats(org, query, signal)
  );
  const { data: lastPage } = useLastReady(resource, org);
  const page = resource.state === "ready" ? resource.data : undefined;

  const select = (key: keyof CoverageQuery, value: string | null) => {
    const next = new URLSearchParams(search);
    if (value) next.set(key, value);
    else next.delete(key);
    if (key !== "cursor") next.delete("cursor");
    navigate(next.size ? `${path}?${next}` : path);
  };

  if (
    resource.state === "error" &&
    resource.error instanceof BftApiError &&
    resource.error.status === 403
  ) {
    return <Forbidden org={org} />;
  }

  return (
    <div className="bft-page bft-coverage-page">
      <div className="bft-page-header">
        <div className="bft-page-heading">
          <h1>{t.title}</h1>
          <p>{t.description}</p>
        </div>
        {canRefresh ? <RefreshCoverage org={org} reload={reload} /> : null}
      </div>
      <div className="bft-coverage-filters">
        <Dropdown
          ariaLabel={t.provider}
          items={[
            { id: "all", label: t.allProviders },
            ...coverageProviders.map((id) => ({ id, label: providerName(id) })),
          ]}
          onChange={(id) => select("provider", id === "all" ? null : id)}
          size="sm"
          value={query.provider || "all"}
          width="content"
        />
        <Dropdown
          ariaLabel={t.boundary}
          items={[
            { id: "all", label: t.allBoundaries },
            ...boundaries.map((id) => ({ id, label: t.boundaries[id] })),
          ]}
          onChange={(id) => select("boundary", id === "all" ? null : id)}
          size="sm"
          value={query.boundary || "all"}
          width="content"
        />
        <Dropdown
          ariaLabel={t.project}
          items={[
            { id: "all", label: t.allProjects },
            ...(lastPage?.projects ?? []).map(({ id, name }) => ({ id, label: name })),
          ]}
          onChange={(id) => select("project", id === "all" ? null : id)}
          size="sm"
          value={lastPage ? query.project || "all" : "all"}
          width="content"
        />
      </div>
      {page ? (
        <>
          <CoverageList page={page} />
          {page.next_cursor || page.previous_cursor ? (
            <div className="bft-coverage-pagination">
              <Button
                hierarchy="secondary-gray"
                isDisabled={!page.previous_cursor}
                onPress={() => select("cursor", page.previous_cursor)}
                size="medium"
              >
                {t.previous}
              </Button>
              <Button
                hierarchy="secondary-gray"
                isDisabled={!page.next_cursor}
                onPress={() => select("cursor", page.next_cursor)}
                size="medium"
              >
                {t.next}
              </Button>
            </div>
          ) : null}
        </>
      ) : resource.state === "error" ? (
        <ErrorState onRetry={retry} />
      ) : (
        <output className="bft-quiet">{messages.common.working}</output>
      )}
    </div>
  );
}

function CoverageList({ page }: { page: CoverageChats }) {
  const { summary, items } = page;
  const byProvider = new Map(summary.per_provider.map((item) => [item.provider, item]));

  return (
    <>
      <p className="bft-coverage-summary">
        <strong>{coverageValue(summary)}</strong> {coverageExplanation(summary)}
      </p>
      {items.length === 0 ? (
        <p className="bft-quiet">{t.empty}</p>
      ) : (
        <ScrollArea
          className="bft-coverage-scroll"
          edgeEffect="none"
          orientation="vertical"
          scrollbarVisibility="hover"
          viewportClassName="bft-scroll-viewport"
        >
          <ul aria-label={t.title} className="bft-list">
            {items.map((item, index) => {
              const provider = byProvider.get(item.provider);
              const complete = provider?.exact_total != null;

              return (
                <li className="bft-coverage-row" key={index}>
                  <span className={item.name ? undefined : "bft-coverage-row-context"}>
                    {item.name ?? t.unnamed}
                  </span>
                  <span className="bft-coverage-platform">
                    {providerName(item.provider)}
                    <small>
                      {complete
                        ? t.certified
                        : provider?.completeness === "observed_only"
                          ? t.observedOnly
                          : t.sync.pending}
                    </small>
                  </span>
                  <span>{t.boundaries[item.boundary]}</span>
                  <span className="bft-coverage-row-context">
                    {item.projects.map(({ name }) => name).join(", ")}
                  </span>
                </li>
              );
            })}
          </ul>
        </ScrollArea>
      )}
    </>
  );
}

function RefreshCoverage({ org, reload }: { org: string; reload: () => void }) {
  const api = useApi();
  const [busy, setBusy] = useState(false);
  const [seconds, setSeconds] = useState(0);
  const [notice, setNotice] = useState("");
  const [canReload, setCanReload] = useState(false);
  const cooling = seconds > 0;

  useEffect(() => {
    if (!cooling) return;
    const delay = window.setInterval(
      () => setSeconds((value) => Math.max(0, value - 1)),
      1000
    );
    return () => window.clearInterval(delay);
  }, [cooling]);

  async function refresh() {
    setBusy(true);
    setNotice("");
    try {
      const result = await api.refreshCoverage(org);
      setSeconds(result.retry_after_seconds);
      setCanReload(result.queued > 0);
      setNotice(
        result.failed
          ? t.partial(result.queued, result.failed)
          : t.queued(result.queued)
      );
    } catch (error) {
      if (error instanceof BftApiError) {
        setSeconds(error.retryAfterSeconds ?? 0);
        setNotice(error.status === 429 ? t.cooldown : t.unavailable);
      } else {
        setNotice(t.unavailable);
      }
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="bft-coverage-refresh">
      <Button
        hierarchy="primary"
        isDisabled={busy || cooling}
        onPress={refresh}
        size="medium"
      >
        {busy ? messages.common.working : cooling ? t.refreshIn(seconds) : t.refresh}
      </Button>
      {notice ? <output className="bft-coverage-refresh-note">{notice}</output> : null}
      {canReload ? (
        <Button hierarchy="tertiary-gray" onPress={reload} size="medium">
          {t.reload}
        </Button>
      ) : null}
    </div>
  );
}
