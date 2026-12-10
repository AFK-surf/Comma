/// <reference lib="dom" />

/**
 * Electron's `session.setPermissionCheckHandler` returns only a boolean:
 * `true` maps to `"granted"`, and `false` maps to `"denied"`. There is no
 * way to report `"prompt"` for an origin whose camera or microphone choice is
 * still `"ask"`.
 *
 * Sites such as Google Meet query `navigator.permissions.query` before
 * calling `getUserMedia`. When they see `"denied"`, they treat media as
 * blocked and never invoke `getUserMedia`, so Comma's permission prompt never
 * opens.
 *
 * Runs in the main world of browser sidebar pages before page scripts. In
 * top-level HTTPS frames (matching `BrowserSitePermissions`'s HTTPS main-frame
 * guard; Main still rejects unregistered tabs such as auth popups), `"denied"`
 * on `microphone` or `camera` reads as `"prompt"` while `"granted"` passes
 * through unchanged. Main remains the sole authority on actual `getUserMedia`
 * requests (including remembered `"block"` choices).
 */
// oxlint-disable unicorn/consistent-function-scoping -- executeInMainWorld serializes this function body without module-scope helpers.
export function installBrowserPagePermissionsGuard() {
  if (
    typeof globalThis.window === "undefined" ||
    globalThis.window !== globalThis.top ||
    globalThis.location?.protocol !== "https:"
  ) {
    return;
  }

  const permissionsProto = (globalThis as { Permissions?: { prototype?: Permissions } })
    .Permissions?.prototype;
  const statusProto = (
    globalThis as { PermissionStatus?: { prototype?: PermissionStatus } }
  ).PermissionStatus?.prototype;
  const queryDescriptor = permissionsProto
    ? Object.getOwnPropertyDescriptor(permissionsProto, "query")
    : undefined;
  const stateDescriptor = statusProto
    ? Object.getOwnPropertyDescriptor(statusProto, "state")
    : undefined;
  if (
    !permissionsProto ||
    !statusProto ||
    !queryDescriptor?.configurable ||
    typeof queryDescriptor.value !== "function" ||
    !stateDescriptor?.configurable ||
    typeof stateDescriptor.get !== "function"
  ) {
    return;
  }

  const nativeQuery = queryDescriptor.value as Permissions["query"];
  const nativeStateGet = stateDescriptor.get;
  const mediaStatuses = new WeakSet<PermissionStatus>();

  // A Proxy keeps the native name, length and toString of replaced methods and getters.
  const wrappedStateGet = new Proxy(nativeStateGet, {
    apply(target, thisArg, args) {
      const state = Reflect.apply(target, thisArg, args) as PermissionState;
      if (
        state === "denied" &&
        thisArg &&
        typeof thisArg === "object" &&
        mediaStatuses.has(thisArg as PermissionStatus)
      ) {
        return "prompt";
      }
      return state;
    },
  });

  const wrappedQuery = new Proxy(nativeQuery, {
    apply(target, thisArg, args) {
      const result = Reflect.apply(target, thisArg, args);
      let name: unknown;
      try {
        const descriptor = args[0];
        name =
          descriptor && typeof descriptor === "object"
            ? (descriptor as { name?: unknown }).name
            : undefined;
      } catch {
        return result;
      }
      if (name !== "microphone" && name !== "camera") {
        return result;
      }
      return Promise.resolve(result).then((status) => {
        if (status && typeof status === "object") {
          mediaStatuses.add(status as PermissionStatus);
        }
        return status;
      });
    },
  });

  Object.defineProperty(statusProto, "state", {
    configurable: true,
    enumerable: stateDescriptor.enumerable ?? true,
    get: wrappedStateGet,
  });

  Object.defineProperty(permissionsProto, "query", {
    configurable: true,
    enumerable: queryDescriptor.enumerable ?? true,
    value: wrappedQuery,
    writable: true,
  });
}
