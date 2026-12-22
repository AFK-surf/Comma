import { useCommaMessages } from "@comma/i18n/react";
import { Dialog } from "@comma/ui/components/dialog";
import { ExclamationTriangleIcon } from "@comma/ui/components/icons";

/**
 * Settings › Debug › Quick Control Computer › Unrestricted control, before it turns on. The person must press the red
 * button: Enter does not run it, and Escape, Cancel and the scrim leave the switch off.
 */
export function SkydiveUnrestrictedDialog({
  onClose,
  onConfirm,
}: {
  onClose: () => void;
  onConfirm: () => void;
}) {
  const m = useCommaMessages();
  return (
    <Dialog
      isOpen
      isDismissable
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={m.settings_debug_skydive_unrestricted_confirm_title()}
      actions={[
        {
          label: m.settings_debug_skydive_unrestricted_confirm_cancel(),
          hierarchy: "secondary-gray",
          onPress: onClose,
        },
        {
          label: m.settings_debug_skydive_unrestricted_confirm_accept(),
          hierarchy: "destructive",
          shortcut: false,
          onPress: onConfirm,
        },
      ]}
    >
      <div className="flex flex-col gap-lg text-sm">
        <div className="flex flex-col gap-md rounded-lg border border-utility-error-200 bg-[color:var(--comma-badge-error-bg)] p-lg text-primary">
          <p className="flex items-start gap-md font-semibold text-utility-error-700">
            <ExclamationTriangleIcon aria-hidden className="mt-0.5 size-4 shrink-0" />
            <span className="min-w-0">
              {m.settings_debug_skydive_unrestricted_confirm_danger()}
            </span>
          </p>
          <ul className="flex flex-col gap-xs">
            {[
              m.settings_debug_skydive_unrestricted_confirm_passwords(),
              m.settings_debug_skydive_unrestricted_confirm_approvals(),
            ].map((risk) => (
              <li key={risk} className="flex items-start gap-md">
                {/* A 4px dot centred under the heading's icon, so the words line up with the heading's. */}
                <span
                  aria-hidden
                  className="flex h-5 w-4 shrink-0 items-center justify-center"
                >
                  <span className="size-1 rounded-full bg-utility-error-700" />
                </span>
                <span className="min-w-0">{risk}</span>
              </li>
            ))}
          </ul>
        </div>
        <p className="text-tertiary">
          {m.settings_debug_skydive_unrestricted_confirm_limits()}
        </p>
      </div>
    </Dialog>
  );
}
