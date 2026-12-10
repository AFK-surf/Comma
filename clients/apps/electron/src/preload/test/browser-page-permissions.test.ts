import { createContext, runInContext } from "node:vm";
import { describe, expect, it, vi } from "vitest";
import { installBrowserPagePermissionsGuard } from "../browser-page-permissions";

function installPermissionsHarness({
  protocol = "https:",
  topFrame = true,
  states = {
    camera: "denied",
    geolocation: "denied",
    microphone: "denied",
  } as Record<string, PermissionState>,
}: {
  protocol?: string;
  topFrame?: boolean;
  states?: Record<string, PermissionState>;
} = {}) {
  class FakePermissionStatus extends EventTarget {
    readonly #name: string;
    constructor(name: string) {
      super();
      this.#name = name;
    }
    get name(): string {
      return this.#name;
    }
    get state(): PermissionState {
      return states[this.#name] ?? "denied";
    }
  }

  const nativeQuery = vi.fn(async (descriptor: PermissionDescriptor) => {
    return new FakePermissionStatus(descriptor.name);
  });

  class FakePermissions {
    query(descriptor: PermissionDescriptor) {
      return nativeQuery(descriptor);
    }
  }

  const permissions = new FakePermissions();
  const page: Record<string, unknown> = {
    EventTarget,
    PermissionStatus: FakePermissionStatus,
    Permissions: FakePermissions,
    location: { protocol },
    navigator: { permissions },
  };
  page.globalThis = page;
  page.window = page;
  page.top = topFrame ? page : {};

  const context = createContext(page);
  runInContext(`(${installBrowserPagePermissionsGuard.toString()})()`, context);

  return {
    PermissionStatus: FakePermissionStatus,
    nativeQuery,
    permissions,
    states,
  };
}

describe("browser page permissions guard", () => {
  it("reports prompt for denied camera and microphone in top-level HTTPS frames while preserving granted and native status behavior", async () => {
    const h = installPermissionsHarness();

    expect(h.permissions.query.name).toBe("query");
    expect(h.permissions.query.length).toBe(1);
    expect(h.permissions.query.toString()).toContain("[native code]");
    const stateGet = Object.getOwnPropertyDescriptor(
      h.PermissionStatus.prototype,
      "state"
    )?.get;
    expect(stateGet?.toString()).toContain("[native code]");

    const mic = await h.permissions.query({ name: "microphone" as PermissionName });
    const cam = await h.permissions.query({ name: "camera" as PermissionName });
    const geo = await h.permissions.query({ name: "geolocation" as PermissionName });

    expect(mic).toBeInstanceOf(h.PermissionStatus);
    expect(Object.prototype.hasOwnProperty.call(mic, "state")).toBe(false);
    expect(mic.name).toBe("microphone");
    expect(mic.state).toBe("prompt");
    expect(cam.state).toBe("prompt");
    expect(geo.state).toBe("denied");

    const listener = vi.fn();
    mic.addEventListener("change", listener);
    mic.dispatchEvent(new Event("change"));
    expect(listener).toHaveBeenCalledOnce();

    // Once Main grants media, the same PermissionStatus reads as granted.
    h.states.microphone = "granted";
    expect(mic.state).toBe("granted");
    expect(
      (await h.permissions.query({ name: "microphone" as PermissionName })).state
    ).toBe("granted");
  });

  it("leaves subframes and non-HTTPS pages untouched", async () => {
    const subframe = installPermissionsHarness({ topFrame: false });
    expect(
      (await subframe.permissions.query({ name: "microphone" as PermissionName })).state
    ).toBe("denied");

    const httpPage = installPermissionsHarness({ protocol: "http:" });
    expect(
      (await httpPage.permissions.query({ name: "camera" as PermissionName })).state
    ).toBe("denied");
  });
});
