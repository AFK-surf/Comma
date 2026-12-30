import { Button } from "@comma/ui/components/Button";
import { ExclamationTriangleIcon } from "@comma/ui/components/icons";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { useMemo, useRef, useState } from "react";
import type { BftOrgSchedules, BftOrgSchedulesPage } from "./api";
import { messages } from "./messages";
import { useApi, useResource } from "./resource";
import { ScheduleList } from "./ScheduleList";
import { mergeOrgPages } from "./scheduleModel";
import { useWrite } from "./settingsForm";
import { ErrorState, Skeleton } from "./states";

const t = messages.orgSchedules;

/**
 * Every schedule and Loop of the organization's Agent Swarms the viewer can
 * open: calm page header, slim unavailable notice when needed, and one
 * hierarchy-first table where task & cadence lead, run health anchors the
 * second column, and target/owner recede into quiet secondary context.
 */
export function OrgSchedulesPage({ org }: { org: string }) {
  const api = useApi();
  const [loaded, retry, refresh] = useResource(`org-schedules:${org}`, (signal) =>
    api.orgSchedules(org, signal)
  );
  // Pages read after the first, until the list is read again.
  const [later, setLater] = useState<BftOrgSchedules[]>([]);
  const pageGenRef = useRef(0);
  const more = useWrite();
  const load = (page: BftOrgSchedulesPage) => {
    const gen = pageGenRef.current;
    return more.run(
      () => api.orgSchedules(org, undefined, page),
      (data) => {
        if (pageGenRef.current === gen) {
          setLater((pages) => [...pages, data]);
        }
      }
    );
  };
  const readyData = loaded.state === "ready" ? loaded.data : null;
  const data = useMemo(
    () => (readyData ? mergeOrgPages([readyData, ...later]) : null),
    [readyData, later]
  );

  return (
    <div className="bft-page">
      <div className="bft-page-header">
        <div className="bft-page-heading">
          <h1>{t.title}</h1>
          <p>{t.description}</p>
        </div>
      </div>

      {loaded.state === "error" ? (
        <section className="bft-panel bft-panel-fill">
          <ErrorState onRetry={retry} />
        </section>
      ) : !data ? (
        <section className="bft-panel bft-panel-table">
          <div className="bft-rows-skeleton">
            {Array.from({ length: 6 }, (_, index) => (
              <Skeleton height={14} key={index} />
            ))}
          </div>
        </section>
      ) : (
        <ScrollArea
          className="bft-sched-page-scroll"
          contentClassName="bft-sched-page-body"
          edgeEffect="none"
          orientation="vertical"
          scrollbarVisibility="hover"
          viewportClassName="bft-scroll-viewport"
        >
          {data.unavailable.length > 0 || data.loops_unavailable.length > 0 ? (
            <div className="bft-sched-banners">
              {data.unavailable.length > 0 ? (
                <Banner>
                  {t.unavailable(
                    data.unavailable.map((swarm) => swarm.name).join(", ")
                  )}
                </Banner>
              ) : null}
              {data.loops_unavailable.length > 0 ? (
                <Banner>
                  {t.loopsUnavailable(
                    data.loops_unavailable.map((swarm) => swarm.name).join(", ")
                  )}
                </Banner>
              ) : null}
            </div>
          ) : null}

          <section className="bft-panel bft-panel-table bft-sched-panel">
            <ScheduleList
              footer={
                more.error || data.more.length > 0 || data.next_swarm_cursor ? (
                  <div className="bft-sched-footer">
                    {more.error ? <p className="bft-notice">{more.error}</p> : null}
                    {data.more.map((swarm) => (
                      <div className="bft-sched-footer-row" key={swarm.id}>
                        <span className="bft-sched-sub">
                          {t.moreInSwarm(swarm.name)}
                        </span>
                        <Button
                          hierarchy="secondary-gray"
                          isDisabled={more.busy}
                          onPress={() =>
                            load({ project: swarm.id, cursor: swarm.cursor })
                          }
                          size="small"
                        >
                          {t.loadSwarm(swarm.name)}
                        </Button>
                      </div>
                    ))}
                    {data.next_swarm_cursor ? (
                      <div className="bft-sched-footer-row">
                        <span className="bft-sched-sub">
                          {t.moreSwarms(data.swarms.length)}
                        </span>
                        <Button
                          hierarchy="secondary-gray"
                          isDisabled={more.busy}
                          onPress={() =>
                            data.next_swarm_cursor &&
                            load({ swarmCursor: data.next_swarm_cursor })
                          }
                          size="small"
                        >
                          {t.loadSwarms}
                        </Button>
                      </div>
                    ) : null}
                  </div>
                ) : null
              }
              missingPresets={data.missing_presets}
              onChanged={() => {
                pageGenRef.current += 1;
                setLater([]);
                refresh();
              }}
              org={org}
              rows={data.schedules}
              showSwarm
            />
          </section>
        </ScrollArea>
      )}
    </div>
  );
}

/** A warning above the table: what could not be read and is left out. */
function Banner({ children }: { children: React.ReactNode }) {
  return (
    <p className="bft-sched-banner">
      <ExclamationTriangleIcon aria-hidden="true" className="bft-sched-banner-icon" />
      <span>{children}</span>
    </p>
  );
}
