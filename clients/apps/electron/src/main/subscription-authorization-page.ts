import { baseLocale, messages, type CommaLocale } from "@comma/i18n";
import { authorizationReturnScript } from "./authorization-return";
import { renderOAuthCallbackPage } from "./oauth-callback-page";

type State = "received" | "denied" | "invalid" | "notFound";
type Source = "subscription" | "byok";

export function subscriptionAuthorizationPage(
  state: State,
  source: Source = "subscription",
  returnUrl?: string,
  locale: CommaLocale = baseLocale
): string {
  const models = messages.settings_models_title({}, { locale });
  const copy: Record<State, { heading: string; body: () => string }> = {
    received: {
      heading: messages.authorization_page_received({}, { locale }),
      body: () =>
        source === "byok"
          ? messages.authorization_page_byok({}, { locale })
          : messages.authorization_page_saving({ models }, { locale }),
    },
    denied: {
      heading: messages.authorization_page_denied({}, { locale }),
      body: () => messages.authorization_page_retry({ models }, { locale }),
    },
    invalid: {
      heading: messages.authorization_page_invalid({}, { locale }),
      body: () => messages.authorization_page_restart({ models }, { locale }),
    },
    notFound: {
      heading: messages.authorization_page_missing({}, { locale }),
      body: () => messages.authorization_page_connect({ models }, { locale }),
    },
  };

  const page = copy[state];
  return renderOAuthCallbackPage({
    action: returnUrl
      ? {
          id: "comma-return",
          href: returnUrl,
          label: messages.authorization_page_return({}, { locale }),
        }
      : undefined,
    body: page.body(),
    bodyAttributes: `data-auto-close="${state === "received" || state === "denied"}"`,
    heading: page.heading,
    locale,
    script: authorizationReturnScript,
    state: "plain",
  });
}

/**
 * Every page the core's loopback listener shows (hosts/loopback.ts), rendered once: received and denied link back to
 * the app at `returnUrl`.
 */
export function loopbackAuthorizationPages(
  returnUrl?: string,
  locale: CommaLocale = baseLocale
): Record<
  "subscription" | "byok",
  Record<"received" | "denied" | "invalid" | "notFound", string>
> {
  const pages = (source: "subscription" | "byok") => ({
    received: subscriptionAuthorizationPage("received", source, returnUrl, locale),
    denied: subscriptionAuthorizationPage("denied", source, returnUrl, locale),
    invalid: subscriptionAuthorizationPage("invalid", source, undefined, locale),
    notFound: subscriptionAuthorizationPage("notFound", source, undefined, locale),
  });
  return { subscription: pages("subscription"), byok: pages("byok") };
}
