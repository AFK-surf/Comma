import { spacedMessage } from "@comma/i18n";
import { useCommaMessages } from "@comma/i18n/react";
import { useId, useState } from "react";
import { Button } from "../Button";
import { Dialog } from "../dialog";
import { Dropdown } from "../dropdown";
import { FolderIcon } from "../icons";
import {
  LocalCliRuntimeIcon,
  localCliNote,
  localCliRuntimeName,
  type LocalCliAccountSource,
  type LocalCliRuntime,
} from "./localCliRuntime";

export interface LocalCliConsentDialogProps {
  isOpen: boolean;
  /**
   * `launch` (the default): confirms one run now, and remembers its tool and folder.
   * `choose`: Settings picks the tool and folder later runs use; its button saves them and
   * starts nothing.
   */
  purpose?: "launch" | "choose";
  /** Who the run is as, by the name they know themselves by. */
  user: string;
  workspaceName: string;
  /** This Mac, as Settings › Devices names it; empty: the title says this Mac. */
  deviceName: string;
  /** The coding tools that can be picked: on for this account on this Mac, and able to run here. */
  runtimes: readonly LocalCliRuntime[];
  /** The tool the sheet has picked. */
  runtime: LocalCliRuntime;
  /** Whose account the picked tool runs on here, as the Mac's station says; absent: it claims neither. */
  accountSource?: LocalCliAccountSource | undefined;
  /** The exact folder the tool runs in; empty until one is chosen. */
  targetDir: string;
  /** Saving, or confirming and starting: every control waits. */
  busy?: boolean;
  /** Why the last press did not go through, in one line. */
  error?: string | undefined;
  onRuntimeChange: (runtime: LocalCliRuntime) => void;
  /** Opens a folder picker; the folder chosen comes back as `targetDir`. */
  onChangeDirectory?: () => void;
  /**
   * Saves or runs what the sheet shows. Every control waits until the promise it returns
   * settles, however it settles.
   */
  onSubmit: () => Promise<unknown>;
  onCancel: () => void;
  /** Opens Settings › Devices › This Mac, when no tool can run here. */
  onOpenSettings?: () => void;
}

/**
 * The sheet before a Task runs with a coding tool on this Mac (REQ-GOV-05), as plain as it
 * can be: the tool, the folder, one quiet line of who it runs as and whose account it uses,
 * and Cancel or Run. It draws what its parent gives it and keeps nothing of its own but a
 * press on its way. Nothing confirms it but a press of Run: no Enter shortcut, never by
 * itself, and one press at a time, until that press is answered.
 */
