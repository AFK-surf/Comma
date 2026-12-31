import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { initializeCommaI18n } from "@comma/i18n";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { ChatTaskPanel } from "../ChatTaskPanel";
import type { ChatAttentionCard } from "../useChatAttentionCards";
import type { ChatCreatedTask } from "../useChatCreatedTasks";

function makeCards(
  count: number,
  options: { dismissible?: boolean; expiresAt?: number | null; zh?: boolean } = {}
): ChatAttentionCard[] {
  const { dismissible = true, expiresAt = null, zh = true } = options;
  return Array.from({ length: count }, (_, i) => ({
    actionLabel: zh ? "去回答" : "Answer",
    dismissible,
    expiresAt: i === 0 ? expiresAt : null,
    id: `card-${i}`,
    kind: "question",
    kindLabel: zh ? "待回答" : "Question",
    messageId: `msg-${i}`,
    priority: 1,
    title: zh ? "需要我怎么跟进？" : "How should I follow up?",
    turnKey: `turn-${i}`,
  }));
}

function makeTask(
  id: string,
  statusBucket: "in_progress" | "needs_review",
  title?: string
): ChatCreatedTask {
  return {
    archiveVersion: undefined,
    conversationId: id,
    groupId: "grp_1",
    loopStop: undefined,
    messageId: `msg_${id}`,
    needsAttention: statusBucket === "needs_review",
    needsInput: false,
    statusBucket,
    title: title ?? (statusBucket === "in_progress" ? "Running task" : `Review ${id}`),
    turnKey: "msg_u1",
    version: 1,
  };
}

const noop = () => {};
const noopArchive = async () => {};

