import { messages, type CommaLocale } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import {
  installNativeBridgeMock,
  createNativeStateBridgeMock,
} from "@comma/test-utils/native-bridge";
import { render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { expect, it } from "vitest";
import { SitePermissionMenuApp } from "../SitePermissionMenuApp";

const tree = (locale: CommaLocale) => (
  <CommaI18nProvider locale={locale}>
    <SitePermissionMenuApp />
  </CommaI18nProvider>
);

it("keeps menu action errors local to the current language", async () => {
  const reason = "Website permission menu has closed. Open it again.";
  installNativeBridgeMock({
    sitePermissionMenu: {
      state: createNativeStateBridgeMock(() => ({
        generation: 1,
        revision: 1,
        menu: { site: null, systemSettings: false },
      })),
      act: async ({ action }) => {
        if (action === "pick") throw new Error(reason);
      },
    },
  });
  const view = render(tree("en"));
  const user = userEvent.setup();
  await user.click(await screen.findByText(messages.browser_import_sign_ins()));
  const alert = await screen.findByRole("alert");
  for (const locale of ["en", "zh-CN", "en"] as const) {
    view.rerender(tree(locale));
    expect(alert).toHaveTextContent(
      messages.browser_menu_action_failed({}, { locale })
    );
    expect(document.body).not.toHaveTextContent(reason);
  }
});
