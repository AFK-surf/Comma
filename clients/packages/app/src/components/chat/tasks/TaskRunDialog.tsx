import { useTopic } from "@comma/core-client";
import type { ChatTaskAction, ChatTaskRunChoice } from "@comma/chat-contract";
import { taskRunOptions, type ChatTaskRun, type TaskRunOption } from "@comma/core/chat";
import { useCommaMessages } from "@comma/i18n/react";
import { Dialog } from "@comma/ui/components/dialog";
import { Label } from "@comma/ui/components/form";
import {
  CheckIcon,
  ChevronDownIcon,
  LoadingCircleIcon,
} from "@comma/ui/components/icons";
import { MenuPopover } from "@comma/ui/components/menu";
import { ModelVendorIcon } from "@comma/ui/components/model-icons/ModelVendorIcon";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { cx } from "@comma/ui/components/utils";
import { spacing } from "@comma/ui/tokens";
import { useMemo, useState, type ReactNode } from "react";
import type { Key } from "react-aria-components";
import {
  Button as AriaButton,
  Header as AriaHeader,
  ListBox as AriaListBox,
  ListBoxItem as AriaListBoxItem,
  ListBoxLoadMoreItem as AriaListBoxLoadMoreItem,
  ListBoxSection as AriaListBoxSection,
  Select as AriaSelect,
  Text as AriaText,
} from "react-aria-components";
import { CommaProductMark } from "../../CommaProductMark";
import { RUNTIME_NAMES, taskRunLabel, taskRunPlace } from "./taskRunLabel";

type CommaMessages = ReturnType<typeof useCommaMessages>;

export interface TaskRunPickerItem {
  id: string;
  label: string;
  group: string;
  leading: ReactNode;
}

/** The model's maker mark in the picker: bare primary-ink glyph, matching Settings' ModelPicker. */
function TaskRunModelIcon({ vendor }: { vendor: string | undefined }) {
  return (
    <span
      aria-hidden
      className="flex size-4 shrink-0 items-center justify-center text-primary"
      data-model-vendor={vendor}
    >
      {vendor && vendor !== "comma" ? (
        <ModelVendorIcon vendor={vendor} />
      ) : (
        <CommaProductMark className="size-4 shrink-0" />
      )}
    </span>
  );
}

/** An option's model in reader words: its name, or the default it stands for. */
function optionLabel(messages: CommaMessages, option: TaskRunOption): string {
  if (option.model) return option.model;
  if (option.runtime)
    return messages.task_panel_run_model_runtime_default({
      runtime: RUNTIME_NAMES[option.runtime] ?? option.runtime,
    });
  return messages.task_run_default_model();
}

/** Why a switch was refused, in the reader's words where the reason is known. */
export function taskRunRefusal(messages: CommaMessages, error: unknown): string {
  const detail = (error as { detail?: unknown } | null)?.detail as
    | { code?: unknown; reason?: unknown; message?: unknown }
    | undefined;
  if (detail?.code !== "task_run_refused") return messages.task_run_failed();
  switch (detail.reason) {
    case "device_offline":
      return messages.task_run_refused_offline();
    case "station_outdated":
      return messages.task_run_refused_outdated();
    case "cloud_vm_not_running":
      return messages.task_run_refused_cloud_vm();
    case "sandbox_not_running":
      return messages.task_run_refused_sandbox();
    case "task_running":
      return messages.task_run_refused_running();
    default:
      return typeof detail.message === "string" && detail.message
        ? messages.task_run_refused({ why: detail.message })
        : messages.task_run_failed();
  }
}

/**
 * What a person picks a Task's next model from, and the switch: the options (`taskRunOptions`) as picker items,
 * each under where it runs, the one picked, and whether the switch runs or why it was refused.
 */
export function useTaskRunChoice(
  workspaceId: string,
  onSwitch: (run: ChatTaskRunChoice) => Promise<unknown>,
  /**
   * Where a Task that cannot move runs (only what runs there is offered), and whether it runs on computers alone (not
   * inside Comma).
   */
  limits: { within?: ChatTaskRun | undefined; computers?: boolean | undefined } = {}
) {
  const messages = useCommaMessages();
  const { value: models } = useTopic({ topic: "models", prefer: workspaceId });
  const { value: devices } = useTopic({ topic: "devices", prefer: workspaceId });
  const { within, computers } = limits;
  const options = useMemo(
    () => taskRunOptions(models, devices, { within, computers }),
    [models, devices, within, computers]
  );
  const [chosen, setChosen] = useState<string>();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string>();
  const items = useMemo<TaskRunPickerItem[]>(
    () =>
      options.map((option) => ({
        id: option.id,
        label: optionLabel(messages, option),
        group: taskRunPlace(messages, option.place),
        leading: <TaskRunModelIcon vendor={option.vendor} />,
      })),
    [messages, options]
  );
  const picked = options.find((option) => option.id === chosen);
  /** Switches to the option picked; `done` once the server took it. */
  const switchRun = (done?: () => void) => {
    if (!picked || busy) return;
    setBusy(true);
    setError(undefined);
    onSwitch(picked.run).then(
      () => {
        setBusy(false);
        done?.();
      },
      (reason: unknown) => {
        setBusy(false);
        setError(taskRunRefusal(messages, reason));
      }
    );
  };
  return {
    busy,
    chosen,
    error,
    items,
    loading: !models || !devices,
    picked,
    setChosen,
    switchRun,
  };
}

