import { readFile } from "node:fs/promises";
import { parseArgs } from "node:util";
import { z } from "zod";

import {
  evaluateCftShadowReleaseGate,
  evaluateCftTriageReleaseGate,
} from "./evaluation";

const ShadowSummarySchema = z
  .object({
    totalBranches: z.number().int().nonnegative(),
    candidateContractInvalidCount: z.number().int().nonnegative(),
    candidateContractRegressionCount: z.number().int().nonnegative(),
  })
  .loose();

const TriageSummarySchema = z
  .object({
    totalItems: z.number().int().nonnegative(),
    contractInvalidCount: z.number().int().nonnegative(),
    mustStaySilentBranchCount: z.number().int().nonnegative().optional(),
    falseInterventionCount: z.number().int().nonnegative().optional(),
    mustActBranchCount: z.number().int().nonnegative().optional(),
    helpHitCount: z.number().int().nonnegative().optional(),
  })
  .loose()
  .refine(
    (s) => (s.falseInterventionCount ?? 0) <= (s.mustStaySilentBranchCount ?? 0),
    "falseInterventionCount exceeds mustStaySilentBranchCount"
  )
  .refine(
    (s) => (s.helpHitCount ?? 0) <= (s.mustActBranchCount ?? 0),
    "helpHitCount exceeds mustActBranchCount"
  );

const { values, positionals } = parseArgs({
  args: Bun.argv.slice(2),
  allowPositionals: true,
  options: {
    "max-false-intervention-rate": { type: "string" },
    "min-help-recall": { type: "string" },
  },
});
const summaryPath = positionals[0];
if (positionals.length !== 1 || !summaryPath) {
  console.error(
    "Usage: bun run experiments/cft-triage/check-cft-triage-gate.ts <aggregated_eval_results.json> [--max-false-intervention-rate <0..1>] [--min-help-recall <0..1>]"
  );
  process.exit(2);
}

const raw: unknown = JSON.parse(await readFile(summaryPath, "utf8"));
const shadow = ShadowSummarySchema.safeParse(raw);
const thresholds = {
  ...(values["max-false-intervention-rate"] !== undefined
    ? {
        maxFalseInterventionRate: z.coerce
          .number()
          .min(0)
          .max(1)
          .parse(values["max-false-intervention-rate"]),
      }
    : {}),
  ...(values["min-help-recall"] !== undefined
    ? {
        minHelpRecall: z.coerce.number().min(0).max(1).parse(values["min-help-recall"]),
      }
    : {}),
};
if (shadow.success && Object.keys(thresholds).length > 0) {
  console.error(
    "thresholds apply only to a cft-triage summary, not a shadow diff summary"
  );
  process.exit(2);
}
const result = shadow.success
  ? evaluateCftShadowReleaseGate(shadow.data)
  : evaluateCftTriageReleaseGate(TriageSummarySchema.parse(raw), thresholds);

console.log(
  JSON.stringify(
    { summary: shadow.success ? "cft-triage-shadow-diff" : "cft-triage", ...result },
    null,
    2
  )
);
process.exit(result.passed ? 0 : 1);
