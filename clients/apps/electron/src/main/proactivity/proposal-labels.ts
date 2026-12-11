// The words of lanes T and R's rows beside the focused window (the card host shows what it is given). Main has no
// message catalog of its own for them yet (as for lane F's card, proactivity-labels.ts), so English and Simplified
// Chinese are here. The server sends no words for a row but its title: the line under it is made here from the
// proposal's source (`source_kind`, its root anchor's type), its lane and its state.
import type { AnchorType } from "./anchor-trigger";

export type ProposalRowState = "applying" | "failed" | "created" | undefined;

export interface ProposalLabels {
  /** R's primary action: open the memory-only preview. */
  preview: string;
  /** T's primary action: make the Task (in the cloud sandbox). */
  createTask: string;
  /** A made Task's primary action: open it in Comma. */
  openTask: string;
  dismiss: string;
  /** The undo after a draft is discarded. */
  discarded: string;
  undo: string;
  /** The line under a row's title: where it came from, by lane, or what its Apply is doing. */
  subtitle(sourceKind: AnchorType, lane: "R" | "T", state: ProposalRowState): string;
  /** Why an Apply from a row failed, in a few words (by the server's error code). */
  applyFailed(errorCode: string | undefined): string;
}

const englishSources: Record<AnchorType, string> = {
  slack: "Slack thread",
  github: "GitHub",
  github_run: "GitHub Actions run",
  linear: "Linear issue",
  notion: "Notion page",
  drive: "Google Drive file",
};

const chineseSources: Record<AnchorType, string> = {
  slack: "Slack 讨论",
  github: "GitHub",
  github_run: "GitHub Actions 运行",
  linear: "Linear 工单",
  notion: "Notion 页面",
  drive: "Google 云端硬盘文件",
};

const englishFailures: Record<string, string> = {
  source_closed: "Source closed",
  source_revoked: "Access revoked",
  permission_unverifiable: "Can't verify access",
  network: "You're offline",
};

const chineseFailures: Record<string, string> = {
  source_closed: "来源已关闭",
  source_revoked: "访问权限已撤销",
  permission_unverifiable: "暂无法确认权限",
  network: "网络未连接",
};

/** Chinese text with a space between Han characters and Latin letters or digits, either way round. */
function spaced(text: string) {
  return text
    .replace(/([\u4e00-\u9fff])([A-Za-z0-9])/g, "$1 $2")
    .replace(/([A-Za-z0-9])([\u4e00-\u9fff])/g, "$1 $2");
}

const english: ProposalLabels = {
  preview: "Preview",
  createTask: "Create Task",
  openTask: "Open",
  dismiss: "Dismiss",
  discarded: "Draft discarded",
  undo: "Undo",
  subtitle: (source, lane, state) =>
    state === "applying"
      ? "Creating Task…"
      : state === "created"
        ? "Task created"
        : lane === "R"
          ? `PRD draft from ${englishSources[source]}`
          : `Task from ${englishSources[source]}`,
  applyFailed: (code) => englishFailures[code ?? ""] ?? "Couldn't create Task",
};

const simplifiedChinese: ProposalLabels = {
  preview: "预览",
  createTask: "创建任务",
  openTask: "打开",
  dismiss: "忽略",
  discarded: "草稿已丢弃",
  undo: "撤销",
  subtitle: (source, lane, state) =>
    state === "applying"
      ? "正在创建任务…"
      : state === "created"
        ? "任务已创建"
        : spaced(
            lane === "R"
              ? `根据${chineseSources[source]}起草的 PRD`
              : `来自${chineseSources[source]}的任务`
          ),
  applyFailed: (code) => chineseFailures[code ?? ""] ?? "未能创建任务",
};

export function proposalLabels(locale: string): ProposalLabels {
  return locale.toLowerCase().startsWith("zh") ? simplifiedChinese : english;
}
