import type { FileSource } from "@comma/core-client";
import { flush } from "@comma/test-utils/fake-clock";
import { act, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { useAvatarUrl } from "../useProfileAvatarUrl";

const ORG_ICON: FileSource = {
  source: "org-icon",
  workspace: "ws_team",
  revision: "hash-1",
};

const PNG_BYTES = { bytes: new Uint8Array([137, 80, 78, 71]), type: "image/png" };

function Face({ id, source }: { id: string; source: FileSource | undefined }) {
  const url = useAvatarUrl(source);
  return <div data-testid={id}>{url ?? ""}</div>;
}

describe("useAvatarUrl", () => {
  let nextUrl = 0;
  let createdUrls: string[] = [];
  let revokedUrls: string[] = [];

  beforeEach(() => {
    nextUrl = 0;
    createdUrls = [];
    revokedUrls = [];
    vi.spyOn(URL, "createObjectURL").mockImplementation(() => {
      const made = `blob:avatar-${++nextUrl}`;
      createdUrls.push(made);
      return made;
    });
    vi.spyOn(URL, "revokeObjectURL").mockImplementation((url) => {
      revokedUrls.push(url);
    });
  });

  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("evicts transient failures so a later face mount recovers both faces without leaking URLs", async () => {
    let calls = 0;
    const core = createScriptedCore({
      calls: (name) => {
        if (name !== "files.read") return null;
        calls += 1;
        if (calls === 1) {
          return Promise.reject(
            Object.assign(new Error("service unavailable"), {
              code: "server_error",
              status: 503,
            })
          );
        }
        return Promise.resolve(PNG_BYTES);
      },
    });

    const view = render(core.wrap(<Face id="rail" source={ORG_ICON} />));
    await flush();
    expect(calls).toBe(1);
    expect(screen.getByTestId("rail").textContent).toBe("");

    // Opening the workspace switcher mounts another face for the same org icon; it reads anew and wakes the rail face.
    view.rerender(
      core.wrap(
        <>
          <Face id="rail" source={ORG_ICON} />
          <Face id="menu" source={ORG_ICON} />
        </>
      )
    );
    await flush();
    expect(calls).toBe(2);
    expect(screen.getByTestId("menu").textContent).toBe("blob:avatar-1");
    expect(screen.getByTestId("rail").textContent).toBe("blob:avatar-1");

    // Closing the switcher keeps the shared object URL alive for the rail face until the rail face also unmounts.
    view.rerender(core.wrap(<Face id="rail" source={ORG_ICON} />));
    await flush();
    expect(revokedUrls).toEqual([]);

    view.unmount();
    expect(revokedUrls).toEqual(["blob:avatar-1"]);
  });

  it("retries mounted faces once per window focus or online recovery after a transient failure", async () => {
    let calls = 0;
    const core = createScriptedCore({
      calls: (name) => {
        if (name !== "files.read") return null;
        calls += 1;
        if (calls <= 2) {
          return Promise.reject(
            Object.assign(new Error("GET /org-icon took too long"), {
              code: "timeout",
            })
          );
        }
        return Promise.resolve(PNG_BYTES);
      },
    });

    render(
      core.wrap(
        <>
          <Face id="rail" source={ORG_ICON} />
          <Face id="switcher" source={ORG_ICON} />
        </>
      )
    );
    await flush();
    expect(calls).toBe(1);
    expect(screen.getByTestId("rail").textContent).toBe("");
    expect(screen.getByTestId("switcher").textContent).toBe("");

    // First focus retries once for both shared faces and fails again.
    await act(async () => {
      window.dispatchEvent(new Event("focus"));
    });
    await flush();
    expect(calls).toBe(2);
    expect(screen.getByTestId("rail").textContent).toBe("");

    // Coming back online retries once for both faces and recovers.
    await act(async () => {
      window.dispatchEvent(new Event("online"));
    });
    await flush();
    expect(calls).toBe(3);
    expect(screen.getByTestId("rail").textContent).toBe("blob:avatar-1");
    expect(screen.getByTestId("switcher").textContent).toBe("blob:avatar-1");

    // Subsequent focus events do not refetch once loaded.
    await act(async () => {
      window.dispatchEvent(new Event("focus"));
    });
    await flush();
    expect(calls).toBe(3);
  });

  it("does not retry on focus or online after a permanent client refusal", async () => {
    let calls = 0;
    const core = createScriptedCore({
      calls: (name) => {
        if (name !== "files.read") return null;
        calls += 1;
        return Promise.reject(
          Object.assign(new Error("not found"), {
            code: "not_found",
            status: 404,
          })
        );
      },
    });

    render(core.wrap(<Face id="rail" source={ORG_ICON} />));
    await flush();
    expect(calls).toBe(1);

    await act(async () => {
      window.dispatchEvent(new Event("focus"));
      window.dispatchEvent(new Event("online"));
    });
    await flush();
    expect(calls).toBe(1);
  });

  it("keeps the previous revision visible while a new revision loads and revokes it once replaced", async () => {
    let resolveNext!: (value: typeof PNG_BYTES) => void;
    const nextRead = new Promise<typeof PNG_BYTES>((resolve) => {
      resolveNext = resolve;
    });
    const core = createScriptedCore({
      calls: (name, params) => {
        if (name !== "files.read") return null;
        const src = params as FileSource;
        if ("revision" in src && src.revision === "hash-2") return nextRead;
        return Promise.resolve(PNG_BYTES);
      },
    });

    const view = render(core.wrap(<Face id="rail" source={ORG_ICON} />));
    await flush();
    expect(screen.getByTestId("rail").textContent).toBe("blob:avatar-1");

    view.rerender(
      core.wrap(<Face id="rail" source={{ ...ORG_ICON, revision: "hash-2" }} />)
    );
    await flush();
    expect(screen.getByTestId("rail").textContent).toBe("blob:avatar-1");
    expect(revokedUrls).toEqual([]);

    await act(async () => {
      resolveNext(PNG_BYTES);
    });
    await flush();
    expect(screen.getByTestId("rail").textContent).toBe("blob:avatar-2");
    expect(revokedUrls).toEqual(["blob:avatar-1"]);
  });

  it("returns an already-loaded shared URL synchronously on mount without a blank first frame", async () => {
    const core = createScriptedCore({
      calls: (name) => (name === "files.read" ? Promise.resolve(PNG_BYTES) : null),
    });

    const view = render(core.wrap(<Face id="holder" source={ORG_ICON} />));
    await flush();
    expect(screen.getByTestId("holder").textContent).toBe("blob:avatar-1");

    // Mount a second face for the same loaded avatar and assert BEFORE flushing effects.
    view.rerender(
      core.wrap(
        <>
          <Face id="holder" source={ORG_ICON} />
          <Face id="switcher" source={ORG_ICON} />
        </>
      )
    );
    expect(screen.getByTestId("switcher").textContent).toBe("blob:avatar-1");
  });
});
