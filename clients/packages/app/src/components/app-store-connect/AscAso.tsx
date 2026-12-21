// The ASO tab: where the app stands in one App Store market. One card says how the storefront sees it (its rating
// and its category chart); under it, one of three parts at a time, so none is a long scroll away: the search ranks
// of its keywords, the reviews that wait for an answer, and the page text that decides the ranks, edited in place.
import { useCall, useTopic } from "@comma/core-client";
import type {
  AscAso,
  AscChartPlacement,
  AscCustomerReview,
  AscLocalization,
} from "@comma/core/contract";
import { formatDate, formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { ButtonGroup } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown } from "@comma/ui/components/dropdown";
import { InputField } from "@comma/ui/components/input";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { toast } from "@comma/ui/components/toast";
import { cx } from "@comma/ui/components/utils";
import { useContext, useEffect, useMemo, useRef, useState } from "react";
import {
  AscAgentButton,
  AscAppNameContext,
  AscAutoHeight,
  AscCard,
  AscConfirmSubject,
  AscNotice,
  AscSection,
  AscState,
  AscTag,
  AscTextAction,
  AscWell,
  ascAgentPrompt,
  useAscConfirm,
} from "./AscKit";
import { AscScreenshots } from "./AscScreenshots";
import { ascCategoryLabel } from "./ascViews";
import { PhoneDynamicIslandIcon, TabletIcon } from "@comma/ui/components/icons";

/** The App Store markets the ASO view offers, by storefront code. */
export const ascMarkets = [
  "us",
  "cn",
  "jp",
  "gb",
  "de",
  "fr",
  "kr",
  "ca",
  "au",
] as const;

/** The languages a market's store searches in, first the one it prefers (as the server ranks keywords). */
const marketLocales: Record<string, string[]> = {
  us: ["en-US"],
  gb: ["en-GB", "en-US"],
  au: ["en-AU", "en-GB", "en-US"],
  ca: ["en-CA", "en-US", "fr-CA"],
  cn: ["zh-Hans", "zh-Hant", "en-US"],
  jp: ["ja", "en-US"],
  kr: ["ko", "en-US"],
  de: ["de-DE", "en-US"],
  fr: ["fr-FR", "en-US"],
};

/** A review's territory (ISO 3166 alpha-3, as App Store Connect sends it) as a storefront code. */
const territoryMarket: Record<string, string> = {
  USA: "us",
  CHN: "cn",
  JPN: "jp",
  GBR: "gb",
  DEU: "de",
  FRA: "fr",
  KOR: "kr",
  CAN: "ca",
  AUS: "au",
};

/** What App Store Connect allows in each field (`SalixAgent.AppStoreConnect.Client` `@field_limits`). */
const limits = { name: 30, subtitle: 30, keywords: 100 } as const;
type Field = keyof typeof limits;
const fields: Field[] = ["name", "subtitle", "keywords"];

const regionName = (code: string, locale: string) => {
  try {
    return (
      new Intl.DisplayNames([locale], { type: "region" }).of(code.toUpperCase()) ?? code
    );
  } catch {
    return code.toUpperCase();
  }
};

const languageName = (code: string, locale: string) => {
  try {
    return new Intl.DisplayNames([locale], { type: "language" }).of(code) ?? code;
  } catch {
    return code;
  }
};

/** The App Store category id of a genre the store named in English (`Developer Tools` → `DEVELOPER_TOOLS`). */
const genreCategory = (genre: string | null | undefined) =>
  genre
    ? genre
        .toUpperCase()
        .replace(/ & /g, "_AND_")
        .replace(/[^A-Z]+/g, "_")
    : null;

