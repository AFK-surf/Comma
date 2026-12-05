import "@comma/ui/styles.css";
import "@comma/app/styles.css";

import type { TeamAdminMemberPage } from "@comma/core-client";
import { CommaI18nProvider, useCommaMessages } from "@comma/i18n/react";
import { cleanup, render, screen } from "@comma/test-utils/render";
import { afterEach, describe, expect, it, vi } from "vitest";
import { commands, page, userEvent } from "vitest/browser";
import { TeamMembersDirectory } from "../TeamMembersDirectory";

const memberPage: TeamAdminMemberPage = {
  view: "admin",
  members: [
    {
      bft_user_id: "u_ada",
      name: "Ada",
      email: "ada@example.com",
      role: "admin",
      joined_at: "2026-10-15T00:00:00Z",
      is_self: false,
      binding: {
        binding_id: "bnd_ada",
        binding_status: "active",
        binding_version: 1,
        comma_email: "ada@example.com",
        team_workspace_id: "ws_team",
      },
      usage: {
        monthly_used_credits: 0,
        cap_credits: 80_000_000,
        cap_is_custom: false,
        remaining_credits: 80_000_000,
      },
    },
  ],
  total: 1,
  limit: 20,
  offset: 0,
  next_offset: null,
  query: null,
};

function DirectoryHost({ width = 640 }: { width?: number }) {
  const m = useCommaMessages();
  return (
    <div
      className="@container/members bg-main-panel-bg px-xl py-lg"
      style={{ width: `${width}px` }}
    >
      <TeamMembersDirectory
        adminView
        locale="en"
        m={m}
        managerRole="owner"
        onAction={vi.fn()}
        onPageChange={vi.fn()}
        page={memberPage}
      />
    </div>
  );
}

/** Paint a CSS background color over an opaque surface on a 1px canvas to measure rendered luminance. */
function renderedLuminance(surfaceCss: string, overlayCss: string): number {
  const canvas = document.createElement("canvas");
  canvas.width = 1;
  canvas.height = 1;
  const ctx = canvas.getContext("2d")!;
  ctx.fillStyle = surfaceCss;
  ctx.fillRect(0, 0, 1, 1);
  ctx.fillStyle = overlayCss;
  ctx.fillRect(0, 0, 1, 1);
  const [r = 0, g = 0, b = 0] = ctx.getImageData(0, 0, 1, 1).data;
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

afterEach(async () => {
  await commands.mouseLeaveFrame();
  cleanup();
  document.documentElement.classList.remove("dark");
  document.documentElement.style.fontSize = "";
});

describe("TeamMembersDirectory row overflow trigger", () => {
  it("keeps the ··· hover target compact, inset from the row edge, and contrasted against the hovered row", async () => {
    await page.viewport(960, 640);
    render(
      <CommaI18nProvider locale="en">
        <DirectoryHost />
      </CommaI18nProvider>
    );

    const trigger = screen.getByRole("button", { name: "Actions for Ada" });
    await expect.element(page.elementLocator(trigger)).toBeVisible();
    const row = trigger.closest("tr")!;
    const cell = trigger.closest("td")!;

    for (const rootFontSize of [14.4, 16, 17.6]) {
      document.documentElement.style.fontSize = `${rootFontSize}px`;
      const rowRect = row.getBoundingClientRect();
      const btnRect = trigger.getBoundingClientRect();
      expect(btnRect.width).toBeCloseTo(28, 1);
      expect(btnRect.height).toBeCloseTo(28, 1);
      // Inset from the row's right edge rather than flush against its border.
      expect(rowRect.right - btnRect.right).toBeCloseTo(12, 1);
      // Centered vertically inside the row.
      expect(btnRect.top - rowRect.top).toBeCloseTo(rowRect.bottom - btnRect.bottom, 1);
    }
    document.documentElement.style.fontSize = "";

    for (const dark of [false, true]) {
      document.documentElement.classList.toggle("dark", dark);
      await userEvent.hover(trigger);
      // Measure the settled hover color independently of browser frame timing.
      for (const animation of trigger.getAnimations()) {
        if (
          animation instanceof CSSTransition &&
          animation.transitionProperty === "background-color"
        ) {
          animation.finish();
        }
      }
      const rowBg = getComputedStyle(cell).backgroundColor;
      const btnBg = getComputedStyle(trigger).backgroundColor;
      const rowLum = renderedLuminance(rowBg, "transparent");
      const btnLum = renderedLuminance(rowBg, btnBg);
      // Light mode darkens over the hovered row; dark mode lightens over it.
      expect(dark ? btnLum - rowLum : rowLum - btnLum).toBeGreaterThanOrEqual(12);
    }
  });

  it("stays inside the row at narrow container widths", async () => {
    await page.viewport(960, 640);
    render(
      <CommaI18nProvider locale="en">
        <DirectoryHost width={390} />
      </CommaI18nProvider>
    );

    const trigger = screen.getByRole("button", { name: "Actions for Ada" });
    await expect.element(page.elementLocator(trigger)).toBeVisible();
    const cellRect = trigger.closest("td")!.getBoundingClientRect();
    const btnRect = trigger.getBoundingClientRect();
    expect(btnRect.width).toBeCloseTo(28, 1);
    expect(cellRect.right - btnRect.right).toBeCloseTo(12, 1);
    expect(btnRect.left).toBeGreaterThanOrEqual(cellRect.left);
  });
});
