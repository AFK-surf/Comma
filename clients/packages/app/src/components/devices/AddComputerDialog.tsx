import { useState } from "react";
import { useCall } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { DeviceAddDialog } from "@comma/ui/components/settings";
import { AddComputerCommand } from "./AddComputerCommand";
import { AddCommaDeviceOption, AddDevice } from "./AddDevice";
import { AddDeviceOptions } from "./AddDeviceOption";
import { LinuxComputeCommand } from "./LinuxComputeCommand";

/**
 * Add device's other ways into `workspace`, folded under More options: a Comma device over Bluetooth where this app
 * can set one up (`onSetUp`), and a Linux server's command.
 */
export function AddComputerOptions({
  workspace,
  onSetUp,
}: {
  workspace: string;
  onSetUp: () => void;
}) {
  return (
    <AddDeviceOptions>
      <AddCommaDeviceOption onSetUp={onSetUp} />
      <LinuxComputeCommand key={workspace} workspace={workspace} />
    </AddDeviceOptions>
  );
}

/**
 * Add device for `workspace` outside Settings (the New task window's machine menu): the install command, read as it
 * opens, and More options; a Comma device's setup continues in its own dialog. `onClose` once it and that setup are
 * closed. Closed, the devices are read again once, so a computer added is offered (the setup reads them itself).
 */
export function AddComputerDialog({
  workspace,
  onClose,
}: {
  workspace: string;
  onClose: () => void;
}) {
  const m = useCommaMessages();
  const call = useCall();
  const [settingUp, setSettingUp] = useState(false);
  if (settingUp) return <AddDevice workspace={workspace} onClose={onClose} />;
  const close = () => {
    void call("devices.refresh", {}).catch(() => undefined);
    onClose();
  };
  return (
    <DeviceAddDialog
      title={m.settings_devices_add()}
      description={m.settings_devices_install_description()}
      closeLabel={m.common_close()}
      moreOptionsLabel={m.settings_devices_more_options()}
      content={<AddComputerCommand workspace={workspace} />}
      options={
        <AddComputerOptions workspace={workspace} onSetUp={() => setSettingUp(true)} />
      }
      onClose={close}
    />
  );
}