/** A rating in the store's five stars, filled in amber as far as it goes; the rest an empty outline. */
function Stars({ rating, size = "sm" }: { rating: number; size?: "sm" | "md" }) {
  return (
    <span aria-hidden className="flex shrink-0 items-center gap-[1px]">
      {[0, 1, 2, 3, 4].map((i) => {
        const filled = rating >= i + 0.75;
        return (
          <svg
            key={i}
            className={cx(
              size === "md" ? "size-3.5" : "size-3",
              filled ? "text-fg-warning-secondary" : "text-fg-senary"
            )}
            viewBox="0 0 16 16"
          >
            <path
              d="M8 1.6l1.9 4 4.4.5-3.3 3 .9 4.3L8 11.2l-3.9 2.2.9-4.3-3.3-3 4.4-.5z"
              fill={filled ? "currentColor" : "none"}
              stroke="currentColor"
              strokeLinejoin="round"
              strokeWidth="1.2"
              vectorEffect="non-scaling-stroke"
            />
          </svg>
        );
      })}
    </span>
  );
}

/** How much of a field is used, quiet until it nears what App Store Connect allows: amber at 90 %, red past it. */
function Count({ used, limit }: { used: number; limit: number }) {
  return (
    <span
      className={cx(
        "shrink-0 text-xs tabular-nums",
        used > limit
          ? "text-utility-error-700"
          : used >= limit * 0.9
            ? "text-utility-warning-700"
            : "text-quaternary"
      )}
    >
      {used}/{limit}
    </span>
  );
}

type Tier = "top10" | "top50" | "top200" | "out";
const tierOf = (rank: number | null): Tier =>
  rank == null ? "out" : rank <= 10 ? "top10" : rank <= 50 ? "top50" : "top200";
// The bands step down in lightness of one ink, light and dark alike: the better a keyword ranks, the stronger its
// band. No hue stands for a rank; outside the top is the empty groove.
const tierColor: Record<Tier, string> = {
  top10: "bg-fg-primary",
  top50: "bg-[color:color-mix(in_oklab,var(--color-fg-primary)_55%,transparent)]",
  top200: "bg-[color:color-mix(in_oklab,var(--color-fg-primary)_28%,transparent)]",
  out: "comma-asc-track",
};

/**
 * The keywords by where they rank, as one card: how many are in the top, a bar of the four bands with its legend,
 * then every keyword best first, its band's mark before it and its rank at its end.
 */
function KeywordRanks({
  ranks,
  onEdit,
}: {
  ranks: NonNullable<AscAso["keyword_ranks"]>;
  onEdit: (() => void) | null;
}) {
  const messages = useCommaMessages();
  const tiers: { tier: Tier; label: string }[] = [
    { tier: "top10", label: messages.asc_aso_tier_top10() },
    { tier: "top50", label: messages.asc_aso_tier_top50() },
    { tier: "top200", label: messages.asc_aso_tier_top200({ limit: ranks.limit }) },
    { tier: "out", label: messages.asc_aso_not_ranked({ limit: ranks.limit }) },
  ];
  const sorted = ranks.rankings.toSorted(
    (a, b) => (a.rank ?? Infinity) - (b.rank ?? Infinity)
  );
  const counts = new Map<Tier, number>();
  for (const r of sorted)
    counts.set(tierOf(r.rank), (counts.get(tierOf(r.rank)) ?? 0) + 1);
  const ranked = sorted.length - (counts.get("out") ?? 0);
  return (
    <AscSection
      title={messages.asc_aso_keywords()}
      action={
        onEdit ? (
          <AscTextAction className="text-secondary" onPress={onEdit}>
            {messages.asc_aso_edit_keywords()}
          </AscTextAction>
        ) : undefined
      }
    >
      <AscCard>
        <div className="flex flex-col gap-md px-lg py-lg">
          <span className="text-sm font-medium text-primary tabular-nums">
            {messages.asc_aso_tiers_summary({
              ranked,
              total: sorted.length,
              limit: ranks.limit,
            })}
          </span>
          <div aria-hidden className="flex h-1.5 gap-xxs">
            {tiers.map(({ tier }) =>
              counts.get(tier) ? (
                <div
                  key={tier}
                  className={cx("h-full rounded-full", tierColor[tier])}
                  style={{ flexGrow: counts.get(tier) }}
                />
              ) : null
            )}
          </div>
          <ul className="m-0 flex list-none flex-wrap gap-x-lg gap-y-xs p-0">
            {tiers.map(({ tier, label }) => (
              <li className="flex h-5 items-center gap-xs text-xs" key={tier}>
                <span
                  aria-hidden
                  className={cx("size-2 rounded-full", tierColor[tier])}
                />
                <span className="text-tertiary">{label}</span>
                <span className="font-medium text-secondary tabular-nums">
                  {counts.get(tier) ?? 0}
                </span>
              </li>
            ))}
          </ul>
        </div>
        {sorted.map((r) => {
          const tier = tierOf(r.rank);
          return (
            <div
              key={r.keyword}
              className="flex min-h-11 items-center gap-md px-lg py-md text-sm"
            >
              <span
                aria-hidden
                className={cx("size-2 shrink-0 rounded-full", tierColor[tier])}
              />
              <span
                className={cx(
                  "min-w-0 flex-1 truncate",
                  tier === "out" ? "text-tertiary" : "text-primary"
                )}
              >
                {r.keyword}
              </span>
              {r.rank != null ? (
                <span className="comma-asc-tag inline-flex h-5 min-w-10 shrink-0 items-center justify-center rounded-sm px-sm text-xs font-semibold text-primary tabular-nums">
                  #{r.rank}
                </span>
              ) : (
                <AscTag>{messages.asc_aso_not_ranked({ limit: ranks.limit })}</AscTag>
              )}
            </div>
          );
        })}
      </AscCard>
    </AscSection>
  );
}

