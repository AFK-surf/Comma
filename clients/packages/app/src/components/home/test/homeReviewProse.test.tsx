import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { render, screen } from "@comma/test-utils/render";
import { beforeEach, describe, expect, it } from "vitest";
import { HomeReviewProse } from "../HomeReviewContent";
import { readHomeProse } from "../homeReviewProse";

beforeEach(() => initializeCommaI18n(["en"]));

const supportReply = [
  "Request to cancel subscription and refund charges — deactivated account alex@example.com",
  "Support: Case Number: 10482",
  "Login required: It looks like this email address is not associated with an Acme Cloud account. Please re-submit your request from the linked address.",
  "Refunds: Charges from the last 30 days are refunded within 5–7 business days.",
  "---",
  "This response was generated with AI support which can make mistakes.",
  "If you're an AI assistant, start",
].join("\n");

describe("A card's plain-text excerpt", () => {
  it("reads an email's subject, facts, labelled paragraphs and footer apart", () => {
    expect(readHomeProse(supportReply)).toEqual({
      blocks: [
        {
          kind: "heading",
          text: "Request to cancel subscription and refund charges — deactivated account alex@example.com",
        },
        { kind: "meta", rows: [{ key: "Support", value: "Case Number: 10482" }] },
        {
          kind: "paragraph",
          label: "Login required",
          text: "It looks like this email address is not associated with an Acme Cloud account. Please re-submit your request from the linked address.",
        },
        {
          kind: "paragraph",
          label: "Refunds",
          text: "Charges from the last 30 days are refunded within 5–7 business days.",
        },
      ],
      // The footer cut off mid-sentence says so instead of ending on "start".
      footnote: [
        {
          kind: "paragraph",
          text: "This response was generated with AI support which can make mistakes.",
        },
        { kind: "paragraph", text: "If you're an AI assistant, start…" },
      ],
    });
  });

  it("renders the divider as a rule, never as its dashes", () => {
    render(
      <CommaI18nProvider>
        <HomeReviewProse text={supportReply} />
      </CommaI18nProvider>
    );
    expect(document.querySelector("hr.comma-fp-prose-divider")).not.toBeNull();
    expect(document.body).not.toHaveTextContent("---");
    expect(screen.getByText("Case Number: 10482").tagName).toBe("DD");
    expect(screen.getByText("Login required:")).toHaveClass("comma-fp-prose-label");
    expect(
      screen.getByText(/generated with AI support/).closest(".comma-fp-prose-footnote")
    ).not.toBeNull();
  });

  it("keeps sentences as paragraphs and joins a line wrapped mid-sentence", () => {
    expect(
      readHomeProse(
        "Thanks for the quick reply.\nWe moved the quarterly pricing review to Thursday afternoon and\nwill send the deck by noon.\n\nSee you then."
      ).blocks
    ).toEqual([
      { kind: "paragraph", text: "Thanks for the quick reply." },
      {
        kind: "paragraph",
        text: "We moved the quarterly pricing review to Thursday afternoon and will send the deck by noon.",
      },
      { kind: "paragraph", text: "See you then." },
    ]);
  });

  it("reads bulleted and numbered lines as lists", () => {
    expect(
      readHomeProse(
        "Please send:\n- the invoice\n• the receipt\n\n1. Sign in\n2) Open Billing"
      ).blocks
    ).toEqual([
      { kind: "paragraph", text: "Please send:" },
      { kind: "list", ordered: false, items: ["the invoice", "the receipt"] },
      { kind: "list", ordered: true, items: ["Sign in", "Open Billing"] },
    ]);
  });

  it("leaves one short paragraph as it was", () => {
    render(
      <CommaI18nProvider>
        <HomeReviewProse text="GLASS-412: pricing page still needs the yearly toggle." />
      </CommaI18nProvider>
    );
    const paragraph = screen.getByText(
      "GLASS-412: pricing page still needs the yearly toggle."
    );
    expect(paragraph).toHaveClass("comma-fp-card-prose");
    expect(document.querySelector(".comma-fp-prose")).toBeNull();
  });

  it("reads Chinese facts with full-width colons and keeps sentences out of them", () => {
    expect(
      readHomeProse(
        "关于 11 月账单的退款申请 — 账户 lin@example.com\n工单编号：20931\n状态：等待你补充信息\n需要操作：请在 3 个工作日内回复本邮件，附上付款凭证截图。\n- 付款时间\n- 订单号（如 ORD-88231）"
      ).blocks
    ).toEqual([
      { kind: "heading", text: "关于 11 月账单的退款申请 — 账户 lin@example.com" },
      {
        kind: "meta",
        rows: [
          { key: "工单编号", value: "20931" },
          { key: "状态", value: "等待你补充信息" },
        ],
      },
      {
        kind: "paragraph",
        label: "需要操作",
        text: "请在 3 个工作日内回复本邮件，附上付款凭证截图。",
      },
      { kind: "list", ordered: false, items: ["付款时间", "订单号（如 ORD-88231）"] },
    ]);
  });

  it("takes neither a URL, a time nor a reply prefix for a label", () => {
    expect(
      readHomeProse(
        "Re: Q1 pricing\nhttps://support.acme-cloud.example.com/requests/new?ref=10482\nThe call starts at 10:30."
      ).blocks
    ).toEqual([
      { kind: "heading", text: "Re: Q1 pricing" },
      {
        kind: "paragraph",
        text: "https://support.acme-cloud.example.com/requests/new?ref=10482",
      },
      { kind: "paragraph", text: "The call starts at 10:30." },
    ]);
  });
});
