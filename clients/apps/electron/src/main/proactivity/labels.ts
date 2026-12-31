import type { HotFileSource } from "./hot-file-pool";
import type { AnchorType, LocalWritingIntent } from "./anchor-trigger";

export interface ProactivityLabels {
  attach: string;
  copy: string;
  dismiss: string;
  attachUnavailable: string;
  reason(via: "T0-A" | "T1", source: HotFileSource | undefined, ageMs: number): string;
  source(source: HotFileSource | undefined): string;
  age(ms: number): string;
  sampleImageName: string;
  sampleFileName: string;
}

const sources = {
  screenshot: ["screenshot", "Screenshot", "截图"],
  download_complete: ["download", "Downloads", "下载"],
  clipboard_file_url: ["copy", "Copied", "已复制"],
  comma_attachment: ["save", "Comma", "Comma"],
  ax_document: ["open", "Open document", "已打开的文稿"],
  user_dir_write: ["save", "Recent file", "最近的文件"],
  spotlight_recent: ["save", "Recent file", "最近的文件"],
} as const satisfies Record<HotFileSource, readonly string[]>;
type Kind = (typeof sources)[HotFileSource][0];

function age(
  ms: number,
  [seconds, minutes, hours, days]: [string, string, string, string]
) {
  const s = Math.max(0, Math.round(ms / 1000));
  if (s < 60) return s + seconds;
  const m = Math.round(s / 60);
  if (m < 60) return m + minutes;
  const h = Math.round(m / 60);
  return h < 48 ? h + hours : Math.round(h / 24) + days;
}

const englishSentences: Record<Kind, [string, (n: number) => string]> = {
  screenshot: [
    "Screenshot just taken",
    (n) => `Screenshot ${n} ${n === 1 ? "minute" : "minutes"} ago`,
  ],
  download: [
    "Downloaded just now",
    (n) => `Downloaded ${n} ${n === 1 ? "minute" : "minutes"} ago`,
  ],
  copy: ["Copied just now", (n) => `Copied ${n} ${n === 1 ? "minute" : "minutes"} ago`],
  open: ["Open document", () => "Open document"],
  save: ["Saved just now", (n) => `Saved ${n} ${n === 1 ? "minute" : "minutes"} ago`],
};
const chineseSentences: Record<Kind, [string, (n: number) => string]> = {
  screenshot: ["刚截的图", (n) => `${n} 分钟前的截图`],
  download: ["刚下载", (n) => `${n} 分钟前下载`],
  copy: ["刚复制", (n) => `${n} 分钟前复制`],
  open: ["已打开的文稿", () => "已打开的文稿"],
  save: ["刚保存", (n) => `${n} 分钟前保存`],
};

function sentence(
  table: Record<Kind, [string, (n: number) => string]>,
  source: HotFileSource | undefined,
  ageMs: number
) {
  const [now, ago] = table[sources[source ?? "user_dir_write"][0]];
  const n = ageMs < 60_000 ? null : Math.max(1, Math.round(ageMs / 60_000));
  return n === null ? now : ago(n);
}

const english: ProactivityLabels = {
  attach: "Attach",
  copy: "Copy file",
  dismiss: "Dismiss",
  attachUnavailable: "Changed — copy or drag in",
  reason: (via, source, ageMs) =>
    via === "T1"
      ? "Suggested for this message"
      : sentence(englishSentences, source, ageMs),
  source: (source) => sources[source ?? "user_dir_write"][1],
  age: (ms) => age(ms, ["s ago", "m ago", "h ago", "d ago"]),
  sampleImageName: "Screenshot 2026-12-10 at 14.32.png",
  sampleFileName: "Q4 Review.pdf",
};

const chinese: ProactivityLabels = {
  attach: "添加附件",
  copy: "复制文件",
  dismiss: "关闭",
  attachUnavailable: "内容已变，复制或拖入",
  reason: (via, source, ageMs) =>
    via === "T1" ? "适合这条消息" : sentence(chineseSentences, source, ageMs),
  source: (source) => sources[source ?? "user_dir_write"][2],
  age: (ms) => age(ms, [" 秒前", " 分钟前", " 小时前", " 天前"]),
  sampleImageName: "Screenshot 2026-12-10 at 14.32.png",
  sampleFileName: "Q4 复盘.pdf",
};

export function proactivityLabels(locale: string): ProactivityLabels {
  return locale.toLowerCase().startsWith("zh") ? chinese : english;
}

export type ProposalRowState = "applying" | "failed" | "created" | undefined;

