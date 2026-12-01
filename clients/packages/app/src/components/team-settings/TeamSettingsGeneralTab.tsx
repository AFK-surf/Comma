// Settings › Team Workspace › General: the org profile (icon, name, team URL, default language) that an owner or
// admin edits and every member reads, and leaving the workspace.
import {
  useCall,
  type TeamAdminGeneral,
  type TeamAdminOverview,
  type TeamSlugAvailability,
} from "@comma/core-client";
import { uiClock } from "@comma/ui/clock";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { ChevronRightSmallIcon } from "@comma/ui/components/icons";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { toast } from "@comma/ui/components/toast";
import { useEffect, useRef, useState } from "react";
import { AvatarCropDialog } from "../profile/AvatarCropDialog";
import { avatarTypes, isAcceptedAvatarFile } from "../profile/avatarImage";
import { useAvatarUrl } from "../useProfileAvatarUrl";
import {
  consoleSection,
  factItem,
  roleLabel,
  teamCategoryIds,
  teamStateSections,
  type Messages,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";
import { TeamLeaveDialog } from "./TeamLeaveDialog";

/** `Organization.@max_icon_chars`: the longest icon data URL CFT keeps. */
export const maxTeamIconChars = 512_000;
const slugPattern = /^[a-z0-9](?:[a-z0-9]|-(?!-)){1,38}[a-z0-9]$/;
const slugCheckDelayMs = 350;
const teamUrlHost = "comma.surf";

/** What a refused save says, by the server's code. */
export function teamSaveError(m: Messages, code: string | undefined): string {
  switch (code) {
    case "slug_taken":
      return m.team_settings_slug_taken();
    case "reserved_slug":
      return m.team_settings_slug_reserved();
    case "invalid_slug":
      return m.team_settings_slug_invalid();
    case "invalid_name":
      return m.team_settings_name_invalid();
    case "invalid_icon":
      return m.team_settings_icon_invalid();
    case "insufficient_role":
    case "forbidden":
      return m.team_settings_save_forbidden();
    default:
      return m.team_settings_save_failed();
  }
}

const codeOf = (error: unknown) =>
  typeof error === "object" && error !== null && "code" in error
    ? String((error as { code: unknown }).code)
    : undefined;

function readDataUrl(file: Blob): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.addEventListener("load", () => resolve(String(reader.result)));
    reader.addEventListener("error", () => reject(reader.error));
    reader.readAsDataURL(file);
  });
}

/** The org's icon, or its initial on a plain tile while it has none. */
export function TeamOrgIcon({
  workspace,
  general,
  size = "md",
}: {
  workspace: string;
  general: Pick<TeamAdminGeneral, "name" | "has_icon" | "icon_hash">;
  size?: "sm" | "md";
}) {
  const url = useAvatarUrl(
    general.has_icon && general.icon_hash
      ? { source: "team-icon", workspace, revision: general.icon_hash }
      : undefined
  );
  const box =
    size === "md" ? "size-10 rounded-lg text-md" : "size-6 rounded-md text-xs";
  return (
    <span
      aria-hidden="true"
      className={`inline-flex shrink-0 items-center justify-center overflow-hidden border-[0.5px] border-primary bg-secondary font-medium text-secondary ${box}`}
    >
      {url ? (
        <img alt="" className="size-full object-cover" src={url} />
      ) : (
        (general.name.trim()[0] ?? "").toUpperCase()
      )}
    </span>
  );
}

