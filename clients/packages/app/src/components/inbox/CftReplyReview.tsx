import type { CftRequestSource, TaskRequestIncoming } from "@comma/core/contract";
import { useCall } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { useId, useMemo, useState } from "react";

export function CftSourceHeading({ source }: { source: CftRequestSource }) {
  const m = useCommaMessages();
  const { org_name: org, swarm_name: swarm, destination } = source;
  return (
    <div className="flex min-w-0 flex-col gap-xs break-words text-sm text-secondary">
      <span>{m.cft_review_source()}</span>
      {org || swarm ? (
        <strong className="font-medium text-primary">
          {[org, swarm].filter(Boolean).join(" / ")}
        </strong>
      ) : null}
      {destination?.chat_id && destination.thread_id ? (
        <span className="[overflow-wrap:anywhere]">
          {m.cft_review_destination({
            provider: destination.provider,
            chat: destination.chat_id,
            thread: destination.thread_id,
          })}
        </span>
      ) : null}
    </div>
  );
}

export function CftReplyReview({
  request,
  workspace,
}: {
  request: TaskRequestIncoming;
  workspace: string;
}) {
  const source = request.cft;
  return source?.reply ? (
    <ReplyCard
      key={request.id}
      reply={source.reply}
      request={request.id}
      workspace={workspace}
    />
  ) : null;
}

function ReplyCard({
  reply,
  request,
  workspace,
}: {
  reply: NonNullable<CftRequestSource["reply"]>;
  request: string;
  workspace: string;
}) {
  const m = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const heading = useId();
  const limit = useId();
  const [edited, setEdited] = useState<string>();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string>();
  const status = reply.status;
  const pending = status === "pending_review";
  const canEdit = pending && reply.published_content === null;
  const draft = edited ?? reply.draft ?? "";
  const tooLong = useMemo(() => {
    if (draft.length <= 4_000) return false;
    const text = draft.trim();
    return (
      (typeof Intl.Segmenter === "function"
        ? Array.from(new Intl.Segmenter().segment(text)).length
        : Array.from(text).length) > 4_000
    );
  }, [draft]);
  const perform = async (action: "publish" | "suppress" | "confirm") => {
    setBusy(true);
    setError(undefined);
    try {
      const scope = { workspace, request };
      if (action === "publish") {
        await call("taskRequests.cftReply", {
          ...scope,
          action,
          ...(canEdit ? { content: draft } : {}),
        });
      } else {
        await call("taskRequests.cftReply", { ...scope, action });
      }
    } catch (failure) {
      setError(
        (failure as { code?: string } | null)?.code === "cft_reply_in_flight"
          ? m.cft_review_inflight()
          : m.task_requests_failed()
      );
    } finally {
      setBusy(false);
    }
  };
  const statusText = {
    pending_review: m.cft_review_visibility,
    publishing: m.cft_review_publishing,
    published: m.cft_review_published,
    published_confirmed: m.cft_review_published,
    suppressed: m.cft_review_suppressed,
    publish_uncertain: m.cft_review_uncertain,
  }[status];
  return (
    <section
      aria-labelledby={heading}
      className="flex min-w-0 flex-col gap-sm rounded-xl border border-border-secondary p-md"
    >
      <h2 className="text-sm font-medium text-primary" id={heading}>
        {m.cft_review_draft()}
      </h2>
      <p aria-live="polite" className="text-sm text-secondary">
        {statusText()}
      </p>
      {reply.published_at !== null ? (
        <time
          className="text-xs text-tertiary"
          dateTime={new Date(reply.published_at * 1000).toISOString()}
        >
          {new Intl.DateTimeFormat(locale, {
            dateStyle: "medium",
            timeStyle: "short",
          }).format(reply.published_at * 1000)}
        </time>
      ) : null}
      {canEdit ? (
        <textarea
          aria-describedby={tooLong ? limit : undefined}
          aria-invalid={tooLong || undefined}
          aria-labelledby={heading}
          className="w-full rounded-lg border border-border-secondary bg-transparent p-sm text-sm text-primary outline-none focus-visible:shadow-focus-gray"
          disabled={busy}
          onChange={(event) => setEdited(event.target.value)}
          rows={4}
          value={draft}
        />
      ) : (
        <p className="whitespace-pre-wrap break-words text-sm text-primary">
          {reply.published_content ?? reply.draft}
        </p>
      )}
      {tooLong && canEdit ? (
        <p className="text-sm text-secondary" id={limit}>
          {m.cft_review_limit()}
        </p>
      ) : null}
      {error ? (
        <p className="text-sm text-secondary" role="alert">
          {error}
        </p>
      ) : null}
      {pending || status === "publishing" || status === "publish_uncertain" ? (
        <div className="flex flex-wrap-reverse gap-xs">
          {status === "publish_uncertain" ? (
            <Button
              disabled={busy}
              hierarchy="secondary-gray"
              onPress={() => void perform("confirm")}
              size="medium"
            >
              {m.cft_review_confirm()}
            </Button>
          ) : (
            <Button
              disabled={busy || (canEdit && (tooLong || !draft.trim()))}
              onPress={() => void perform("publish")}
              size="medium"
            >
              {pending ? m.cft_review_publish() : m.cft_review_retry()}
            </Button>
          )}
          {pending ? (
            <Button
              disabled={busy}
              hierarchy="secondary-gray"
              onPress={() => void perform("suppress")}
              size="medium"
            >
              {m.cft_review_keep()}
            </Button>
          ) : null}
        </div>
      ) : null}
    </section>
  );
}