export interface ProposalLabels {
  preview: string;
  createTask: string;
  openTask: string;
  dismiss: string;
  discarded: string;
  undo: string;
  previewFailed: string;
  subtitle(
    sourceKind: AnchorType,
    lane: "R" | "T",
    state: ProposalRowState,
    artifactKind?: "prd" | "image" | "demo",
    deliverableFormat?: LocalWritingIntent
  ): string;
  applyFailed(errorCode: string | undefined): string;
}

const englishSources: Record<AnchorType, string> = {
  slack: "Slack thread",
  feishu: "Feishu discussion",
  lark: "Lark discussion",
  github: "GitHub",
  github_run: "GitHub Actions run",
  linear: "Linear issue",
  notion: "Notion page",
  drive: "Google Drive file",
  gmail: "Gmail thread",
  outlook: "Outlook thread",
  desktop_note: "your note",
};

const chineseSources: Record<AnchorType, string> = {
  slack: "Slack 讨论",
  feishu: "飞书讨论",
  lark: "Lark 讨论",
  github: "GitHub",
  github_run: "GitHub Actions 运行",
  linear: "Linear 工单",
  notion: "Notion 页面",
  drive: "Google 云端硬盘文件",
  gmail: "Gmail 邮件",
  outlook: "Outlook 邮件",
  desktop_note: "你的本地笔记",
};

const englishFailures: Record<string, string> = {
  source_closed: "Source closed. Reopen it to try again.",
  source_revoked: "Access revoked. Reconnect in Plugins.",
  permission_unverifiable: "Can't verify access. Check Plugins and try again.",
  network: "You're offline. Check your connection and try again.",
};

const chineseFailures: Record<string, string> = {
  source_closed: "来源已关闭，重新打开后再试。",
  source_revoked: "访问权限已撤销，前往“插件”重新连接。",
  permission_unverifiable: "暂无法确认权限，检查“插件”后重试。",
  network: "网络未连接，检查网络后重试。",
};

function spaced(text: string) {
  return text
    .replace(/([\u4e00-\u9fff])([A-Za-z0-9])/g, "$1 $2")
    .replace(/([A-Za-z0-9])([\u4e00-\u9fff])/g, "$1 $2");
}

const englishProposals: ProposalLabels = {
  preview: "Preview",
  createTask: "Create task",
  openTask: "Open task",
  dismiss: "Dismiss",
  discarded: "Draft discarded",
  undo: "Undo",
  previewFailed: "Couldn't load the draft. Open it in a window.",
  subtitle: (source, lane, state, artifactKind, deliverableFormat) =>
    state === "applying"
      ? "Creating task…"
      : state === "created"
        ? "Task created"
        : lane === "R"
          ? artifactKind === "image"
            ? `Image draft from ${englishSources[source]}`
            : artifactKind === "demo" || deliverableFormat === "prototype"
              ? `Interactive demo from ${englishSources[source]}`
              : deliverableFormat === "comparison"
                ? `Comparison from ${englishSources[source]}`
                : deliverableFormat === "summary"
                  ? `Summary from ${englishSources[source]}`
                  : deliverableFormat === "reply_draft"
                    ? `Reply draft from ${englishSources[source]}`
                    : `PRD draft from ${englishSources[source]}`
          : `Task from ${englishSources[source]}`,
  applyFailed: (code) =>
    englishFailures[code ?? ""] ?? "Couldn't create task. Try again later.",
};

const simplifiedChinese: ProposalLabels = {
  preview: "预览",
  createTask: "创建任务",
  openTask: "打开任务",
  dismiss: "关闭",
  discarded: "草稿已丢弃",
  undo: "撤销",
  previewFailed: "草稿暂时无法加载，可在窗口中打开",
  subtitle: (source, lane, state, artifactKind, deliverableFormat) =>
    state === "applying"
      ? "正在创建任务…"
      : state === "created"
        ? "任务已创建"
        : spaced(
            lane === "R"
              ? artifactKind === "image"
                ? `根据${chineseSources[source]}生成的图片`
                : artifactKind === "demo" || deliverableFormat === "prototype"
                  ? `根据${chineseSources[source]}生成的交互原型`
                  : deliverableFormat === "comparison"
                    ? `根据${chineseSources[source]}整理的对比表`
                    : deliverableFormat === "summary"
                      ? `根据${chineseSources[source]}整理的摘要`
                      : deliverableFormat === "reply_draft"
                        ? `根据${chineseSources[source]}起草的回复草稿`
                        : `根据${chineseSources[source]}起草的 PRD`
              : `来自${chineseSources[source]}的任务`
          ),
  applyFailed: (code) => chineseFailures[code ?? ""] ?? "未能创建任务，稍后重试。",
};

export function proposalLabels(locale: string): ProposalLabels {
  return locale.toLowerCase().startsWith("zh") ? simplifiedChinese : englishProposals;
}
