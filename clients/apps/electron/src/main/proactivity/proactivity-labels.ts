// The card's words. Main has no message catalog of its own for lane F yet, so English and Simplified Chinese are
// here; the host shows what it is given. Nothing here names a person or carries text from the screen. The Settings
// preview uses the same sentences and sample names, so the page and the desktop card read alike.
import type { HotFileSource } from "./hot-file-pool";

export interface ProactivityLabels {
  attach: string;
  copy: string;
  dismiss: string;
  /** Shown when the Attach button turned into Copy because a live check failed. */
  attachUnavailable: string;
  /**
   * The card's one-line reason, a natural sentence: where the file came from and when (T0-A), that it matches the
   * typed name (T0-B), or that it suits the message (T1).
   */
  reason(
    via: "T0-A" | "T0-B" | "T1",
    source: HotFileSource | undefined,
    ageMs: number
  ): string;
  source(source: HotFileSource | undefined): string;
  age(ms: number): string;
  sampleImageName: string;
  sampleFileName: string;
}

type Kind = "screenshot" | "download" | "copy" | "open" | "save";
function kindOf(source: HotFileSource | undefined): Kind {
  switch (source) {
    case "screenshot":
      return "screenshot";
    case "download_complete":
      return "download";
    case "clipboard_file_url":
      return "copy";
    case "ax_document":
      return "open";
    default:
      return "save";
  }
}

/** Whole minutes, at least 1, once a minute has passed; null for "just now". */
function minutes(ms: number) {
  return ms < 60_000 ? null : Math.max(1, Math.round(ms / 60_000));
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
  const [now, ago] = table[kindOf(source)];
  const n = minutes(ageMs);
  return n === null ? now : ago(n);
}

const english: ProactivityLabels = {
  attach: "Attach",
  copy: "Copy",
  dismiss: "Dismiss",
  attachUnavailable: "Changed — copy or drag in",
  reason: (via, source, ageMs) =>
    via === "T0-B"
      ? "Matches the name you typed"
      : via === "T1"
        ? "Suggested for this message"
        : sentence(englishSentences, source, ageMs),
  source: (source) => {
    switch (source) {
      case "screenshot":
        return "Screenshot";
      case "download_complete":
        return "Downloads";
      case "clipboard_file_url":
        return "Copied";
      case "comma_attachment":
        return "Comma";
      case "ax_document":
        return "Open document";
      default:
        return "Recent file";
    }
  },
  age: (ms) => {
    const seconds = Math.max(0, Math.round(ms / 1000));
    if (seconds < 60) return `${seconds}s ago`;
    const mins = Math.round(seconds / 60);
    if (mins < 60) return `${mins}m ago`;
    const hours = Math.round(mins / 60);
    if (hours < 48) return `${hours}h ago`;
    return `${Math.round(hours / 24)}d ago`;
  },
  sampleImageName: "Screenshot 2026-12-10 at 14.32.png",
  sampleFileName: "Q4 Review.pdf",
};

const chinese: ProactivityLabels = {
  attach: "附到输入框",
  copy: "复制文件",
  dismiss: "关闭",
  attachUnavailable: "内容已变，请复制或拖入",
  reason: (via, source, ageMs) =>
    via === "T0-B"
      ? "匹配你输入的文件名"
      : via === "T1"
        ? "适合这条消息"
        : sentence(chineseSentences, source, ageMs),
  source: (source) => {
    switch (source) {
      case "screenshot":
        return "截图";
      case "download_complete":
        return "下载";
      case "clipboard_file_url":
        return "已复制";
      case "comma_attachment":
        return "Comma";
      case "ax_document":
        return "已打开的文稿";
      default:
        return "最近的文件";
    }
  },
  age: (ms) => {
    const seconds = Math.max(0, Math.round(ms / 1000));
    if (seconds < 60) return `${seconds} 秒前`;
    const mins = Math.round(seconds / 60);
    if (mins < 60) return `${mins} 分钟前`;
    const hours = Math.round(mins / 60);
    if (hours < 48) return `${hours} 小时前`;
    return `${Math.round(hours / 24)} 天前`;
  },
  sampleImageName: "Screenshot 2026-12-10 at 14.32.png",
  sampleFileName: "Q4 复盘.pdf",
};

/** The labels for a Comma locale (`zh-CN`, `en`, …): Chinese for any `zh`, English otherwise. */
export function proactivityLabels(locale: string): ProactivityLabels {
  return locale.toLowerCase().startsWith("zh") ? chinese : english;
}
