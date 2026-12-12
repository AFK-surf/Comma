import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import {
  AiInput,
  createAiInputRichValue,
  type AiInputMenuGroup,
  type AiInputRichValue,
} from "@comma/ui/components/ai-input";
import { Avatar } from "@comma/ui/components/avatar";
import { resolveProviderBrandLogo } from "@comma/ui/components/provider-brand-logos";
import { useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { slackMentionMenu } from "../slackMentionMenu";

afterEach(cleanup);

const SlackLogo = resolveProviderBrandLogo("slack");
const icon = SlackLogo ? <SlackLogo /> : null;
const channels = ["bug-reports", "bugs", "comma-bugs", "design", "general", "ios-bugs"];
const people = [
  ["Amy Li", "amy"],
  ["Ben Wu", "ben"],
  ["Bugsy Chen", "bugsy"],
] as const;

const menu = slackMentionMenu(
  {
    channels: channels.map((name, index) => ({
      id: `C${index}`,
      name,
      member: index < 3,
      teamId: "T1",
    })),
    people: people.map(([name, handle]) => ({
      id: `U-${handle}`,
      name,
      handle,
      avatarRef: null,
      teamId: "T1",
    })),
  },
  {
    channelsGroup: "Slack channels",
    dmsGroup: "Slack direct messages",
    channels: "Channels",
    dms: "Direct messages",
    wholeChannel: "Whole channel",
    channelMembers: "Members",
    search: "Search channels and people",
    empty: "No channels or people",
    noResults: "No results",
  },
  icon,
  (person) => <Avatar alt="" name={person.name} size="xs" />,
  { channelId: "C0", memberIds: ["U-amy", "U-bugsy"] }
);

const plugins: AiInputMenuGroup = {
  id: "plugins",
  label: "Plugins",
  items: [
    {
      id: "plugin:slack",
      label: "Slack",
      icon,
      tokenLabel: "Slack",
      plainText: "@slack",
      browse: menu.rowBrowse,
    },
  ],
};

function SlackMentionInput() {
  const [value, setValue] = useState<AiInputRichValue>(() =>
    createAiInputRichValue([])
  );
  return (
    <div className="flex min-h-96 items-end pb-xl" style={{ width: 640 }}>
      <AiInput
        menuRegistrations={[
          {
            id: "mentions",
            trigger: "@",
            label: "Mentions",
            maxItems: Number.POSITIVE_INFINITY,
            groups: [plugins, ...menu.groups],
          },
        ]}
        richValue={value}
        onRichValueChange={setValue}
      />
    </div>
  );
}

describe("SlackMentionMenu", () => {
  it("opens plugins, autocompletes channels/people, and navigates second and third levels", async () => {
    await page.viewport(960, 720);

    render(<SlackMentionInput />);
    const editor = page.getByRole("textbox");
    await userEvent.click(editor);
    await userEvent.type(editor, "@");
    await expect.element(page.getByRole("option", { name: "Slack" })).toBeVisible();

    cleanup();
    render(<SlackMentionInput />);
    await userEvent.type(page.getByRole("textbox"), "@bug");
    await expect
      .element(page.getByRole("option", { name: /bug-reports/ }))
      .toBeVisible();

    cleanup();
    render(<SlackMentionInput />);
    await userEvent.type(page.getByRole("textbox"), "@sla{ArrowRight}");
    await expect
      .element(page.getByRole("option", { name: /bug-reports/ }))
      .toBeVisible();

    await userEvent.keyboard("{ArrowRight}");
    await expect
      .element(page.getByRole("option", { name: "Whole channel" }))
      .toBeVisible();
  });
});
