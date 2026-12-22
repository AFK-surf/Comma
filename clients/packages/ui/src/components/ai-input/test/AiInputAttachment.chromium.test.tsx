import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { AiInput } from "../../index";

afterEach(cleanup);

const remove = (name: string) => page.getByRole("button", { name: `Remove ${name}` });
const opacity = (name: string) => getComputedStyle(remove(name).element()).opacity;

it("shows the remove button of a failed attachment without hover", async () => {
  await page.viewport(400, 480);
  const onRemove = vi.fn();
  render(
    <AiInput
      attachments={[
        { id: "failed", name: "contract.pdf", state: "error", onRemove },
        { id: "ready", name: "notes.pdf", state: "ready", onRemove },
      ]}
    />
  );
  await expect.element(remove("contract.pdf")).toBeInTheDocument();
  expect(opacity("contract.pdf")).toBe("1");
  expect(opacity("notes.pdf")).toBe("0");

  await remove("contract.pdf").click();
  expect(onRemove).toHaveBeenCalledOnce();
});
