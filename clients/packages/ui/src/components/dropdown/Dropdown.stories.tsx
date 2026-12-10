import type { Meta, StoryObj } from "@storybook/react-vite";
import { useState } from "react";
import { Dropdown } from "../index";

const dropdownItems = [
  { id: "1", label: "Option one" },
  { id: "2", label: "Option two" },
  { id: "3", label: "Option three" },
];

const languageItems = [
  { id: "system", label: "Auto detect" },
  { id: "en", label: "English" },
  { id: "zh-CN", label: "Simplified Chinese" },
];

const edgeItems = [
  { id: "smaller", label: "Smaller" },
  { id: "small", label: "Small" },
  { id: "default", label: "Default" },
  { id: "large", label: "Large" },
  { id: "larger", label: "Larger" },
];

const longEdgeItems = Array.from({ length: 20 }, (_, index) => ({
  id: `option-${index + 1}`,
  label: `Option ${index + 1}`,
}));

const ContentWidthDropdown = () => {
  const [value, setValue] = useState("system");

  return (
    <div className="px-3xl pt-7xl pb-3xl">
      <Dropdown
        items={languageItems}
        onChange={setValue}
        placeholder="Select language"
        size="sm"
        value={value}
        width="content"
      />
    </div>
  );
};

const NarrowContentWidthDropdown = () => (
  <div className="p-3xl">
    <div className="w-[100px]">
      <Dropdown
        defaultValue="zh-CN"
        items={languageItems}
        placeholder="Select language"
        size="sm"
        width="content"
      />
    </div>
  </div>
);

const ViewportEdgeDropdown = () => (
  <div className="fixed right-xl bottom-7xl">
    <Dropdown defaultValue="default" items={edgeItems} size="sm" width="content" />
  </div>
);

const FractionalViewportDropdown = () => (
  <div className="fixed top-[100.5px] left-xl">
    <Dropdown defaultValue="system" items={languageItems} size="sm" width="content" />
  </div>
);

const LongViewportEdgeDropdown = () => (
  <div className="fixed right-xl bottom-7xl">
    <Dropdown defaultValue="option-3" items={longEdgeItems} size="sm" width="content" />
  </div>
);

const meta = {
  // Asserts popover geometry against the viewport and wheel scrolling.
  tags: ["browser"],
  title: "Base components/Dropdown",
  parameters: {
    layout: "centered",
  },
} satisfies Meta;

export default meta;
type Story = StoryObj<typeof meta>;

export const Default: Story = {
  render: () => (
    <Dropdown
      label="Team"
      hint="This is a hint text to help user."
      placeholder="Select teams"
      items={dropdownItems}
      defaultValue="1"
    />
  ),
};

export const SmallSize: Story = {
  render: () => (
    <Dropdown
      size="sm"
      label="Team"
      items={dropdownItems}
      placeholder="Select option"
    />
  ),
};

export const ContentWidth: Story = {
  render: () => <ContentWidthDropdown />,
};

export const NarrowContentWidth: Story = {
  render: () => <NarrowContentWidthDropdown />,
};

export const ContentWidthInteraction: Story = {
  tags: ["!dev", "!autodocs"],
  render: () => <ContentWidthDropdown />,
};

export const FractionalViewportWheelInteraction: Story = {
  tags: ["!dev", "!autodocs"],
  parameters: {
    layout: "fullscreen",
  },
  render: () => <FractionalViewportDropdown />,
};

export const ViewportEdge: Story = {
  parameters: {
    layout: "fullscreen",
  },
  render: () => <ViewportEdgeDropdown />,
};

export const ViewportEdgeInteraction: Story = {
  tags: ["!dev", "!autodocs"],
  parameters: {
    layout: "fullscreen",
  },
  render: () => <ViewportEdgeDropdown />,
};

export const LongViewportEdge: Story = {
  parameters: {
    layout: "fullscreen",
  },
  render: () => <LongViewportEdgeDropdown />,
};

export const LongViewportEdgeInteraction: Story = {
  tags: ["!dev", "!autodocs"],
  parameters: {
    layout: "fullscreen",
  },
  render: () => <LongViewportEdgeDropdown />,
};

const fontSizeItems = [
  { id: "small", label: "Small" },
  { id: "default", label: "Default" },
  { id: "large", label: "Large" },
];

const FontSizeDropdown = () => (
  <div className="px-3xl pt-7xl pb-3xl">
    <Dropdown
      defaultValue="default"
      items={fontSizeItems}
      placeholder="Select font size"
      size="sm"
      width="content"
    />
  </div>
);

const leadingSeparatorItems = [
  {
    id: "default",
    label: "Default",
    leading: <span data-testid="swatch-default">Aa</span>,
  },
  {
    id: "light",
    label: "Light",
    leading: <span data-testid="swatch-light">Aa</span>,
    separatorBefore: true,
  },
  {
    id: "dark",
    label: "Dark",
    leading: <span data-testid="swatch-dark">Aa</span>,
    separatorBefore: true,
  },
];

const LeadingSeparatorDropdown = () => (
  <div className="px-3xl pt-7xl pb-3xl">
    <Dropdown
      defaultValue="light"
      items={leadingSeparatorItems}
      placeholder="Select theme"
      size="sm"
      width="content"
    />
  </div>
);

export const FontSize: Story = {
  render: () => <FontSizeDropdown />,
};

export const FontSizeInteraction: Story = {
  tags: ["!dev", "!autodocs"],
  render: () => <FontSizeDropdown />,
};

export const LeadingSeparators: Story = {
  render: () => <LeadingSeparatorDropdown />,
};

export const LeadingSeparatorsInteraction: Story = {
  tags: ["!dev", "!autodocs"],
  render: () => <LeadingSeparatorDropdown />,
};

export const Destructive: Story = {
  render: () => (
    <Dropdown
      destructive
      label="Team"
      items={dropdownItems}
      hint="Selection required"
    />
  ),
};
