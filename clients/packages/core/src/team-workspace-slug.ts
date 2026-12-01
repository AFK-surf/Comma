// The slug of a new Team Workspace's Organization, as the server's policy (`BridgeForTeams.OrgSlug`) has it: 3 to 40 of
// `a-z0-9` and single inner hyphens, a letter or digit at each end. The reserved words stay the server's
// (`teamWorkspaces.checkSlug` answers `reserved`); this module only shapes what a person types.

export const TEAM_SLUG_MIN = 3;
export const TEAM_SLUG_MAX = 40;
/** The name of a new Team Workspace: 2 to 80 characters after trimming. */
export const TEAM_NAME_MIN = 2;
export const TEAM_NAME_MAX = 80;

const FORMAT = /^[a-z0-9](?:[a-z0-9]|-(?!-)){1,38}[a-z0-9]$/;

/** Whether `slug` has the server's format (not whether it is free or reserved). */
export function teamSlugFormatValid(slug: string): boolean {
  return FORMAT.test(slug);
}

/**
 * What a person typed in the slug field, as it can be kept while typing: lowercase, every run of other characters one
 * hyphen, no leading hyphen, at most {@link TEAM_SLUG_MAX}. A trailing hyphen stays, so `acme-` can become `acme-labs`.
 */
export function teamSlugInput(raw: string): string {
  return raw
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+/, "")
    .slice(0, TEAM_SLUG_MAX);
}

/**
 * The slug a name suggests, as the server makes it (`OrgSlug.slugify/2`): its ASCII letters and digits joined by single
 * hyphens. `""` when that is not a valid slug (a name in another script): the server then picks one.
 */
export function teamSlugFromName(name: string): string {
  const slug = name
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, TEAM_SLUG_MAX)
    .replace(/-+$/, "");
  return teamSlugFormatValid(slug) ? slug : "";
}
