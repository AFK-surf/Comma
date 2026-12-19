// The rows the card host's golden holds (show-proposals-golden.test.ts checks it; write-show-proposals-golden.ts writes
// it): the real orchestrator and labels.ts write `showProposals` lines through the real card host bridge.
import { ManualMainClock } from "../../test-clock";
import { IDLE_PAUSE_MS } from "../anchor-trigger";
import { ActiveProposalArbiter } from "../arbiter-and-governance";
import { FileCardHostBridge, type FileCardHostProcess } from "../file-card-host-bridge";
import { proposalLabels } from "../labels";
import { ProactiveProposalsService } from "../tr-orchestrator";
import {
  draft,
  FakeProactiveApi,
  ok,
  PENDING,
  proposal,
  refused,
  triggered,
} from "./proactive-fakes";

/** Where the golden is, from this directory. */
export const SHOW_PROPOSALS_GOLDEN =
  "../../../../native/macos/ProactiveFileCardHost/Tests/Fixtures/show-proposals.golden.jsonl";
const ISSUE = "https://github.com/acme/api/issues/7";
const OTHER = "https://github.com/acme/api/issues/8";
const frame = { x: 1_800, y: 40, width: 1_200, height: 800 };

/** Lanes T and R in `locale`, writing to a card host whose lines are kept as sent. */
function rows(locale: string) {
  const clock = new ManualMainClock();
  const fake = new FakeProactiveApi();
  const lines: string[] = [];
  const process: FileCardHostProcess = {
    write: (line) => void lines.push(line.trimEnd()),
    onLine: (listener) => listener(JSON.stringify({ type: "ready" })),
    onExit: () => undefined,
    kill: () => undefined,
  };
  const bridge = new FileCardHostBridge({
    executablePath: "/x",
    spawnHost: () => process,
    onEvent: () => undefined,
  });
  const service = new ProactiveProposalsService({
    clock,
    api: fake.api,
    overlay: {
      setProposalOverlay: (overlay) =>
        overlay
          ? bridge.showProposals({ ...overlay, appearance: "system" })
          : bridge.hideProposals(),
    },
    arbiter: new ActiveProposalArbiter({ hideFileCard: () => undefined }),
    deviceId: () => "dev-1",
    userId: () => "user-ada",
    fallbackRect: () => ({ x: 0, y: 25, width: 1440, height: 875 }),
    publishPreview: () => undefined,
    chooseSavePath: async () => null,
    openExternal: async () => undefined,
    station: {
      state: async () => ({ preferences: [], choice: null, revision: 0 }),
      setPreference: async () => {
        throw new Error("unused");
      },
      recordConfirmation: async () => {
        throw new Error("unused");
      },
      setChoice: async () => {
        throw new Error("unused");
      },
      clearChoice: async () => {
        throw new Error("unused");
      },
    },
    labels: () => proposalLabels(locale),
    // A late answer may come after a pause at another anchor.
    requestTimeoutMs: 10 * 60 * 1000,
  });
  service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-1" });
  service.setFeatureEnabled(true);
  service.sensorRunning(true);
  service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
  const at = (windowId: number, url: string | null) => ({ windowId, url, frame });
  return {
    clock,
    fake,
    service,
    /** The last `showProposals` line sent, as sent. */
    last: () => lines.filter((line) => line.includes('"showProposals"')).at(-1),
    /** A T row: the person left `url` for another window. */
    leave: async (url: string) => {
      service.focus(at(1, url));
      service.focus(at(2, null));
      await clock.advanceTo(clock.now());
    },
    /** An R row: the person paused at `url`. */
    pause: async (url: string) => {
      service.focus(at(1, url));
      await clock.advanceTo(clock.now() + IDLE_PAUSE_MS);
    },
  };
}

/**
 * What the server titles a row with: the short topic of its root, as the replay's golden stories give it
 * (systems/apps/comma_web/test/fixtures/proactive_replay/cross_space_tr_2026_12_10.json), in the conversation's
 * language. The row's own words (its line, its actions) are the client's.
 */
const topics = {
  en: {
    task: "Invoice bulk export",
    draft: "Analytics chart CSV export",
    image: "Q4 funnel architecture diagram",
    demo: "Checkout flow prototype",
    long: "Invoice bulk export for finance: CSV and PDF per customer, batched by billing period, with the Q4 review totals and the missing tax lines the auditors asked for",
  },
  "zh-CN": {
    task: "发票批量导出",
    draft: "分析图表 CSV 导出",
    image: "Q4 漏斗架构图",
    demo: "结账流程交互原型",
    long: "为财务做发票批量导出：按客户分别生成 CSV 和 PDF 两种格式，按账期分批处理，附上第四季度复盘里的各项合计与同比变化，补齐审计组上周点名要求的税费明细行和退款冲销记录，导出完成后通知各区域负责人逐一核对金额，确认无误后再归档到财务共享盘的年度目录里，并把异常客户单独列一张清单",
  },
} as const;

