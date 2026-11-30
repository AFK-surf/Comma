// An IM guest Magic Link (`https://app.comma.surf/im-claim/<token>`) opens the main Comma SPA:
// the web Worker serves `/` with no-store/no-referrer/noindex, and web boot moves the path into
// its hash route (`#/im-claim/<token>`) BEFORE analytics or AuthGate runs so sign-in, reloads,
// and pageview sanitization all see the canonical hash route.

const TOKEN = "[A-Za-z0-9_-]{8,256}";
const PATH = new RegExp(`^/im-claim/(${TOKEN})/?$`);
const HASH = new RegExp(`^#/im-claim/(${TOKEN})(?:[/?].*)?$`);

/** The IM guest claim token the page was opened with: `/im-claim/<token>` or `#/im-claim/<token>`. */
export function imClaimTokenFromLocation(
  location: Pick<Location, "pathname" | "hash">
): string | undefined {
  return PATH.exec(location.pathname)?.[1] ?? HASH.exec(location.hash)?.[1];
}

/** The hash route path that opens an IM guest claim link. */
export function imClaimLinkRoute(token: string): string {
  return `/im-claim/${encodeURIComponent(token)}`;
}

/**
 * Rewrites `/im-claim/<token>` to `/#/im-claim/<token>` before analytics and routing boot so
 * sign-in, reloads, and route normalization preserve the claim flow without leaking the token.
 */
export function adoptImClaimLinkLocation(
  location: Pick<Location, "pathname" | "hash">,
  history: Pick<History, "replaceState">
): void {
  const token = PATH.exec(location.pathname)?.[1];
  if (!token) return;
  history.replaceState(null, "", `/#${imClaimLinkRoute(token)}`);
}
