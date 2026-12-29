import type {
  TaskRequestContact,
  TeamColleague,
  UpcomingMeetingItem,
} from "@comma/core/contract";
import type { Face } from "../people/AvatarStack";

/** What the initials of someone outside the workspace are filled with; white is read on each. */
const tints = [
  "#2f6bff",
  "#0a8558",
  "#c2570c",
  "#7a4dff",
  "#c9356f",
  "#0b7f9e",
  "#9a6400",
  "#a03bc4",
];

const tintOf = (key: string) => {
  let sum = 0x811c9dc5;
  for (const letter of key) sum = Math.imul(sum ^ letter.codePointAt(0)!, 0x01000193);
  return tints[(sum >>> 24) % tints.length]!;
};

export interface HomeSelfPerson {
  id?: string | null | undefined;
  name?: string | null | undefined;
  email?: string | null | undefined;
  avatarRevision?: string | null | undefined;
}

/**
 * Combines task-request contacts, org colleagues, and the signed-in user into a
 * single contact list for Home reminders/meetings so attendee avatars resolve
 * even on first load before visiting People or Settings.
 */
export function mergeHomePeople(
  contacts: readonly TaskRequestContact[] | null | undefined,
  colleagues: readonly TeamColleague[] | null | undefined,
  self?: HomeSelfPerson | undefined
): TaskRequestContact[] | undefined {
  const merged: TaskRequestContact[] = [...(contacts ?? [])];
  const indexById = new Map<string, number>();
  const indexByEmail = new Map<string, number>();
  const register = (contact: TaskRequestContact, idx: number) => {
    indexById.set(contact.id, idx);
    if (contact.email) indexByEmail.set(contact.email.toLowerCase(), idx);
  };
  merged.forEach(register);

  const upsert = (entry: {
    id: string;
    name: string | null;
    email: string | null;
    avatar: TaskRequestContact["avatar"];
  }) => {
    const emailKey = entry.email?.toLowerCase();
    const existingIdx =
      indexById.get(entry.id) ?? (emailKey ? indexByEmail.get(emailKey) : undefined);
    if (existingIdx !== undefined) {
      const prev = merged[existingIdx]!;
      merged[existingIdx] = {
        ...prev,
        name: prev.name || entry.name,
        email: prev.email || entry.email,
        avatar: prev.avatar ?? entry.avatar,
      };
      register(merged[existingIdx]!, existingIdx);
      return;
    }
    const next: TaskRequestContact = {
      id: entry.id,
      name: entry.name,
      email: entry.email,
      avatar: entry.avatar,
      sends: null,
      receives: [],
      waiting: null,
      lastAt: null,
      lastTitle: null,
    };
    const idx = merged.length;
    merged.push(next);
    register(next, idx);
  };

  for (const colleague of colleagues ?? []) {
    const id = colleague.commaUserId ?? colleague.bftUserId;
    if (!id && !colleague.email) continue;
    upsert({
      id: id || colleague.email!,
      name: colleague.name,
      email: colleague.email,
      avatar: colleague.avatar,
    });
  }

  if (self?.email || self?.id) {
    upsert({
      id: self.id || self.email!,
      name: self.name ?? null,
      email: self.email ?? null,
      avatar: self.avatarRevision
        ? { source: "avatar", revision: self.avatarRevision }
        : null,
    });
  }

  return merged.length > 0 ? merged : undefined;
}

/**
 * Who else is in a meeting, as faces: with their own picture where the reader
 * works with them, else with initials in a colour that stays theirs.
 */
export function meetingFaces(
  { attendees }: Pick<UpcomingMeetingItem, "attendees">,
  people: readonly TaskRequestContact[] | undefined
): Face[] {
  const byEmail = new Map<string, TaskRequestContact>();
  for (const person of people ?? []) {
    if (!person.email) continue;
    const emailKey = person.email.toLowerCase();
    const existing = byEmail.get(emailKey);
    if (!existing) {
      byEmail.set(emailKey, person);
    } else if ((!existing.avatar && person.avatar) || (!existing.name && person.name)) {
      byEmail.set(emailKey, {
        ...existing,
        name: existing.name || person.name,
        avatar: existing.avatar ?? person.avatar,
      });
    }
  }
  return (attendees ?? []).flatMap(({ email = null, name = null }, index) => {
    const key = email?.toLowerCase() || name;
    if (!key) return [];
    const known = email ? byEmail.get(email.toLowerCase()) : undefined;
    return [
      {
        id: `${key}:${index}`,
        name: known?.name || name,
        email,
        avatar: known?.avatar ?? null,
        tint: tintOf(key),
      },
    ];
  });
}
