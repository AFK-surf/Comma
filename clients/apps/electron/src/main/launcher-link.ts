/** The longest text a compose link may carry. */
export const LAUNCHER_COMPOSE_MAX_CHARS = 8_000;

const id = /^[A-Za-z0-9_-]{1,128}$/;
/** Returns a main window route for a Home, compose, or Task link. */
export function launcherLinkRoute(
  value: string,
  expectedScheme: string
): string | undefined {
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return undefined;
  }
  if (url.protocol !== `${expectedScheme}:`) return undefined;
  if (url.username || url.password || url.port || url.hash) return undefined;
  const params = [...url.searchParams.keys()];
  const only = (...names: string[]) =>
    params.length === new Set(params).size &&
    params.every((name) => names.includes(name));
  const path = url.pathname.replace(/\/$/, "");

  if (url.hostname === "home" && path === "" && only()) {
    return "/";
  }
  if (url.hostname === "home" && path === "/compose" && only("text")) {
    const text = url.searchParams.get("text") ?? "";
    if (!text.trim() || [...text].length > LAUNCHER_COMPOSE_MAX_CHARS) return undefined;
    // The router reads a search value as JSON when it can: the quotes keep "42" or "true" a text.
    const draft = encodeURIComponent(JSON.stringify(text));
    return `/?draft=${draft}`;
  }
  if (url.hostname === "task" && only()) {
    const ids = path.split("/").slice(1);
    if (ids.length !== 3 || !ids.every((part) => id.test(part))) return undefined;
    return `/inbox/${ids.join("/")}`;
  }
  return undefined;
}
