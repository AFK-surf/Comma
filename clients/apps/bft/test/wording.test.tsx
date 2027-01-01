import { cleanup, render, screen, within } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { busyActionLabel, ConfirmDialog } from "../src/dialogs";
import { messagesFor } from "../src/messages";

afterEach(cleanup);

function collectStrings(node: unknown, path: string, out: [string, string][]) {
  if (typeof node === "string") {
    out.push([path, node]);
    return;
  }
  if (Array.isArray(node)) {
    node.forEach((item, index) => collectStrings(item, `${path}[${index}]`, out));
    return;
  }
  if (node && typeof node === "object") {
    for (const [key, value] of Object.entries(node)) {
      collectStrings(value, path ? `${path}.${key}` : key, out);
    }
  }
}

describe("BFT wording catalog invariants", () => {
  const en = messagesFor("en");
  const zh = messagesFor("zh_Hans");

  it("contains no ASCII triple-dot ellipses or (s) pseudo-plurals in string leaves", () => {
    for (const [localeName, catalog] of [
      ["en", en],
      ["zh_Hans", zh],
    ] as const) {
      const leaves: [string, string][] = [];
      collectStrings(catalog, localeName, leaves);
      expect(leaves.length).toBeGreaterThan(500);

      const asciiEllipsis = leaves.filter(([, v]) => v.includes("..."));
      const pseudoPlural = leaves.filter(([, v]) => v.includes("(s)"));
      expect(asciiEllipsis).toEqual([]);
      expect(pseudoPlural).toEqual([]);
    }
  });

  it("uses Simplified Chinese curly quotes, full-width commas, and unified workspace terms", () => {
    const leaves: [string, string][] = [];
    collectStrings(zh, "zh_Hans", leaves);

    const cornerQuotes = leaves.filter(([, v]) => /[「」]/.test(v));
    const halfWidthCjkComma = leaves.filter(([, v]) =>
      /[\u4e00-\u9fff”」）],\s*|,\s*[\u4e00-\u9fff“（]/.test(v)
    );
    const oldWorkspaceTerms = leaves.filter(([, v]) =>
      /(工作空间|工位|团队空间|Team\s*空间|公司空间|个人空间|空间额度)/.test(v)
    );
    const brokenInviteOrRequest = leaves.filter(([, v]) => /申(?!请)|邀(?!请)/.test(v));

    const enLeaves: [string, string][] = [];
    const zhLeaves: [string, string][] = [];
    collectStrings(en, "", enLeaves);
    collectStrings(zh, "", zhLeaves);
    const zhByPath = new Map(zhLeaves);
    const workspaceAsKongjian = enLeaves.filter(([path, enVal]) => {
      const zhVal = zhByPath.get(path);
      return (
        typeof zhVal === "string" &&
        (path.toLowerCase().includes("workspace") || /\bworkspaces?\b/i.test(enVal)) &&
        zhVal.includes("空间")
      );
    });

    expect(cornerQuotes).toEqual([]);
    expect(halfWidthCjkComma).toEqual([]);
    expect(oldWorkspaceTerms).toEqual([]);
    expect(brokenInviteOrRequest).toEqual([]);
    expect(workspaceAsKongjian).toEqual([]);
    expect(zh.members.columnWorkspaceCredits).toBe("工作区额度");
  });

  it("uses Intl.PluralRules for English singular and plural counts", () => {
    expect(en.billing.seatCount(1)).toBe("1 seat");
    expect(en.billing.seatCount(2)).toBe("2 seats");
    expect(en.teamOnboarding.channelMembersCount(1)).toBe("1 member");
    expect(en.teamOnboarding.channelMembersCount(3)).toBe("3 members");
    expect(en.teamOnboarding.doneTitleCount(1)).toBe("Joined 1 channel");
    expect(en.teamOnboarding.doneTitleCount(4)).toBe("Joined 4 channels");
    expect(en.teamOnboarding.brokenScopesTitle(1)).toBe("1 required scope missing");
    expect(en.teamOnboarding.brokenScopesTitle(2)).toBe("2 required scopes missing");
  });

  it("uses specific action labels and safe empty fallbacks", () => {
    expect(en.billing.viewDetails).toBe("Manage seats and invoices");
    expect(zh.billing.viewDetails).toBe("管理席位与账单");
    expect(en.larkTriage.confirmOffTitle("Acme Feishu")).toBe(
      "Turn off group triage for “Acme Feishu”?"
    );
    expect(zh.larkTriage.confirmOffTitle("Acme 飞书")).toBe(
      "关闭“Acme 飞书”的群聊分诊？"
    );
    expect(en.larkTriage.keepOn).toBe("Keep triage on");
    expect(zh.larkTriage.keepOn).toBe("保持开启");
    expect(en.members.removeBody("Ada", "")).toBe(
      "Ada will lose access to this organization."
    );
    expect(en.members.removeBody("Ada", "Acme")).toBe("Ada will lose access to Acme.");
    expect(zh.members.removeBody("Ada", "")).toBe("Ada 将失去对当前组织的访问权限。");
    expect(zh.members.removeBody("Ada", "Acme")).toBe("Ada 将失去对 Acme 的访问权限。");
    expect(en.taskDetail.deleteScheduleTitle("Refund above the limit")).toBe(
      "Delete schedule for “Refund above the limit”?"
    );
    expect(en.taskDetail.deleteScheduleTitle("  ")).toBe("Delete schedule?");
    expect(zh.taskDetail.deleteScheduleTitle("退款审批")).toBe(
      "删除“退款审批”的定时计划？"
    );
    expect(zh.taskDetail.deleteScheduleTitle("")).toBe("删除定时计划？");
    expect(en.alwaysOn.confirmReleaseTitle("Team Workspace")).toBe(
      "Release always-on for “Team Workspace”?"
    );
    expect(en.alwaysOn.confirmReleaseTitle("  ")).toBe("Release always-on?");
    expect(zh.alwaysOn.confirmReleaseTitle("团队工作区")).toBe(
      "释放“团队工作区”的常驻沙箱？"
    );
    expect(zh.alwaysOn.confirmReleaseTitle("")).toBe("释放常驻沙箱？");
    expect(en.settings.general.governanceKeepOn).toBe("Keep governance on");
    expect(en.settings.general.governanceOffConfirm).toBe("Turn off governance");
    expect(en.settings.general.memberImPolicyRequireDirectoryEmailConfirmCancel).toBe(
      "Keep current policy"
    );
    expect(en.settings.general.memberImPolicyRequireDirectoryEmailConfirmAction).toBe(
      "Turn on email check"
    );
    expect(zh.members.revokeInviteBody("Ada")).toContain("尚未接受的邀请");
    expect(zh.settings.general.governanceOffBody).toContain("待审批的申请");
  });
});

