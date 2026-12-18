// App Clip: what the App Clip card shows people (its subtitle in each language and its button), and changing it.
// The card stands first as people see it; each language's subtitle opens a change of subtitle and button.
import type { AscAppClips, AscStatus } from "@comma/core/contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { SquareCursorIcon } from "@comma/ui/components/icons";
import { TitleSwap } from "@comma/ui/components/title-swap";
import { AscAppIcon } from "./AscAppIcon";
import {
  AscCard,
  AscEmpty,
  AscRow,
  AscSection,
  AscSurface,
  AscTextAction,
  AscWell,
  useAscConfirm,
} from "./AscKit";
import { ascKindLabel } from "./ascViews";

type Clip = AscAppClips["app_clips"][number];
type Experience = Clip["default_experiences"][number];
type Localization = Experience["localizations"][number];

/** The longest subtitle App Store Connect takes. */
const SUBTITLE_MAX = 56;
const ACTIONS = ["OPEN", "VIEW", "PLAY"] as const;

/** The card's language: the one of the app's primary locale, else the first. */
const cardLocalization = (experience: Experience, primary: string | undefined) =>
  experience.localizations.find((l) => l.locale === primary) ??
  experience.localizations.find(
    (l) => primary && l.locale?.startsWith(primary.split("-")[0]!)
  ) ??
  experience.localizations[0];

export function AscAppClipsView({
  data,
  workspace,
  status,
}: {
  data: AscAppClips;
  workspace: string;
  status?: AscStatus | undefined;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const { ask, dialog } = useAscConfirm(workspace);
  const app =
    status?.apps.find((a) => a.id === status.default_app_id) ?? status?.apps[0];
  const language = (code: string | null) => {
    if (!code) return messages.asc_clip_language_unknown();
    try {
      return new Intl.DisplayNames([locale], { type: "language" }).of(code) ?? code;
    } catch {
      return code;
    }
  };
  const actionLabel = (action: string | null) =>
    ascKindLabel(action, messages) ?? messages.asc_kind_open();
  if (!data.app_clips.length)
    return (
      <AscEmpty
        icon={<SquareCursorIcon className="size-6" />}
        title={messages.asc_clip_empty_title()}
        body={messages.asc_clip_empty_body()}
      />
    );
  const edit = (experience: Experience, localization: Localization) =>
    ask({
      title: messages.asc_clip_edit_title(),
      subject: {
        label: messages.asc_subject_card(),
        value: language(localization.locale),
        detail: localization.subtitle ?? undefined,
      },
      description: messages.asc_clip_edit_desc({ max: SUBTITLE_MAX }),
      confirmLabel: messages.asc_save(),
      input: {
        label: messages.asc_clip_subtitle(),
        field: "subtitle",
        initial: localization.subtitle ?? "",
      },
      choice: {
        label: messages.asc_clip_button(),
        field: "clip_action",
        items: ACTIONS.map((action) => ({ id: action, label: actionLabel(action) })),
        initial: experience.action ?? "OPEN",
      },
      view: "app-clips",
      op: "",
      body: {
        experience_id: experience.id,
        localization_id: localization.id,
        locale: localization.locale,
      },
      done: messages.asc_done_saved(),
    });

  return (
    <div className="flex flex-col gap-3xl">
      {data.app_clips.flatMap((clip) =>
        clip.default_experiences.map((experience) => {
          const card = cardLocalization(experience, app?.primary_locale ?? undefined);
          return (
            <div key={experience.id} className="flex flex-col gap-3xl">
              <AscSection title={messages.asc_clip_card()}>
                <AscWell className="rounded-xl p-xl">
                  <AscSurface className="flex items-center gap-md rounded-2xl">
                    <AscAppIcon className="size-11" src={app?.icon_url} />
                    <div className="flex min-w-0 flex-1 flex-col gap-xxs">
                      <span className="truncate text-sm font-semibold text-primary">
                        {app?.name ?? clip.bundle_id}
                      </span>
                      <TitleSwap
                        className="text-xs text-tertiary"
                        identity={experience.id}
                        text={card?.subtitle || messages.asc_clip_no_subtitle()}
                      />
                    </div>
                    <span className="shrink-0 rounded-full bg-fg-primary px-lg py-xs text-sm font-semibold text-[color:var(--color-bg-primary)]">
                      <TitleSwap
                        identity={experience.id}
                        text={actionLabel(experience.action)}
                      />
                    </span>
                  </AscSurface>
                </AscWell>
              </AscSection>
              {experience.localizations.length ? (
                <AscSection title={messages.asc_clip_subtitles()}>
                  <AscCard>
                    {experience.localizations.map((localization) => (
                      <AscRow
                        key={localization.id}
                        title={language(localization.locale)}
                        subtitle={
                          <TitleSwap
                            className="block"
                            identity={localization.id}
                            text={
                              localization.subtitle || messages.asc_clip_no_subtitle()
                            }
                          />
                        }
                        trailing={
                          <AscTextAction
                            className="-mr-sm text-secondary"
                            onPress={() => edit(experience, localization)}
                          >
                            {messages.asc_clip_edit()}
                          </AscTextAction>
                        }
                      />
                    ))}
                  </AscCard>
                </AscSection>
              ) : null}
            </div>
          );
        })
      )}
      {dialog}
    </div>
  );
}
