import { initializeCommaI18n, type CommaLocale } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { render } from "@testing-library/react";
import type { ReactNode } from "react";
import { onTestFinished } from "vitest";

/** Keep the same children so that only the locale can refresh their labels. */
export function renderWithLocale(children: ReactNode, initial: CommaLocale = "en") {
  onTestFinished(() => {
    initializeCommaI18n(["en"]);
  });
  const tree = (locale: CommaLocale) => (
    <CommaI18nProvider locale={locale}>{children}</CommaI18nProvider>
  );
  const view = render(tree(initial));
  return {
    ...view,
    switchLocale: (locale: CommaLocale) => view.rerender(tree(locale)),
  };
}
