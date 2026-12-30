import type { CommaLocale } from "@comma/i18n";
import type { ReactNode } from "react";
import type { useCommaMessages } from "@comma/i18n/react";
import {
  ListChecksIcon,
  SquareGridCircleIcon,
  WindowAppIcon,
  WindowCursorIcon,
} from "@comma/ui/components/icons";

export const NEW_APP_COMMAND_SKILL_ID = "mini-app-builder";
export const NEW_APP_COMMAND_DRAFT = `/${NEW_APP_COMMAND_SKILL_ID} `;

export interface ToolCommand {
  skillId: string;
  label: (
    messages: ReturnType<typeof useCommaMessages>,
    locale?: CommaLocale
  ) => string;
  icon: ReactNode;
  describe: (messages: ReturnType<typeof useCommaMessages>) => string;
}

/**
 * Built-in skills the "/" menu lists as tools with their own icons. Picking one
 * attaches the skill, which has the agent do the message with that tool
 * (computer use in its background mode).
 */
export const toolCommands: readonly ToolCommand[] = [
  {
    skillId: "computer-use",
    label: (messages, locale) =>
      messages.chat_command_computer_use_label({}, locale ? { locale } : {}),
    icon: <WindowCursorIcon className="size-4!" />,
    describe: (messages) => messages.chat_command_computer_use(),
  },
  {
    skillId: "browser-use",
    label: (messages, locale) =>
      messages.chat_command_browser_use_label({}, locale ? { locale } : {}),
    icon: <WindowAppIcon className="size-4!" />,
    describe: (messages) => messages.chat_command_browser_use(),
  },
  {
    skillId: "new-task",
    label: (messages, locale) =>
      messages.chat_command_new_task_label({}, locale ? { locale } : {}),
    icon: <ListChecksIcon className="size-4!" />,
    describe: (messages) => messages.chat_command_new_task(),
  },
  {
    skillId: NEW_APP_COMMAND_SKILL_ID,
    label: (messages, locale) =>
      messages.chat_command_new_app_label({}, locale ? { locale } : {}),
    icon: <SquareGridCircleIcon className="size-4!" />,
    describe: (messages) => messages.chat_command_new_app(),
  },
];

export const NEW_WIDGET_COMMAND_SKILL_ID = "new-widget";

const newWidgetBubbleCommand: ToolCommand = {
  skillId: NEW_WIDGET_COMMAND_SKILL_ID,
  label: (messages, locale) =>
    messages.chat_command_new_widget_label({}, locale ? { locale } : {}),
  icon: <SquareGridCircleIcon className="size-4!" />,
  describe: (messages) => messages.chat_command_new_widget(),
};

export function toolCommand(skillId: string) {
  return toolCommands.find((command) => command.skillId === skillId);
}

/** Command chip descriptor rendered inside user chat bubbles (includes `/new-widget`). */
export function bubbleCommand(skillId: string): ToolCommand | undefined {
  if (skillId.toLowerCase() === NEW_WIDGET_COMMAND_SKILL_ID) {
    return newWidgetBubbleCommand;
  }
  return toolCommand(skillId);
}
