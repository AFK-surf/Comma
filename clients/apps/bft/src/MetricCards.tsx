import { Button } from "@comma/ui/components/Button";
import { CircleInfoIcon } from "@comma/ui/components/icons";
import { Tooltip } from "@comma/ui/components/tooltip";
import { spaLinkClick } from "./router";
import { Skeleton } from "./states";

export interface MetricCard {
  label: string;
  value: string;
  /** Full value on hover when `value` is abbreviated. */
  title?: string;
  detail?: string;
  caption?: string;
  explanation?: string;
  href?: string;
}

/** Headline numbers with matching skeletons until the data arrives. */
export function MetricCards({
  cards,
  count = 4,
}: {
  cards: MetricCard[] | undefined;
  count?: number;
}) {
  return (
    <div className="bft-metrics" data-count={count === 4 ? undefined : count}>
      {cards
        ? cards.map((card) => (
            <section className="bft-metric" key={card.label}>
              <div
                className="bft-metric-heading"
                data-explanation={card.explanation ? true : undefined}
              >
                <h2 className="bft-metric-label" title={card.label}>
                  {card.href ? (
                    <a className="bft-link" href={card.href} onClick={spaLinkClick}>
                      {card.label}
                    </a>
                  ) : (
                    card.label
                  )}
                </h2>
                {card.explanation ? (
                  <Tooltip content={card.explanation}>
                    <Button
                      aria-label={card.explanation}
                      hierarchy="tertiary-gray"
                      size="small"
                    >
                      <CircleInfoIcon className="size-3.5" />
                    </Button>
                  </Tooltip>
                ) : null}
              </div>
              <p
                className="bft-metric-value"
                data-wrap={card.explanation ? true : undefined}
                title={card.title}
              >
                {card.value}
              </p>
              <p
                className="bft-metric-detail"
                data-wrap={card.explanation ? true : undefined}
                title={card.detail}
              >
                {card.detail ?? " "}
              </p>
              {card.caption ? (
                <p className="bft-metric-detail" data-wrap>
                  {card.caption}
                </p>
              ) : null}
            </section>
          ))
        : Array.from({ length: count }, (_, index) => (
            <div aria-busy="true" className="bft-metric" key={index}>
              <Skeleton width="60%" />
              <Skeleton height={22} width="40%" />
              <Skeleton width="50%" />
            </div>
          ))}
    </div>
  );
}
