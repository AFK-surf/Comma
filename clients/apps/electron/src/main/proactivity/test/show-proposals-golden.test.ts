// The rows' words and shape as the card host gets them must equal the golden the host's own snapshot tests read
// (native/macos/ProactiveFileCardHost/Tests/Fixtures/show-proposals.golden.jsonl): the host never words a row. A golden
// out of date fails here; `pnpm --dir clients/apps/electron exec tsx src/main/proactivity/test/write-show-proposals-golden.ts`
// writes it anew.
import { describe, expect, it } from "vitest";

import kept from "../../../../native/macos/ProactiveFileCardHost/Tests/Fixtures/show-proposals.golden.jsonl?raw";
import { showProposalsGolden } from "./show-proposals-golden";

describe("the card host's golden rows", () => {
  it("equals what Main writes", async () => {
    expect(
      kept,
      "show-proposals.golden.jsonl is out of date: run write-show-proposals-golden.ts"
    ).toBe(await showProposalsGolden());
  });
});
