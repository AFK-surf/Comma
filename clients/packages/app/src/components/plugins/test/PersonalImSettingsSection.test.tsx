import type { PersonalImSendAudit, PersonalImSettings } from "@comma/core-client";
import { act, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { PersonalImSettingsSection } from "../PersonalImSettingsSection";
import { PluginPersonalSources } from "../PluginPersonalSources";

describe("PluginPersonalSources 4A account identity badge", () => {
  const baseSources = {
    error: undefined,
    confirmation: undefined,
    pending: undefined,
    retry: vi.fn(),
    prepare: vi.fn(),
    confirm: vi.fn(),
    remove: vi.fn(),
    cancel: vi.fn(),
  };

  it("renders verified directory email badge for device_directory_email", () => {
    const core = createScriptedCore();
    render(
      <PluginPersonalSources
        onReauthorize={vi.fn()}
        personalSources={{
          ...baseSources,
          sources: [
            {
              connectionId: "feishu-member",
              toolkit: "feishu",
              kind: "managed_oauth",
              state: "ready",
              candidates: [],
              account: {
                name: "Lin Chen",
                openId: "ou_lin_verified",
                verificationMethod: "device_directory_email",
                workspaceName: "Acme Team",
              },
            },
          ],
        }}
        plugin={{ name: "Feishu", brand: "feishu" }}
        reauthorizingConnectionId={undefined}
      />,
      { wrapper: ({ children }) => core.wrap(children) }
    );

    expect(screen.getByText("Lin Chen")).toBeVisible();
    expect(screen.queryByText("ou_lin_verified")).toBeNull();
    expect(screen.getByTestId("plugin-source-account-identity")).toHaveAttribute(
      "title",
      "ou_lin_verified"
    );
    expect(screen.getByText("Verified")).toBeVisible();
    expect(screen.getByText("Acme Team")).toBeVisible();
  });

  it("renders browser login warning badge for browser_oauth", () => {
    const core = createScriptedCore();
    render(
      <PluginPersonalSources
        onReauthorize={vi.fn()}
        personalSources={{
          ...baseSources,
          sources: [
            {
              connectionId: "lark-member",
              toolkit: "lark",
              kind: "managed_oauth",
              state: "ready",
              candidates: [],
              account: {
                name: "Alex Wu",
                openId: "ou_alex_browser",
                verificationMethod: "browser_oauth",
                workspaceName: "Acme Global",
              },
            },
          ],
        }}
        plugin={{ name: "Lark", brand: "lark" }}
        reauthorizingConnectionId={undefined}
      />,
      { wrapper: ({ children }) => core.wrap(children) }
    );

    expect(screen.getByText("Alex Wu")).toBeVisible();
    expect(screen.getByText("Acme Global")).toBeVisible();
    expect(screen.getByText("Unverified login")).toBeVisible();
    expect(screen.getByText("ou_alex_browser")).toBeVisible();
  });

  it("keeps legacy connections with null verificationMethod neutral without warning badge", () => {
    const core = createScriptedCore();
    render(
      <PluginPersonalSources
        onReauthorize={vi.fn()}
        personalSources={{
          ...baseSources,
          sources: [
            {
              connectionId: "feishu-member",
              toolkit: "feishu",
              kind: "managed_oauth",
              state: "ready",
              candidates: [],
              account: {
                name: "Morgan Li",
                openId: "ou_legacy_01",
                verificationMethod: null,
                workspaceName: "Acme Team",
              },
            },
          ],
        }}
        plugin={{ name: "Feishu", brand: "feishu" }}
        reauthorizingConnectionId={undefined}
      />,
      { wrapper: ({ children }) => core.wrap(children) }
    );

    expect(screen.getByText("Morgan Li")).toBeVisible();
    expect(screen.getByText("Acme Team")).toBeVisible();
    expect(screen.queryByText("ou_legacy_01")).toBeNull();
    expect(screen.getByTestId("plugin-source-account-identity")).toHaveAttribute(
      "title",
      "ou_legacy_01"
    );
    expect(screen.queryByText("Unverified login")).toBeNull();
    expect(screen.queryByText("Verified")).toBeNull();
  });
});

describe("PersonalImSettingsSection", () => {
  const sampleSettings: PersonalImSettings = {
    attributionSuffixEnabled: false,
    orgAttributionSuffixForced: true,
    orgPolicyUnavailable: false,
    effectiveAttributionSuffix: true,
    attributionLocale: "zh_Hans",
    trustedTargets: [
      {
        provider: "feishu",
        targetType: "chat_id",
        targetId: "oc_team_1",
        label: "Core Team",
        addedAt: "2026-12-14T10:00:00Z",
      },
      {
        provider: "lark",
        targetType: "chat_id",
        targetId: "oc_lark_other",
        label: "Lark Ops",
        addedAt: "2026-12-14T10:00:00Z",
      },
    ],
  };

  const sampleAudits: PersonalImSendAudit[] = [
    {
      id: "aud-1",
      provider: "feishu",
      senderOpenId: "ou_lin_01",
      targetType: "chat_id",
      targetId: "oc_team_1",
      replyToMessageId: null,
      contentSha256: "a".repeat(64),
      attributionApplied: true,
      approvalMode: "card",
      requestId: "cap-1",
      status: "sent",
      providerMessageId: "om_1",
      errorCode: null,
      insertedAt: "2026-12-14T10:30:00Z",
    },
    {
      id: "aud-2",
      provider: "feishu",
      senderOpenId: "ou_lin_01",
      targetType: "chat_id",
      targetId: "oc_team_2",
      replyToMessageId: null,
      contentSha256: "b".repeat(64),
      attributionApplied: false,
      approvalMode: "allowlist",
      requestId: null,
      status: "sent",
      providerMessageId: "om_2",
      errorCode: null,
      insertedAt: "2026-12-14T10:35:00Z",
    },
  ];

  it("renders org-enforced attribution lock, trusted targets, audits, and calls atomic removeTrustedTarget", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "personalIm.getSettings") return sampleSettings;
        if (name === "personalIm.listAudits") return sampleAudits;
        if (name === "personalIm.removeTrustedTarget") {
          return {
            ...sampleSettings,
            trustedTargets: [sampleSettings.trustedTargets[1]!],
          };
        }
        return null;
      },
    });

    render(<PersonalImSettingsSection groupId="grp-1" provider="feishu" />, {
      wrapper: ({ children }) => core.wrap(children),
    });

    expect(await screen.findByTestId("personal-im-settings-section")).toBeVisible();
    const toggle = screen.getByRole("switch", { name: /Append source attribution/ });
    expect(toggle).toBeChecked();
    expect(toggle).toBeDisabled();
    expect(
      screen.getByText("Enforced by your organization administrator.")
    ).toBeVisible();
    expect(screen.getByRole("button", { name: "— 经 Comma 发送" })).toBeVisible();
    expect(screen.getByRole("button", { name: "— Sent via Comma" })).toBeVisible();

    expect(screen.getByText("Core Team")).toHaveAttribute(
      "title",
      "Group chat (oc_team_1)"
    );
    expect(screen.queryByText("Lark Ops")).toBeNull();
    expect(screen.getAllByText("Sent")).toHaveLength(2);
    expect(screen.getByText("Auto")).toBeVisible();
    expect(screen.queryByText("Confirmed")).toBeNull();
    expect(screen.queryByText("With tag")).toBeNull();

    await user.click(screen.getByRole("button", { name: "Remove" }));
    expect(core.sentTo("personalIm.removeTrustedTarget")).toEqual([
      {
        group: "grp-1",
        provider: "feishu",
        targetType: "chat_id",
        targetId: "oc_team_1",
      },
    ]);
  });

  it("hides attribution language picker when effectiveAttributionSuffix is false", async () => {
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "personalIm.getSettings") {
          return {
            ...sampleSettings,
            orgAttributionSuffixForced: false,
            effectiveAttributionSuffix: false,
          };
        }
        if (name === "personalIm.listAudits") return [];
        return null;
      },
    });

    render(<PersonalImSettingsSection groupId="grp-1" provider="feishu" />, {
      wrapper: ({ children }) => core.wrap(children),
    });

    expect(await screen.findByTestId("personal-im-settings-section")).toBeVisible();
    expect(screen.queryByText("Attribution language")).toBeNull();
  });

  it("shows fail-closed org policy unavailable hint when orgPolicyUnavailable is true", async () => {
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "personalIm.getSettings") {
          return { ...sampleSettings, orgPolicyUnavailable: true };
        }
        if (name === "personalIm.listAudits") return [];
        return null;
      },
    });

    render(<PersonalImSettingsSection groupId="grp-1" provider="feishu" />, {
      wrapper: ({ children }) => core.wrap(children),
    });

    expect(await screen.findByTestId("personal-im-settings-section")).toBeVisible();
    expect(
      screen.getByText(
        "Organization policy is temporarily unreachable; attribution is enforced by default for safety."
      )
    ).toBeVisible();
  });

  it("hides silently on forbidden error and shows retryable alert on transient error", async () => {
    const forbiddenCore = createScriptedCore({
      calls: (name) => {
        if (name === "personalIm.getSettings" || name === "personalIm.listAudits") {
          throw new Error("forbidden");
        }
        return null;
      },
    });

    const { unmount } = render(
      <PersonalImSettingsSection groupId="grp-shared" provider="feishu" />,
      { wrapper: ({ children }) => forbiddenCore.wrap(children) }
    );

    await act(async () => {
      await Promise.resolve();
    });
    expect(screen.queryByTestId("personal-im-settings-section")).toBeNull();
    expect(screen.queryByRole("alert")).toBeNull();
    unmount();

    const transientCore = createScriptedCore({
      calls: (name) => {
        if (name === "personalIm.getSettings") {
          throw new Error("temporarily_unavailable");
        }
        return [];
      },
    });

    render(<PersonalImSettingsSection groupId="grp-1" provider="feishu" />, {
      wrapper: ({ children }) => transientCore.wrap(children),
    });

    expect(await screen.findByRole("alert")).toHaveTextContent(
      "Could not load personal messaging settings."
    );
    expect(screen.getByRole("button", { name: "Retry" })).toBeVisible();
  });

  it("filters trusted targets and send audits for Slack provider and removes Slack trusted target", async () => {
    const user = userEvent.setup();
    const slackSettings: PersonalImSettings = {
      attributionSuffixEnabled: true,
      orgAttributionSuffixForced: false,
      orgPolicyUnavailable: false,
      effectiveAttributionSuffix: true,
      attributionLocale: "zh_Hans",
      trustedTargets: [
        {
          provider: "slack",
          targetType: "chat_id",
          targetId: "C0TEST123",
          label: "#engineering",
          addedAt: "2026-12-14T10:00:00Z",
        },
        {
          provider: "feishu",
          targetType: "chat_id",
          targetId: "oc_team_1",
          label: "Core Team",
          addedAt: "2026-12-14T09:00:00Z",
        },
      ],
    };
    const slackAudits: PersonalImSendAudit[] = [
      {
        id: "audit-slack-1",
        provider: "slack",
        senderOpenId: "U0TEST123",
        targetType: "chat_id",
        targetId: "C0TEST123",
        replyToMessageId: null,
        contentSha256: "aaa",
        attributionApplied: true,
        approvalMode: "card",
        requestId: "req-slack-1",
        status: "sent",
        providerMessageId: "1734160000.000100",
        errorCode: null,
        insertedAt: "2026-12-14T10:05:00Z",
      },
    ];
    const core = createScriptedCore({
      calls: (name) => {
        if (name === "personalIm.getSettings") return slackSettings;
        if (name === "personalIm.listAudits") return slackAudits;
        if (name === "personalIm.removeTrustedTarget") {
          return {
            ...slackSettings,
            trustedTargets: [slackSettings.trustedTargets[1]!],
          };
        }
        return null;
      },
    });

    render(<PersonalImSettingsSection groupId="grp-1" provider="slack" />, {
      wrapper: ({ children }) => core.wrap(children),
    });

    expect(await screen.findByTestId("personal-im-settings-section")).toBeVisible();
    expect(screen.getByText("#engineering")).toHaveAttribute(
      "title",
      "Group chat (C0TEST123)"
    );
    expect(screen.queryByText("Core Team")).toBeNull();
    expect(screen.getByText("C0TEST123")).toBeVisible();

    await user.click(screen.getByRole("button", { name: "Remove" }));
    expect(core.sentTo("personalIm.removeTrustedTarget")).toEqual([
      {
        group: "grp-1",
        provider: "slack",
        targetType: "chat_id",
        targetId: "C0TEST123",
      },
    ]);
  });
});
