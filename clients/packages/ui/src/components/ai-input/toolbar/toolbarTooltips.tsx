import type { ReactNode } from "react";
import { Tooltip } from "../../tooltip";

const VOICE_INPUT_SHORTCUT = ["⌃", "D"] as const;

export const VoiceInputTooltip = ({
  prefix,
  suffix,
  children,
}: {
  prefix: string;
  suffix: string;
  children: ReactNode;
}) => (
  <Tooltip
    content={prefix}
    placement="top"
    shortcut={VOICE_INPUT_SHORTCUT}
    suffix={suffix}
  >
    {children}
  </Tooltip>
);

export const PrimaryActionTooltip = ({
  isDisabled = false,
  mode,
  newLineLabel,
  sendLabel,
  voicePrefix,
  voiceSuffix,
  children,
}: {
  isDisabled?: boolean;
  mode: "send" | "voice";
  newLineLabel: string;
  sendLabel: string;
  voicePrefix: string;
  voiceSuffix: string;
  children: ReactNode;
}) =>
  mode === "voice" ? (
    <Tooltip
      content={voicePrefix}
      isDisabled={isDisabled}
      placement="top"
      shortcut={VOICE_INPUT_SHORTCUT}
      suffix={voiceSuffix}
    >
      {children}
    </Tooltip>
  ) : (
    <Tooltip
      content={sendLabel}
      isDisabled={isDisabled}
      placement="top"
      rows={[
        {
          label: sendLabel,
          shortcut: "↩",
          shortcutLabel: "Enter",
        },
        {
          label: newLineLabel,
          shortcut: ["⇧", "↩"],
          shortcutLabel: "Shift Enter",
        },
      ]}
    >
      {children}
    </Tooltip>
  );
