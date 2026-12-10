import type { Meta, StoryObj } from "@storybook/react-vite";
import { useState } from "react";
import { FilePaperIcon } from "../file-type-icon";
import { SettingsPanel } from "../settings-panel";
import {
  ProactiveFileCardPreview,
  type ProactiveFileCardPreviewLabels,
} from "./ProactiveFileCardPreview";

const english: ProactiveFileCardPreviewLabels = {
  kind: "Preview",
  file: "File",
  image: "Image",
  attach: "Attach",
  tryOnDesktop: "Try on desktop",
  fileName: "Q4 Review.pdf",
  fileReason: "Downloaded just now",
  imageName: "Screenshot 2026-12-10 at 14.32.png",
  imageReason: "Screenshot just taken",
  fileAsk: "Can you send the Q4 review before the sync?",
  imageAsk: "What does the error look like on your side?",
  reply: "Sure, one sec",
  followUp: "Thanks, no rush",
  fileDraft: "Sending you the Q4 review",
  imageDraft: "Here’s the screenshot",
};

const chinese: ProactiveFileCardPreviewLabels = {
  kind: "预览",
  file: "文件",
  image: "图片",
  attach: "附到输入框",
  tryOnDesktop: "在桌面试看",
  fileName: "Q4 复盘.pdf",
  fileReason: "刚下载",
  imageName: "Screenshot 2026-12-10 at 14.32.png",
  imageReason: "刚截的图",
  fileAsk: "同步会前能把 Q4 复盘发我吗？",
  imageAsk: "你那边报错是什么样的？",
  reply: "好的，马上",
  followUp: "谢谢，不急",
  fileDraft: "把 Q4 复盘发你",
  imageDraft: "截图发你看一下",
};

const InSettings = ({
  labels = english,
  width = 760,
}: {
  labels?: ProactiveFileCardPreviewLabels;
  width?: number;
}) => {
  const [enabled, setEnabled] = useState(true);
  return (
    <div style={{ width }}>
      <SettingsPanel
        className="h-[640px]"
        sections={[
          {
            id: "proactivity.files",
            title: "File suggestions",
            items: [
              {
                id: "proactivity.files.sensor",
                title: "Live suggestions on this Mac",
                description:
                  "Offers a file you just downloaded, copied or screenshotted beside the message box in chat and mail apps.",
                control: {
                  type: "toggle",
                  checked: enabled,
                  onChange: (event) => setEnabled(event.target.checked),
                },
                content: (
                  <ProactiveFileCardPreview
                    inactive={!enabled}
                    labels={labels}
                    onTryOnDesktop={() => undefined}
                  />
                ),
              },
            ],
          },
        ]}
      />
    </div>
  );
};

const meta = {
  title: "App components/Settings/Proactive file card",
  component: ProactiveFileCardPreview,
  args: { labels: english },
  parameters: { layout: "centered" },
} satisfies Meta<typeof ProactiveFileCardPreview>;

export default meta;
type Story = StoryObj<typeof meta>;

export const Default: Story = {
  render: () => <InSettings />,
};

export const Chinese: Story = {
  render: () => <InSettings labels={chinese} />,
};

/** A phone-width column: the same suggestion at the same size, narrower. */
export const Narrow: Story = {
  render: () => <InSettings width={360} />,
};

/** Every glyph the paper icon draws, at the card's size and twice it. */
export const PaperIcons: Story = {
  render: () => (
    <div className="flex flex-col gap-3xl p-3xl">
      {[44, 88].map((height) => (
        <div className="flex items-end gap-2xl" key={height}>
          {[
            "meeting-notes.m4a",
            "Q4 Review.pdf",
            "launch-plan.xlsx",
            "keynote.key",
            "archive.zip",
            "demo.mov",
            "shot.png",
            "brand.fig",
            "main.swift",
            "Inter.otf",
            "installer.dmg",
          ].map((name) => (
            // The sheet's box: 34 x 44 points and 4 points around it for its shadow.
            <span
              className="inline-flex shrink-0"
              key={name}
              style={{ height: (height / 44) * 52, width: (height / 44) * 42 }}
            >
              <FilePaperIcon className="size-full" fileName={name} />
            </span>
          ))}
        </div>
      ))}
    </div>
  ),
};