function TeamNameDialog({
  ctx,
  current,
  onClose,
}: {
  ctx: TeamSettingsContext;
  current: string;
  onClose: () => void;
}) {
  const { m } = ctx;
  const call = useCall();
  const [name, setName] = useState(current);
  const [error, setError] = useState<string>();
  const [pending, setPending] = useState(false);
  const trimmed = name.trim();
  const invalid = trimmed.length < 2 || trimmed.length > 80;
  const save = async () => {
    setPending(true);
    try {
      await call("teamAdmin.updateGeneral", {
        workspace: ctx.workspace,
        name: trimmed,
      });
      toast.success(m.team_settings_saved());
      onClose();
    } catch (failure) {
      setError(teamSaveError(m, codeOf(failure)));
    } finally {
      setPending(false);
    }
  };
  return (
    <Dialog
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          onPress: onClose,
        },
        {
          label: m.settings_profile_save(),
          hierarchy: "primary",
          disabled: pending || invalid || trimmed === current,
          onPress: () => void save(),
        },
      ]}
      description={m.team_settings_name_description()}
      input={{
        "aria-label": m.team_settings_name(),
        autoFocus: true,
        maxLength: 80,
        ...(error ? { errorMessage: error } : {}),
        onChange: (event) => {
          setName(event.target.value);
          setError(undefined);
        },
        value: name,
      }}
      isDismissable
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={m.team_settings_name_edit()}
      variant="input"
    />
  );
}

type SlugCheck =
  | { state: "idle" }
  | { state: "checking"; slug: string }
  | { state: "done"; slug: string; answer: TeamSlugAvailability }
  | { state: "failed"; slug: string };

/** What the slug field says under it: the rule, the live availability, or why the save was refused. */
export function slugHint(
  m: Messages,
  slug: string,
  current: string,
  check: SlugCheck
): { hint?: string; error?: string } {
  if (!slug) return { hint: m.team_settings_slug_rule() };
  if (slug === current) return { hint: m.team_settings_slug_unchanged() };
  if (!slugPattern.test(slug)) return { error: m.team_settings_slug_invalid() };
  if (check.state === "checking" || check.state === "idle" || check.slug !== slug)
    return { hint: m.team_settings_slug_checking() };
  if (check.state === "failed") return { hint: m.team_settings_slug_check_failed() };
  if (check.answer.available) return { hint: m.team_settings_slug_available() };
  return {
    error:
      check.answer.reason === "taken"
        ? m.team_settings_slug_taken()
        : check.answer.reason === "reserved"
          ? m.team_settings_slug_reserved()
          : m.team_settings_slug_invalid(),
  };
}

function TeamSlugDialog({
  ctx,
  current,
  onClose,
}: {
  ctx: TeamSettingsContext;
  current: string;
  onClose: () => void;
}) {
  const { m } = ctx;
  const call = useCall();
  const [slug, setSlug] = useState(current);
  const [check, setCheck] = useState<SlugCheck>({ state: "idle" });
  const [saveError, setSaveError] = useState<string>();
  const [pending, setPending] = useState(false);
  const normalized = slug.trim().toLowerCase();
  const needsCheck = normalized !== current && slugPattern.test(normalized);

  // One check per pause in typing; a newer value drops the answer to an older one.
  useEffect(() => {
    if (!needsCheck) return undefined;
    let live = true;
    setCheck({ state: "checking", slug: normalized });
    const cancel = uiClock.after(slugCheckDelayMs, () => {
      call("teamAdmin.checkSlug", { slug: normalized }).then(
        (answer) => {
          if (live) setCheck({ state: "done", slug: normalized, answer });
        },
        () => {
          if (live) setCheck({ state: "failed", slug: normalized });
        }
      );
    });
    return () => {
      live = false;
      cancel();
    };
  }, [call, needsCheck, normalized]);

  const { hint, error } = slugHint(m, normalized, current, check);
  const blocked =
    !needsCheck ||
    Boolean(error) ||
    (check.state === "checking" && check.slug === normalized);
  const save = async () => {
    setPending(true);
    try {
      await call("teamAdmin.updateGeneral", {
        workspace: ctx.workspace,
        slug: normalized,
      });
      toast.success(m.team_settings_saved());
      onClose();
    } catch (failure) {
      setSaveError(teamSaveError(m, codeOf(failure)));
    } finally {
      setPending(false);
    }
  };
  const shownError = saveError ?? error;
  return (
    <Dialog
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          onPress: onClose,
        },
        {
          label: m.settings_profile_save(),
          hierarchy: "primary",
          disabled: pending || blocked,
          onPress: () => void save(),
        },
      ]}
      description={m.team_settings_slug_dialog_description()}
      input={{
        "aria-label": m.team_settings_slug(),
        autoFocus: true,
        maxLength: 40,
        ...(shownError ? { errorMessage: shownError } : hint ? { hint } : {}),
        onChange: (event) => {
          setSlug(event.target.value);
          setSaveError(undefined);
        },
        value: slug,
      }}
      isDismissable
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={m.team_settings_slug_edit()}
      variant="input"
    />
  );
}

