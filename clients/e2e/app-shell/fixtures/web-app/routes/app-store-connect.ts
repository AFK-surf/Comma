// The App Store Connect plugin's API for the sidebar's views (`/v1/comma/workspaces/:workspace/plugins/
// app-store-connect/...`), answering as `CommaWeb.AppStoreConnectStudio` does, field for field, for one connected
// account with the Comma iOS app. Changes a view confirms are kept, so reading the view again shows them.
import type { IncomingMessage, ServerResponse } from "node:http";
import {
  chatSmokeTaskConversation,
  chatSmokeWorkspace,
} from "../../../../p0/chat-stub";

const appId = "6741234567";
/** The app's icon, as the App Store lists it (fixtures/external-files.ts). */
const appIconUrl = "https://assets.comma.test/asc-app-icon.svg";
const json = (response: ServerResponse, status: number, body: unknown) => {
  response.writeHead(status, { "content-type": "application/json" });
  response.end(JSON.stringify(body));
};
const read = async (request: IncomingMessage) => {
  let body = "";
  for await (const chunk of request) body += (chunk as Buffer).toString("utf8");
  return body ? (JSON.parse(body) as Record<string, unknown>) : {};
};

/** 30 days of units ending 2026-11-25: nothing until the launch on Nov 10, then a launch-week spike and steady days. */
const dailyUnits = [
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 21, 15, 8, 8, 6, 3, 9, 9, 6, 21,
  16, 15, 11,
];
const round = (amount: number) => Math.round(amount * 100) / 100;
const dateOf = (offset: number) => {
  const day = new Date(Date.UTC(2026, 10, 25 - offset));
  return day.toISOString().slice(0, 10);
};

/** A version's page text in one language. */
const localization = (locale: string, keywords: string) => ({
  id: `vloc-${locale}`,
  locale,
  description: "Comma is your personal AI agent.",
  keywords,
  promotional_text: "Your agents, one tap away.",
  whats_new: "An App Store Connect tab in the sidebar.",
  support_url: "https://comma.surf/support",
  marketing_url: "https://comma.surf",
});

/** One App Review submission, as the server lists it. */
type ReviewSubmission = {
  id: string;
  platform: string;
  state: string;
  submitted_date: string | null;
  unresolved_issues: boolean;
  app_store_version: { id: string; version_string: string; app_store_state: string };
  items: { id: string; state: string; item_type: string; target_id: string }[];
};

/** The information App Review's reviewers use, for 1.0.5. */
const detailOf = () => ({
  id: "rd-105",
  version_id: "ver-105",
  contact_first_name: "Mia" as string | null,
  contact_last_name: "Lin" as string | null,
  contact_phone: "+1 415 555 0136" as string | null,
  contact_email: "appreview@comma.surf" as string | null,
  demo_account_required: true,
  demo_account_name: "review@comma.surf" as string | null,
  has_demo_password: true,
  notes: "Sign in with the demo account. Tap New Task and say “summarize my inbox”." as
    | string
    | null,
});
/** 1.0.6 with an in-app event: not sent yet, or sent back by Apple. */
const draft = (state: string, itemState: string): ReviewSubmission => ({
  id: "sub-106",
  platform: "IOS",
  state,
  submitted_date: state === "READY_FOR_REVIEW" ? null : "2026-11-25T17:04:00.000+08:00",
  unresolved_issues: state === "UNRESOLVED_ISSUES",
  app_store_version: {
    id: "ver-106",
    version_string: "1.0.6",
    app_store_state:
      state === "READY_FOR_REVIEW" ? "PREPARE_FOR_SUBMISSION" : "REJECTED",
  },
  items: [
    {
      id: "itm-6",
      state: itemState,
      item_type: "appStoreVersion",
      target_id: "ver-106",
    },
    {
      id: "itm-7",
      state: itemState,
      item_type: "appEvent",
      target_id: "evt-launch",
    },
  ],
});

/** One store screenshot of the demo app, 6.9" iPhone portrait (fixtures/external-files.ts). */
type Screenshot = {
  id: string;
  file_name: string;
  file_size: number;
  width: number;
  height: number;
  state: string;
  image_url: string;
};
const screenshotOf = (n: number, name: string): Screenshot => ({
  id: `shot-${n}`,
  file_name: name,
  file_size: 1_180_000 + n * 23_000,
  width: 1290,
  height: 2796,
  state: "COMPLETE",
  image_url: `https://assets.comma.test/asc-screenshot-${((n - 1) % 3) + 1}.svg`,
});

