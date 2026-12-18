// In-App Purchases: what the app sells and whether each one is on sale, and each product's ID to copy into code.
// Subscriptions come first, by group, as the store shows them; one-off purchases after.
import type { AscIap } from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { ShoppingBagIcon } from "@comma/ui/components/icons";
import {
  AscCard,
  AscCopyValue,
  AscEmpty,
  AscSection,
  AscState,
  AscTag,
  AscTrail,
} from "./AscKit";
import { ascKindLabel } from "./ascViews";

type Product = {
  id: string;
  name: string | null;
  product_id: string | null;
  kind: string | null;
  state: string | null;
};

function ProductRows({ products }: { products: Product[] }) {
  const messages = useCommaMessages();
  return (
    <AscCard>
      {products.map((product) => (
        <div
          key={product.id}
          className="flex min-h-11 min-w-0 items-center gap-lg px-lg py-md"
          data-product-row={product.id}
        >
          <div className="flex min-w-0 flex-1 flex-col gap-xs">
            <span className="flex h-5 min-w-0 items-center gap-sm">
              <span className="truncate text-sm font-medium text-primary">
                {product.name ?? messages.asc_iap_unnamed()}
              </span>
              {ascKindLabel(product.kind, messages) ? (
                <AscTag>{ascKindLabel(product.kind, messages)}</AscTag>
              ) : null}
            </span>
            {product.product_id ? (
              <span className="flex min-w-0">
                <AscCopyValue
                  label={messages.asc_iap_copy_id()}
                  value={product.product_id}
                />
              </span>
            ) : null}
          </div>
          <AscTrail>
            <AscState state={product.state} />
          </AscTrail>
        </div>
      ))}
    </AscCard>
  );
}

export function AscIapView({ data }: { data: AscIap }) {
  const messages = useCommaMessages();
  const groups = data.subscription_groups.filter((group) => group.subscriptions.length);
  if (!data.in_app_purchases.length && !groups.length)
    return (
      <AscEmpty
        icon={<ShoppingBagIcon className="size-6" />}
        title={messages.asc_iap_empty_title()}
        body={messages.asc_iap_empty_body()}
      />
    );
  return (
    <div className="flex flex-col gap-3xl">
      {groups.map((group) => (
        <AscSection
          key={group.id}
          title={
            group.reference_name
              ? messages.asc_iap_group({ group: group.reference_name })
              : messages.asc_iap_subscriptions()
          }
        >
          <ProductRows
            products={group.subscriptions.map((sub) => ({
              id: sub.id,
              name: sub.name,
              product_id: sub.product_id,
              kind: sub.subscription_period,
              state: sub.state,
            }))}
          />
        </AscSection>
      ))}
      {data.in_app_purchases.length ? (
        <AscSection title={messages.asc_iap_products()}>
          <ProductRows
            products={data.in_app_purchases.map((item) => ({
              id: item.id,
              name: item.name,
              product_id: item.product_id,
              kind: item.in_app_purchase_type,
              state: item.state,
            }))}
          />
        </AscSection>
      ) : null}
    </div>
  );
}
