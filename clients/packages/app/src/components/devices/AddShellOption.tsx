import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { settingsCompactButtonClassName } from "@comma/ui/components/settings-panel";
import { AddDeviceOption } from "./AddDeviceOption";
import { needsDesktopApp, requestDesktopApp } from "../DesktopAppPrompt";

/**
 * Add device's way to a Shell: a sandboxed Shell on a device whose Local Sandbox is on. Where none is ready it says
 * what to turn on first (and, on the web, offers the desktop app that turns it on).
 */
export function AddShellOption({
  canCreate,
  canManage,
  reason,
  onCreate,
}: {
  /** A host environment can take a new Shell now. */
  canCreate: boolean;
  /** The person may create Shells in this workspace. */
  canManage: boolean;
  /** Why none can be created now. */
  reason: string;
  onCreate: () => void;
}) {
  const m = useCommaMessages();
  if (!canManage) return null;
  return (
    <AddDeviceOption
      slot="add-shell"
      title={m.settings_devices_option_shell_title()}
      description={
        canCreate ? (
          m.devices_add_shell_description()
        ) : (
          <>
            <p className="m-0">{m.compute_create_needs_host()}</p>
            <p className="m-0">{reason}</p>
          </>
        )
      }
      action={
        canCreate ? (
          <Button
            className={settingsCompactButtonClassName}
            hierarchy="secondary-gray"
            size="sm"
            onPress={onCreate}
          >
            {m.devices_add_shell()}
          </Button>
        ) : needsDesktopApp() ? (
          <Button
            className={settingsCompactButtonClassName}
            hierarchy="secondary-gray"
            size="sm"
            onPress={() => requestDesktopApp("compute-node")}
          >
            {m.compute_ui_desktop()}
          </Button>
        ) : undefined
      }
    />
  );
}
