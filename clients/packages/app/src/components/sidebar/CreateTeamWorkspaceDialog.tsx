import { useCall } from "@comma/core-client";
import type { CreatedTeamWorkspace } from "@comma/core/contract";
import {
  TEAM_NAME_MAX,
  TEAM_NAME_MIN,
  TEAM_SLUG_MAX,
  teamSlugFormatValid,
  teamSlugFromName,
  teamSlugInput,
} from "@comma/core/team-workspace-slug";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { Dialog } from "@comma/ui/components/dialog";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { CheckIcon } from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { useEffect, useState } from "react";

/** How long the slug rests before its availability is asked (the server allows a check every 2 s, 30 at once). */
export const SLUG_CHECK_DELAY_MS = 400;

type SlugStatus =
  | "empty"
  | "checking"
  | "available"
  | "taken"
  | "reserved"
  | "invalid"
  /** The check failed (offline, limited): the server decides on create. */
  | "unknown";

function errorCode(error: unknown): string | undefined {
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === "string" ? code : undefined;
}

/**
 * Creates a self-serve Team Workspace: a name, and the URL slug it suggests until the person edits the slug. The core
 * creates it and makes it the workspace the app works in; `onCreated` hears it before the dialog closes.
 */
export function CreateTeamWorkspaceDialog({
  onClose,
  onCreated,
}: {
  onClose: () => void;
  onCreated: (created: CreatedTeamWorkspace) => void;
}) {
  const m = useCommaMessages();
  const call = useCall();
  const [name, setName] = useState("");
  const [slug, setSlug] = useState("");
  /** The person typed a slug: the name no longer changes it. */
  const [slugEdited, setSlugEdited] = useState(false);
  /** What is known of `checked.slug`: a status for another slug is stale. */
  const [checked, setChecked] = useState<{ slug: string; status: SlugStatus }>({
    slug: "",
    status: "empty",
  });
  const [nameError, setNameError] = useState<string>();
  const [formError, setFormError] = useState<string>();
  const [pending, setPending] = useState(false);

  const slugStatus: SlugStatus =
    slug === "" ? "empty" : checked.slug === slug ? checked.status : "checking";

  useEffect(() => {
    if (slug === "") return undefined;
    let current = true;
    // Typing intent, as hover intent: the slug is asked about once it rests.
    const cancel = uiClock.after(SLUG_CHECK_DELAY_MS, () => {
      if (!teamSlugFormatValid(slug)) {
        setChecked({ slug, status: "invalid" });
        return;
      }
      call("teamWorkspaces.checkSlug", { slug }).then(
        (answer) => {
          if (!current) return;
          setChecked({
            slug,
            status: answer.available
              ? "available"
              : answer.reason === "reserved"
                ? "reserved"
                : answer.reason === "invalid_format"
                  ? "invalid"
                  : "taken",
          });
        },
        () => {
          if (current) setChecked({ slug, status: "unknown" });
        }
      );
    });
    return () => {
      current = false;
      cancel();
    };
  }, [call, slug]);

  // The field says only why a URL is refused; otherwise it keeps one helper line, so it never shifts while typing.
  const slugError =
    slugStatus === "taken"
      ? m.workspace_create_slug_taken()
      : slugStatus === "reserved"
        ? m.workspace_create_slug_reserved()
        : slugStatus === "invalid"
          ? m.workspace_create_slug_invalid()
          : undefined;
  const slugRefused = slugError !== undefined;
  const slugState =
    slugStatus === "checking" ? (
      <LoadingIndicator label={m.workspace_create_slug_checking()} />
    ) : slugStatus === "available" ? (
      <CheckIcon aria-hidden="true" className="size-4 text-fg-success-primary" />
    ) : undefined;
  const trimmedName = name.trim();
  const canSubmit = !pending && trimmedName.length >= TEAM_NAME_MIN && !slugRefused;

  const submit = async () => {
    if (!canSubmit) return;
    setPending(true);
    setFormError(undefined);
    try {
      const created = await call("teamWorkspaces.create", {
        name: trimmedName,
        ...(slug ? { slug } : {}),
      });
      onCreated(created);
      onClose();
    } catch (failure) {
      switch (errorCode(failure)) {
        case "slug_taken":
          setChecked({ slug, status: "taken" });
          break;
        case "reserved_slug":
          setChecked({ slug, status: "reserved" });
          break;
        case "invalid_slug":
          setChecked({ slug, status: "invalid" });
          break;
        case "invalid_name":
          setNameError(m.workspace_create_name_invalid());
          break;
        case "self_serve_org_limit_reached":
          setFormError(m.workspace_create_limit());
          break;
        case "rate_limited":
          setFormError(m.workspace_create_rate_limited());
          break;
        case "forbidden":
          setFormError(m.workspace_create_forbidden());
          break;
        default:
          setFormError(m.workspace_create_failed());
      }
    } finally {
      setPending(false);
    }
  };

  return (
    <Dialog
      isOpen
      isDismissable={!pending}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={m.workspace_create_title()}
      description={m.workspace_create_description()}
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          disabled: pending,
          onPress: onClose,
        },
        {
          label: pending
            ? m.workspace_create_submitting()
            : m.workspace_create_submit(),
          hierarchy: "primary",
          disabled: !canSubmit,
          onPress: () => void submit(),
        },
      ]}
    >
      <div className="flex w-full flex-col gap-lg" data-testid="create-team-workspace">
        <InputField
          // oxlint-disable-next-line jsx-a11y/no-autofocus -- the dialog opens to type its name.
          autoFocus
          className="w-full"
          disabled={pending}
          label={m.workspace_create_name_label()}
          maxLength={TEAM_NAME_MAX}
          placeholder={m.workspace_create_name_placeholder()}
          value={name}
          onChange={(event) => {
            const next = event.target.value;
            setName(next);
            setNameError(undefined);
            setFormError(undefined);
            if (!slugEdited) setSlug(teamSlugFromName(next));
          }}
          {...(nameError ? { errorMessage: nameError } : {})}
        />
        <InputField
          autoComplete="off"
          className="w-full"
          disabled={pending}
          label={m.workspace_create_slug_label()}
          leadingText="comma.surf/"
          maxLength={TEAM_SLUG_MAX}
          placeholder={m.workspace_create_slug_placeholder()}
          value={slug}
          onChange={(event) => {
            const next = teamSlugInput(event.target.value);
            setSlug(next);
            // Emptied, the slug follows the name again.
            setSlugEdited(next !== "");
            setFormError(undefined);
          }}
          {...(slugState ? { trailingIcon: slugState } : {})}
          {...(slugError
            ? { errorMessage: slugError }
            : { hint: m.workspace_create_slug_hint() })}
        />
        {formError ? (
          <p className="text-sm text-error-primary" role="alert">
            {formError}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}
