import { formatInteger } from "./format";
import type { CoverageSummary } from "./groupCoverageApi";
import { messages } from "./messages";
import type { MetricCard } from "./MetricCards";

const t = messages.groupCoverage;

function countRange({ min, max }: CoverageSummary["observed_range"]) {
  return min === max
    ? formatInteger(min)
    : `${formatInteger(min)}–${formatInteger(max)}`;
}

export function coverageValue(coverage: CoverageSummary) {
  return coverage.exact_total === null
    ? t.observed(countRange(coverage.observed_range))
    : formatInteger(coverage.exact_total);
}

export function coverageExplanation(coverage: CoverageSummary) {
  if (coverage.exact_total !== null) return t.reasons.exact;

  const reasons = [];
  if (coverage.freshness.observed_only_connects > 0) reasons.push(t.reasons.observed);
  if (coverage.freshness.incomplete_connects > 0) reasons.push(t.reasons.incomplete);
  if (coverage.freshness.stale_connects > 0) reasons.push(t.reasons.stale);
  return reasons.length ? reasons.join(" ") : t.reasons.unverified;
}

export function coverageMetric(
  coverage: CoverageSummary | null | undefined,
  href?: string
): MetricCard {
  const label = t.title;
  const link = href ? { href } : {};
  if (!coverage) return { label, value: "—", detail: t.unavailable, ...link };

  return {
    label,
    value: coverageValue(coverage),
    detail: t.distribution(
      formatInteger(coverage.buckets.internal),
      formatInteger(coverage.buckets.external),
      countRange(coverage.buckets.unknown_observed)
    ),
    explanation: coverageExplanation(coverage),
    ...link,
  };
}