export function appStoreConnectRoutes() {
  let connected = true;
  let plugin = true;
  // The account's sign-in expired (`setAscReauth`), a second app in it (`setAscApps`), or every read fails.
  let reauth = false;
  let twoApps = false;
  let failing = false;
  let defaultApp = appId;
  const posts: { path: string; body: Record<string, unknown> }[] = [];
  // The store screenshots of the version being prepared, by device size, for English (`setAscScreenshotsEmpty`).
  let screenshotCount = 3;
  let screenshots = new Map<string, Screenshot[]>([
    [
      "APP_IPHONE_67",
      [
        screenshotOf(1, "start-a-task.png"),
        screenshotOf(2, "one-inbox.png"),
        screenshotOf(3, "any-device.png"),
      ],
    ],
  ]);
  const screenshotsView = (query: URLSearchParams) => {
    const version = query.get("version_id") || "ver-106";
    const locale = query.get("locale") || "en-US";
    const shown = version === "ver-106" && locale === "en-US";
    return {
      app_id: appId,
      version_id: version,
      version_string: version === "ver-106" ? "1.0.6" : "1.0.4",
      app_store_state:
        version === "ver-106" ? "PREPARE_FOR_SUBMISSION" : "READY_FOR_SALE",
      editable: version === "ver-106",
      version_localization_id: `vloc-${locale}`,
      locale,
      max_per_set: 10,
      sets: shown
        ? [...screenshots].map(([display_type, list]) => ({
            id: `set-${display_type}`,
            display_type,
            screenshots: list,
          }))
        : [],
    };
  };
  const builds = [
    {
      id: "bld-1104-23",
      app_version: "1.0.4",
      build_number: "23",
      processing_state: "VALID",
      expired: false,
      expiration_date: "2027-02-23T09:12:00.000+00:00",
      expires_in_days: 89,
      uploaded_date: "2026-11-25T09:12:00.000+00:00",
      internal_build_state: "IN_BETA_TESTING",
      external_build_state: "READY_FOR_BETA_SUBMISSION",
      beta_review_state: null,
      beta_groups: [
        { id: "grp-internal", name: "Internal Testers", is_internal_group: true },
      ],
      what_to_test: [
        {
          id: "loc-23-en",
          locale: "en-US",
          whats_new:
            "New App Store Connect tab in the sidebar. Check TestFlight, ASO and sales without leaving a chat.",
        },
      ],
    },
    {
      id: "bld-1104-22",
      app_version: "1.0.4",
      build_number: "22",
      processing_state: "VALID",
      expired: false,
      expiration_date: "2027-02-21T03:40:00.000+00:00",
      expires_in_days: 87,
      uploaded_date: "2026-11-23T03:40:00.000+00:00",
      internal_build_state: "IN_BETA_TESTING",
      external_build_state: "WAITING_FOR_BETA_REVIEW",
      beta_review_state: "WAITING_FOR_REVIEW",
      beta_groups: [
        { id: "grp-internal", name: "Internal Testers", is_internal_group: true },
        { id: "grp-public", name: "Public Beta", is_internal_group: false },
      ],
      what_to_test: [
        {
          id: "loc-22-en",
          locale: "en-US",
          whats_new: "Voice input starts faster. Try a long dictation in a Task.",
        },
      ],
    },
    {
      id: "bld-1104-21",
      app_version: "1.0.4",
      build_number: "21",
      processing_state: "VALID",
      expired: false,
      expiration_date: "2027-02-20T11:05:00.000+00:00",
      expires_in_days: 86,
      uploaded_date: "2026-11-22T11:05:00.000+00:00",
      internal_build_state: "IN_BETA_TESTING",
      external_build_state: "IN_BETA_TESTING",
      beta_review_state: "APPROVED",
      beta_groups: [
        { id: "grp-public", name: "Public Beta", is_internal_group: false },
        { id: "grp-partners", name: "Design Partners", is_internal_group: false },
      ],
      what_to_test: [
        {
          id: "loc-21-en",
          locale: "en-US",
          whats_new: "Shared Tasks now sync across iPhone and Mac.",
        },
      ],
    },
    {
      id: "bld-1103-20",
      app_version: "1.0.3",
      build_number: "20",
      processing_state: "VALID",
      expired: true,
      expiration_date: "2026-11-20T08:00:00.000+00:00",
      expires_in_days: 0,
      uploaded_date: "2026-08-22T08:00:00.000+00:00",
      internal_build_state: "EXPIRED",
      external_build_state: "EXPIRED",
      beta_review_state: "APPROVED",
      beta_groups: [
        { id: "grp-public", name: "Public Beta", is_internal_group: false },
      ],
      what_to_test: [],
    },
  ];
  const groups = [
    {
      id: "grp-internal",
      name: "Internal Testers",
      is_internal_group: true,
      has_access_to_all_builds: true,
      public_link_enabled: false,
      public_link: null,
      public_link_limit_enabled: false,
      public_link_limit: null,
      feedback_enabled: true,
      created_date: "2026-06-02T08:00:00.000+00:00",
      tester_count: 14,
    },
    {
      id: "grp-public",
      name: "Public Beta",
      is_internal_group: false,
      has_access_to_all_builds: false,
      public_link_enabled: true,
      public_link: "https://testflight.apple.com/join/HCZaHyaA",
      public_link_limit_enabled: true,
      public_link_limit: 1000,
      feedback_enabled: true,
      created_date: "2026-07-14T08:00:00.000+00:00",
      tester_count: 164,
    },
    {
      id: "grp-partners",
      name: "Design Partners",
      is_internal_group: false,
      has_access_to_all_builds: false,
      public_link_enabled: false,
      public_link: null,
      public_link_limit_enabled: false,
      public_link_limit: null,
      feedback_enabled: true,
      created_date: "2026-09-03T08:00:00.000+00:00",
      tester_count: 23,
    },
  ];
  const tester = (
    id: string,
    first: string,
    last: string,
    email: string,
    state: string,
    group: string
  ) => ({
    id,
    email,
    first_name: first,
    last_name: last,
    invite_type: group === "grp-public" ? "PUBLIC_LINK" : "EMAIL",
    state,
    beta_group_ids: [group],
    beta_groups: [groups.find((g) => g.id === group)!].map((g) => ({
      id: g.id,
      name: g.name,
      is_internal_group: g.is_internal_group,
    })),
  });
  const testers = [
    tester("tst-1", "Mia", "Lin", "mia@comma.surf", "INSTALLED", "grp-internal"),
    tester("tst-2", "Jonas", "Weber", "jonas@comma.surf", "INSTALLED", "grp-internal"),
    tester("tst-3", "Priya", "Raman", "priya@comma.surf", "INSTALLED", "grp-internal"),
    tester("tst-4", "Hana", "Sato", "hana.sato@hey.com", "INSTALLED", "grp-partners"),
    tester("tst-5", "Leo", "Martin", "leo@studio-north.co", "ACCEPTED", "grp-partners"),
    tester(
      "tst-6",
      "Ava",
      "Brooks",
      "ava.brooks@icloud.com",
      "INSTALLED",
      "grp-public"
    ),
  ];
  const reviews = [
    {
      id: "rvw-1",
      rating: 5,
      title: "Finally one place for my agents",
      body: "I run coding tasks from my phone and pick them up on my Mac. The handoff just works.",
      reviewer_nickname: "kchen_dev",
      territory: "USA",
      created_date: "2026-11-24T15:20:00.000-08:00",
      response: null as null | Record<string, unknown>,
    },
    {
      id: "rvw-2",
      rating: 4,
      title: "Great, wish it had widgets",
      body: "Voice input is fast and accurate. A home screen widget for new tasks would make it perfect.",
      reviewer_nickname: "marisol.t",
      territory: "USA",
      created_date: "2026-11-21T09:02:00.000-08:00",
      response: {
        id: "rsp-2",
        response_body: "Thanks! Widgets are on our list for the next release.",
        state: "PUBLISHED",
        last_modified_date: "2026-11-22T10:00:00.000-08:00",
      },
    },
    {
      id: "rvw-3",
      rating: 2,
      title: "Keeps signing me out",
      body: "Every few days I have to sign in again on my iPhone, and my running tasks disappear until I do.",
      reviewer_nickname: "drew_p",
      territory: "USA",
      created_date: "2026-11-20T18:40:00.000-08:00",
      response: null as null | Record<string, unknown>,
    },
    {
      id: "rvw-4",
      rating: 5,
      title: "移动端终于好用了",
      body: "在手机上发任务，回到电脑上接着看结果，很顺。",
      reviewer_nickname: "小林",
      territory: "CHN",
      created_date: "2026-11-19T11:15:00.000+08:00",
      response: null as null | Record<string, unknown>,
    },
    {
      id: "rvw-5",
      rating: 3,
      title: "Good start",
      body: "Useful already. I would like to pick which agent runs a task before it starts.",
      reviewer_nickname: "ohm.k",
      territory: "USA",
      created_date: "2026-11-17T08:05:00.000-08:00",
      response: null as null | Record<string, unknown>,
    },
  ];
  const earlierSubmissions: ReviewSubmission[] = [
    {
      id: "sub-105",
      platform: "IOS",
      state: "WAITING_FOR_REVIEW",
      submitted_date: "2026-11-25T17:04:00.000+08:00",
      unresolved_issues: false,
      app_store_version: {
        id: "ver-105",
        version_string: "1.0.5",
        app_store_state: "WAITING_FOR_REVIEW",
      },
      items: [
        {
          id: "itm-1",
          state: "ACCEPTED",
          item_type: "appStoreVersion",
          target_id: "ver-105",
        },
        {
          id: "itm-2",
          state: "ACCEPTED",
          item_type: "appEvent",
          target_id: "evt-launch",
        },
      ],
    },
    {
      id: "sub-104",
      platform: "IOS",
      state: "COMPLETE",
      submitted_date: "2026-11-17T20:41:00.000+08:00",
      unresolved_issues: false,
      app_store_version: {
        id: "ver-104",
        version_string: "1.0.4",
        app_store_state: "READY_FOR_SALE",
      },
      items: [
        {
          id: "itm-3",
          state: "APPROVED",
          item_type: "appStoreVersion",
          target_id: "ver-104",
        },
      ],
    },
    {
      id: "sub-103",
      platform: "IOS",
      state: "COMPLETE",
      submitted_date: "2026-11-08T11:15:00.000+08:00",
      unresolved_issues: false,
      app_store_version: {
        id: "ver-103",
        version_string: "1.0.3",
        app_store_state: "REPLACED_WITH_NEW_VERSION",
      },
      items: [
        {
          id: "itm-4",
          state: "APPROVED",
          item_type: "appStoreVersion",
          target_id: "ver-103",
        },
      ],
    },
  ];
  /** Views of Xcode Cloud, App Information, In-App Purchases and App Clip that read as empty (`setAscEmpty`). */
  const empty = new Set<string>();
  const emptyViews: Record<string, unknown> = {
    "xcode-cloud": {
      app_id: appId,
      configured: false,
      workflows: [],
      build_runs: [],
      repositories: [],
      git_references: [],
    },
    "app-info": {
      app_id: appId,
      app_infos: [],
      availability: null,
      price_schedule: null,
    },
    iap: { app_id: appId, in_app_purchases: [], subscription_groups: [] },
    "app-clips": { app_id: appId, count: 0, app_clips: [] },
  };
  /** App Review as the account has it (`setAscReview`): by default 1.0.5 waits for review. */
  let submissions: ReviewSubmission[] = structuredClone(earlierSubmissions);
  const completed = () =>
    structuredClone(earlierSubmissions).map((s) => ({ ...s, state: "COMPLETE" }));
  let reviewDetail: ReturnType<typeof detailOf> | null = detailOf();
  let reviewFails = false;
  const setReview = (scenario: string) => {
    reviewFails = scenario === "fail";
    reviewDetail = detailOf();
    if (scenario === "waiting") submissions = structuredClone(earlierSubmissions);
    if (scenario === "in-review") {
      submissions = structuredClone(earlierSubmissions);
      submissions[0]!.state = "IN_REVIEW";
    }
    if (scenario === "ready" || scenario === "ready-incomplete")
      submissions = [draft("READY_FOR_REVIEW", "READY_FOR_REVIEW"), ...completed()];
    if (scenario === "ready-incomplete" && reviewDetail)
      reviewDetail.contact_phone = null;
    if (scenario === "rejected")
      submissions = [draft("UNRESOLVED_ISSUES", "REJECTED"), ...completed()];
    if (scenario === "approved") {
      submissions = structuredClone(earlierSubmissions);
      submissions[0]!.state = "COMPLETE";
      submissions[0]!.items = submissions[0]!.items.map((i) => ({
        ...i,
        state: "APPROVED",
      }));
    }
    if (scenario === "empty") {
      submissions = [];
      reviewDetail = null;
    }
  };
  let latencyMs = 0;
  // TestFlight: App Store Connect refuses its changes (`setAscTestflightFail`), or the app has no builds yet.
  let testflightFail = false;
  let testflightEmpty = false;
  const accountApps = () => [
    {
      id: appId,
      name: "Comma",
      bundle_id: "surf.comma.ios",
      sku: "comma-ios",
      primary_locale: "en-US",
      icon_url: appIconUrl,
    },
    ...(twoApps
      ? [
          {
            id: "6749876543",
            name: "Comma Teams",
            bundle_id: "surf.comma.teams",
            sku: "comma-teams",
            primary_locale: "en-US",
            icon_url: null,
          },
        ]
      : []),
  ];
  const status = () => {
    const signedIn = connected && !reauth;
    const app = accountApps().find((a) => a.id === defaultApp) ?? accountApps()[0]!;
    return {
      plugin_enabled: plugin,
      connected: signedIn,
      needs_reauthorization: connected && reauth,
      has_vendor_number: signedIn,
      default_app_id: signedIn ? app.id : null,
      default_app_name: signedIn ? app.name : null,
      default_bundle_id: signedIn ? app.bundle_id : null,
      default_app_icon_url: signedIn ? app.icon_url : null,
      apps: signedIn ? accountApps() : [],
    };
  };
  // The page text App Store Connect keeps: 1.0.6 is being prepared (editable), 1.0.5 waits for review.
  const appInfoLocalizations = [
    {
      id: "iloc-en",
      locale: "en-US",
      name: "Comma: Personal AI Agent",
      subtitle: "Chat, tasks and agents in one",
      privacy_policy_url: "https://comma.surf/privacy",
    },
    {
      id: "iloc-zh",
      locale: "zh-Hans",
      name: "Comma：个人 AI 智能体",
      subtitle: "对话、任务和智能体，一处搞定",
      privacy_policy_url: "https://comma.surf/privacy",
    },
    {
      id: "iloc-ja",
      locale: "ja",
      name: "Comma：パーソナルAIエージェント",
      subtitle: "チャットもタスクもひとつに",
      privacy_policy_url: "https://comma.surf/privacy",
    },
  ];
  const draftLocalizations = [
    localization(
      "en-US",
      "ai agent,assistant,chat,tasks,automation,productivity,coding,voice notes,meeting"
    ),
    localization("zh-Hans", "AI 助手,智能体,任务,自动化,效率,语音笔记"),
    localization("ja", "AIエージェント,アシスタント,タスク,自動化"),
  ];
  const versions = [
    {
      id: "ver-106",
      version_string: "1.0.6",
      app_store_state: "PREPARE_FOR_SUBMISSION",
      editable: true,
      localizations: draftLocalizations,
    },
    {
      id: "ver-105",
      version_string: "1.0.5",
      app_store_state: "WAITING_FOR_REVIEW",
      editable: false,
      localizations: [
        localization(
          "en-US",
          "ai agent,assistant,chat,tasks,automation,productivity,coding,voice notes,meeting"
        ),
        localization("zh-Hans", "AI 助手,智能体,任务,自动化"),
        localization("ja", "AIエージェント,アシスタント,タスク"),
      ],
    },
  ];
  const analytics = { ongoing_enabled: false, status: "not_enabled" };
  /** The server ranks the keywords of the market's language (`extract_metadata_keywords`). */
  const marketLocales: Record<string, string[]> = {
    us: ["en-US"],
    gb: ["en-GB", "en-US"],
    au: ["en-AU", "en-GB", "en-US"],
    ca: ["en-CA", "en-US"],
    cn: ["zh-Hans", "en-US"],
    jp: ["ja", "en-US"],
    kr: ["ko", "en-US"],
    de: ["de-DE", "en-US"],
    fr: ["fr-FR", "en-US"],
  };
  const marketKeywords = (country: string) => {
    const locales = marketLocales[country] ?? ["en-US"];
    const chosen =
      locales
        .map((locale) => draftLocalizations.find((l) => l.locale === locale))
        .find(Boolean) ?? draftLocalizations[0]!;
    return chosen.keywords
      .split(/[,，]/)
      .map((k) => k.trim())
      .filter(Boolean);
  };
  /** Where the app shows in each market's search, by keyword. */
  const searchRanks: Record<string, Record<string, number>> = {
    us: {
      "ai agent": 18,
      assistant: 64,
      tasks: 37,
      automation: 121,
      "voice notes": 88,
      meeting: 152,
      coding: 7,
    },
    cn: { 智能体: 9, "AI 助手": 46, 任务: 133, 语音笔记: 27 },
    jp: { AIエージェント: 31, タスク: 112 },
  };
  const aso = (country: string, keywords: string[]) => ({
    app_id: appId,
    country,
    metadata: {
      app_id: appId,
      platform: "IOS",
      editable_version: {
        id: "ver-106",
        version_string: "1.0.6",
        app_store_state: "PREPARE_FOR_SUBMISSION",
      },
      live_version: {
        id: "ver-104",
        version_string: "1.0.4",
        app_store_state: "READY_FOR_SALE",
      },
      app_infos: [
        {
          id: "info-1",
          app_store_state: "PREPARE_FOR_SUBMISSION",
          localizations: appInfoLocalizations,
        },
      ],
      versions,
    },
    reviews: { app_id: appId, count: reviews.length, reviews },
    analytics: {
      app_id: appId,
      count: analytics.ongoing_enabled ? 1 : 0,
      ongoing_enabled: analytics.ongoing_enabled,
      status: analytics.status,
      reports: [],
      report_requests: analytics.ongoing_enabled
        ? [{ id: "arr-1", access_type: "ONGOING", stopped_due_to_inactivity: false }]
        : [],
    },
    store_listing: {
      app_id: appId,
      bundle_id: "surf.comma.ios",
      name: "Comma: Personal AI Agent",
      seller_name: "Comma Labs Inc.",
      version: "1.0.4",
      price: 0,
      formatted_price: "Free",
      average_user_rating: 4.8,
      user_rating_count: 126,
      primary_genre: "Productivity",
      primary_genre_id: "6007",
      genres: ["Productivity", "Utilities"],
      track_view_url: `https://apps.apple.com/us/app/comma/id${appId}`,
      description: "Comma is your personal AI agent.",
      release_notes: "An App Store Connect tab in the sidebar.",
    },
    category_rankings: {
      action: "category_rankings",
      country,
      chart: "topfree",
      limit: 200,
      app_id: appId,
      genre_id: "6007",
      primary_genre: "Productivity",
      checked_at: "2026-11-26T06:15:00.000000Z",
      iphone: {
        device: "iphone",
        rank: country === "us" ? 142 : null,
        display_rank: country === "us" ? "#142" : ">200",
        in_top_limit: country === "us",
        chart_size: 200,
        top_entries: [],
      },
      ipad: {
        device: "ipad",
        rank: null,
        display_rank: ">200",
        in_top_limit: false,
        chart_size: 200,
        top_entries: [],
      },
    },
    keyword_ranks: keywords.length
      ? {
          action: "keyword_ranks",
          country,
          app_id: appId,
          bundle_id: null,
          limit: 200,
          checked_at: "2026-11-26T06:15:00.000000Z",
          rankings: keywords.map((keyword) => {
            const rank = searchRanks[country]?.[keyword] ?? null;
            return {
              keyword,
              rank,
              display_rank: rank ? `#${rank}` : ">200",
              in_top_limit: rank !== null,
              total_results: 200,
              top_competitors: [],
            };
          }),
        }
      : null,
  });
  // Proceeds per day in two currencies, so every total below is the sum of the days.
  const series = dailyUnits.map(
    (
      units,
      index
    ): {
      date: string;
      units: number;
      proceeds_by_currency: Record<string, number>;
    } => ({
      date: dateOf(dailyUnits.length - 1 - index),
      units,
      proceeds_by_currency: units
        ? { USD: round(units * 1.04), CNY: round(units * 2.06) }
        : {},
    })
  );
  /** What the account's sales report holds (`setAscSales`): sales, no vendor number, no sales yet, or an error. */
  let salesState: "sales" | "no_vendor" | "empty" | "failed" = "sales";
  const sales = () => {
    if (salesState === "no_vendor")
      return { vendor_available: false, reason: "sales_vendor_unavailable" };
    const days: typeof series =
      salesState === "empty"
        ? series.map((day) => ({ ...day, units: 0, proceeds_by_currency: {} }))
        : series;
    const total = days.reduce((sum, d) => sum + d.units, 0);
    const proceeds: Record<string, number> = {};
    for (const day of days)
      for (const [currency, amount] of Object.entries(day.proceeds_by_currency))
        proceeds[currency] = round((proceeds[currency] ?? 0) + amount);
    return {
      vendor_number: "89123456",
      report_type: "SALES",
      report_sub_type: "SUMMARY",
      frequency: "DAILY",
      days: 30,
      start_date: days[0]!.date,
      end_date: days.at(-1)!.date,
      last_7_days_units: days.slice(-7).reduce((sum, d) => sum + d.units, 0),
      last_30_days_units: total,
      total_units: total,
      proceeds_by_currency: proceeds,
      units_by_country: total
        ? { US: 71, CN: 38, JP: 14, GB: 11, DE: 9, CA: 6, AU: 5 }
        : {},
      daily_series: days,
      recent: days.slice(-7).toReversed(),
      vendor_available: true,
    };
  };
  // Xcode Cloud as `list_ci_workflows` reads it: the repository's branches and tags (branches first, main on top), and
  // the latest runs, newest first: a pull request's run failed last.
  const gitReferences = [
    { id: "ref-main", name: "main", canonical_name: "refs/heads/main", kind: "BRANCH" },
    {
      id: "ref-voice",
      name: "feature/voice-input",
      canonical_name: "refs/heads/feature/voice-input",
      kind: "BRANCH",
    },
    {
      id: "ref-widgets",
      name: "feature/widgets",
      canonical_name: "refs/heads/feature/widgets",
      kind: "BRANCH",
    },
    {
      id: "ref-login",
      name: "fix/login-crash",
      canonical_name: "refs/heads/fix/login-crash",
      kind: "BRANCH",
    },
    { id: "ref-v104", name: "v1.0.4", canonical_name: "refs/tags/v1.0.4", kind: "TAG" },
  ];
  const workflowNames: Record<string, string> = {
    "wf-release": "Release",
    "wf-pr": "Pull Requests",
  };
  const xcodeRun = (
    number: number,
    workflow: "wf-release" | "wf-pr",
    ref: string,
    result: string | null,
    started: string,
    minutes: number,
    commit: [sha: string, message: string, author: string],
    issues: Record<string, number> | null = null
  ) => {
    const reference = gitReferences.find((r) => r.id === ref)!;
    return {
      id: `run-${number}`,
      number,
      execution_progress: "COMPLETE" as string,
      completion_status: result,
      start_reason:
        workflow === "wf-release" ? "GIT_REF_CHANGE" : "PULL_REQUEST_UPDATE",
      cancel_reason: null as string | null,
      is_pull_request_build: workflow === "wf-pr",
      created_date: started,
      started_date: started as string | null,
      finished_date: new Date(Date.parse(started) + minutes * 60_000).toISOString() as
        | string
        | null,
      issue_counts: issues,
      source_commit: {
        sha: commit[0],
        message: commit[1],
        author: commit[2],
        html_url: `https://github.com/comma-labs/comma-ios/commit/${commit[0]}`,
      },
      workflow_id: workflow,
      workflow_name: workflowNames[workflow]!,
      source_branch_or_tag_id: reference.id,
      git_reference: reference.name,
      git_reference_kind: reference.kind,
    };
  };
  const xcodeRuns = [
    xcodeRun(
      412,
      "wf-pr",
      "ref-voice",
      "FAILED",
      "2026-11-25T08:41:00.000Z",
      14,
      ["9f3c2a1d7be04c55a1e2", "Stream voice input into the composer", "Mia Lin"],
      { analyzerWarnings: 0, errors: 2, testFailures: 1, warnings: 3 }
    ),
    xcodeRun(
      411,
      "wf-release",
      "ref-main",
      "SUCCEEDED",
      "2026-11-25T06:02:00.000Z",
      23,
      ["51e0b7c93a2d4f8e6b10", "Release 1.0.4 (23)", "Jonas Weber"],
      { analyzerWarnings: 0, errors: 0, testFailures: 0, warnings: 4 }
    ),
    xcodeRun(410, "wf-pr", "ref-widgets", "SUCCEEDED", "2026-11-24T13:27:00.000Z", 11, [
      "c7a44e0f19b3d2a85e67",
      "Add a New Task widget",
      "Priya Raman",
    ]),
    xcodeRun(
      409,
      "wf-release",
      "ref-main",
      "SUCCEEDED",
      "2026-11-23T02:55:00.000Z",
      22,
      ["0b8e31f6a5c27d94e3f2", "Release 1.0.4 (22)", "Jonas Weber"]
    ),
    xcodeRun(408, "wf-pr", "ref-login", "CANCELED", "2026-11-22T10:12:00.000Z", 3, [
      "e42d9b07c1f8a3365b9d",
      "Fix a crash when signing in twice",
      "Leo Martin",
    ]),
  ];
  /** One run in detail (`get_ci_build_details`): its actions, each with its issues and test results. */
  const xcodeBuild = (id: string) => {
    const run = xcodeRuns.find((r) => r.id === id);
    if (!run) return null;
    const failed = run.completion_status === "FAILED";
    const action = (
      name: string,
      type: string,
      completion: string | null,
      issues: unknown[],
      tests: unknown[],
      counts: Record<string, number> | null
    ) => ({
      id: `${id}-${type.toLowerCase()}`,
      name,
      action_type: type,
      execution_progress: run.execution_progress,
      completion_status: completion,
      is_required_to_pass: true,
      started_date: run.started_date,
      finished_date: run.finished_date,
      issue_counts: counts,
      issues,
      test_results: tests,
    });
    const actions = failed
      ? [
          action(
            "Build - iOS",
            "BUILD",
            "FAILED",
            [
              {
                id: "iss-1",
                issue_type: "ERROR",
                category: null,
                message: "Cannot find 'VoiceStream' in scope",
                file_path: "Comma/Composer/ComposerView.swift",
                line_number: 128,
              },
              {
                id: "iss-2",
                issue_type: "ERROR",
                category: null,
                message: "Value of type 'AudioSession' has no member 'startStreaming'",
                file_path: "Comma/Voice/VoiceInput.swift",
                line_number: 57,
              },
              {
                id: "iss-3",
                issue_type: "WARNING",
                category: null,
                message:
                  "Variable 'buffer' was never mutated; consider changing to 'let'",
                file_path: "Comma/Voice/VoiceInput.swift",
                line_number: 41,
              },
            ],
            [],
            { analyzerWarnings: 0, errors: 2, testFailures: 0, warnings: 3 }
          ),
          action(
            "Test - iOS",
            "TEST",
            "FAILED",
            [],
            [
              {
                id: "tr-1",
                class_name: "VoiceInputTests",
                name: "testDictationStopsOnSilence()",
                status: "FAILURE",
                message:
                  'XCTAssertEqual failed: ("recording") is not equal to ("idle")',
                file_path: "CommaTests/VoiceInputTests.swift",
                line_number: 33,
                destination_results: [],
              },
              {
                id: "tr-2",
                class_name: "ComposerTests",
                name: "testSendClearsDraft()",
                status: "SUCCESS",
                message: null,
                file_path: null,
                line_number: null,
                destination_results: [],
              },
            ],
            { analyzerWarnings: 0, errors: 0, testFailures: 1, warnings: 0 }
          ),
        ]
      : [
          action(
            "Archive - iOS",
            "ARCHIVE",
            run.completion_status,
            [],
            [],
            run.issue_counts
          ),
        ];
    return {
      build_run: run,
      actions,
      failed_action_count: failed ? 2 : 0,
      error_count: failed ? 2 : 0,
      test_failure_count: failed ? 1 : 0,
    };
  };
  const appClipExperience = {
    id: "exp-1",
    action: "OPEN",
    localizations: [
      { id: "eloc-1", locale: "en-US", subtitle: "Start a Task in seconds" },
      { id: "eloc-2", locale: "zh-Hans", subtitle: "几秒钟开始一个任务" },
    ],
  };
  const views: Record<string, (query: URLSearchParams) => unknown> = {
    testflight: () => ({
      app_id: appId,
      builds: testflightEmpty ? [] : builds,
      beta_groups: groups,
      beta_testers: testers,
    }),
    // With no keywords asked, the server ranks the metadata's own.
    aso: (query) => {
      const asked = (query.get("keywords") ?? "")
        .split(/[,，]/)
        .map((k) => k.trim())
        .filter(Boolean);
      const country = query.get("country") ?? "us";
      return aso(country, asked.length ? asked : marketKeywords(country));
    },
    "app-review": () => ({
      app_id: appId,
      count: submissions.length,
      submissions,
      review_detail: reviewDetail,
    }),
    "sales-reports": () => sales(),
    "xcode-cloud": () => ({
      app_id: appId,
      configured: true,
      ci_product_id: "ci-1",
      ci_product_name: "Comma",
      workflows: [
        {
          id: "wf-release",
          name: "Release",
          description: "Archive main and upload to TestFlight",
          is_enabled: true,
          is_locked_for_editing: false,
          clean: true,
          last_modified_date: "2026-11-20T08:00:00.000Z",
        },
        {
          id: "wf-pr",
          name: "Pull Requests",
          description: "Build and test every pull request",
          is_enabled: true,
          is_locked_for_editing: false,
          clean: false,
          last_modified_date: "2026-10-02T08:00:00.000Z",
        },
        {
          id: "wf-nightly",
          name: "Nightly UI Tests",
          description: "Run the UI test plan on six simulators",
          is_enabled: false,
          is_locked_for_editing: false,
          clean: false,
          last_modified_date: "2026-09-12T08:00:00.000Z",
        },
      ],
      build_runs: xcodeRuns,
      repositories: [
        {
          id: "repo-1",
          owner_name: "comma-labs",
          repository_name: "comma-ios",
          http_clone_url: "https://github.com/comma-labs/comma-ios.git",
        },
      ],
      git_references: gitReferences,
    }),
    "app-info": () => ({
      app_id: appId,
      app_infos: [
        {
          id: "info-1",
          app_store_state: "READY_FOR_SALE",
          primary_category: "PRODUCTIVITY",
          secondary_category: "UTILITIES",
          age_rating_declaration: null,
        },
      ],
      availability: {
        id: "avail-1",
        available_in_new_territories: true,
        available_territory_count: 174,
        total_territory_count: 175,
      },
      price_schedule: { id: "price-1", base_territory: "USA", manual_price_count: 1 },
    }),
    iap: () => ({
      app_id: appId,
      in_app_purchases: [
        {
          id: "iap-1",
          name: "1,000 Credits",
          product_id: "surf.comma.credits.1000",
          in_app_purchase_type: "CONSUMABLE",
          state: "APPROVED",
        },
      ],
      subscription_groups: [
        {
          id: "sg-1",
          reference_name: "Comma Pro",
          subscriptions: [
            {
              id: "sub-m",
              name: "Pro Monthly",
              product_id: "surf.comma.pro.monthly",
              subscription_period: "ONE_MONTH",
              state: "APPROVED",
            },
            {
              id: "sub-y",
              name: "Pro Yearly",
              product_id: "surf.comma.pro.yearly",
              subscription_period: "ONE_YEAR",
              state: "APPROVED",
            },
            {
              id: "sub-t",
              name: "Team Monthly",
              product_id: "surf.comma.team.monthly",
              subscription_period: "ONE_MONTH",
              state: "READY_TO_SUBMIT",
            },
          ],
        },
      ],
    }),
    "app-clips": () => ({
      app_id: appId,
      count: 1,
      app_clips: [
        {
          id: "clip-1",
          bundle_id: "surf.comma.ios.Clip",
          default_experiences: [appClipExperience],
        },
      ],
    }),
  };
  const groupRef = (id: string) => {
    const group = groups.find((g) => g.id === id)!;
    return {
      id: group.id,
      name: group.name,
      is_internal_group: group.is_internal_group,
    };
  };
  /** TestFlight's changes, kept as App Store Connect keeps them. */
  const testflightChange = (path: string, body: Record<string, unknown>) => {
    const ids = Array.isArray(body.beta_group_ids)
      ? (body.beta_group_ids as string[])
      : [];
    if (path === "testflight/builds") {
      const build = builds.find((b) => b.id === body.build_id);
      if (!build) return;
      if (body.action === "add_to_groups")
        for (const id of ids)
          if (!build.beta_groups.some((g) => g.id === id))
            build.beta_groups.push(groupRef(id));
      if (body.action === "remove_from_groups")
        build.beta_groups = build.beta_groups.filter((g) => !ids.includes(g.id));
      if (body.action === "submit_beta_review") {
        build.beta_review_state = "WAITING_FOR_REVIEW";
        build.external_build_state = "WAITING_FOR_BETA_REVIEW";
      }
      if (body.action === "expire") {
        build.expired = true;
        build.expires_in_days = 0;
        build.internal_build_state = "EXPIRED";
        build.external_build_state = "EXPIRED";
      }
    }
    if (path === "testflight/groups" && body.action === "update") {
      const group = groups.find((g) => g.id === body.beta_group_id);
      if (!group) return;
      if (typeof body.public_link_enabled === "boolean") {
        group.public_link_enabled = body.public_link_enabled;
        if (body.public_link_enabled && !group.public_link)
          group.public_link = `https://testflight.apple.com/join/${group.id.replace(/\W/g, "").slice(-8)}`;
      }
      if (typeof body.public_link_limit_enabled === "boolean")
        group.public_link_limit_enabled = body.public_link_limit_enabled;
      if (typeof body.public_link_limit === "number")
        group.public_link_limit = body.public_link_limit;
    }
    if (path === "testflight/testers" && body.action === "invite") {
      const email = String(body.email ?? "");
      let one = testers.find((t) => t.email === email);
      if (!one) {
        one = {
          ...tester(`tst-${testers.length + 1}`, "", "", email, "INVITED", ids[0]!),
          beta_group_ids: [],
          beta_groups: [],
        };
        testers.push(one);
      }
      for (const id of ids) {
        if (one.beta_group_ids.includes(id)) continue;
        one.beta_group_ids.push(id);
        one.beta_groups.push(groupRef(id));
        const group = groups.find((g) => g.id === id);
        if (group) group.tester_count += 1;
      }
    }
    if (path === "testflight/testers" && body.action === "remove") {
      const one = testers.find((t) => t.id === body.tester_id);
      if (!one) return;
      for (const id of ids) {
        if (!one.beta_group_ids.includes(id)) continue;
        one.beta_group_ids = one.beta_group_ids.filter((g) => g !== id);
        one.beta_groups = one.beta_groups.filter((g) => g.id !== id);
        const group = groups.find((g) => g.id === id);
        if (group) group.tester_count -= 1;
      }
    }
  };
  const change = (path: string, body: Record<string, unknown>) => {
    testflightChange(path, body);
    if (path === "testflight/builds" && body.action === "set_what_to_test") {
      const build = builds.find((b) => b.id === body.build_id);
      const note = build?.what_to_test.find((w) => w.locale === body.locale);
      if (note) note.whats_new = String(body.whats_new);
      else
        build?.what_to_test.push({
          id: "loc-new",
          locale: String(body.locale),
          whats_new: String(body.whats_new),
        });
    }
    if (path === "aso/reviews/reply") {
      const review = reviews.find((r) => r.id === body.review_id);
      if (review)
        review.response = {
          id: "rsp-new",
          response_body: String(body.response_body),
          state: "PENDING_PUBLISH",
          last_modified_date: "2026-11-26T07:00:00.000Z",
        };
    }
    if (
      path === "xcode-cloud/builds" &&
      (body.action === "start" || body.action === "rerun")
    ) {
      const source = xcodeRuns.find((r) => r.id === body.build_run_id);
      const workflow =
        source?.workflow_id ?? (body.workflow_id === "wf-pr" ? "wf-pr" : "wf-release");
      const ref =
        source?.source_branch_or_tag_id ?? String(body.git_reference_id ?? "ref-main");
      const run = xcodeRun(
        xcodeRuns[0]!.number + 1,
        workflow,
        gitReferences.some((r) => r.id === ref) ? ref : "ref-main",
        null,
        "2026-11-26T07:00:00.000Z",
        0,
        source
          ? [
              source.source_commit.sha,
              source.source_commit.message,
              source.source_commit.author,
            ]
          : ["3d1f0a9c8b7e6d5c4b3a", "Merge pull request #212", "Mia Lin"]
      );
      xcodeRuns.unshift({
        ...run,
        execution_progress: "PENDING",
        start_reason: "MANUAL",
        is_pull_request_build: false,
        started_date: null,
        finished_date: null,
      });
    }
    if (path === "app-clips") {
      if (typeof body.clip_action === "string")
        appClipExperience.action = body.clip_action;
      const note = appClipExperience.localizations.find(
        (l) => l.id === body.localization_id
      );
      if (note && typeof body.subtitle === "string") note.subtitle = body.subtitle;
    }
    if (path === "aso/analytics/enable") {
      analytics.ongoing_enabled = true;
      analytics.status = "generating";
    }
    if (path === "aso/metadata") {
      const locale = String(body.locale ?? "en-US");
      const draftText = draftLocalizations.find((l) => l.locale === locale);
      if (draftText && typeof body.keywords === "string")
        draftText.keywords = body.keywords;
      const info = appInfoLocalizations.find((l) => l.locale === locale);
      if (info && typeof body.name === "string") info.name = body.name;
      if (info && typeof body.subtitle === "string") info.subtitle = body.subtitle;
    }
    if (path === "app-review") {
      const submission = submissions.find((s) => s.id === body.submission_id);
      if (submission && body.action === "cancel") submission.state = "CANCELING";
      if (submission && body.action === "submit") {
        submission.state = "WAITING_FOR_REVIEW";
        submission.submitted_date = "2026-11-26T16:20:00.000+08:00";
        submission.items = submission.items.map((i) => ({ ...i, state: "ACCEPTED" }));
      }
      if (submission && body.action === "remove_item")
        submission.items = submission.items.filter((i) => i.id !== body.item_id);
      if (body.action === "update_review_detail" && reviewDetail) {
        for (const key of [
          "contact_first_name",
          "contact_last_name",
          "contact_phone",
          "contact_email",
          "demo_account_name",
          "notes",
        ] as const)
          if (typeof body[key] === "string") reviewDetail[key] = body[key];
        if (typeof body.demo_account_required === "boolean")
          reviewDetail.demo_account_required = body.demo_account_required;
        if (typeof body.demo_account_password === "string")
          reviewDetail.has_demo_password = true;
      }
    }
  };
  /**
   * The launch readiness lines `SummaryFormatter` writes for this account, from the stub's own state: the newest
   * Xcode Cloud run, the low-rated reviews nobody answered and the newest App Review submission.
   */
  const summaryOf = (locale: string) => {
    const zh = locale.toLowerCase().startsWith("zh");
    const say = (en: string, cn: string) => (zh ? cn : en);
    const unanswered = reviews.filter((r) => r.rating <= 3 && !r.response).length;
    const newest = submissions.toSorted((a, b) =>
      (b.submitted_date ?? "9").localeCompare(a.submitted_date ?? "9")
    )[0];
    const version = newest?.app_store_version.version_string ?? "";
    const review = (() => {
      switch (newest?.state) {
        case "UNRESOLVED_ISSUES":
          return {
            text: say(`${version} rejected`, `${version} 审核被拒`),
            tone: "attention",
          };
        case "IN_REVIEW":
          return {
            text: say(`${version} in review`, `${version} 审核中`),
            tone: "progress",
          };
        case "WAITING_FOR_REVIEW":
          return {
            text: say(`${version} waiting for review`, `${version} 等待审核`),
            tone: "progress",
          };
        case "READY_FOR_REVIEW":
          return {
            text: say(`${version} ready to submit`, `${version} 准备提交`),
            tone: "neutral",
          };
        default:
          return newest
            ? {
                text: say(`Version ${version}`, `当前版本 ${version}`),
                tone: "neutral",
              }
            : { text: say("No submissions yet", "暂无版本提交"), tone: "neutral" };
      }
    })();
    const failed = xcodeRuns[0]?.completion_status === "FAILED";
    return {
      app_id: appId,
      cached: false,
      generated_at: "2026-11-25T12:00:00.000Z",
      items: [
        {
          view: "testflight",
          text: say("Latest #23, 3 active", "最新构建 #23，3 个可用"),
          tone: "neutral",
        },
        unanswered
          ? {
              view: "aso",
              text: say(
                `${unanswered} low-rating reviews need reply`,
                `${unanswered} 条差评待回复`
              ),
              tone: "attention",
            }
          : {
              view: "aso",
              text: say("Recent 4.8★, all replied", "近期均分 4.8，评价已全部回复"),
              tone: "neutral",
            },
        { view: "app-review", ...review },
        {
          view: "sales-reports",
          text: say("131 units last week", "上周 131 次下载"),
          tone: "neutral",
        },
        failed
          ? {
              view: "xcode-cloud",
              text: say("Latest build failed", "最近一次构建失败"),
              tone: "attention",
            }
          : {
              view: "xcode-cloud",
              text: say("Build #412 passed", "构建 #412 已通过"),
              tone: "neutral",
            },
        {
          view: "app-info",
          text: say("Categories & age rating", "分类与年龄分级"),
          tone: "neutral",
        },
        {
          view: "iap",
          text: say("3 in-app purchases", "3 个 App 内购买项目"),
          tone: "neutral",
        },
        {
          view: "app-clips",
          text: say("1 App Clip configured", "已配置 1 个 App Clip"),
          tone: "neutral",
        },
      ],
    };
  };

  return {
    async handle(request: IncomingMessage, url: URL, response: ServerResponse) {
      const match =
        /^\/v1\/comma\/workspaces\/([^/]+)\/plugins(?:\/app-store-connect\/(.*))?$/.exec(
          url.pathname
        );
      if (!match) return false;
      const sub = match[2];
      if (sub === undefined) {
        if (request.method !== "GET") return false;
        json(response, 200, {
          data: [
            {
              id: "app-store-connect",
              name: "App Store Connect",
              summary: "A better App Store page for your iOS app",
              brand: "app-store-connect",
              category: "Developer",
              installed: plugin,
              locked: false,
              mcps: [],
              skills: [{ id: "ios-aso", name: "ios-aso" }],
            },
          ],
          has_more: false,
        });
        return true;
      }
      // How long the account's App Store Connect takes to answer (`setAscLatency`).
      if (latencyMs)
        // ast-grep-ignore: ts-test-timer -- the stub's delay runs on its realm's time.
        await new Promise((resolve) => setTimeout(resolve, latencyMs));
      if (sub === "status") {
        json(response, 200, status());
        return true;
      }
      if (sub === "default-app" && request.method === "POST") {
        const body = await read(request);
        posts.push({ path: sub, body });
        if (accountApps().some((a) => a.id === body.app_id))
          defaultApp = String(body.app_id);
        json(response, 200, status());
        return true;
      }
      if (sub === "connect" && request.method === "POST") {
        const body = await read(request);
        posts.push({ path: sub, body });
        json(
          response,
          200,
          connected && !reauth
            ? { ...status(), status: "connected" }
            : {
                status: "task_started",
                workspace_id: match[1],
                group_id: chatSmokeWorkspace.group_id,
                task_id: chatSmokeTaskConversation.id,
                conversation_id: chatSmokeTaskConversation.id,
              }
        );
        return true;
      }
      if (!plugin) {
        json(response, 403, {
          error: "plugin_disabled",
          code: "plugin_disabled",
          message: "Install App Store Connect in this Workspace first.",
        });
        return true;
      }
      if (!connected || reauth) {
        const code = reauth ? "reauthorization_required" : "not_connected";
        json(response, 409, {
          error: code,
          code,
          message: "Sign in to App Store Connect first.",
        });
        return true;
      }
      if (failing) {
        json(response, 502, {
          error: "upstream_failed",
          message: "App Store Connect did not answer.",
        });
        return true;
      }
      const build = /^xcode-cloud\/builds\/([^/]+)$/.exec(sub);
      if (build && request.method === "GET") {
        const details = empty.has("xcode-cloud") ? null : xcodeBuild(build[1]!);
        if (details) json(response, 200, details);
        else json(response, 404, { error: "not_found", code: "not_found" });
        return true;
      }
      if (sub === "aso/screenshots" && request.method === "GET") {
        json(response, 200, screenshotsView(url.searchParams));
        return true;
      }
      // An upload: a multipart body with the file, its fields in the query (`CommaWeb.AppStoreConnectRouter`).
      if (sub === "aso/screenshots" && request.method === "POST") {
        let size = 0;
        for await (const chunk of request) size += (chunk as Buffer).length;
        const type = url.searchParams.get("display_type") || "APP_IPHONE_67";
        posts.push({ path: sub, body: { display_type: type, size } });
        screenshotCount += 1;
        const added = screenshotOf(
          screenshotCount,
          `screenshot-${screenshotCount}.png`
        );
        screenshots.set(type, [...(screenshots.get(type) ?? []), added]);
        json(response, 200, { screenshot_id: added.id, uploaded: true });
        return true;
      }
      const removed = /^aso\/screenshots\/([^/]+)$/.exec(sub);
      if (removed && request.method === "DELETE") {
        posts.push({ path: sub, body: {} });
        for (const [type, list] of screenshots)
          screenshots.set(
            type,
            list.filter((shot) => shot.id !== removed[1])
          );
        json(response, 200, { deleted: true, screenshot_id: removed[1] });
        return true;
      }
      if (request.method === "POST") {
        const body = await read(request);
        posts.push({ path: sub, body });
        // Apple's API cannot cancel a running build.
        if (sub === "xcode-cloud/builds" && body.action === "cancel") {
          json(response, 422, {
            error: "cancel_not_supported_by_apple",
            code: "cancel_not_supported_by_apple",
            message:
              "Apple's App Store Connect API does not support canceling a running Xcode Cloud build. Cancel it in Xcode or App Store Connect.",
          });
          return true;
        }
        if (testflightFail && sub.startsWith("testflight/")) {
          json(response, 422, {
            error: "asc_invalid",
            code: "asc_invalid",
            message: "App Store Connect refused the change.",
          });
          return true;
        }
        change(sub, body);
        json(response, 200, { ok: true });
        return true;
      }
      if (sub === "app-review" && reviewFails) {
        json(response, 502, { error: "asc_unavailable", code: "asc_unavailable" });
        return true;
      }
      if (sub === "summary") {
        json(response, 200, summaryOf(url.searchParams.get("locale") ?? "en"));
        return true;
      }
      const view = views[sub];
      if (!view) return false;
      if (sub === "sales-reports" && salesState === "failed") {
        json(response, 502, {
          error: "upstream_error",
          code: "upstream_error",
          message: "App Store Connect did not answer.",
        });
        return true;
      }
      json(response, 200, empty.has(sub) ? emptyViews[sub] : view(url.searchParams));
      return true;
    },
    calls: {
      ascPosts: () => structuredClone(posts),
      setAscConnected: (value: boolean) => {
        connected = value;
      },
      setAscEmpty: (view: string, value: boolean) => {
        if (value) empty.add(view);
        else empty.delete(view);
      },
      /** App Review's state: `waiting` (default), `in-review`, `ready`, `ready-incomplete` (no phone), `rejected`, `approved`, `empty`, or `fail` (its read fails). */
      setAscReview: (scenario: string) => {
        setReview(scenario);
      },
      setAscLatency: (ms: number) => {
        latencyMs = ms;
      },
      setAscTestflightFail: (value: boolean) => {
        testflightFail = value;
      },
      setAscTestflightEmpty: (value: boolean) => {
        testflightEmpty = value;
      },
      setAscSales: (state: typeof salesState) => {
        salesState = state;
      },
      setAscPlugin: (value: boolean) => {
        plugin = value;
      },
      setAscReauth: (value: boolean) => {
        reauth = value;
      },
      setAscApps: (two: boolean) => {
        twoApps = two;
        if (!two) defaultApp = appId;
      },
      setAscFailing: (value: boolean) => {
        failing = value;
      },
      /** The version being prepared has no store screenshots yet. */
      setAscScreenshotsEmpty: (value: boolean) => {
        screenshots = value ? new Map() : screenshots;
      },
    },
  };
}