/**
 * Grouped model picker anchored cleanly below its trigger with compact 28px rows, uniform 6px outer insets
 * (concentric 12px shell / 6px row radius), and primary-ink marks and labels matching Settings' ModelPicker.
 */
export function TaskRunPicker({
  ariaLabel,
  className,
  disabled = false,
  items,
  label,
  loading = false,
  onChange,
  placeholder,
  value,
}: {
  ariaLabel: string;
  className?: string;
  disabled?: boolean;
  items: readonly TaskRunPickerItem[];
  label?: string;
  loading?: boolean;
  onChange: (id: string) => void;
  placeholder: string;
  value?: string | undefined;
}) {
  const messages = useCommaMessages();
  const selectedItem = value ? items.find((item) => item.id === value) : undefined;
  const groups = useMemo(() => {
    const grouped: Array<{ name: string; items: TaskRunPickerItem[] }> = [];
    const byName = new Map<string, TaskRunPickerItem[]>();
    for (const item of items) {
      let bucket = byName.get(item.group);
      if (!bucket) {
        bucket = [];
        byName.set(item.group, bucket);
        grouped.push({ name: item.group, items: bucket });
      }
      bucket.push(item);
    }
    return grouped;
  }, [items]);

  const handleChange = (key: Key | null) => {
    if (key != null) onChange(String(key));
  };

  return (
    <AriaSelect
      aria-label={ariaLabel}
      className={cx("flex min-w-0 flex-col gap-1.5", className)}
      data-slot="task-run-picker"
      isDisabled={disabled}
      onSelectionChange={handleChange}
      selectedKey={value ?? null}
    >
      {label ? (
        <Label className="text-xs font-medium text-tertiary">{label}</Label>
      ) : null}
      <AriaButton
        aria-label={ariaLabel}
        className={({ isFocusVisible, isDisabled }) =>
          cx(
            "flex h-8 w-full min-w-0 cursor-pointer items-center gap-sm rounded-md border-[length:var(--border-width-0-5)] border-primary bg-primary ps-lg pe-md text-left text-sm shadow-xs outline-none transition-[border-color,background-color,box-shadow] duration-[var(--motion-duration-state-change)] ease-[var(--motion-easing-smooth-out)]",
            "hover:bg-primary_hover",
            isFocusVisible && "shadow-focus-brand-shadow-xs",
            isDisabled && "cursor-not-allowed bg-disabled text-disabled"
          )
        }
        data-no-press-feedback=""
        data-slot="dropdown-trigger"
      >
        {selectedItem ? (
          <>
            {selectedItem.leading}
            <span className="min-w-0 flex-1 truncate text-primary">
              {selectedItem.label}
            </span>
          </>
        ) : (
          <span className="min-w-0 flex-1 truncate text-placeholder">
            {placeholder}
          </span>
        )}
        <ChevronDownIcon
          aria-hidden="true"
          className="size-4 shrink-0 text-quaternary"
        />
      </AriaButton>
      <MenuPopover
        className="w-[var(--trigger-width)] max-w-[calc(100vw-(var(--spacing-lg)*2))]"
        offset={spacing.xs}
        placement="bottom start"
      >
        <div
          className="flex max-h-[inherit] flex-col overflow-hidden rounded-xl border-[length:var(--border-width-0-5)] border-primary bg-popup-secondary shadow-lg outline-none"
          data-slot="dropdown-popover"
        >
          <ScrollArea
            className="min-h-0 max-h-72"
            contentClassName="p-sm"
            edgeEffect="mask"
          >
            <AriaListBox
              shouldFocusOnHover={false}
              shouldSelectOnPressUp
              className="flex flex-col outline-none"
            >
              {groups.map((group, groupIndex) => (
                <AriaListBoxSection
                  key={group.name}
                  aria-label={group.name}
                  className={cx(
                    "flex flex-col",
                    groupIndex > 0 &&
                      "mt-xs border-t-[length:var(--border-width-0-5)] border-secondary pt-xs"
                  )}
                >
                  <AriaHeader
                    className={cx(
                      "px-md pb-xs text-xs font-medium text-quaternary",
                      groupIndex === 0 ? "pt-xxs" : "pt-xs"
                    )}
                  >
                    {group.name}
                  </AriaHeader>
                  {group.items.map((item) => (
                    <AriaListBoxItem
                      id={item.id}
                      key={item.id}
                      textValue={item.label}
                      className="outline-none"
                      data-slot="dropdown-option"
                    >
                      {(state) => (
                        <div
                          className={cx(
                            "flex h-7 w-full min-w-0 cursor-pointer items-center gap-sm rounded-sm px-md text-sm text-primary outline-none select-none transition-colors duration-[var(--motion-duration-feedback-out)] ease-[var(--motion-easing-smooth-out)]",
                            (state.isFocusVisible || state.isHovered) &&
                              "bg-quaternary",
                            state.isSelected &&
                              !state.isHovered &&
                              !state.isFocusVisible &&
                              "bg-secondary"
                          )}
                          data-slot="dropdown-option-content"
                        >
                          {item.leading}
                          <AriaText
                            slot="label"
                            className="min-w-0 flex-1 truncate"
                            data-slot="dropdown-option-label"
                          >
                            {item.label}
                          </AriaText>
                          <CheckIcon
                            aria-hidden="true"
                            className={cx(
                              "size-3.5 shrink-0 text-primary transition-opacity duration-[var(--motion-duration-feedback-out)]",
                              state.isSelected ? "opacity-100" : "opacity-0"
                            )}
                          />
                        </div>
                      )}
                    </AriaListBoxItem>
                  ))}
                </AriaListBoxSection>
              ))}
              {loading ? (
                <AriaListBoxLoadMoreItem isLoading className="outline-none">
                  <div className="flex h-7 items-center gap-sm px-md text-sm text-tertiary">
                    <LoadingCircleIcon
                      aria-hidden="true"
                      className="size-4 shrink-0 motion-safe:animate-spin"
                    />
                    {messages.common_loading()}
                  </div>
                </AriaListBoxLoadMoreItem>
              ) : null}
            </AriaListBox>
          </ScrollArea>
        </div>
      </MenuPopover>
    </AriaSelect>
  );
}