/** Where the app is in its category's chart on one kind of device: the device, then its place at the end. */
function Placement({
  device,
  placement,
  limit,
}: {
  device: "iPhone" | "iPad";
  placement: AscChartPlacement | undefined;
  limit: number;
}) {
  const messages = useCommaMessages();
  const Icon = device === "iPad" ? TabletIcon : PhoneDynamicIslandIcon;
  const ranked = placement?.rank != null;
  return (
    <div className="flex h-7 min-w-0 items-center gap-sm">
      <span className="comma-asc-tag flex size-6 shrink-0 items-center justify-center rounded-sm text-secondary">
        <Icon aria-hidden className="size-3.5" />
      </span>
      <span className="min-w-0 flex-1 truncate text-sm text-secondary">{device}</span>
      {ranked ? (
        <span className="text-md font-semibold text-primary tabular-nums">
          #{placement!.rank}
        </span>
      ) : (
        <span
          className="text-sm text-quaternary"
          title={messages.asc_aso_not_ranked({ limit })}
        >
          <span aria-hidden>—</span>
          <span className="sr-only">{messages.asc_aso_not_ranked({ limit })}</span>
        </span>
      )}
    </div>
  );
}

function Review({
  review,
  fresh,
  onReply,
}: {
  review: AscCustomerReview;
  fresh: boolean;
  onReply: () => void;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const market = review.territory ? territoryMarket[review.territory] : undefined;
  const response = review.response?.response_body ? review.response : null;
  return (
    <div className="flex flex-col gap-xs px-lg py-lg">
      <div className="flex h-5 items-center gap-sm">
        <Stars rating={review.rating} />
        <span className="min-w-0 flex-1 truncate text-sm font-medium text-primary">
          {review.title}
        </span>
        <span className="shrink-0 text-xs text-quaternary tabular-nums">
          {review.created_date
            ? formatDate(new Date(review.created_date), locale, {
                month: "short",
                day: "numeric",
              })
            : ""}
        </span>
      </div>
      {review.body ? (
        <p className="m-0 text-pretty text-sm text-secondary">{review.body}</p>
      ) : null}
      <div className="flex h-6 items-center justify-between gap-md">
        <span className="flex min-w-0 items-center gap-sm text-xs text-tertiary">
          <span className="truncate">{review.reviewer_nickname}</span>
          {market ? (
            <AscTag className="font-normal">{regionName(market, locale)}</AscTag>
          ) : null}
        </span>
        {response ? null : (
          <AscTextAction className="-mr-sm text-secondary" onPress={onReply}>
            {messages.asc_aso_reply()}
          </AscTextAction>
        )}
      </div>
      <AscAutoHeight>
        {response ? (
          <AscWell
            className={cx(
              "mt-xs flex flex-col gap-xxs px-md py-sm",
              fresh && "comma-asc-rise-in"
            )}
          >
            <span className="flex h-5 items-center gap-sm text-xs text-tertiary">
              <span className="font-medium">{messages.asc_aso_replied()}</span>
              {response.state === "PENDING_PUBLISH" ? (
                <span className="text-quaternary">
                  {messages.asc_aso_reply_pending()}
                </span>
              ) : null}
            </span>
            <span className="text-sm text-secondary">{response.response_body}</span>
          </AscWell>
        ) : null}
      </AscAutoHeight>
    </div>
  );
}

type Draft = Record<Field, string>;

/** The page text of one language, edited in a dialog: each field with what App Store Connect allows. */
function MetadataDialog({
  subject,
  initial,
  focus,
  onClose,
  onSave,
}: {
  /** The version and language the text is for, checked in the body rather than named in the title. */
  subject: { label: string; value: string; detail: string };
  initial: Draft;
  focus: Field;
  onClose: () => void;
  onSave: (changed: Partial<Draft>) => void;
}) {
  const messages = useCommaMessages();
  const [draft, setDraft] = useState(initial);
  const changed = Object.fromEntries(
    fields
      .filter((f) => draft[f].trim() !== initial[f])
      .map((f) => [f, draft[f].trim()])
  ) as Partial<Draft>;
  const over = fields.some((f) => draft[f].trim().length > limits[f]);
  const ready = Object.keys(changed).length > 0 && !over;
  const labels: Record<Field, string> = {
    name: messages.asc_aso_field_name(),
    subtitle: messages.asc_aso_field_subtitle(),
    keywords: messages.asc_aso_field_keywords(),
  };
  const save = () => {
    if (ready) onSave(changed);
  };
  // The field the reader asked to edit takes the caret, at the end of what it holds.
  const fieldsRef = useRef<HTMLDivElement | null>(null);
  useEffect(() => {
    const input = fieldsRef.current?.querySelector<HTMLInputElement>(
      `input[aria-label="${labels[focus]}"]`
    );
    input?.focus();
    input?.setSelectionRange(input.value.length, input.value.length);
    // Only when the dialog opens: typing must not move the caret.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);
  return (
    <Dialog
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={messages.asc_aso_edit_title()}
      description={messages.asc_aso_edit_desc()}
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
          disabled: !ready,
          onPress: save,
        },
      ]}
    >
      <div ref={fieldsRef} className="flex flex-col gap-lg">
        <AscConfirmSubject {...subject} />
        {fields.map((field) => {
          const used = draft[field].trim().length;
          return (
            <div key={field} className="flex flex-col gap-sm">
              <InputField
                aria-label={labels[field]}
                className="w-full"
                onKeyDown={(event) => {
                  if (event.key === "Enter" && !event.nativeEvent.isComposing) {
                    event.preventDefault();
                    save();
                  }
                }}
                {...(used > limits[field]
                  ? {
                      errorMessage: messages.asc_aso_too_long({
                        count: used - limits[field],
                      }),
                    }
                  : {})}
                label={
                  <span className="flex w-full items-center justify-between gap-md">
                    <span>{labels[field]}</span>
                    <Count limit={limits[field]} used={used} />
                  </span>
                }
                {...(field === "keywords"
                  ? { hint: messages.asc_aso_keywords_hint() }
                  : {})}
                onChange={(event) =>
                  setDraft((d) => ({ ...d, [field]: event.target.value }))
                }
                value={draft[field]}
              />
            </div>
          );
        })}
      </div>
    </Dialog>
  );
}