type Scenario = (
  t: ReturnType<typeof rows>,
  topic: (typeof topics)[keyof typeof topics]
) => Promise<void>;

const scenarios: Record<string, Scenario> = {
  "one T row": async (t, topic) => {
    t.fake.queue(
      "anchorTrigger",
      triggered({ proposal: proposal({ key: "t-1", title: topic.task }) })
    );
    await t.leave(ISSUE);
  },
  // A server that names no source: the line under the title is the anchor's it came for.
  "a row whose source the server does not name": async (t, topic) => {
    const { sourceKind: _unnamed, ...unnamed } = proposal({
      key: "t-1",
      title: topic.task,
    });
    t.fake.queue("anchorTrigger", triggered({ proposal: unnamed }));
    await t.leave("https://linear.app/acme/issue/API-7/fix-it");
  },
  "an R and a T row, with a discard's undo": async (t, topic) => {
    // The T row's answer comes late, while the person pauses at the R row's anchor.
    t.fake.queue("anchorTrigger", PENDING);
    await t.leave(OTHER);
    t.fake.queue(
      "claim",
      triggered({
        proposal: proposal({
          key: "r-1",
          lane: "R",
          draftId: "draft-1",
          draftRev: 2,
          sourceKind: "slack",
          title: topic.draft,
        }),
      })
    );
    await t.pause(ISSUE);
    t.fake
      .called("anchorTrigger")[0]!
      .answer(triggered({ proposal: proposal({ key: "t-1", title: topic.task }) }));
    await t.clock.advanceTo(t.clock.now());
    t.fake.queue("preview", ok(draft(t.clock.now(), { draftId: "draft-9" })));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-9" });
    t.fake.queue(
      "discard",
      ok({ rowGeneration: 3, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
    );
    await t.service.discardDraft({
      workspaceId: "ws-1",
      draftId: "draft-9",
      draftRev: 1,
    });
  },
  "a row whose Task is being made": async (t, topic) => {
    t.fake.queue(
      "anchorTrigger",
      triggered({ proposal: proposal({ key: "t-1", title: topic.task }) })
    );
    await t.leave(ISSUE);
    t.fake.queue("applyTask", PENDING);
    void t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-1#0",
    });
  },
  "a row whose Apply failed": async (t, topic) => {
    t.fake.queue(
      "anchorTrigger",
      triggered({ proposal: proposal({ key: "t-1", title: topic.task }) })
    );
    await t.leave(ISSUE);
    t.fake.queue("applyTask", refused(409, "source_revoked"));
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-1#0",
    });
  },
  "a row whose Task was made": async (t, topic) => {
    t.fake.queue(
      "anchorTrigger",
      triggered({ proposal: proposal({ key: "t-1", title: topic.task }) })
    );
    await t.leave(ISSUE);
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: false })
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-1#0",
    });
  },
  "a row with the longest title": async (t, topic) => {
    t.fake.queue(
      "anchorTrigger",
      triggered({
        proposal: proposal({
          key: "t-1",
          sourceKind: "notion",
          title: topic.long.slice(0, 160),
        }),
      })
    );
    await t.leave(ISSUE);
  },
  "an image R row": async (t, topic) => {
    t.fake.queue(
      "claim",
      triggered({
        proposal: proposal({
          key: "r-img",
          lane: "R",
          draftId: "draft-img",
          draftRev: 1,
          artifactKind: "image",
          sourceKind: "slack",
          title: topic.image,
        }),
      })
    );
    await t.pause(ISSUE);
  },
  "a demo R row": async (t, topic) => {
    t.fake.queue(
      "claim",
      triggered({
        proposal: proposal({
          key: "r-demo",
          lane: "R",
          draftId: "draft-demo",
          draftRev: 1,
          artifactKind: "demo",
          sourceKind: "slack",
          title: topic.demo,
        }),
      })
    );
    await t.pause(ISSUE);
  },
};

/** The golden: one JSON line per scenario and language, `{ name, message }`, `message` the line Main wrote. */
export async function showProposalsGolden() {
  const out: string[] = [];
  for (const locale of ["en", "zh-CN"] as const)
    for (const [name, run] of Object.entries(scenarios)) {
      const t = rows(locale);
      await run(t, topics[locale]);
      const line = t.last();
      if (!line) throw new Error(`${locale} ${name}: no showProposals was written`);
      out.push(
        JSON.stringify({ name: `${locale}: ${name}`, message: JSON.parse(line) })
      );
    }
  return `${out.join("\n")}\n`;
}
