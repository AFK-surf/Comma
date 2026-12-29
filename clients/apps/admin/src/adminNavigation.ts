export type AdminSection =
  | "overview"
  | "users"
  | "organizations"
  | "oauth"
  | "compute"
  | "cmft"
  | "billing"
  | "models-providers"
  | "guest"
  | "audit";

const defaultAdminSection: AdminSection = "users";
const sectionParam = "section";
// View-scoped parameters belong to the section that wrote them.
const viewParams = [
  "tenant",
  "registration",
  "user",
  "org",
  "cmft_tab",
  "cmft_org",
  "project",
  "model_tab",
];

export function adminSectionFromSearch(search: string): AdminSection {
  const section = new URLSearchParams(search).get(sectionParam);
  if (section === "free-models" || section === "hosted-models")
    return "models-providers";
  return section === "overview" ||
    section === "organizations" ||
    section === "oauth" ||
    section === "compute" ||
    section === "cmft" ||
    section === "billing" ||
    section === "models-providers" ||
    section === "guest" ||
    section === "audit"
    ? section
    : defaultAdminSection;
}

export function adminSectionHref(section: AdminSection, currentHref: string): string {
  const url = new URL(currentHref);
  for (const param of viewParams) url.searchParams.delete(param);
  if (section === defaultAdminSection) {
    url.searchParams.delete(sectionParam);
  } else {
    url.searchParams.set(sectionParam, section);
  }
  return `${url.pathname}${url.search}${url.hash}`;
}
