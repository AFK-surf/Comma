import { screen, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { Toaster } from "@comma/ui/components/toast";
import { expect, it } from "vitest";
import { renderWithLocale } from "../../../test/renderWithLocale";
import { CreditWarningToast } from "../CreditWarningToast";

it("updates a visible credit warning without dismissing or duplicating it", async () => {
  const warning = { percent: 5, threshold: 5 } as const;
  const core = createScriptedCore({
    values: ({ topic }) => (topic === "creditWarning" ? warning : undefined),
    calls: () => null,
  });
  const { switchLocale } = renderWithLocale(
    core.wrap(
      <>
        <CreditWarningToast active workspaceId="ws-1" />
        <Toaster />
      </>
    )
  );
  expect(await screen.findByTestId("out-of-credits")).toHaveTextContent(
    "5% of usage credits remaining"
  );
  switchLocale("zh-CN");
  await waitFor(() =>
    expect(screen.getByTestId("out-of-credits")).toHaveTextContent("使用额度剩余 5%")
  );
  expect(core.sentTo("billing.dismissWarning")).toEqual([]);
});
