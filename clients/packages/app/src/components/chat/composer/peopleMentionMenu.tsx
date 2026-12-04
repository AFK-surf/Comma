import { requestMentionPlainText, shareMentionPlainText } from "@comma/core/chat";
import type { FileSource } from "@comma/core/contract";
import type { AiInputMenuGroup, AiInputMenuItem } from "@comma/ui/components/ai-input";
import { ArrowUpRightIcon, PeopleGroupIcon } from "@comma/ui/components/icons";
import type { ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import type {
  ComposerRequestMentionItem,
  ComposerShareMentionItem,
} from "./useComposerMentionSources";

export interface PeopleMentionEntry {
  key: string;
  name: string;
  email?: string | null | undefined;
  avatar?: FileSource | undefined;
  share?: ComposerShareMentionItem | undefined;
  requests: ComposerRequestMentionItem[];
}

const collaborateIcon = <PeopleGroupIcon />;
const requestIcon = <ArrowUpRightIcon />;

/**
 * The "@" menu's People section: one row per person, merging collaboration and
 * Task request targets. Picking a person with more than one way to work with
 * them opens a second level to choose Collaborate or Request their Comma; a
 * person with only one available action is picked directly.
 */
export function peopleMentionMenu(
  shares: readonly ComposerShareMentionItem[],
  requests: readonly ComposerRequestMentionItem[],
  labels: {
    peopleGroupLabel: string;
    collaborateLabel: string;
    /** What Collaborate does, in plain words: the choice's tooltip. */
    collaborateHint: string;
    requestLabel: string;
    /** What Request their Comma does, in plain words: the choice's tooltip. */
    requestHint: string;
    noResultsLabel: string;
  },
  renderAvatar: (person: PeopleMentionEntry) => ReactNode
): AiInputMenuGroup {
  const {
    peopleGroupLabel,
    collaborateLabel,
    collaborateHint,
    requestLabel,
    requestHint,
    noResultsLabel,
  } = labels;
  const entries: PeopleMentionEntry[] = [];
  const byUserId = new Map<string, PeopleMentionEntry>();

  for (const share of shares) {
    if (byUserId.has(share.userId)) continue;
    const entry: PeopleMentionEntry = {
      key: `user:${share.userId}`,
      name: share.name,
      email: share.email,
      avatar: share.avatar ?? undefined,
      share,
      requests: [],
    };
    entries.push(entry);
    byUserId.set(share.userId, entry);
  }

  for (const request of requests) {
    if (request.full) continue;
    const requestAvatar: FileSource | undefined = request.avatarRevision
      ? {
          source: "target-avatar",
          grant: request.grantId,
          revision: request.avatarRevision,
        }
      : undefined;
    const existing = request.userId ? byUserId.get(request.userId) : undefined;
    if (existing) {
      existing.requests.push(request);
      existing.avatar ??= requestAvatar;
      existing.email ??= request.email;
      continue;
    }
    const entry: PeopleMentionEntry = {
      key: request.userId ? `user:${request.userId}` : `grant:${request.grantId}`,
      name: request.name,
      email: request.email,
      avatar: requestAvatar,
      requests: [request],
    };
    entries.push(entry);
    if (request.userId) byUserId.set(request.userId, entry);
  }

  const nameCounts = new Map<string, number>();
  for (const entry of entries) {
    nameCounts.set(entry.name, (nameCounts.get(entry.name) ?? 0) + 1);
  }

  const collaborateTokenIconMarkup = renderToStaticMarkup(collaborateIcon) || undefined;
  const requestTokenIconMarkup = renderToStaticMarkup(requestIcon) || undefined;

  const items: AiInputMenuItem[] = [];
  for (const entry of entries) {
    const choices: AiInputMenuItem[] = [];
    if (entry.share) {
      choices.push({
        id: `share:${entry.share.userId}`,
        opaqueId: true,
        label: collaborateLabel,
        tooltip: collaborateHint,
        icon: collaborateIcon,
        tokenLabel: entry.name,
        ...(collaborateTokenIconMarkup
          ? { tokenIconMarkup: collaborateTokenIconMarkup }
          : {}),
        plainText: shareMentionPlainText(entry.name, entry.share.userId),
        data: { kind: "share", userId: entry.share.userId },
      });
    }
    for (const request of entry.requests) {
      choices.push({
        id: `request:${request.grantId}`,
        opaqueId: true,
        label: requestLabel,
        tooltip: requestHint,
        ...(entry.requests.length > 1 && request.workspace
          ? { description: request.workspace }
          : {}),
        icon: requestIcon,
        tokenLabel: entry.name,
        ...(requestTokenIconMarkup ? { tokenIconMarkup: requestTokenIconMarkup } : {}),
        plainText: requestMentionPlainText(entry.name, request.grantId),
        data: { kind: "request", grantId: request.grantId },
      });
    }
    if (choices.length === 0) continue;

    const disambiguator =
      (nameCounts.get(entry.name) ?? 0) > 1
        ? entry.email || entry.requests[0]?.workspace || undefined
        : undefined;
    const keywords = [
      ...new Set(
        [entry.email, ...entry.requests.map((request) => request.workspace)].filter(
          (value): value is string => Boolean(value)
        )
      ),
    ];
    const icon = renderAvatar(entry);

    if (choices.length === 1) {
      const only = choices[0]!;
      items.push({
        ...only,
        label: entry.name,
        ...(disambiguator ? { description: disambiguator } : {}),
        icon,
        keywords,
      });
      continue;
    }

    const rowId = `person:${entry.key}`;
    items.push({
      id: rowId,
      opaqueId: true,
      label: entry.name,
      ...(disambiguator ? { description: disambiguator } : {}),
      icon,
      keywords,
      browseGroupId: rowId,
      browse: {
        compact: true,
        label: entry.name,
        title: entry.name,
        searchPlaceholder: entry.name,
        emptyLabel: noResultsLabel,
        noResultsLabel,
        groups: [{ id: `${rowId}/actions`, items: choices }],
      },
    });
  }

  return {
    id: "people",
    label: peopleGroupLabel,
    items,
  };
}
