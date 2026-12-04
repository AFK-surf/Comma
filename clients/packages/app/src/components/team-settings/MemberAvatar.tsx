import type { TeamAdminMember } from "@comma/core-client";
import { Avatar } from "@comma/ui/components/avatar";
import { useAvatarUrl } from "../useProfileAvatarUrl";

/** A member's face: their avatar when the row names one, their initials until it arrives or without one. */
export function MemberAvatar({
  member,
  name,
}: {
  member: TeamAdminMember;
  name: string;
}) {
  const url = useAvatarUrl(member.avatar ?? undefined);
  return <Avatar alt="" name={name} size="sm" {...(url ? { src: url } : {})} />;
}
