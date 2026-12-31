import { messages } from "@comma/i18n";
import { act, fireEvent, screen, within } from "@comma/test-utils/render";
import { toast, Toaster } from "@comma/ui/components/toast";
import { afterEach, expect, it, vi } from "vitest";
import { airDropToastProps } from "../components/airdrop/AirDropToasts";
import { renderWithLocale } from "./renderWithLocale";

afterEach(() => {
  act(() => toast.dismissAll());
});

it("keeps the same AirDrop offer and decision while its language changes", async () => {
  const decide = vi.fn();
  const { switchLocale } = renderWithLocale(<Toaster />);
  const id = "airdrop-offer";
  const requestId = "53b1a811-3db0-48bc-9913-3ef2ca60e473";
  toast.fileTransfer({
    id,
    testId: id,
    ...airDropToastProps(
      {
        requestId,
        phase: "offer",
        canReveal: false,
        chatTitle: "Project",
        files: [{ name: "plan.pdf", kind: "document" }],
        linkCount: 0,
        unattachedCount: 0,
      },
      { act: decide, previewUrl: () => undefined }
    ),
  });
  const card = await screen.findByTestId(id);
  const accept = within(card).getByRole("button", { name: messages.airdrop_accept() });
  for (const locale of ["zh-CN", "en"] as const) {
    switchLocale(locale);
    expect(screen.getByTestId(id)).toBe(card);
    const sender = messages.airdrop_unknown_sender(undefined, { locale });
    expect(card).toHaveTextContent(
      messages.airdrop_offer_title({ sender }, { locale })
    );
    expect(card).toHaveTextContent(
      messages.airdrop_chat_destination({ chat: "Project" }, { locale })
    );
    expect(
      within(card).getByRole("button", {
        name: messages.airdrop_accept(undefined, { locale }),
      })
    ).toBe(accept);
  }
  fireEvent.click(accept);
  expect(decide).toHaveBeenCalledWith("accept", requestId);
});
