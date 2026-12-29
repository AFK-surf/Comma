import { describe, expect, it } from "vitest";
import { messages } from "@comma/i18n";
import {
  inferExhaustionScopeFromSummary,
  resolveCreditsStopCopy,
} from "../outOfCredits";
import {
  taskCreateBillingFailure,
  taskRequestAcceptBillingFailure,
} from "../billingError";
import { fundingStopActions, stopNotice } from "../fundingStops";
import { keepaliveErrorMessage } from "../../chat/tasks/CodingKeepaliveDialog";
import { participantStatusLabel } from "../../chat/thread/activity/participantStatusLabel";
import { startFailure } from "../../people/startFailure";
import type { BillingSummary } from "@comma/core/contract";
import type { ChatParticipantStatus } from "@comma/core/chat";

function creditsStopStatus(
  issueDetail?: ChatParticipantStatus["issueDetail"]
): ChatParticipantStatus {
  return {
    conversationId: "cnv_team_1",
    participantId: "p_router",
    state: "error",
    status: "error",
    issue: "insufficient_credits",
    updatedAt: 1_760_000_000,
    ...(issueDetail ? { issueDetail } : {}),
  };
}

describe("team workspace credits stop copy and actions", () => {
  it("uses team_member_cap copy and View usage action when exhaustionScope is team_member_cap", () => {
    const notice = stopNotice(
      creditsStopStatus({
        exhaustionScope: "team_member_cap",
        workspaceId: "ws_team_1",
      }),
      "en"
    );
    expect(notice?.title).toBe("Monthly personal limit reached");
    expect(notice?.actions.map((a) => a.label)).toEqual(["View usage"]);
  });

  it("uses team_pool_exhausted copy and View usage action when exhaustionScope is team_pool_exhausted", () => {
    const notice = stopNotice(
      creditsStopStatus({
        exhaustionScope: "team_pool_exhausted",
        workspaceId: "ws_team_1",
      }),
      "en"
    );
    expect(notice?.title).toBe("Organization credit pool depleted");
    expect(notice?.actions.map((a) => a.label)).toEqual(["View usage"]);
  });

  it("shows organization pool copy and View usage for an organization spend cap", () => {
    const status = creditsStopStatus({ exhaustionScope: "org_spend_cap_exceeded" });
    const notice = stopNotice(status, "en");
    expect(notice?.title).toBe(messages.billing_team_pool_exhausted_title());
    expect(notice?.detail).toBe(messages.billing_team_pool_exhausted_detail());
    expect(notice?.actions.map((a) => a.label)).toEqual(["View usage"]);
    expect(
      participantStatusLabel(
        messages as unknown as Parameters<typeof participantStatusLabel>[0],
        status,
        "en"
      )
    ).toBe(messages.billing_team_pool_exhausted_title());
  });

  it("falls back to generic team credits copy and View usage when team workspace has no exhaustionScope", () => {
    const notice = stopNotice(creditsStopStatus(), "en", {
      isTeamWorkspace: true,
    });
    expect(notice?.title).toBe("Team workspace credits unavailable");
    expect(notice?.actions.map((a) => a.label)).toEqual(["View usage"]);
  });

  it("keeps personal Add credits action for personal workspaces", () => {
    const actions = fundingStopActions("credits", undefined, "en");
    expect(actions.map((a) => a.label)).toEqual(["Add credits"]);
    const copy = resolveCreditsStopCopy("en");
    expect(copy.actionLabel).toBe("Add credits");
  });

  it("infers exhaustion scope from team_pool summary with pool priority over member cap", () => {
    const base: BillingSummary = {
      billing_account_id: "ba_team_ws_1",
      current_credits: 0,
      workspace_kind: "team",
      managed_by_org: true,
      active_grants: [],
      team_pool: {
        pool_total_credits: 8_000_000_000,
        pool_used_credits: 8_000_000_000,
        pool_remaining_credits: 0,
        member_cap_credits: 80_000_000,
        member_used_credits: 80_000_000,
        member_remaining_credits: 0,
      },
    };
    expect(inferExhaustionScopeFromSummary(base)).toBe("team_pool_exhausted");
    expect(
      inferExhaustionScopeFromSummary({
        ...base,
        team_pool: {
          ...base.team_pool!,
          pool_used_credits: 1_000_000_000,
          pool_remaining_credits: 7_000_000_000,
        },
      })
    ).toBe("team_member_cap");
  });

  it("uses team cap and pool copy in task creation, task requests, collaboration, keepalive, and activity labels", () => {
    const capError = {
      status: 402,
      code: "billing_unavailable",
      detail: {
        error: "billing_unavailable",
        reason: "insufficient_credits",
        exhaustion_scope: "team_member_cap",
      },
    };
    const poolError = {
      status: 402,
      code: "billing_unavailable",
      detail: {
        error: "billing_unavailable",
        reason: "insufficient_credits",
        exhaustion_scope: "team_pool_exhausted",
      },
    };
    const enMessages = messages as unknown as Parameters<
      typeof taskCreateBillingFailure
    >[1];

    expect(taskCreateBillingFailure(capError, enMessages, "task")).toBe(
      messages.billing_team_member_cap_detail()
    );
    expect(taskCreateBillingFailure(poolError, enMessages, "sandbox")).toBe(
      messages.billing_team_pool_exhausted_detail()
    );
    expect(taskRequestAcceptBillingFailure(capError, enMessages)).toBe(
      messages.billing_team_member_cap_detail()
    );
    expect(startFailure(poolError, enMessages)).toBe(
      messages.billing_team_pool_exhausted_detail()
    );
    expect(keepaliveErrorMessage(enMessages, capError, "fallback")).toBe(
      messages.billing_team_member_cap_detail()
    );
    expect(
      participantStatusLabel(
        enMessages,
        creditsStopStatus({ exhaustionScope: "team_member_cap" }),
        "en"
      )
    ).toBe(messages.billing_team_member_cap_title());
    expect(
      participantStatusLabel(
        enMessages,
        creditsStopStatus({ exhaustionScope: "team_pool_exhausted" }),
        "en"
      )
    ).toBe(messages.billing_team_pool_exhausted_title());
  });
});
