// App Information: is what the store shows about the app right (its state, categories, where it sells and how it is
// priced), and where to change it. Nothing here changes App Store Connect; the link opens the page that does.
import type { AscAppInfo } from "@comma/core/contract";
import { formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { ArrowUpRightIcon, CircleInfoIcon } from "@comma/ui/components/icons";
import { openUrlInExternalBrowser } from "../chat/thread/inline/linkActions";
import { AscCard, AscEmpty, AscField, AscSection, AscState } from "./AscKit";
import { ascCategoryLabel } from "./ascViews";

// App Store Connect names a territory by its three-letter code (`USA`); Intl wants two.
const territoryRegion: Record<string, string> = {
  USA: "US",
  CHN: "CN",
  JPN: "JP",
  GBR: "GB",
  DEU: "DE",
  FRA: "FR",
  KOR: "KR",
  CAN: "CA",
  AUS: "AU",
  HKG: "HK",
  TWN: "TW",
  SGP: "SG",
};

/** The App Store Connect page of the app's information, where its categories, availability and price change. */
const ascAppPage = (appId: string) =>
  `https://appstoreconnect.apple.com/apps/${encodeURIComponent(appId)}/distribution/info`;

export function AscAppInfoView({ data }: { data: AscAppInfo }) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const info = data.app_infos[0];
  const region = (code: string | null) => {
    if (!code) return messages.asc_info_none();
    try {
      return (
        new Intl.DisplayNames([locale], { type: "region" }).of(
          territoryRegion[code] ?? code
        ) ?? code
      );
    } catch {
      return code;
    }
  };
  if (!info && !data.availability && !data.price_schedule)
    return (
      <AscEmpty
        icon={<CircleInfoIcon className="size-6" />}
        title={messages.asc_info_empty_title()}
        body={messages.asc_info_empty_body()}
      />
    );
  const availability = data.availability;
  const share = availability?.total_territory_count
    ? availability.available_territory_count / availability.total_territory_count
    : 0;
  const prices = data.price_schedule;
  return (
    <div className="flex flex-col gap-3xl">
      {info ? (
        <AscSection title={messages.asc_info_store()}>
          <AscCard>
            <AscField
              label={messages.asc_info_status()}
              value={<AscState state={info.app_store_state} />}
            />
            <AscField
              label={messages.asc_info_primary()}
              value={
                ascCategoryLabel(info.primary_category, messages) ??
                messages.asc_info_none()
              }
            />
            <AscField
              label={messages.asc_info_secondary()}
              value={
                ascCategoryLabel(info.secondary_category, messages) ??
                messages.asc_info_none()
              }
            />
          </AscCard>
        </AscSection>
      ) : null}
      {availability ? (
        <AscSection title={messages.asc_info_availability()}>
          <AscCard>
            <div className="flex flex-col gap-sm px-lg py-md">
              <div className="flex items-baseline justify-between gap-lg">
                <span className="text-sm text-tertiary">
                  {messages.asc_info_territories_label()}
                </span>
                <span className="text-sm tabular-nums text-tertiary">
                  <span className="text-md font-semibold text-primary">
                    {formatNumber(availability.available_territory_count, locale)}
                  </span>
                  {" / "}
                  {formatNumber(availability.total_territory_count, locale)}
                </span>
              </div>
              <div
                aria-hidden
                className="comma-asc-track h-1 overflow-hidden rounded-full"
              >
                <span
                  className="block h-full rounded-full bg-fg-tertiary"
                  style={{ width: `${Math.round(share * 1000) / 10}%` }}
                />
              </div>
            </div>
            <AscField
              label={messages.asc_info_new_territories()}
              value={
                availability.available_in_new_territories
                  ? messages.asc_info_new_yes()
                  : messages.asc_info_new_no()
              }
            />
          </AscCard>
        </AscSection>
      ) : null}
      {prices ? (
        <AscSection title={messages.asc_info_price()}>
          <AscCard>
            <AscField
              label={messages.asc_info_base_territory()}
              value={region(prices.base_territory)}
            />
            <AscField
              label={messages.asc_info_other_territories()}
              value={
                prices.manual_price_count > 1
                  ? messages.asc_info_manual_prices({
                      count: prices.manual_price_count - 1,
                    })
                  : messages.asc_info_auto_prices()
              }
            />
          </AscCard>
        </AscSection>
      ) : null}
      {data.app_id ? (
        <div className="flex">
          <Button
            hierarchy="secondary-gray"
            iconTrailing={<ArrowUpRightIcon />}
            onPress={() => void openUrlInExternalBrowser(ascAppPage(data.app_id!))}
            size="medium"
          >
            {messages.asc_info_edit_in_asc()}
          </Button>
        </div>
      ) : null}
    </div>
  );
}
