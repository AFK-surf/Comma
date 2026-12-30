// How a meeting submission's failure is worded and whether it is retried on its own. The words name the stage and a
// class of cause only: no response body, credential, host path or arbitrary exception message reaches a person.
import { CoreError, HostError } from "@comma/core-kernel";
import type { CommaLocale } from "@comma/i18n";
import * as messages from "@comma/i18n/messages";
import type { MeetingFailure } from "../host.ts";

export type MeetingSubmissionStage =
  | "journal"
  | "prepare"
  | "snapshot"
  | "upload"
  | "register"
  | "submit"
  | "confirm";

export type MeetingArchiveFailure = "missing" | "pending" | "error";

export function meetingArchiveError(
  archive: MeetingArchiveFailure,
  locale: CommaLocale = "en",
  options?: { localOnly?: boolean }
): string {
  if (archive === "missing") return messages.meeting_archive_missing({}, { locale });
  if (archive === "pending") return messages.meeting_archive_pending({}, { locale });
  return options?.localOnly
    ? messages.meeting_archive_failed_local({}, { locale })
    : messages.meeting_archive_failed({}, { locale });
}

/** Main could not do what the core asked, for the reason it named. */
export class MeetingPortFailure extends Error {
  readonly failure: MeetingFailure;

  constructor(failure: MeetingFailure) {
    super(
      failure.kind === "failed" && failure.reason
        ? failure.reason
        : `Meeting recorder: ${failure.kind}`
    );
    this.failure = failure;
  }
}

function billingReason(detail: unknown): string | undefined {
  if (typeof detail !== "object" || detail === null) return undefined;
  const reason = (detail as { reason?: unknown }).reason;
  return typeof reason === "string" ? reason : undefined;
}

function billingExhaustionScope(detail: unknown): string | undefined {
  if (typeof detail !== "object" || detail === null) return undefined;
  const scope = (detail as { exhaustion_scope?: unknown }).exhaustion_scope;
  return typeof scope === "string" ? scope : undefined;
}

export function meetingSubmissionError(
  stage: MeetingSubmissionStage,
  error: unknown,
  locale: CommaLocale = "en",
  options?: { teamWorkspace?: boolean }
): string {
  let detail: string = messages.meeting_failure_unexpected({}, { locale });
  if (error instanceof CoreError) {
    if (error.code === "workspace_lost")
      return messages.workspace_lost_title({}, { locale });
    if (
      error.status === 402 ||
      error.code === "billing_unavailable" ||
      error.code === "budget_exhausted"
    ) {
      const reason = billingReason(error.detail);
      const scope = billingExhaustionScope(error.detail);
      if (reason === "insufficient_credits" || error.code === "budget_exhausted") {
        if (scope === "team_member_cap")
          return messages.billing_team_member_cap_detail({}, { locale });
        if (scope === "team_pool_exhausted" || scope === "org_spend_cap_exceeded")
          return messages.billing_team_pool_exhausted_detail({}, { locale });
        if (options?.teamWorkspace)
          return messages.billing_team_out_of_credits_detail({}, { locale });
        return messages.meeting_submission_insufficient_credits({}, { locale });
      }
      if (reason === "account_inactive")
        return messages.meeting_submission_account_inactive({}, { locale });
      if (reason === "missing_account")
        return messages.meeting_submission_account_missing({}, { locale });
      if (reason === "model_not_in_plan")
        return messages.chat_billing_model_not_in_plan({}, { locale });
      return messages.meeting_submission_billing_unavailable({}, { locale });
    }
    if (error.status === 429 || error.code === "rate_limited")
      return messages.meeting_submission_rate_limited({}, { locale });
    if (error.status === 503)
      return messages.meeting_submission_service_unavailable({}, { locale });
    if (error.status !== undefined) detail = `HTTP ${error.status}.`;
    else if (error.code === "timeout" || error.code === "signed_out")
      detail = messages.meeting_failure_timeout({}, { locale });
    else if (error.code === "network")
      detail = messages.meeting_failure_network({}, { locale });
  } else if (error instanceof MeetingPortFailure) {
    const failure = error.failure;
    if (failure.kind === "registration")
      detail = failure.remediation
        ? messages.meeting_failure_reconnect({}, { locale })
        : failure.retryable
          ? messages.meeting_failure_unavailable({}, { locale })
          : messages.meeting_failure_rejected({}, { locale });
    else if (failure.kind === "snapshot")
      detail = messages.meeting_failure_file({ code: failure.errorClass }, { locale });
    else if (failure.kind === "storage")
      detail = messages.meeting_failure_storage({ code: failure.code }, { locale });
    else if (failure.kind === "session")
      detail = messages.meeting_failure_timeout({}, { locale });
  } else if (error instanceof HostError && stage === "journal")
    detail = messages.meeting_failure_journal({}, { locale });
  else if (error instanceof HostError && stage === "upload")
    detail = messages.meeting_failure_recording({}, { locale });
  const stageLabel = {
    journal: messages.meeting_stage_journal({}, { locale }),
    prepare: messages.meeting_stage_prepare({}, { locale }),
    snapshot: messages.meeting_stage_snapshot({}, { locale }),
    upload: messages.meeting_stage_upload({}, { locale }),
    register: messages.meeting_stage_register({}, { locale }),
    submit: messages.meeting_stage_submit({}, { locale }),
    confirm: messages.meeting_stage_confirm({}, { locale }),
  }[stage];
  return messages.meeting_failure_summary({ stage: stageLabel, detail }, { locale });
}

/** Upload, registration and submission are retried on their own when a later try may succeed. */
export function canRetryMeetingSubmission(
  stage: MeetingSubmissionStage,
  error: unknown
): boolean {
  if (stage !== "upload" && stage !== "register" && stage !== "submit") return false;
  if (error instanceof MeetingPortFailure)
    return error.failure.kind === "registration" && error.failure.retryable;
  if (error instanceof CoreError) {
    if (error.status !== undefined)
      return error.status === 408 || error.status === 429 || error.status >= 500;
    return error.code === "network" || error.code === "timeout";
  }
  return false;
}
