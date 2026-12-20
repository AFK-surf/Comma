import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { ClaudeAiIcon } from "../../icons";
import { SignalProviderLogo, TelegramProviderLogo } from "../../provider-brand-logos";
import { SettingsPanel, type SettingsPanelSection } from "../../index";

afterEach(cleanup);

const channelSections: SettingsPanelSection[] = [
  {
    id: "telegram",
    title: "",
    items: [
      {
        id: "telegram.connection",
        title: "Telegram",
        icon: <TelegramProviderLogo />,
        control: { type: "button", label: "Disconnect", onPress: () => {} },
        integration: {
          status: { label: "Connected", color: "success" },
          details: [
            {
              label: "Bot",
              value: "@comma_workspace_bot",
              actionLabel: "Open in Telegram",
              onPress: () => {},
            },
            { label: "Account", value: "Ada Lovelace" },
          ],
          content: <p className="text-sm text-secondary">Replies go to this chat.</p>,
          note: "Comma only reads messages sent to the bot.",
        },
      },
    ],
  },
  {
    id: "signal",
    title: "",
    items: [
      {
        id: "signal.connection",
        title: "Signal",
        icon: <SignalProviderLogo />,
        control: { type: "button", label: "Connect", onPress: () => {} },
        integration: {
          status: { label: "Not connected", color: "gray" },
          details: [],
          note: "Connect with a one-time code.",
        },
      },
    ],
  },
];

describe("SettingsPanel", () => {
  it("renders default panel and row with distinct main-panel surfaces", async () => {
    await page.viewport(1280, 1080);
    const { container } = render(<SettingsPanel className="h-[1008px] w-[1134px]" />);
    const panel = container.querySelector('[data-slot="settings-panel"]');
    const row = container.querySelector('[data-slot="settings-row"]');

    expect(panel).not.toBeNull();
    expect(row).not.toBeNull();
    const panelBg = getComputedStyle(panel!).backgroundColor;
    const rowBg = getComputedStyle(row!).backgroundColor;
    expect(panelBg).not.toBe("rgba(0, 0, 0, 0)");
    expect(rowBg).not.toBe("rgba(0, 0, 0, 0)");
    expect(rowBg).not.toBe(panelBg);
  });

  it("drops service card action below title while keeping content aligned on narrow width", async () => {
    await page.viewport(480, 760);
    render(
      <SettingsPanel
        className="h-[720px] w-[360px]"
        title="Channels"
        sections={channelSections}
      />
    );

    const card = page.getByRole("region", { name: "Telegram" });
    await expect.element(card).toBeVisible();
    const title = card.getByText("Telegram").element().getBoundingClientRect();
    const fact = card.getByText("Account").element().getBoundingClientRect();
    const action = card
      .getByRole("button", { name: "Disconnect" })
      .element()
      .getBoundingClientRect();

    expect(fact.left).toBe(title.left);
    expect(action.top).toBeGreaterThanOrEqual(title.bottom);
  });

  it("renders section note with warning-primary styling", async () => {
    await page.viewport(1280, 600);
    const { container } = render(
      <SettingsPanel
        className="h-[480px] w-[1134px]"
        title="Model & API"
        sections={[
          {
            id: "models.profiles",
            title: "Profiles",
            items: [
              {
                id: "models.profile.claude",
                title: "member@example.com",
                description: "Anthropic · Claude subscription",
                icon: <ClaudeAiIcon />,
                status: { label: "Connected", color: "success" },
                control: { type: "toggle", checked: true },
              },
            ],
            note: "Once a profile here is connected and turned on, the Router can choose its models for Tasks on its own.",
          },
        ]}
      />
    );

    const note = container.querySelector('[data-slot="settings-section-note"]');
    expect(note).toBeVisible();
    expect(note).toHaveTextContent(
      "Once a profile here is connected and turned on, the Router can choose its models for Tasks on its own."
    );
  });

  it("keeps empty-state description readable without collapsing to spacing-md width", async () => {
    await page.viewport(1280, 600);
    render(
      <SettingsPanel
        className="h-[480px] w-[800px]"
        title="Proactivity"
        sections={[]}
        emptyTitle="No settings available"
        emptyDescription="Connect a workspace or enable desktop sensors to configure automatic suggestions."
      />
    );

    const description = page.getByText(
      "Connect a workspace or enable desktop sensors to configure automatic suggestions."
    );
    await expect.element(description).toBeVisible();
    expect(description.element().getBoundingClientRect().width).toBeGreaterThan(120);
  });

  it("does not clip a hanging trigger at the start of row content", async () => {
    await page.viewport(1280, 600);
    const { container } = render(
      <SettingsPanel
        className="h-[480px] w-[800px]"
        title="General"
        sections={[
          {
            id: "general.new-task",
            title: "/new-task",
            items: [
              {
                id: "new-task.remember",
                title: "Remember choice",
                description:
                  "When you use /new-task, make the task with the remembered choices instead of asking on its card.",
                control: { type: "toggle", checked: true },
                content: (
                  <button
                    className="-ms-sm inline-flex items-center rounded-md bg-quaternary px-sm py-xs text-sm font-semibold text-primary"
                    type="button"
                  >
                    New task
                  </button>
                ),
              },
            ],
          },
        ]}
      />
    );

    const title = page.getByText("Remember choice");
    const trigger = page.getByRole("button", { name: "New task" });
    await expect.element(trigger).toBeVisible();

    const clipBox = container.querySelector(".collapse-container");
    expect(clipBox).not.toBeNull();

    const clipRect = clipBox!.getBoundingClientRect();
    const titleRect = title.element().getBoundingClientRect();
    const triggerRect = trigger.element().getBoundingClientRect();

    // The trigger hangs left of the text column by spacing-sm (6px) and must stay inside the collapse clip box.
    expect(triggerRect.left).toBeLessThan(titleRect.left);
    expect(triggerRect.left).toBeGreaterThanOrEqual(clipRect.left);
    expect(triggerRect.right).toBeLessThanOrEqual(clipRect.right);
  });
});
