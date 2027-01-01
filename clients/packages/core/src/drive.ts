// Drive's network: a fresh node is enrolled in the Workspace's network, which answers with the zone that names it. A
// Workspace whose network is not ready yet answers no zone; the node works on its own until then.
//
// Bounds: one status read and at most one enrollment per call.
import { CoreError } from "@comma/core-kernel";
import { Effect } from "effect";
import {
  synchronicityDeviceSchema,
  synchronicityStatusSchema,
} from "./comma/schemas.ts";
import type { Ctx } from "./ctx.ts";
import type { LocalDriveState } from "./host.ts";

/**
 * The membership zone uses the label as a DNS label, while an OS device name may contain spaces, punctuation, Unicode,
 * or collide with another laptop in the same Workspace. Keep the readable ASCII stem and add a deterministic public-key
 * suffix; the private node key never crosses this boundary.
 */
export function enrollmentLabel(deviceName: string, nk: string): string {
  const suffix =
    nk
      .toLowerCase()
      .replace(/[^a-z0-9]/g, "")
      .slice(0, 12) || "node";
  const stem = (deviceName || "comma-desktop")
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
  const maxStemLength = 63 - suffix.length - 1;
  const boundedStem = (stem || "comma-desktop")
    .slice(0, maxStemLength)
    .replace(/-+$/g, "");
  return `${boundedStem || "comma"}-${suffix}`;
}

export type EnrollBeforePutResult =
  | { kind: "proceed" }
  | { kind: "already_enrolled"; state: LocalDriveState }
  | { kind: "retry" }
  | { kind: "cancelled" };

export type EnrollNodeResult =
  | { status: "enrolled"; domain: string }
  | { status: "already_enrolled"; state: LocalDriveState }
  | { status: "provisioning" }
  | { status: "unconfigured" }
  | { status: "cancelled" };

export interface SynchronicityStatusResult {
  status: "unconfigured" | "provisioning" | "ready";
  orgSlug: string;
}

/**
 * Fetches `/v1/comma/me/synchronicity/status` for `workspaceId` to check readiness and verify `org_slug`.
 */
export function fetchSynchronicityStatus(
  ctx: Ctx,
  workspaceId?: string
): Effect.Effect<SynchronicityStatusResult, CoreError> {
  const statusPath = workspaceId
    ? `/v1/comma/me/synchronicity/status?workspace_id=${encodeURIComponent(workspaceId)}`
    : "/v1/comma/me/synchronicity/status";
  return ctx.session.account().pipe(
    Effect.flatMap((account) =>
      ctx.api.request(account, "GET", statusPath, synchronicityStatusSchema).pipe(
        Effect.map((res) => ({
          status: res.status,
          orgSlug: res.org_slug ?? "",
        }))
      )
    )
  );
}

/**
 * Enrolls a node by its key in the active Workspace's network: returns the assigned zone domain,
 * `{ status: "provisioning" }` while the network is not ready yet, `{ status: "unconfigured" }`
 * when synchronicity is disabled on the server, or `{ status: "already_enrolled" | "cancelled" }`
 * when `beforePut` short-circuits before issuing `PUT /devices/current`.
 */
export function enrollNode(
  ctx: Ctx,
  nk: string,
  deviceName: string,
  workspaceId?: string,
  beforePut?: () => Effect.Effect<EnrollBeforePutResult>,
  onOrgSlug?: (orgSlug: string) => void
): Effect.Effect<EnrollNodeResult, CoreError> {
  const label = enrollmentLabel(deviceName, nk);
  const statusPath = workspaceId
    ? `/v1/comma/me/synchronicity/status?workspace_id=${encodeURIComponent(workspaceId)}`
    : "/v1/comma/me/synchronicity/status";
  const body = workspaceId ? { label, nk, workspace_id: workspaceId } : { label, nk };
  return ctx.session.account().pipe(
    Effect.flatMap((account) =>
      ctx.api.request(account, "GET", statusPath, synchronicityStatusSchema).pipe(
        Effect.flatMap((status): Effect.Effect<EnrollNodeResult, CoreError> => {
          if (status.org_slug) onOrgSlug?.(status.org_slug);
          if (status.status === "unconfigured") {
            return Effect.succeed({ status: "unconfigured" });
          }
          if (status.status !== "ready") {
            return Effect.succeed({ status: "provisioning" });
          }
          const putDevice = (): Effect.Effect<EnrollNodeResult, CoreError> =>
            ctx.api
              .request(
                account,
                "PUT",
                "/v1/comma/me/synchronicity/devices/current",
                synchronicityDeviceSchema,
                body
              )
              .pipe(
                Effect.map(
                  (device): EnrollNodeResult =>
                    device.domain
                      ? { status: "enrolled", domain: device.domain }
                      : { status: "provisioning" }
                )
              );
          if (!beforePut) return putDevice();
          return beforePut().pipe(
            Effect.flatMap((check): Effect.Effect<EnrollNodeResult, CoreError> => {
              if (check.kind === "already_enrolled") {
                return Effect.succeed({
                  status: "already_enrolled",
                  state: check.state,
                });
              }
              if (check.kind === "cancelled") {
                return Effect.succeed({ status: "cancelled" });
              }
              if (check.kind === "retry") {
                return Effect.succeed({ status: "provisioning" });
              }
              return putDevice();
            })
          );
        })
      )
    )
  );
}
