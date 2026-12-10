import type { Meta, StoryObj } from "@storybook/react-vite";
import { Avatar } from "../avatar";
import {
  BubbleAlertFilledIcon,
  CircleCheckFilledIcon,
  InviteFilledIcon,
  PeopleCircleFilledIcon,
  PeopleGroupFilledIcon,
} from "../icons";
import { InboxItem, inboxItemHover } from "./InboxItem";

const meta = {
  title: "App components/Inbox/Inbox Item",
  component: InboxItem,
  args: {
    avatar: <Avatar name="Sam Rivera" size="sm" />,
    badge: <InviteFilledIcon />,
    badgeTone: "orange",
    title: "Draft the launch tweet thread",
    subtitle: "New request from Sam Rivera",
    time: "10m",
    unread: true,
    className: inboxItemHover,
  },
  decorators: [
    (Story) => (
      <div className="w-[320px] bg-main-panel-bg p-md">
        <Story />
      </div>
    ),
  ],
} satisfies Meta<typeof InboxItem>;

export default meta;
type Story = StoryObj<typeof meta>;

export const Request: Story = {};

export const EveryKind: Story = {
  render: () => (
    <div className="flex flex-col gap-xxs">
      <InboxItem
        avatar={<Avatar name="Sam Rivera" size="sm" />}
        badge={<InviteFilledIcon />}
        badgeTone="orange"
        className={inboxItemHover}
        subtitle="New request from Sam Rivera"
        time="10m"
        title="Draft the launch tweet thread"
        unread
      />
      <InboxItem
        avatar={<Avatar name="Comma" size="sm" />}
        badge={<BubbleAlertFilledIcon />}
        badgeTone="warning"
        className={inboxItemHover}
        subtitle="Fixed and pushed; the cold start now reads the cache first."
        time="22m"
        title="Improve local-first sync loading"
        unread
      />
      <InboxItem
        avatar={<Avatar name="Priya Shah" size="sm" />}
        badge={<PeopleGroupFilledIcon />}
        badgeTone="brand"
        className={inboxItemHover}
        subtitle="Priya Shah invited you"
        time="2h"
        title="Plan the Q1 roadmap"
        unread
      />
      <InboxItem
        avatar={<Avatar name="Mia Chen" size="sm" />}
        badge={<CircleCheckFilledIcon />}
        badgeTone="success"
        className={inboxItemHover}
        subtitle="To Mia Chen · Completed"
        time="5h"
        title="Review the pricing page copy"
      />
      <InboxItem
        avatar={<Avatar name="Jordan Lee" size="sm" />}
        badge={<PeopleCircleFilledIcon />}
        badgeTone="success"
        className={inboxItemHover}
        subtitle="They took your invite link."
        time="2d"
        title="Jordan Lee joined your People"
      />
    </div>
  ),
};