describe("ConfirmDialog action-preserving busy labels and custom cancel labels", () => {
  it("derives verb-preserving busy labels for English, Chinese, and fallback verbs", () => {
    expect(busyActionLabel("Remove member")).toBe("Removing member…");
    expect(busyActionLabel("Turn off triage")).toBe("Turning off triage…");
    expect(busyActionLabel("Withdraw invitation")).toBe("Withdrawing invitation…");
    expect(busyActionLabel("Delete skill")).toBe("Deleting skill…");
    expect(busyActionLabel("移除成员")).toBe("正在移除成员…");
    expect(busyActionLabel("关闭分诊")).toBe("正在关闭分诊…");
    expect(busyActionLabel("Publish snapshot")).toBe("Publish snapshot…");
  });

  it("renders custom cancelLabel and preserves confirm verb while busy", () => {
    render(
      <ConfirmDialog
        busy
        cancelLabel="Keep triage on"
        confirmLabel="Turn off triage"
        description="The Agent Swarm stops reading group chats."
        destructive
        error={undefined}
        onClose={vi.fn()}
        onConfirm={vi.fn()}
        title="Turn off group triage for “Acme Feishu”?"
      />
    );

    const dialog = screen.getByRole("dialog", {
      name: "Turn off group triage for “Acme Feishu”?",
    });
    expect(
      within(dialog).getByRole("button", { name: "Keep triage on" })
    ).toBeDisabled();
    expect(
      within(dialog).getByRole("button", { name: "Turning off triage…" })
    ).toBeDisabled();
    expect(within(dialog).queryByRole("button", { name: /Working/ })).toBeNull();
  });
});