function MetadataField({
  label,
  value,
  limit,
}: {
  label: string;
  value: string;
  limit: number;
}) {
  return (
    <div className="flex flex-col gap-xxs px-lg py-md">
      <div className="flex h-5 items-center justify-between gap-lg">
        <span className="text-xs font-medium text-tertiary">{label}</span>
        <Count limit={limit} used={value.length} />
      </div>
      <span className="min-w-0 break-words text-sm text-primary">
        {value.replaceAll(",", ",\u200b") || "—"}
      </span>
    </div>
  );
}

export function AscAsoView({
  data,
  workspace,
  country,
  onCountryChange,
}: {
  data: AscAso;
  workspace: string;
  country: string;
  onCountryChange: (country: string) => void;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const { ask, dialog } = useAscConfirm(workspace);
  const marketItems = useMemo(
    () => ascMarkets.map((code) => ({ id: code, label: regionName(code, locale) })),
    [locale]
  );

  // Another market is read beside the shown one, which stays until it is in: then the tab shows it at once.
  const [pending, setPending] = useState<string | null>(null);
  const [cover, setCover] = useState<{ top: number; height: number } | null>(null);
  const body = useRef<HTMLDivElement | null>(null);
  const { value: next } = useTopic(
    pending
      ? { topic: "ascView", workspace, view: "aso", app: "", country: pending }
      : null
  );
  useEffect(() => {
    if (!pending) return;
    if (pending === country) {
      setPending(null);
      return;
    }
    if (next?.status === "ready" && next.data) onCountryChange(pending);
    else if (next?.status === "error") {
      toast.error(
        messages.asc_aso_market_failed({ market: regionName(pending, locale) })
      );
      setPending(null);
    }
  }, [pending, country, next, onCountryChange, messages, locale]);
  const pickMarket = (code: string) => {
    if (code === country) {
      setPending(null);
      return;
    }
    // The loading sits in the middle of what the reader sees of the tab, under the market.
    const element = body.current;
    const viewport = element?.closest<HTMLElement>(
      '[data-slot="scroll-area-viewport"]'
    );
    if (element && viewport) {
      const box = element.getBoundingClientRect();
      const seen = viewport.getBoundingClientRect();
      const top = Math.max(seen.top, box.top);
      const bottom = Math.min(seen.bottom, box.bottom);
      setCover({ top: top - box.top, height: Math.max(0, bottom - top) });
    }
    setPending(code);
  };
  const switching = pending !== null && pending !== country;

  const when = (iso: string | null | undefined) =>
    iso
      ? formatDate(new Date(iso), locale, {
          month: "short",
          day: "numeric",
          hour: "numeric",
          minute: "2-digit",
        })
      : "";
  const rankings = data.category_rankings;
  const checkedAt = data.keyword_ranks?.checked_at ?? rankings?.checked_at;
  // The store names the genre in its own language: the category's id words it in the reader's.
  const category =
    ascCategoryLabel(genreCategory(rankings?.primary_genre), messages, {
      orOther: false,
    }) ??
    rankings?.primary_genre ??
    data.store_listing?.primary_genre ??
    undefined;

  // The page text: the version being prepared when there is one (it can be changed), else the newest.
  const versions = data.metadata?.versions ?? [];
  const version = versions.find((v) => v.editable) ?? versions[0];
  const infos = data.metadata?.app_infos[0]?.localizations ?? [];
  const languages = [
    ...new Set(
      [...(version?.localizations ?? []), ...infos].flatMap((l) =>
        l.locale ? [l.locale] : []
      )
    ),
  ];
  const marketLanguage =
    (marketLocales[country] ?? ["en-US"]).find((l) => languages.includes(l)) ??
    languages[0] ??
    "en-US";
  const [chosenLanguage, setLanguage] = useState<string | null>(null);
  const language =
    chosenLanguage && languages.includes(chosenLanguage)
      ? chosenLanguage
      : marketLanguage;
  const of = (list: AscLocalization[]) => list.find((l) => l.locale === language);
  const text: Draft = {
    name: of(infos)?.name ?? "",
    subtitle: of(infos)?.subtitle ?? "",
    keywords: of(version?.localizations ?? [])?.keywords ?? "",
  };
  const editable = Boolean(version?.editable);
  const [editing, setEditing] = useState<Field | null>(null);
  const saveMetadata = (changed: Partial<Draft>) => {
    setEditing(null);
    call("asc.act", {
      workspace,
      view: "aso",
      op: "metadata",
      body: { version_id: version?.id, locale: language, ...changed },
    }).then(
      () => toast.success(messages.asc_done_saved()),
      () => toast.error(messages.asc_action_reverted())
    );
  };

  // Reviews: those that waited for an answer when the tab first showed them come first, newest first in each. A
  // reply written here leaves its review where it is, so nothing moves under the reader.
  const all = data.reviews?.reviews ?? [];
  const answeredAtFirst = useRef<Set<string> | null>(null);
  answeredAtFirst.current ??= new Set(
    all.filter((r) => r.response?.response_body).map((r) => r.id)
  );
  const before = answeredAtFirst.current;
  const reviews = all.toSorted(
    (a, b) =>
      Number(before.has(a.id)) - Number(before.has(b.id)) ||
      (b.created_date ?? "").localeCompare(a.created_date ?? "")
  );
  const waiting = all.filter((r) => !r.response?.response_body).length;
  const appName = useContext(AscAppNameContext);
  const [allReviews, setAllReviews] = useState(false);
  const shownReviews = allReviews ? reviews : reviews.slice(0, 5);
  // A reply the reader just posted (the change shown before App Store Connect answers) arrives; read ones do not.
  const fresh = useRef(new Set<string>());
  for (const r of all) if (r.response?.id === "pending") fresh.current.add(r.id);

  const listing = data.store_listing;
  const analytics = data.analytics;
  const [part, setPart] = useState("keywords");
  const replyTo = (review: AscCustomerReview) =>
    ask({
      title: messages.asc_aso_reply_title(),
      subject: {
        label: messages.asc_subject_review(),
        value: [review.reviewer_nickname, review.title].filter(Boolean).join(": "),
        detail: review.body ?? undefined,
      },
      description: messages.asc_aso_reply_desc(),
      confirmLabel: messages.asc_aso_reply_send(),
      input: {
        label: messages.asc_aso_reply(),
        field: "response_body",
        multiline: true,
      },
      view: "aso",
      op: "reviews/reply",
      body: { review_id: review.id },
      done: messages.asc_aso_reply_sent(),
    });

  const rating = listing?.average_user_rating;
  const reviewsPart = (
    <AscSection
      title={
        waiting ? (
          <span className="tabular-nums">
            {messages.asc_aso_reviews_waiting({ count: waiting })}
          </span>
        ) : (
          messages.asc_aso_reviews()
        )
      }
      action={
        waiting ? (
          <AscAgentButton
            className="text-secondary"
            label={messages.asc_aso_reply_with_agent()}
            prompt={ascAgentPrompt(messages, {
              app: appName,
              view: messages.asc_view_aso(),
              issue: messages.asc_aso_reviews_waiting({ count: waiting }),
            })}
          />
        ) : undefined
      }
    >
      {reviews.length === 0 ? (
        <AscNotice>
          {data.reviews
            ? messages.asc_aso_no_reviews()
            : messages.asc_aso_reviews_failed()}
        </AscNotice>
      ) : (
        <AscCard>
          {shownReviews.map((review) => (
            <Review
              key={review.id}
              fresh={fresh.current.has(review.id)}
              onReply={() => replyTo(review)}
              review={review}
            />
          ))}
          {!allReviews && reviews.length > 5 ? (
            <button
              className="comma-asc-pressable comma-asc-row-press flex min-h-11 w-full items-center px-lg text-left text-sm text-secondary outline-none [--comma-asc-press-scale:1]"
              onClick={() => setAllReviews(true)}
              type="button"
            >
              {messages.asc_aso_reviews_all({ count: reviews.length })}
            </button>
          ) : null}
        </AscCard>
      )}
    </AscSection>
  );
  const keywordsPart = data.keyword_ranks?.rankings.length ? (
    <KeywordRanks
      onEdit={editable ? () => setEditing("keywords") : null}
      ranks={data.keyword_ranks}
    />
  ) : (
    <AscSection
      title={messages.asc_aso_keywords()}
      action={
        editable ? (
          <AscTextAction
            className="text-secondary"
            onPress={() => setEditing("keywords")}
          >
            {messages.asc_aso_edit_keywords()}
          </AscTextAction>
        ) : undefined
      }
    >
      <AscNotice>
        {text.keywords
          ? messages.asc_aso_keywords_failed()
          : messages.asc_aso_keywords_empty()}
      </AscNotice>
    </AscSection>
  );
  const listingPart = version ? (
    <>
      <AscSection
        title={messages.asc_aso_metadata()}
        action={
          editable ? (
            <AscTextAction
              className="text-secondary"
              onPress={() => setEditing("name")}
            >
              {messages.asc_aso_edit()}
            </AscTextAction>
          ) : undefined
        }
        footnote={editable ? undefined : messages.asc_aso_locked()}
      >
        <AscCard>
          <div className="flex min-h-11 items-center justify-between gap-md px-lg py-sm">
            {languages.length > 1 ? (
              <Dropdown
                ariaLabel={messages.asc_aso_language()}
                items={languages.map((code) => ({
                  id: code,
                  label: languageName(code, locale),
                }))}
                onChange={setLanguage}
                size="xs"
                value={language}
                width="content"
              />
            ) : (
              <span className="text-sm font-medium text-primary">
                {languageName(language, locale)}
              </span>
            )}
            <span className="flex shrink-0 items-center gap-sm">
              <span className="text-xs text-tertiary tabular-nums">
                {version.version_string}
              </span>
              <AscState state={version.app_store_state} />
            </span>
          </div>
          <MetadataField
            label={messages.asc_aso_field_name()}
            limit={limits.name}
            value={text.name}
          />
          <MetadataField
            label={messages.asc_aso_field_subtitle()}
            limit={limits.subtitle}
            value={text.subtitle}
          />
          <MetadataField
            label={messages.asc_aso_field_keywords()}
            limit={limits.keywords}
            value={text.keywords}
          />
        </AscCard>
      </AscSection>
      <AscScreenshots
        language={languageName(language, locale)}
        locale={language}
        version={version.id}
        versionString={version.version_string ?? ""}
        workspace={workspace}
      />
      {analytics && !analytics.ongoing_enabled ? (
        <AscNotice>
          <span className="flex items-start justify-between gap-md">
            <span className="text-pretty">{messages.asc_aso_analytics_off_hint()}</span>
            <AscTextAction
              className="-my-xxs -mr-sm text-primary"
              onPress={() =>
                ask({
                  title: messages.asc_aso_analytics_enable(),
                  description: messages.asc_aso_analytics_enable_desc(),
                  confirmLabel: messages.asc_aso_analytics_enable(),
                  view: "aso",
                  op: "analytics/enable",
                  body: {},
                  done: messages.asc_aso_analytics_enabled_done(),
                })
              }
            >
              {messages.asc_aso_analytics_turn_on()}
            </AscTextAction>
          </span>
        </AscNotice>
      ) : analytics?.status === "generating" ? (
        <AscNotice>{messages.asc_aso_analytics_generating()}</AscNotice>
      ) : null}
    </>
  ) : null;
  const parts = [
    { id: "keywords", label: messages.asc_aso_tab_keywords() },
    { id: "reviews", label: messages.asc_aso_tab_reviews() },
    ...(version ? [{ id: "listing", label: messages.asc_aso_tab_listing() }] : []),
  ];
  const shownPart = parts.some((p) => p.id === part) ? part : "keywords";

  return (
    <div className="flex flex-col gap-xl">
      <section
        aria-label={messages.asc_aso_storefront()}
        className="comma-asc-card comma-asc-hero comma-asc-group flex flex-col overflow-hidden [--comma-asc-divider-inset:0px]"
      >
        <div className="flex min-h-11 items-center justify-between gap-md px-lg py-sm">
          <Dropdown
            ariaLabel={messages.asc_aso_market()}
            items={marketItems}
            onChange={pickMarket}
            size="xs"
            value={pending ?? country}
            width="content"
          />
          {checkedAt ? (
            <span className="truncate text-xs text-quaternary tabular-nums">
              {messages.asc_aso_checked({ time: when(checkedAt) })}
            </span>
          ) : null}
        </div>
        {rating != null || rankings ? (
          <div
            className={cx(
              "flex min-w-0 items-stretch gap-lg p-lg",
              switching && "comma-asc-dim"
            )}
          >
            {rating != null ? (
              <div className="flex shrink-0 flex-col justify-center gap-xs">
                <span className="text-display-sm font-semibold text-primary tabular-nums">
                  {formatNumber(rating, locale, {
                    minimumFractionDigits: 1,
                    maximumFractionDigits: 1,
                  })}
                </span>
                <Stars rating={rating} size="md" />
                <span className="text-xs text-tertiary tabular-nums">
                  {messages.asc_aso_ratings({
                    count: formatNumber(listing?.user_rating_count ?? 0, locale),
                  })}
                </span>
              </div>
            ) : null}
            {rating != null && rankings ? (
              <span
                aria-hidden
                className="w-[0.5px] shrink-0 bg-[color:var(--comma-asc-divider)]"
              />
            ) : null}
            {rankings ? (
              <div className="flex min-w-0 flex-1 flex-col justify-center gap-xs">
                <span className="truncate text-xs font-medium text-tertiary">
                  {category
                    ? messages.asc_aso_chart({ category })
                    : messages.asc_aso_chart_any()}
                </span>
                <Placement
                  device="iPhone"
                  limit={rankings.limit}
                  placement={rankings.iphone}
                />
                <Placement
                  device="iPad"
                  limit={rankings.limit}
                  placement={rankings.ipad}
                />
              </div>
            ) : null}
          </div>
        ) : null}
      </section>

      <div ref={body} className="relative">
        <div
          aria-busy={switching}
          className={cx(
            "flex flex-col gap-xl",
            switching && "comma-asc-dim pointer-events-none"
          )}
          inert={switching}
        >
          <ButtonGroup
            aria-label={messages.asc_aso_sections()}
            className="w-full dark:bg-[color:var(--comma-asc-well)] [&>button]:flex-1"
            items={parts}
            onChange={setPart}
            size="medium"
            value={shownPart}
            variant="segmented"
          />
          {shownPart === "keywords" ? keywordsPart : null}
        </div>
        {switching ? (
          <div className="absolute inset-x-0 top-0">
            <div
              className="flex items-center justify-center"
              style={cover ? { marginTop: cover.top, height: cover.height } : undefined}
            >
              <LoadingIndicator
                label={messages.asc_aso_market_loading({
                  market: regionName(pending, locale),
                })}
              />
            </div>
          </div>
        ) : null}
      </div>

      {shownPart === "reviews" ? reviewsPart : null}
      {shownPart === "listing" ? listingPart : null}

      {editing && version ? (
        <MetadataDialog
          focus={editing}
          initial={text}
          onClose={() => setEditing(null)}
          onSave={saveMetadata}
          subject={{
            label: messages.asc_subject_version(),
            value: version.version_string ?? "",
            detail: languageName(language, locale),
          }}
        />
      ) : null}
      {dialog}
    </div>
  );
}
