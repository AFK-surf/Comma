import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import { useState } from "react";
import { messages } from "./messages";
import { useApi, useResource } from "./resource";
import { FormSection, SettingsPage, useWrite } from "./settingsForm";

const t = messages.personalLink;

export function personalLinkReturn(
  origin: string | null | undefined,
  grant: string,
  state: string
) {
  if (!origin || !/^[a-f0-9]{32}$/.test(state)) return undefined;
  let url: URL;
  try {
    url = new URL(origin);
  } catch {
    return undefined;
  }
  if (url.origin !== origin) return undefined;
  if (
    url.protocol !== "https:" &&
    !(url.protocol === "http:" && ["localhost", "127.0.0.1"].includes(url.hostname))
  )
    return undefined;
  url.hash = `grant=${encodeURIComponent(grant)}&state=${state}`;
  return url.href;
}

export function PersonalLinkPage() {
  const api = useApi();
  const [request] = useState(() => new URLSearchParams(location.search).get("request"));
  const [state] = useState(
    () => new URLSearchParams(location.search).get("state") ?? ""
  );
  const [org, setOrg] = useState("");
  const write = useWrite();
  const [resource, retry] = useResource("personal-link-request", () =>
    request && /^[a-f0-9]{32}$/.test(state)
      ? api.describePersonalLink(request)
      : Promise.resolve(null)
  );

  return (
    <SettingsPage
      description={t.description}
      onRetry={retry}
      resource={resource}
      title={t.title}
    >
      {(data) => {
        if (!request || !data || !personalLinkReturn(data.comma_origin, "", state))
          return <p role="alert">{t.invalid}</p>;
        const selected = data.orgs.find((candidate) => candidate.org_slug === org);
        return (
          <FormSection title={t.account(data.comma_email)}>
            {data.orgs.length === 0 ? (
              <p>{t.noOrganizations}</p>
            ) : (
              <>
                <Dropdown
                  disabled={write.busy}
                  items={data.orgs.map((candidate) => ({
                    id: candidate.org_slug,
                    label: candidate.org_name,
                  }))}
                  label={t.organization}
                  onChange={setOrg}
                  size="sm"
                  value={org}
                />
                {selected?.linked && !selected.linked_to_this_account ? (
                  <p className="bft-form-section-note">{t.replace}</p>
                ) : null}
                {write.error ? (
                  <p className="bft-dialog-error" role="alert">
                    {write.error}
                  </p>
                ) : null}
                <Button
                  disabled={!selected || write.busy}
                  hierarchy="primary"
                  onPress={() =>
                    write.run(
                      () => api.approvePersonalLink(org, request),
                      ({ grant }) => {
                        const url = personalLinkReturn(data.comma_origin, grant, state);
                        if (url) location.replace(url);
                      }
                    )
                  }
                  size="medium"
                >
                  {t.approve}
                </Button>
              </>
            )}
          </FormSection>
        );
      }}
    </SettingsPage>
  );
}
