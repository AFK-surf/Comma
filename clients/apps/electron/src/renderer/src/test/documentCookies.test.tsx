import posthog from "posthog-js";
import { expect, it, vi } from "vitest";
import { closeDocumentCookies } from "../documentCookies";

it("analytics leaves the cookie store alone", () => {
  // The document's own cookie store.
  const proto = Document.prototype;
  const cookie = Object.getOwnPropertyDescriptor(proto, "cookie")!;
  const read = vi.fn(cookie.get);
  const write = vi.fn(cookie.set);
  try {
    Object.defineProperty(proto, "cookie", { ...cookie, get: read, set: write });
    closeDocumentCookies();
    // A named instance of its own: the module's default instance may have
    // loaded before this test.
    const client = posthog.init(
      "phc_test",
      {
        api_host: "https://posthog.invalid",
        persistence: "localStorage",
        advanced_disable_flags: true,
        disable_external_dependency_loading: true,
      },
      "document-cookies-test"
    );
    client.register({ runtime: "electron" });
    client.has_opted_out_capturing();
    client.reset(true);

    expect(read).not.toHaveBeenCalled();
    expect(write).not.toHaveBeenCalled();
    expect(document.cookie).toBe("");
  } finally {
    Reflect.deleteProperty(document, "cookie");
    Object.defineProperty(proto, "cookie", cookie);
  }
  expect(Object.getOwnPropertyDescriptor(proto, "cookie")).toStrictEqual(cookie);
});
