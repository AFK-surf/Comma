// Writes the card host's golden rows (show-proposals-golden.ts) where the host's tests and
// show-proposals-golden.test.ts read them:
//   pnpm --dir clients/apps/electron exec tsx src/main/proactivity/test/write-show-proposals-golden.ts
import { writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import { SHOW_PROPOSALS_GOLDEN, showProposalsGolden } from "./show-proposals-golden";

void showProposalsGolden().then((golden) =>
  writeFileSync(fileURLToPath(new URL(SHOW_PROPOSALS_GOLDEN, import.meta.url)), golden)
);