describe("ChatTaskPanel concentric dock alignment", () => {
  afterEach(() => {
    cleanup();
    document.documentElement.removeAttribute("dir");
    document.documentElement.removeAttribute("data-theme");
    document.documentElement.classList.remove("dark");
  });

  it("keeps equal top/bottom/right concentric insets, 6px control radius, 4px action gap, and 36px height parity with active pill", async () => {
    await page.viewport(960, 320);
    initializeCommaI18n(["zh-CN"]);
    document.documentElement.lang = "zh-CN";
    const { container } = render(
      <div style={{ width: 680, padding: 24 }}>
        <ChatTaskPanel
          attentionCards={makeCards(77, { dismissible: true, zh: true })}
          items={[makeTask("task-run-1", "in_progress", "检查对齐问题")]}
          onArchive={noopArchive}
          onDismiss={noop}
          onDismissCard={noop}
          onOpen={noop}
          onReveal={noop}
          onRevealCard={noop}
        />
      </div>
    );
    await document.fonts.ready;

    const focus = container.querySelector<HTMLElement>(".comma-chat-dock-focus")!;
    const actions = container.querySelector<HTMLElement>(
      ".comma-chat-dock-focus-actions"
    )!;
    const dismiss = container.querySelector<HTMLElement>(
      ".comma-chat-dock-focus-dismiss"
    )!;
    const cta = container.querySelector<HTMLElement>(".comma-chat-dock-cta")!;
    const more = container.querySelector<HTMLElement>(".comma-chat-dock-more-btn")!;
    const pill = container.querySelector<HTMLElement>(".comma-chat-dock-active-pill")!;

    const fr = focus.getBoundingClientRect();
    const dr = dismiss.getBoundingClientRect();
    const cr = cta.getBoundingClientRect();
    const mr = more.getBoundingClientRect();
    const pr = pill.getBoundingClientRect();

    expect(Math.abs(fr.height - pr.height)).toBeLessThanOrEqual(0.5);
    expect(Math.abs(fr.height - 36)).toBeLessThanOrEqual(0.5);

    const topInset = mr.top - fr.top;
    const botInset = fr.bottom - mr.bottom;
    const rightInset = fr.right - mr.right;
    expect(Math.abs(topInset - 6)).toBeLessThanOrEqual(0.5);
    expect(Math.abs(botInset - 6)).toBeLessThanOrEqual(0.5);
    expect(Math.abs(rightInset - topInset)).toBeLessThanOrEqual(0.6);

    expect(getComputedStyle(focus).borderTopLeftRadius).toBe("12px");
    expect(getComputedStyle(dismiss).borderTopLeftRadius).toBe("6px");
    expect(getComputedStyle(cta).borderTopLeftRadius).toBe("6px");
    expect(getComputedStyle(more).borderTopLeftRadius).toBe("6px");

    expect(getComputedStyle(actions).columnGap).toBe("4px");
    expect(Math.abs(cr.left - dr.right - 4)).toBeLessThanOrEqual(0.5);
    expect(Math.abs(mr.left - cr.right - 4)).toBeLessThanOrEqual(0.5);
  });

  it("preserves concentric trailing inset for single card (rest === 0), narrow <260px container, and RTL", async () => {
    await page.viewport(960, 320);
    initializeCommaI18n(["en"]);
    document.documentElement.lang = "en";

    const r1 = render(
      <div style={{ width: 520, padding: 16 }}>
        <ChatTaskPanel
          attentionCards={makeCards(1, { dismissible: true, zh: false })}
          items={[]}
          onArchive={noopArchive}
          onDismiss={noop}
          onDismissCard={noop}
          onOpen={noop}
          onReveal={noop}
          onRevealCard={noop}
        />
      </div>
    );
    await document.fonts.ready;
    const f1r = r1.container
      .querySelector<HTMLElement>(".comma-chat-dock-focus")!
      .getBoundingClientRect();
    const c1r = r1.container
      .querySelector<HTMLElement>(".comma-chat-dock-cta")!
      .getBoundingClientRect();
    expect(Math.abs(f1r.right - c1r.right - (c1r.top - f1r.top))).toBeLessThanOrEqual(
      0.6
    );
    cleanup();

    const r2 = render(
      <div style={{ width: 240, padding: 0 }}>
        <ChatTaskPanel
          attentionCards={makeCards(5, { dismissible: true, zh: false })}
          items={[]}
          onArchive={noopArchive}
          onDismiss={noop}
          onDismissCard={noop}
          onOpen={noop}
          onReveal={noop}
          onRevealCard={noop}
        />
      </div>
    );
    const d2 = r2.container.querySelector<HTMLElement>(
      ".comma-chat-dock-focus-dismiss"
    )!;
    const c2 = r2.container.querySelector<HTMLElement>(".comma-chat-dock-cta")!;
    const m2 = r2.container.querySelector<HTMLElement>(".comma-chat-dock-more-btn")!;
    expect(getComputedStyle(d2).display).toBe("none");
    expect(
      Math.abs(m2.getBoundingClientRect().left - c2.getBoundingClientRect().right - 4)
    ).toBeLessThanOrEqual(0.5);
    cleanup();

    document.documentElement.setAttribute("dir", "rtl");
    const r3 = render(
      <div style={{ width: 520, padding: 16 }}>
        <ChatTaskPanel
          attentionCards={makeCards(5, { dismissible: false, zh: false })}
          items={[]}
          onArchive={noopArchive}
          onDismiss={noop}
          onOpen={noop}
          onReveal={noop}
          onRevealCard={noop}
        />
      </div>
    );
    const f3r = r3.container
      .querySelector<HTMLElement>(".comma-chat-dock-focus")!
      .getBoundingClientRect();
    const m3r = r3.container
      .querySelector<HTMLElement>(".comma-chat-dock-more-btn")!
      .getBoundingClientRect();
    expect(Math.abs(m3r.left - f3r.left - (m3r.top - f3r.top))).toBeLessThanOrEqual(
      0.6
    );
  });

  it("aligns multi-task and single-task FocusTaskBubble trailing insets", async () => {
    await page.viewport(960, 320);
    initializeCommaI18n(["en"]);
    document.documentElement.lang = "en";

    const r = render(
      <div style={{ width: 560, padding: 16 }}>
        <ChatTaskPanel
          attentionCards={[]}
          items={[
            makeTask("task-r-1", "needs_review"),
            makeTask("task-r-2", "needs_review"),
            makeTask("task-r-3", "needs_review"),
          ]}
          onArchive={noopArchive}
          onDismiss={noop}
          onOpen={noop}
          onReveal={noop}
        />
      </div>
    );
    const fr = r.container
      .querySelector<HTMLElement>(".comma-chat-dock-focus")!
      .getBoundingClientRect();
    const mr = r.container
      .querySelector<HTMLElement>(".comma-chat-dock-more-btn")!
      .getBoundingClientRect();
    expect(Math.abs(fr.right - mr.right - (mr.top - fr.top))).toBeLessThanOrEqual(0.6);
    cleanup();

    const rSingle = render(
      <div style={{ width: 560, padding: 16 }}>
        <ChatTaskPanel
          attentionCards={[]}
          items={[makeTask("task-r-1", "needs_review")]}
          onArchive={noopArchive}
          onDismiss={noop}
          onOpen={noop}
          onReveal={noop}
        />
      </div>
    );
    const singleActions = rSingle.container.querySelector<HTMLElement>(
      ".comma-chat-dock-single-actions"
    )!;
    const focusSingle = rSingle.container.querySelector<HTMLElement>(
      ".comma-chat-dock-focus"
    )!;
    const bw = parseFloat(getComputedStyle(focusSingle).borderRightWidth);
    const pe = parseFloat(getComputedStyle(singleActions).paddingRight);
    expect(Math.abs(pe + bw - 6)).toBeLessThanOrEqual(0.6);
  });
});
