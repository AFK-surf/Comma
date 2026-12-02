import { baseLocale, messages } from "@comma/i18n";
import { authorizationReturnScript } from "./authorization-return";
import { renderOAuthCallbackPage } from "./oauth-callback-page";

type State = "received" | "denied" | "invalid" | "notFound";
type Source = "subscription" | "byok";

// The settings page where both subscriptions and BYOK keys are connected.
const models = () => messages.settings_models_title({}, { locale: baseLocale });

const copy: Record<State, { heading: string; body: (source: Source) => string }> = {
  received: {
    heading: "Authorization received",
    body: (source) =>
      source === "byok"
        ? "Comma is saving the TokenDance key. Then choose a model."
        : `Comma is saving the account to ${models()}.`,
  },
  denied: {
    heading: "Authorization not completed",
    body: () => `Nothing was connected. Try again in ${models()}.`,
  },
  invalid: {
    heading: "This link is no longer valid",
    body: () => `Start again from Settings › ${models()}.`,
  },
  notFound: {
    heading: "Page not found",
    body: () => `Connect accounts from Settings › ${models()}.`,
  },
};

export function subscriptionAuthorizationPage(
  state: State,
  source: Source = "subscription",
  returnUrl?: string
): string {
  const page = copy[state];
  return renderOAuthCallbackPage({
    action: returnUrl
      ? { id: "comma-return", href: returnUrl, label: "Return to Comma" }
      : undefined,
    body: page.body(source),
    bodyAttributes: `data-auto-close="${state === "received" || state === "denied"}"`,
    heading: page.heading,
    locale: "en",
    script: authorizationReturnScript,
    state: "plain",
  });
}

/**
 * Every page the core's loopback listener shows (hosts/loopback.ts), rendered once: received and denied link back to
 * the app at `returnUrl`.
 */
export function loopbackAuthorizationPages(
  returnUrl?: string
): Record<
  "subscription" | "byok",
  Record<"received" | "denied" | "invalid" | "notFound", string>
> {
  const pages = (source: "subscription" | "byok") => ({
    received: subscriptionAuthorizationPage("received", source, returnUrl),
    denied: subscriptionAuthorizationPage("denied", source, returnUrl),
    invalid: subscriptionAuthorizationPage("invalid", source),
    notFound: subscriptionAuthorizationPage("notFound", source),
  });
  return { subscription: pages("subscription"), byok: pages("byok") };
}
