import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { openNativePlatformExternalUrl } from "../../nativePlatformActions";

const GOOGLE_PERMISSIONS_URL = "https://myaccount.google.com/permissions";

export function PluginColabUninstallDialog({
  onClose,
  onUninstall,
}: {
  onClose(): void;
  onUninstall(): void;
}) {
  const messages = useCommaMessages();
  return (
    <Dialog
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={messages.plugins_colab_uninstall_title()}
      actions={[
        {
          label: messages.plugins_personal_source_cancel(),
          hierarchy: "secondary-gray",
          onPress: onClose,
        },
        {
          label: messages.plugins_uninstall(),
          hierarchy: "destructive",
          onPress: () => {
            onClose();
            onUninstall();
          },
        },
      ]}
    >
      <div className="flex w-full flex-col gap-md">
        <p className="m-0 text-sm text-primary">
          {messages.plugins_colab_uninstall_description()}
        </p>
        <div className="flex flex-col gap-xs border-t border-secondary pt-md">
          <p className="m-0 text-xs text-tertiary">
            {messages.plugins_colab_uninstall_revoke_hint()}
          </p>
          <Button
            className="w-fit"
            hierarchy="link-color"
            onPress={() => void openNativePlatformExternalUrl(GOOGLE_PERMISSIONS_URL)}
            size="sm"
          >
            {messages.plugins_colab_uninstall_revoke_link()}
          </Button>
        </div>
      </div>
    </Dialog>
  );
}