/**
 * Runs a Task on another model, perhaps in another place: Comma's models, the Cloud VM's and those of the person's
 * computers that take a Task now (`taskRunOptions`), each under where it runs. A sandbox Task stays on its sandbox and
 * picks from the models its station runs; none while the sandbox is not running, which the dialog says. The Task goes
 * on from where it is; the new model reads what was said so far.
 */
export function TaskRunDialog({
  unsupported = [],
  onClose,
  onSwitch,
  run,
  workspaceId,
}: {
  /**
   * What the Task cannot take: `move`, it switches only to another runtime or model where it runs; `comma`, it runs on
   * computers alone.
   */
  unsupported?: readonly ChatTaskAction[] | undefined;
  onClose: () => void;
  /** Settles once the server took it; fails with why not. */
  onSwitch: (run: ChatTaskRunChoice) => Promise<unknown>;
  /** Where the Task runs now, to say so. */
  run: ChatTaskRun | undefined;
  workspaceId: string;
}) {
  const messages = useCommaMessages();
  const sandbox = run?.place.kind === "sandbox";
  const { busy, chosen, error, items, loading, picked, setChosen, switchRun } =
    useTaskRunChoice(workspaceId, onSwitch, {
      ...(unsupported.includes("move") || sandbox ? { within: run } : {}),
      computers: unsupported.includes("comma"),
    });

  return (
    <Dialog
      isOpen
      isDismissable={!busy}
      onOpenChange={(open) => {
        if (!open && !busy) onClose();
      }}
      title={messages.task_run_title()}
      description={messages.task_run_description()}
      actions={[
        {
          label: messages.task_run_cancel(),
          hierarchy: "secondary-gray",
          disabled: busy,
          onPress: onClose,
        },
        {
          label: messages.task_run_confirm(),
          hierarchy: "primary",
          disabled: !picked || busy,
          onPress: () => switchRun(onClose),
        },
      ]}
    >
      <div className="flex flex-col gap-lg" data-testid="task-run-dialog">
        {run ? (
          // Where it runs now, as the Task panel names it, above what it will run on.
          <div className="flex flex-col gap-1.5" data-testid="task-run-current">
            <span className="text-xs font-medium text-tertiary">
              {messages.task_run_current()}
            </span>
            <div className="flex h-8 min-w-0 items-center gap-sm rounded-md bg-secondary px-lg text-sm text-secondary">
              <TaskRunModelIcon vendor={run.vendor} />
              <span className="truncate">{taskRunLabel(messages, run)}</span>
            </div>
          </div>
        ) : null}
        <div className="flex flex-col gap-sm">
          <TaskRunPicker
            ariaLabel={messages.task_run_model()}
            className="w-full"
            disabled={busy}
            items={items}
            label={messages.task_run_model()}
            loading={loading}
            onChange={setChosen}
            placeholder={messages.task_run_pick()}
            value={chosen}
          />
          {error ? (
            <p role="alert" className="text-pretty text-xs text-error-primary">
              {error}
            </p>
          ) : null}
        </div>
      </div>
    </Dialog>
  );
}