function editButton(label: string, value: string, onPress: () => void) {
  return (
    <Button
      aria-label={`${label}: ${value}`}
      className="max-w-72 gap-xs text-quaternary"
      hierarchy="link-gray"
      iconTrailing={<ChevronRightSmallIcon className="size-4 shrink-0" />}
      onPress={onPress}
      size="sm"
    >
      <span className="max-w-64 truncate tabular-nums">{value}</span>
    </Button>
  );
}

const localeItems = (m: Messages) => [
  { id: "en", label: m.team_settings_language_en() },
  { id: "zh_Hans", label: m.team_settings_language_zh() },
];

export function useTeamSettingsGeneralTab(
  ctx: TeamSettingsContext
): SettingsCategoryDefinition {
  const { m } = ctx;
  const call = useCall();
  const [editing, setEditing] = useState<"name" | "slug" | null>(null);
  const [leaveOpen, setLeaveOpen] = useState(false);
  const [iconFile, setIconFile] = useState<File>();
  const [iconError, setIconError] = useState<string>();
  const [iconPending, setIconPending] = useState(false);
  const [localePending, setLocalePending] = useState(false);
  const fileInput = useRef<HTMLInputElement>(null);
  const overview: TeamAdminOverview | null = ctx.value?.overview ?? null;

  const base = {
    id: teamCategoryIds.general,
    icon: "team-general" as const,
    label: m.team_settings_general(),
    keywords: ["organization", "team", "slug", "leave", "组织", "团队", "退出"],
  };
  const state = teamStateSections(ctx, "team.general");
  if (state || !overview) return { ...base, sections: state ?? [] };

  const { general, permissions } = overview;
  const canEdit = permissions.capabilities.can_update_org;

  const saveIcon = async (icon: string | null) => {
    setIconPending(true);
    setIconError(undefined);
    try {
      await call("teamAdmin.updateGeneral", { workspace: ctx.workspace, icon });
    } catch (failure) {
      setIconError(teamSaveError(m, codeOf(failure)));
    } finally {
      setIconPending(false);
    }
  };
  const confirmIcon = async (file: File) => {
    const dataUrl = await readDataUrl(file);
    setIconFile(undefined);
    if (dataUrl.length > maxTeamIconChars) {
      setIconError(m.team_settings_icon_too_large());
      return;
    }
    await saveIcon(dataUrl);
  };
  const chooseIcon = (file: File | undefined) => {
    if (!file) return;
    if (!isAcceptedAvatarFile(file)) {
      setIconError(m.team_settings_icon_invalid());
      return;
    }
    setIconError(undefined);
    setIconFile(file);
  };
  const saveLocale = async (locale: string) => {
    if (locale === general.default_locale) return;
    setLocalePending(true);
    try {
      await call("teamAdmin.updateGeneral", {
        workspace: ctx.workspace,
        defaultLocale: locale,
      });
    } catch (failure) {
      toast.error(teamSaveError(m, codeOf(failure)));
    } finally {
      setLocalePending(false);
    }
  };

  const localeLabel =
    localeItems(m).find((item) => item.id === general.default_locale)?.label ??
    m.team_settings_language_en();
  const teamUrl = `${teamUrlHost}/${general.slug}`;

  const iconItem: SettingsPanelItem = {
    id: "team.general.icon",
    title: m.team_settings_icon(),
    description: m.team_settings_icon_description(),
    ...(iconError ? { errorMessage: iconError } : {}),
    control: {
      type: "custom",
      content: (
        <div className="flex items-center gap-md">
          {canEdit ? (
            <>
              {general.has_icon ? (
                <Button
                  disabled={iconPending}
                  hierarchy="link-gray"
                  onPress={() => void saveIcon(null)}
                  size="sm"
                >
                  {m.settings_profile_remove_avatar()}
                </Button>
              ) : null}
              <Button
                disabled={iconPending}
                hierarchy="secondary-gray"
                onPress={() => fileInput.current?.click()}
                size="sm"
              >
                {general.has_icon
                  ? m.team_settings_icon_change()
                  : m.team_settings_icon_upload()}
              </Button>
              <input
                ref={fileInput}
                accept={avatarTypes.join(",")}
                aria-label={m.team_settings_icon_upload()}
                className="hidden"
                onChange={(event) => {
                  chooseIcon(event.target.files?.[0]);
                  event.target.value = "";
                }}
                type="file"
              />
            </>
          ) : null}
          <TeamOrgIcon general={general} workspace={ctx.workspace} />
        </div>
      ),
    },
  };

  const sections: SettingsPanelSection[] = [
    {
      id: "team.general.organization",
      title: m.team_settings_organization(),
      ...(canEdit ? {} : { description: m.team_settings_read_only() }),
      items: [
        iconItem,
        canEdit
          ? {
              id: "team.general.name",
              title: m.team_settings_name(),
              control: {
                type: "custom",
                content: editButton(m.team_settings_name_edit(), general.name, () =>
                  setEditing("name")
                ),
              },
            }
          : factItem("team.general.name", m.team_settings_name(), general.name),
        canEdit
          ? {
              id: "team.general.slug",
              title: m.team_settings_slug(),
              description: m.team_settings_slug_description(),
              keywords: ["slug", "url", "地址"],
              control: {
                type: "custom",
                content: editButton(m.team_settings_slug_edit(), teamUrl, () =>
                  setEditing("slug")
                ),
              },
            }
          : factItem("team.general.slug", m.team_settings_slug(), teamUrl, {
              description: m.team_settings_slug_description(),
            }),
        canEdit
          ? {
              id: "team.general.locale",
              title: m.team_settings_language(),
              description: m.team_settings_language_description(),
              control: {
                type: "dropdown",
                ariaLabel: m.team_settings_language(),
                disabled: localePending,
                items: localeItems(m),
                value: general.default_locale ?? "en",
                onChange: (locale: string) => void saveLocale(locale),
              },
            }
          : factItem("team.general.locale", m.team_settings_language(), localeLabel, {
              description: m.team_settings_language_description(),
            }),
        factItem(
          "team.general.role",
          m.team_settings_your_role(),
          roleLabel(m, general.my_role),
          { description: m.team_settings_your_role_description() }
        ),
      ],
    },
    ...consoleSection(ctx, "team.general", general.cft_dashboard_url),
    // Kept apart, last: leaving is the one step here that takes the workspace away.
    {
      id: "team.general.danger",
      title: m.settings_danger_zone(),
      items: [
        {
          id: "team.general.leave",
          title: m.team_settings_leave(),
          description: permissions.capabilities.is_sole_owner
            ? m.team_settings_sole_owner_hint()
            : m.team_settings_leave_description({ org: general.name }),
          control: {
            type: "custom",
            content: (
              <Button
                hierarchy="destructive"
                onPress={() => setLeaveOpen(true)}
                size="sm"
              >
                {m.team_settings_leave_button()}
              </Button>
            ),
          },
        },
      ],
    },
  ];

  return {
    ...base,
    sections,
    overlay: (
      <>
        {editing === "name" ? (
          <TeamNameDialog
            ctx={ctx}
            current={general.name}
            onClose={() => setEditing(null)}
          />
        ) : null}
        {editing === "slug" ? (
          <TeamSlugDialog
            ctx={ctx}
            current={general.slug}
            onClose={() => setEditing(null)}
          />
        ) : null}
        {iconFile ? (
          <AvatarCropDialog
            file={iconFile}
            onCancel={() => setIconFile(undefined)}
            onConfirm={confirmIcon}
          />
        ) : null}
        {leaveOpen ? (
          <TeamLeaveDialog
            ctx={ctx}
            orgName={general.name}
            soleOwner={permissions.capabilities.is_sole_owner}
            onClose={() => setLeaveOpen(false)}
            onOpenMembers={() => {
              setLeaveOpen(false);
              ctx.openCategory(teamCategoryIds.members);
            }}
          />
        ) : null}
      </>
    ),
  };
}