export function LocalCliConsentDialog({
  isOpen,
  purpose = "launch",
  user,
  workspaceName,
  deviceName,
  runtimes,
  runtime,
  accountSource,
  targetDir,
  busy = false,
  error,
  onRuntimeChange,
  onChangeDirectory,
  onSubmit,
  onCancel,
  onOpenSettings,
}: LocalCliConsentDialogProps) {
  const m = useCommaMessages();
  const folderLabelId = useId();
  const offered = Array.from(new Set(runtimes));
  // A press holds every control until its answer comes, whatever the answer is; `busy` and
  // `error` are only the parent's.
  const [pressed, setPressed] = useState(false);
  const waiting = busy || pressed;
  const folder = targetDir.trim();
  const canRun = offered.includes(runtime) && folder !== "";
  const title = deviceName
    ? spacedMessage(m.ui_local_cli_sheet_title_device, { device: deviceName })
    : m.ui_local_cli_consent_title();

  const submit = async () => {
    if (!canRun || waiting) return;
    setPressed(true);
    try {
      await onSubmit();
    } catch {
      // A press that failed is answered too: the parent says how it went.
    } finally {
      setPressed(false);
    }
  };
  const close = (open: boolean) => {
    if (!open) onCancel();
  };

  if (offered.length === 0) {
    return (
      <Dialog
        isOpen={isOpen}
        isDismissable
        onOpenChange={close}
        title={title}
        description={m.ui_local_cli_consent_none_detail()}
        actions={[
          {
            label: m.ui_local_cli_consent_cancel(),
            hierarchy: "secondary-gray",
            shortcut: false,
            onPress: onCancel,
          },
          ...(onOpenSettings
            ? [
                {
                  label: m.ui_local_cli_consent_open_settings(),
                  hierarchy: "primary" as const,
                  shortcut: false as const,
                  onPress: onOpenSettings,
                },
              ]
            : []),
        ]}
      />
    );
  }

  const note = localCliNote(m, {
    user,
    workspace: workspaceName,
    runtime,
    source: accountSource,
  });

  return (
    <Dialog
      isOpen={isOpen}
      isDismissable={!waiting}
      onOpenChange={close}
      title={title}
      actions={[
        {
          label: m.ui_local_cli_consent_cancel(),
          hierarchy: "secondary-gray",
          shortcut: false,
          disabled: waiting,
          onPress: onCancel,
        },
        {
          label:
            purpose === "choose"
              ? m.ui_local_cli_consent_save()
              : m.ui_local_cli_consent_confirm(),
          hierarchy: "primary",
          // Only a press confirms: Enter, pressed while typing elsewhere, must not.
          shortcut: false,
          // On its way, it keeps its look and turns, as the preview's Convert to Task does.
          pending: waiting,
          disabled: !waiting && !canRun,
          onPress: () => void submit(),
        },
      ]}
    >
      <div className="comma-local-cli-consent__body" data-slot="local-cli-consent-body">
        {offered.length === 1 ? (
          // One tool can run here: named with its mark, with nothing to open. A menu that
          // cannot open would look broken; Settings is where another tool is turned on.
          <p className="comma-local-cli-consent__runtime-only">
            <span aria-hidden="true" className="flex shrink-0 items-center">
              <LocalCliRuntimeIcon runtime={offered[0]!} />
            </span>
            {localCliRuntimeName(offered[0]!)}
          </p>
        ) : (
          <Dropdown
            label={m.ui_local_cli_consent_tool()}
            className="w-full"
            disabled={waiting}
            items={offered.map((id) => ({
              id,
              label: localCliRuntimeName(id),
              leading: <LocalCliRuntimeIcon runtime={id} />,
            }))}
            onChange={(id) => {
              if (id !== runtime) onRuntimeChange(id);
            }}
            size="sm"
            value={runtime}
          />
        )}
        <fieldset
          className="comma-local-cli-consent__field"
          aria-labelledby={folderLabelId}
        >
          <span className="comma-local-cli-consent__label" id={folderLabelId}>
            {m.ui_local_cli_consent_folder()}
          </span>
          <div className="comma-local-cli-consent__folder">
            <div
              className="comma-local-cli-consent__path-box"
              data-empty={folder ? undefined : ""}
            >
              <span
                aria-hidden="true"
                className="comma-icon-slot comma-local-cli-consent__folder-icon"
              >
                <FolderIcon />
              </span>
              {folder ? (
                <code className="comma-local-cli-consent__path" title={targetDir}>
                  <bdi>{targetDir}</bdi>
                </code>
              ) : (
                <span className="comma-local-cli-consent__path" data-empty="">
                  {m.ui_local_cli_consent_no_folder()}
                </span>
              )}
            </div>
            {onChangeDirectory ? (
              <Button
                hierarchy="secondary-gray"
                size="medium"
                className="comma-local-cli-consent__change"
                disabled={waiting}
                onPress={onChangeDirectory}
              >
                {folder
                  ? m.ui_local_cli_consent_change_folder()
                  : m.ui_local_cli_consent_choose_folder()}
              </Button>
            ) : null}
          </div>
        </fieldset>
        <p className="comma-local-cli-consent__note" data-slot="local-cli-consent-note">
          {purpose === "choose"
            ? note
            : m.ui_local_cli_consent_remembered({ usage: note })}
        </p>
        {error ? (
          <p className="comma-local-cli-consent__error" role="alert">
            {error}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}
