// App Review: where the newest submission is (a step of four), what the person has to do next, and the one action
// that does it (submit, withdraw, or read Apple's message and submit again). Below it, what the submission sends
// (an item can be taken out while it can still change), the information Apple's reviewers use, and earlier ones.
//
// Motion follows its cause: a change the person makes here moves (the step fills, the sentence swaps, a removed item
// folds away); a read that only tells the client something new shows at once.
import { useCall } from "@comma/core-client";
import type { AscAppReview, AscReviewSubmission } from "@comma/core/contract";
import { formatDate, formatList } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { Button } from "@comma/ui/components/Button";
import { Collapse, CollapseContent } from "@comma/ui/components/collapse";
import { Dialog } from "@comma/ui/components/dialog";
import {
  ArrowUpRightIcon,
  CalendarIcon,
  CheckIcon,
  CubeIcon,
  PhoneDynamicIslandIcon,
  SettingsSliderHorizontalIcon,
  ShoppingBagIcon,
  WindowAppIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { TitleSwap } from "@comma/ui/components/title-swap";
import { toast } from "@comma/ui/components/toast";
import { Toggle } from "@comma/ui/components/toggle";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import { useContext, useEffect, useRef, useState, type ReactNode } from "react";
import { openUrlInExternalBrowser } from "../chat/thread/inline/linkActions";
import {
  AscAgentButton,
  AscAlert,
  AscAppNameContext,
  AscCard,
  AscConfirmSubject,
  ascAgentPrompt,
  AscField,
  AscRow,
  AscSection,
  AscState,
  AscSurface,
  AscTag,
  AscTextAction,
  AscWell,
} from "./AscKit";

type Messages = ReturnType<typeof useCommaMessages>;
type Submission = AscReviewSubmission;
type Item = Submission["items"][number];
type Detail = NonNullable<AscAppReview["review_detail"]>;
type Tone = "progress" | "attention" | "success" | "neutral";

/** App Store Connect's own page for the app's submissions, where Apple's messages are read. */
const ascReviewUrl = (appId: string | undefined) =>
  appId
    ? `https://appstoreconnect.apple.com/apps/${appId}/distribution/reviewsubmissions`
    : "https://appstoreconnect.apple.com/apps";

/** A submission whose items and review information can still change (not sent, or sent back by Apple). */
const editable = (state: string | null) =>
  state === "READY_FOR_REVIEW" || state === "UNRESOLVED_ISSUES";

/** Where a submission is of the four steps (prepare, queued, in review, done), and how that step reads. */
function stepOf(state: string | null): { step: number; tone: Tone } {
  switch (state) {
    case "READY_FOR_REVIEW":
      return { step: 0, tone: "progress" };
    case "WAITING_FOR_REVIEW":
    case "CANCELING":
      return { step: 1, tone: "progress" };
    case "IN_REVIEW":
      return { step: 2, tone: "progress" };
    case "UNRESOLVED_ISSUES":
      return { step: 2, tone: "attention" };
    case "COMPLETING":
    case "COMPLETE":
      return { step: 3, tone: "success" };
    default:
      return { step: 0, tone: "neutral" };
  }
}

// Under way reads in ink, not a hue: only what needs the person (amber) and what is done (green) take colour.
const toneFill: Record<Tone, string> = {
  neutral: "bg-fg-quaternary",
  progress: "bg-fg-primary",
  attention: "bg-fg-warning-primary",
  success: "bg-fg-success-primary",
};
const toneRing: Record<Tone, string> = {
  neutral: "border-fg-quaternary",
  progress: "border-fg-primary",
  attention: "border-fg-warning-primary",
  success: "border-fg-success-primary",
};
const toneText: Record<Tone, string> = {
  neutral: "text-secondary",
  progress: "text-primary",
  attention: "text-utility-warning-700",
  success: "text-utility-success-700",
};

/** What kind of thing an item of a submission is, as an icon beside its name. */
function ItemIcon({ type }: { type: Item["item_type"] }) {
  const Icon =
    type === "appStoreVersion"
      ? PhoneDynamicIslandIcon
      : type === "appEvent"
        ? CalendarIcon
        : type === "appCustomProductPageVersion"
          ? WindowAppIcon
          : type === "appStoreVersionExperiment" ||
              type === "appStoreVersionExperimentV2"
            ? SettingsSliderHorizontalIcon
            : type === "inAppPurchase" ||
                type === "inAppPurchaseV2" ||
                type === "subscription" ||
                type === "subscriptionGroup"
              ? ShoppingBagIcon
              : CubeIcon;
  return (
    <span className="comma-asc-tag flex size-6 shrink-0 items-center justify-center rounded-sm text-secondary">
      <Icon aria-hidden className="size-3.5" />
    </span>
  );
}

const itemTitle = (item: Item, submission: Submission, m: Messages) => {
  switch (item.item_type) {
    case "appStoreVersion": {
      const version = submission.app_store_version?.version_string;
      return version
        ? m.asc_review_item_version({ version })
        : m.asc_review_item_version_any();
    }
    case "subscription":
    case "subscriptionGroup":
      return m.asc_review_item_subscription();
    case "inAppPurchase":
    case "inAppPurchaseV2":
      return m.asc_review_item_iap();
    case "appEvent":
      return m.asc_review_item_event();
    case "appCustomProductPageVersion":
      return m.asc_review_item_page();
    case "appStoreVersionExperiment":
    case "appStoreVersionExperimentV2":
      return m.asc_review_item_test();
    default:
      return m.asc_review_item_other();
  }
};

/** What Apple needs before a submission can go (contact and, when asked for, a demo account), in words. */
function missingOf(detail: Detail | null, m: Messages): string[] {
  if (!detail) return [m.asc_review_info()];
  const missing: string[] = [];
  if (!detail.contact_first_name || !detail.contact_last_name)
    missing.push(m.asc_review_contact_name());
  if (!detail.contact_phone) missing.push(m.asc_review_phone());
  if (!detail.contact_email) missing.push(m.asc_review_email());
  if (
    detail.demo_account_required &&
    (!detail.demo_account_name || !detail.has_demo_password)
  )
    missing.push(m.asc_review_demo());
  return missing;
}

/**
 * Something the person just did here, for a moment: what it changes may move. Anything read meanwhile without it
 * (a refresh, another tab) shows at once.
 */
function useActed() {
  const [acted, setActed] = useState(false);
  const timer = useRef<CancelUiTimer | null>(null);
  useEffect(() => () => timer.current?.(), []);
  const mark = () => {
    timer.current?.();
    setActed(true);
    // Long enough for the step to fill and the sentence to swap.
    timer.current = uiClock.after(1200, () => setActed(false));
  };
  return { acted, mark };
}

type Change = {
  body: Record<string, unknown>;
  done: string;
  /** Shows the change here at once; `undo` puts it back if App Store Connect refuses it. */
  apply?: () => void;
  undo?: () => void;
};
type Confirm = Change & {
  title: string;
  subject: { label: string; value: string; detail?: string | undefined };
  description: string;
  confirmLabel: string;
  destructive?: boolean;
};

export function AscReviewView({
  data,
  workspace,
}: {
  data: AscAppReview;
  workspace: string;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const appName = useContext(AscAppNameContext);
  const { acted, mark } = useActed();
  const [confirm, setConfirm] = useState<Confirm | null>(null);
  const [editing, setEditing] = useState(false);
  const [leaving, setLeaving] = useState<ReadonlySet<string>>(new Set());

  // Newest first, and one not sent yet before all: it is the one to act on.
  const submissions = data.submissions.toSorted((a, b) =>
    a.submitted_date === b.submitted_date
      ? 0
      : a.submitted_date === null
        ? -1
        : b.submitted_date === null
          ? 1
          : Date.parse(b.submitted_date) - Date.parse(a.submitted_date)
  );
  const [current, ...earlier] = submissions;
  const detail = data.review_detail;
  const when = (iso: string | null) =>
    iso
      ? formatDate(new Date(iso), locale, {
          month: "short",
          day: "numeric",
          hour: "numeric",
          minute: "2-digit",
        })
      : "";
  const openAsc = () => void openUrlInExternalBrowser(ascReviewUrl(data.app_id));

  const act = (request: Change) => {
    mark();
    request.apply?.();
    call("asc.act", { workspace, view: "app-review", op: "", body: request.body }).then(
      () => toast.success(request.done),
      () => {
        request.undo?.();
        toast.error(messages.asc_action_reverted());
      }
    );
  };

  if (!current)
    return (
      <div className="flex flex-col items-center gap-lg px-xl py-4xl text-center">
        <div className="flex max-w-[320px] flex-col gap-xs">
          <h3 className="m-0 text-md font-medium text-primary">
            {messages.asc_review_none()}
          </h3>
          <p className="m-0 text-sm text-tertiary">{messages.asc_review_none_body()}</p>
        </div>
        <Button
          hierarchy="secondary-gray"
          iconTrailing={<ArrowUpRightIcon />}
          onPress={openAsc}
          size="medium"
        >
          {messages.asc_review_open_asc()}
        </Button>
      </div>
    );

  const version = current.app_store_version?.version_string ?? "";
  const state = current.state;
  const canChange = editable(state);
  const missing = canChange ? missingOf(detail, messages) : [];
  const items = current.items;
  const shownItems = items.filter((item) => !leaving.has(item.id));

  const submit = () =>
    setConfirm({
      title: messages.asc_review_submit_title(),
      subject: {
        label: messages.asc_subject_version(),
        value: messages.asc_review_version({ version }),
        detail: appName || undefined,
      },
      description: messages.asc_review_submit_desc(),
      confirmLabel: messages.asc_review_submit(),
      body: { action: "submit", submission_id: current.id },
      done: messages.asc_review_submitted_done(),
    });
  const withdraw = () =>
    setConfirm({
      title: messages.asc_review_withdraw_title(),
      subject: {
        label: messages.asc_subject_version(),
        value: messages.asc_review_version({ version }),
        detail: appName || undefined,
      },
      description: messages.asc_review_withdraw_desc(),
      confirmLabel: messages.asc_review_withdraw(),
      destructive: true,
      body: { action: "cancel", submission_id: current.id },
      done: messages.asc_review_withdrawn_done(),
    });
  const remove = (item: Item) => {
    const name = itemTitle(item, current, messages);
    setConfirm({
      title: messages.asc_review_remove_title(),
      subject: { label: messages.asc_subject_item(), value: name },
      description: messages.asc_review_remove_desc(),
      confirmLabel: messages.asc_review_remove(),
      destructive: true,
      body: { action: "remove_item", submission_id: current.id, item_id: item.id },
      done: messages.asc_review_removed_done(),
      apply: () => setLeaving((was) => new Set(was).add(item.id)),
      undo: () =>
        setLeaving((was) => {
          const next = new Set(was);
          next.delete(item.id);
          return next;
        }),
    });
  };

  const sentence =
    state === "READY_FOR_REVIEW"
      ? missing.length
        ? messages.asc_review_next_missing({ fields: formatList(missing, locale) })
        : messages.asc_review_next_ready()
      : state === "WAITING_FOR_REVIEW"
        ? current.submitted_date
          ? messages.asc_review_next_waiting({ time: when(current.submitted_date) })
          : messages.asc_review_next_waiting_now()
        : state === "IN_REVIEW"
          ? messages.asc_review_next_in_review()
          : state === "UNRESOLVED_ISSUES"
            ? messages.asc_review_next_rejected()
            : state === "CANCELING"
              ? messages.asc_review_next_canceling()
              : state === "COMPLETING" || state === "COMPLETE"
                ? messages.asc_review_next_complete({
                    time: when(current.submitted_date),
                  })
                : "";

  const { step, tone } = stepOf(state);
  const steps = [
    messages.asc_review_step_prepare(),
    messages.asc_review_step_queued(),
    state === "UNRESOLVED_ISSUES"
      ? messages.asc_review_step_issues()
      : messages.asc_review_step_review(),
    messages.asc_review_step_done(),
  ];

  // The one thing to do now leads, in ink; what else can be done follows it, quieter.
  const actions: ReactNode[] = [];
  if (state === "READY_FOR_REVIEW") {
    actions.push(
      missing.length ? (
        <Button
          key="fill"
          hierarchy="primary-gray"
          onPress={() => setEditing(true)}
          size="medium"
        >
          {messages.asc_review_fill_info()}
        </Button>
      ) : (
        <Button key="submit" hierarchy="primary-gray" onPress={submit} size="medium">
          {messages.asc_review_submit()}
        </Button>
      )
    );
  } else if (state === "WAITING_FOR_REVIEW") {
    actions.push(
      <Button
        key="withdraw"
        hierarchy="secondary-gray"
        onPress={withdraw}
        size="medium"
      >
        {messages.asc_review_withdraw()}
      </Button>
    );
  } else if (state === "UNRESOLVED_ISSUES") {
    actions.push(
      <Button
        key="read"
        hierarchy="primary-gray"
        iconTrailing={<ArrowUpRightIcon />}
        onPress={openAsc}
        size="medium"
      >
        {messages.asc_review_read_message()}
      </Button>,
      <Button
        key="resubmit"
        hierarchy="secondary-gray"
        isDisabled={missing.length > 0}
        onPress={submit}
        size="medium"
      >
        {messages.asc_review_resubmit()}
      </Button>
    );
  }

  // What only the person can settle here (missing review information, a rejection to answer) can go to Comma with
  // what is known, from the alert that says it.
  const agentIssue =
    state === "READY_FOR_REVIEW" && missing.length
      ? messages.asc_review_missing_prompt({
          version,
          fields: formatList(missing, locale),
        })
      : state === "UNRESOLVED_ISSUES"
        ? `${messages.asc_review_version({ version })}: ${messages.asc_review_next_rejected()}`
        : null;
  const blocked = tone === "attention" || missing.length > 0;

  return (
    <div className="flex flex-col gap-3xl">
      <AscSurface className="flex flex-col gap-xl" hero>
        <div className="flex min-w-0 items-center justify-between gap-md">
          <span className="truncate text-md font-semibold text-primary tabular-nums">
            {messages.asc_review_version({ version })}
          </span>
          <AscState state={state} />
        </div>
        <ol
          aria-label={messages.asc_review_steps()}
          className="m-0 grid list-none grid-cols-4 p-0"
        >
          {steps.map((label, index) => {
            const done = index < step || (index === step && tone === "success");
            const isCurrent = index === step && !done;
            const reached = index <= step;
            const motion = acted
              ? "transition-[background-color,border-color,color] duration-[var(--motion-duration-state-change)] ease-[var(--motion-easing-smooth-out)]"
              : undefined;
            const delay = acted
              ? {
                  transitionDelay: `calc(${index} * var(--motion-duration-reveal-stagger))`,
                }
              : undefined;
            return (
              <li
                key={index}
                aria-current={isCurrent ? "step" : undefined}
                className="relative flex min-w-0 flex-col items-center gap-sm"
              >
                {index > 0 ? (
                  <span
                    aria-hidden
                    className={cx(
                      "absolute right-[calc(50%+var(--spacing-md))] left-[calc(-50%+var(--spacing-md))] top-[calc(var(--spacing-md)-0.75px)] h-[1.5px] rounded-full",
                      reached ? toneFill[tone] : "comma-asc-track",
                      motion
                    )}
                    style={delay}
                  />
                ) : null}
                <span
                  aria-hidden
                  className={cx(
                    "relative flex size-4 items-center justify-center rounded-full",
                    done
                      ? cx(toneFill[tone], "text-[color:var(--comma-asc-card)]")
                      : isCurrent
                        ? cx(
                            "border-[1.5px] bg-[color:var(--comma-asc-card)]",
                            toneRing[tone]
                          )
                        : "border-[1.5px] border-[color:var(--comma-asc-track)] bg-[color:var(--comma-asc-card)]",
                    motion
                  )}
                  style={delay}
                >
                  {done ? (
                    <CheckIcon className="size-2.5" />
                  ) : isCurrent ? (
                    <span className={cx("size-1.5 rounded-full", toneFill[tone])} />
                  ) : null}
                </span>
                <span
                  className={cx(
                    "max-w-full truncate text-xs",
                    isCurrent || done
                      ? cx("font-medium", toneText[isCurrent ? tone : "progress"])
                      : "text-quaternary",
                    motion
                  )}
                >
                  {label}
                </span>
              </li>
            );
          })}
        </ol>
        {sentence ? (
          blocked ? (
            <AscAlert
              action={
                agentIssue ? (
                  <AscAgentButton
                    label={
                      missing.length
                        ? messages.asc_review_fix_with_agent()
                        : messages.asc_agent_action()
                    }
                    prompt={ascAgentPrompt(messages, {
                      app: appName,
                      view: messages.asc_view_app_review(),
                      issue: agentIssue,
                    })}
                  />
                ) : undefined
              }
            >
              <TitleSwap
                identity={
                  acted ? current.id : `${current.id}:${state}:${missing.length}`
                }
                text={sentence}
                textClassName="whitespace-normal"
              />
            </AscAlert>
          ) : (
            <p className="m-0 text-pretty text-sm text-secondary">
              <TitleSwap
                identity={
                  acted ? current.id : `${current.id}:${state}:${missing.length}`
                }
                text={sentence}
                textClassName="whitespace-normal"
              />
            </p>
          )
        ) : null}
        {actions.length ? (
          <div className="flex flex-wrap-reverse gap-sm">{actions}</div>
        ) : null}
      </AscSurface>

      {items.length ? (
        <AscSection
          title={messages.asc_review_items()}
          footnote={canChange ? messages.asc_review_items_add_hint() : undefined}
        >
          <div className="comma-asc-card flex flex-col overflow-hidden">
            {items.map((item) => {
              const gone = leaving.has(item.id);
              const first = shownItems[0]?.id === item.id;
              const name = itemTitle(item, current, messages);
              return (
                <Collapse key={item.id} open={!gone}>
                  <CollapseContent>
                    <div
                      className={cx(
                        "group/row relative",
                        !first &&
                          "before:pointer-events-none before:absolute before:top-0 before:right-0 before:left-[calc(var(--spacing-lg)*2+var(--spacing-3xl))] before:border-t-[0.5px] before:border-[color:var(--comma-asc-divider)] before:content-['']"
                      )}
                    >
                      <AscRow
                        leading={<ItemIcon type={item.item_type} />}
                        title={name}
                        trailing={
                          // The state keeps its place at the row's end; the remove button comes in before it, over
                          // the row's empty middle, only where the pointer is (always on touch and focus).
                          <span className="relative flex items-center">
                            {canChange && shownItems.length > 1 ? (
                              <span className="comma-asc-reveal absolute right-full mr-xs flex">
                                <Tooltip content={messages.asc_review_remove_hint()}>
                                  <Button
                                    aria-label={messages.asc_review_remove_named({
                                      item: name,
                                    })}
                                    hierarchy="tertiary-gray"
                                    iconLeading={<XIcon />}
                                    iconOnly
                                    onPress={() => remove(item)}
                                    size="small"
                                  />
                                </Tooltip>
                              </span>
                            ) : null}
                            <AscState state={item.state} />
                          </span>
                        }
                      />
                    </div>
                  </CollapseContent>
                </Collapse>
              );
            })}
          </div>
        </AscSection>
      ) : null}

      <AscSection
        title={messages.asc_review_info()}
        action={
          canChange && detail ? (
            <AscTextAction className="text-secondary" onPress={() => setEditing(true)}>
              {messages.asc_review_edit()}
            </AscTextAction>
          ) : undefined
        }
        footnote={
          state === "WAITING_FOR_REVIEW" || state === "IN_REVIEW"
            ? messages.asc_review_info_locked()
            : undefined
        }
      >
        {detail ? (
          <ReviewInfo
            detail={detail}
            needed={canChange}
            onEdit={canChange ? () => setEditing(true) : undefined}
          />
        ) : (
          <p className="m-0 px-lg text-sm text-tertiary">
            {messages.asc_review_info_none()}
          </p>
        )}
      </AscSection>

      {earlier.length ? (
        <AscSection title={messages.asc_review_earlier()}>
          <AscCard>
            {earlier.slice(0, 5).map((submission) => (
              <AscRow
                key={submission.id}
                title={
                  <span className="tabular-nums">
                    {messages.asc_review_version({
                      version: submission.app_store_version?.version_string ?? "",
                    })}
                  </span>
                }
                subtitle={
                  <span className="tabular-nums">
                    {when(submission.submitted_date)}
                  </span>
                }
                trailing={<AscState state={submission.state} />}
              />
            ))}
          </AscCard>
        </AscSection>
      ) : null}

      {confirm ? (
        <Dialog
          isOpen
          onOpenChange={(open) => {
            if (!open) setConfirm(null);
          }}
          title={confirm.title}
          description={confirm.description}
          actions={[
            {
              label: messages.asc_review_keep(),
              hierarchy: "secondary-gray",
              keycap: false,
              onPress: () => setConfirm(null),
            },
            {
              label: confirm.confirmLabel,
              hierarchy: confirm.destructive ? "destructive" : "primary-gray",
              keycap: false,
              onPress: () => {
                setConfirm(null);
                act(confirm);
              },
            },
          ]}
        >
          <AscConfirmSubject {...confirm.subject} />
        </Dialog>
      ) : null}
      {editing && detail ? (
        <ReviewInfoDialog
          detail={detail}
          onClose={() => setEditing(false)}
          onSave={(body) => {
            setEditing(false);
            act({
              body: {
                action: "update_review_detail",
                review_detail_id: detail.id,
                ...(detail.version_id ? { version_id: detail.version_id } : {}),
                ...body,
              },
              done: messages.asc_review_info_saved(),
            });
          }}
        />
      ) : null}
    </div>
  );
}

/**
 * The information Apple's reviewers use, as one card of fields. What a submission still needs is an amber action
 * that opens the form on it; what it does not need reads as not set. A demo account's password is a tag beside its
 * name, and the notes sit in a well of their own.
 */
function ReviewInfo({
  detail,
  needed,
  onEdit,
}: {
  detail: Detail;
  needed: boolean;
  onEdit: (() => void) | undefined;
}) {
  const messages = useCommaMessages();
  const missing = (value: ReactNode, add: string) =>
    value ||
    (needed && onEdit ? (
      <AscTextAction className="-mr-sm text-utility-warning-700" onPress={onEdit}>
        {add}
      </AscTextAction>
    ) : (
      <span className="text-quaternary">{messages.asc_review_missing()}</span>
    ));
  const name = [detail.contact_first_name, detail.contact_last_name]
    .filter(Boolean)
    .join(" ");
  return (
    <AscCard>
      <AscField
        label={messages.asc_review_contact_name()}
        value={missing(name, messages.asc_review_add_contact())}
      />
      <AscField
        label={messages.asc_review_phone()}
        value={missing(detail.contact_phone, messages.asc_review_add_phone())}
      />
      <AscField
        label={messages.asc_review_email()}
        value={missing(detail.contact_email, messages.asc_review_add_email())}
      />
      <AscField
        label={messages.asc_review_demo()}
        value={
          detail.demo_account_required ? (
            <span className="flex min-w-0 items-center gap-sm">
              {detail.demo_account_name ? (
                <>
                  <span className="truncate">{detail.demo_account_name}</span>
                  <AscTag tone={detail.has_demo_password ? "neutral" : "attention"}>
                    {detail.has_demo_password
                      ? messages.asc_review_password_set()
                      : messages.asc_review_password_missing()}
                  </AscTag>
                </>
              ) : (
                missing(null, messages.asc_review_add_demo())
              )}
            </span>
          ) : (
            <span className="text-tertiary">{messages.asc_review_demo_none()}</span>
          )
        }
      />
      <div className="flex flex-col gap-sm px-lg py-md text-sm">
        <span className="text-tertiary">{messages.asc_review_notes()}</span>
        <AscWell className="px-md py-sm">
          <p
            className={cx(
              "m-0 whitespace-pre-wrap text-pretty leading-relaxed",
              detail.notes ? "text-secondary" : "text-quaternary"
            )}
          >
            {detail.notes || messages.asc_review_notes_none()}
          </p>
        </AscWell>
      </div>
    </AscCard>
  );
}

/** One form for all of it: only what changed is sent; a password is never shown, only replaced. */
function ReviewInfoDialog({
  detail,
  onClose,
  onSave,
}: {
  detail: Detail;
  onClose: () => void;
  onSave: (body: Record<string, unknown>) => void;
}) {
  const messages = useCommaMessages();
  const [form, setForm] = useState({
    contact_first_name: detail.contact_first_name ?? "",
    contact_last_name: detail.contact_last_name ?? "",
    contact_phone: detail.contact_phone ?? "",
    contact_email: detail.contact_email ?? "",
    demo_account_required: detail.demo_account_required,
    demo_account_name: detail.demo_account_name ?? "",
    demo_account_password: "",
    notes: detail.notes ?? "",
  });
  // It opens on what is missing first, so "Complete review information" lands where to type.
  const [first] = useState(
    () =>
      (
        [
          "contact_first_name",
          "contact_last_name",
          "contact_phone",
          "contact_email",
          ...(detail.demo_account_required ? (["demo_account_name"] as const) : []),
        ] as const
      ).find((field) => !detail[field]) ?? "contact_first_name"
  );
  const fields = useRef<HTMLDivElement | null>(null);
  useEffect(() => {
    fields.current?.querySelector<HTMLInputElement>(`input[name="${first}"]`)?.focus();
  }, [first]);
  const set = (field: keyof typeof form) => (event: { target: { value: string } }) =>
    setForm((was) => ({ ...was, [field]: event.target.value }));
  const changes: Record<string, unknown> = {};
  for (const field of [
    "contact_first_name",
    "contact_last_name",
    "contact_phone",
    "contact_email",
    "demo_account_name",
    "notes",
  ] as const)
    if (form[field].trim() !== (detail[field] ?? ""))
      changes[field] = form[field].trim();
  if (form.demo_account_required !== detail.demo_account_required)
    changes.demo_account_required = form.demo_account_required;
  if (form.demo_account_password)
    changes.demo_account_password = form.demo_account_password;
  const save = () => {
    if (Object.keys(changes).length) onSave(changes);
    else onClose();
  };
  return (
    <Dialog
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={messages.asc_review_edit_title()}
      description={messages.asc_review_edit_desc()}
      actions={[
        {
          label: messages.asc_cancel(),
          hierarchy: "secondary-gray",
          keycap: false,
          onPress: onClose,
        },
        {
          label: messages.asc_save(),
          hierarchy: "primary-gray",
          keycap: false,
          disabled: Object.keys(changes).length === 0,
          onPress: save,
        },
      ]}
    >
      <div className="flex flex-col gap-lg" ref={fields}>
        <div className="grid grid-cols-2 gap-md">
          <InputField
            name="contact_first_name"
            label={messages.asc_review_first_name()}
            onChange={set("contact_first_name")}
            value={form.contact_first_name}
          />
          <InputField
            name="contact_last_name"
            label={messages.asc_review_last_name()}
            onChange={set("contact_last_name")}
            value={form.contact_last_name}
          />
        </div>
        <div className="grid grid-cols-2 gap-md">
          <InputField
            name="contact_phone"
            label={messages.asc_review_phone()}
            onChange={set("contact_phone")}
            type="tel"
            value={form.contact_phone}
          />
          <InputField
            name="contact_email"
            label={messages.asc_review_email()}
            onChange={set("contact_email")}
            type="email"
            value={form.contact_email}
          />
        </div>
        <Toggle
          checked={form.demo_account_required}
          hint={messages.asc_review_demo_hint()}
          label={messages.asc_review_demo_required()}
          onChange={(event) =>
            setForm((was) => ({ ...was, demo_account_required: event.target.checked }))
          }
          size="sm"
        />
        {form.demo_account_required ? (
          <div className="grid grid-cols-2 gap-md">
            <InputField
              name="demo_account_name"
              label={messages.asc_review_demo_user()}
              onChange={set("demo_account_name")}
              value={form.demo_account_name}
            />
            <InputField
              label={messages.asc_review_demo_password()}
              onChange={set("demo_account_password")}
              placeholder={
                detail.has_demo_password
                  ? messages.asc_review_password_keep()
                  : undefined
              }
              type="password"
              value={form.demo_account_password}
            />
          </div>
        ) : null}
        <label className="flex flex-col gap-sm">
          <span className="text-sm font-medium text-secondary">
            {messages.asc_review_notes()}
          </span>
          <textarea
            className={cx(
              "min-h-24 w-full resize-none rounded-md border border-primary bg-primary px-md py-sm",
              "text-sm text-primary outline-none placeholder:text-placeholder",
              "focus:border-brand focus:shadow-focus-brand-shadow-xs"
            )}
            onChange={set("notes")}
            onKeyDown={(event) => {
              if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) {
                event.preventDefault();
                save();
              }
            }}
            placeholder={messages.asc_review_notes_placeholder()}
            value={form.notes}
          />
        </label>
      </div>
    </Dialog>
  );
}
