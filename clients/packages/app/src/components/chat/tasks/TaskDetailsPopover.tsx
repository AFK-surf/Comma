import { useCommaMessages } from "@comma/i18n/react";
import { MenuPopover, menuSurfaceClasses } from "@comma/ui/components/menu";
import { useState } from "react";
import { Dialog as AriaDialog, DialogTrigger } from "react-aria-components";
import { ShellIconButton } from "../../ShellIconButton";
import { TaskDetailsPanel, type TaskDetailsPanelProps } from "./TaskDetailsPanel";

export type TaskDetailsPopoverProps = Omit<
  TaskDetailsPanelProps,
  "id" | "layout" | "onToggle" | "open"
>;

/**
 * Header trigger for a folded Task route: the same details the trailing panel
 * would show, dropped from the header's trailing button the way the window
 * bar's recent-tasks menu drops from its clock — the menu popover surface and
 * its anchored enter/exit, holding a dialog instead of a menu.
 */
export function TaskDetailsPopover(props: TaskDetailsPopoverProps) {
  const messages = useCommaMessages();
  const [isOpen, setIsOpen] = useState(false);
  return (
    <DialogTrigger isOpen={isOpen} onOpenChange={setIsOpen}>
      <ShellIconButton
        className="comma-task-panel-toggle"
        expanded={isOpen}
        icon="list-bullets"
        label={isOpen ? messages.task_panel_hide() : messages.task_panel_toggle()}
        testId="task-panel-toggle"
      />
      <MenuPopover
        className={`${menuSurfaceClasses} comma-task-panel-popover`}
        placement="bottom end"
      >
        <AriaDialog
          aria-label={messages.task_panel_region()}
          className="outline-none"
          data-testid="task-panel-popover"
        >
          {({ close }) => (
            <TaskDetailsPanel
              {...props}
              layout="popover"
              // The popover covers the transcript, so it gives way to the step.
              onRevealActivityStep={
                props.onRevealActivityStep &&
                ((messageId) => {
                  close();
                  props.onRevealActivityStep?.(messageId);
                })
              }
              onOpenBrowser={
                props.onOpenBrowser &&
                (() => {
                  close();
                  props.onOpenBrowser?.();
                })
              }
              onOpenCodingChanges={
                props.onOpenCodingChanges &&
                ((file) => {
                  close();
                  props.onOpenCodingChanges?.(file);
                })
              }
              onOpenCodingTerminal={
                props.onOpenCodingTerminal &&
                ((url) => {
                  close();
                  props.onOpenCodingTerminal?.(url);
                })
              }
              open
            />
          )}
        </AriaDialog>
      </MenuPopover>
    </DialogTrigger>
  );
}
