import type { AscViewName } from "@comma/core/contract";
import type { useCommaMessages } from "@comma/i18n/react";
import {
  AirplaneIcon,
  CircleCheckIcon,
  CircleInfoIcon,
  CloudIcon,
  SearchIcon,
  ShoppingBagIcon,
  SignalBarsIcon,
  SquareCursorIcon,
} from "@comma/ui/components/icons";
import type { ComponentType } from "react";
import testflightLogo from "./assets/testflight.png";
import xcodeLogo from "./assets/xcode.png";

type Messages = ReturnType<typeof useCommaMessages>;

export type AscViewEntry = {
  view: AscViewName;
  Icon: ComponentType<{ className?: string }>;
  /** The app's own icon where the view is an Apple app of its own (Xcode, TestFlight), on the New Tab page. */
  logo?: string;
  title: (messages: Messages) => string;
  summary: (messages: Messages) => string;
};

/** Every App Store Connect view the sidebar opens, in the order of the work: build, submit, grow. */
export const ascViews: readonly AscViewEntry[] = [
  {
    view: "xcode-cloud",
    Icon: CloudIcon,
    logo: xcodeLogo,
    title: (m) => m.asc_view_xcode_cloud(),
    summary: (m) => m.asc_view_xcode_cloud_summary(),
  },
  {
    view: "testflight",
    Icon: AirplaneIcon,
    logo: testflightLogo,
    title: (m) => m.asc_view_testflight(),
    summary: (m) => m.asc_view_testflight_summary(),
  },
  {
    view: "app-info",
    Icon: CircleInfoIcon,
    title: (m) => m.asc_view_app_info(),
    summary: (m) => m.asc_view_app_info_summary(),
  },
  {
    view: "app-clips",
    Icon: SquareCursorIcon,
    title: (m) => m.asc_view_app_clips(),
    summary: (m) => m.asc_view_app_clips_summary(),
  },
  {
    view: "app-review",
    Icon: CircleCheckIcon,
    title: (m) => m.asc_view_app_review(),
    summary: (m) => m.asc_view_app_review_summary(),
  },
  {
    view: "iap",
    Icon: ShoppingBagIcon,
    title: (m) => m.asc_view_iap(),
    summary: (m) => m.asc_view_iap_summary(),
  },
  {
    view: "sales-reports",
    Icon: SignalBarsIcon,
    title: (m) => m.asc_view_sales(),
    summary: (m) => m.asc_view_sales_summary(),
  },
  {
    view: "aso",
    Icon: SearchIcon,
    title: (m) => m.asc_view_aso(),
    summary: (m) => m.asc_view_aso_summary(),
  },
];

/**
 * The stages of getting an app to the store and keeping it there, as the New Tab page's launch readiness groups the
 * views: build and test it, ready its store listing, take it through App Review, then grow it.
 */
export const ascPhases: readonly {
  id: "build" | "listing" | "review" | "growth";
  title: (messages: Messages) => string;
  views: readonly AscViewName[];
}[] = [
  {
    id: "build",
    title: (m) => m.asc_phase_build(),
    views: ["xcode-cloud", "testflight"],
  },
  {
    id: "listing",
    title: (m) => m.asc_phase_listing(),
    views: ["app-info", "iap", "app-clips"],
  },
  { id: "review", title: (m) => m.asc_phase_review(), views: ["app-review"] },
  { id: "growth", title: (m) => m.asc_phase_growth(), views: ["aso", "sales-reports"] },
];

export const ascViewEntry = (view: AscViewName) =>
  ascViews.find((entry) => entry.view === view)!;

/** The message of `key`, if the catalog has one. */
function messageOf(m: Messages, key: string): string | undefined {
  const message = (m as unknown as Record<string, unknown>)[key];
  return typeof message === "function"
    ? String((message as () => unknown)())
    : undefined;
}

/** A state the server sends, in words; one it does not name yet reads as "Other status", never as its code. */
export function ascStateLabel(state: string | null | undefined, m: Messages): string {
  return (
    (state && messageOf(m, `asc_state_${state.toLowerCase()}`)) || m.asc_state_other()
  );
}

/** A product kind, period or action the server sends, in words (`asc_kind_*`), or nothing when it names none known. */
export function ascKindLabel(kind: string | null | undefined, m: Messages) {
  return kind ? messageOf(m, `asc_kind_${kind.toLowerCase()}`) : undefined;
}

/** An App Store category id (`PRODUCTIVITY`), in words. */
export function ascCategoryLabel(
  category: string | null | undefined,
  m: Messages,
  { orOther = true }: { orOther?: boolean } = {}
) {
  if (!category) return undefined;
  const message = messageOf(m, `asc_category_${category.toLowerCase()}`);
  if (message) return message;
  return orOther ? m.asc_category_other() : undefined;
}

/** How a state reads at a glance: done, under way, needs the person, or neither. */
export type AscTone = "success" | "progress" | "attention" | "neutral";

export function ascStateTone(state: string | null | undefined): AscTone {
  switch (state) {
    case "IN_BETA_TESTING":
    case "BETA_APPROVED":
    case "APPROVED":
    case "ACCEPTED":
    case "COMPLETE":
    case "READY_FOR_SALE":
    case "SUCCEEDED":
    case "ACCEPTED_INVITE":
    case "INSTALLED":
      return "success";
    case "PROCESSING":
    case "WAITING_FOR_BETA_REVIEW":
    case "IN_BETA_REVIEW":
    case "WAITING_FOR_REVIEW":
    case "IN_REVIEW":
    case "COMPLETING":
    case "CANCELING":
    case "PENDING":
    case "RUNNING":
    case "PROCESSING_FOR_APP_STORE":
    case "INVITED":
      return "progress";
    case "BETA_REJECTED":
    case "REJECTED":
    case "UNRESOLVED_ISSUES":
    case "MISSING_EXPORT_COMPLIANCE":
    case "PROCESSING_EXCEPTION":
    case "MISSING_METADATA":
    case "DEVELOPER_ACTION_NEEDED":
    case "FAILED":
    case "ERRORED":
      return "attention";
    default:
      return "neutral";
  }
}
