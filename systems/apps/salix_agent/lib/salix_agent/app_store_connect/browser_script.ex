defmodule SalixAgent.AppStoreConnect.BrowserScript do
  @moduledoc """
  Isolated browser evaluation script and tab matching helpers for server-side
  App Store Connect API Key provisioning from a signed-in Comma Browser tab.

  Security & stability invariants:
  - Only runs on `https://appstoreconnect.apple.com` tabs.
  - Every `fetch` call is bounded by an `AbortController` timeout (`10_000 ms`)
    so hung Apple internal endpoints cannot block CDP evaluation indefinitely.
  - `extractVendorNumber` enforces a hard recursion depth cap (`depth <= 8`)
    against deep or cyclic-like nested JSON payloads.
  - `.p8` private keys returned by the script are consumed strictly inside
    `SalixAgent.AppStoreConnect.BrowserProvisioner` and sealed in Postgres.
  """

  @default_key_name "Comma ASO"
  @total_budget_ms 24_000
  @fetch_timeout_ms 6_000
  @orphan_delete_timeout_ms 3_000
  @min_remaining_ms 1_000
  @max_vendor_depth 8

  @doc "Returns true when the given tab map points to `https://appstoreconnect.apple.com`."
  @spec asc_tab?(term()) :: boolean()
  def asc_tab?(%{"url" => url}) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: "appstoreconnect.apple.com"} -> true
      _ -> false
    end
  end

  def asc_tab?(_), do: false

  @doc "Normalize an API key nickname (trimmed, max 48 chars, defaults to `Comma ASO`)."
  @spec normalize_key_name(term()) :: String.t()
  def normalize_key_name(name) when is_binary(name) do
    trimmed = name |> String.trim() |> String.slice(0, 48)
    if trimmed == "", do: @default_key_name, else: trimmed
  end

  def normalize_key_name(_), do: @default_key_name

  @doc "Build the self-contained JavaScript IIFE for App Store Connect API Key provisioning."
  @spec provision_js(String.t()) :: String.t()
  def provision_js(key_name) do
    encoded_name = Jason.encode!(normalize_key_name(key_name))

    """
    (async () => {
      if (window.location.hostname !== 'appstoreconnect.apple.com') {
        return { status: 'not_on_app_store_connect' };
      }

      const deadline = Date.now() + #{@total_budget_ms};
      const FETCH_TIMEOUT_MS = #{@fetch_timeout_ms};
      const MIN_REMAINING_MS = #{@min_remaining_ms};
      const MAX_VENDOR_DEPTH = #{@max_vendor_depth};

      const fetchWithTimeout = async (url, init = {}) => {
        const remaining = deadline - Date.now();
        if (remaining <= MIN_REMAINING_MS) {
          throw new Error('ASC_BUDGET_EXCEEDED');
        }
        const timeoutMs = Math.min(FETCH_TIMEOUT_MS, remaining);
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), timeoutMs);
        try {
          return await fetch(url, { ...init, signal: controller.signal });
        } finally {
          clearTimeout(timer);
        }
      };

      const fetchJson = async (url, init = {}) => {
        const resp = await fetchWithTimeout(url, {
          credentials: 'include',
          headers: {
            Accept: 'application/json',
            ...(init.body ? { 'Content-Type': 'application/json' } : {}),
            ...(init.headers || {})
          },
          ...init
        });
        let body = null;
        try {
          const text = await resp.text();
          body = text ? JSON.parse(text) : null;
        } catch (_e) {
          body = null;
        }
        return { ok: resp.ok, status: resp.status, body };
      };

      try {
        const sess = await fetchJson('/olympus/v1/session');
        if (sess.status === 401 || sess.status === 403 || !sess.body || !sess.body.user) {
          return { status: 'not_signed_in', http_status: sess.status };
        }

        let issuerId = null;
        const issuersResp = await fetchJson('/iris/v1/apiKeyIssuers?limit=1');
        if (issuersResp.ok && issuersResp.body && Array.isArray(issuersResp.body.data) && issuersResp.body.data[0]) {
          issuerId = issuersResp.body.data[0].id || null;
        }
        if (!issuerId) {
          const keysResp = await fetchJson('/iris/v1/apiKeys?limit=1');
          if (keysResp.ok && keysResp.body && Array.isArray(keysResp.body.data) && keysResp.body.data[0]) {
            const first = keysResp.body.data[0];
            issuerId = (first.relationships && first.relationships.issuer && first.relationships.issuer.data && first.relationships.issuer.data.id)
              || (first.attributes && first.attributes.issuerId)
              || null;
          }
        }

        const extractVendorNumber = (obj, depth = 0) => {
          if (depth > MAX_VENDOR_DEPTH || !obj || typeof obj !== 'object') return null;
          const direct = obj.vendorNumber || obj.vendor_number || obj.sapVendorNumber;
          if (typeof direct === 'string' && /^\\d{6,12}$/.test(direct.trim())) return direct.trim();
          if (typeof direct === 'number' && /^\\d{6,12}$/.test(String(direct))) return String(direct);
          if (Array.isArray(obj)) {
            for (const item of obj) {
              const found = extractVendorNumber(item, depth + 1);
              if (found) return found;
            }
            return null;
          }
          for (const key of ['provider', 'data', 'results', 'vendors', 'availableProviders', 'attributes']) {
            if (obj[key]) {
              const found = extractVendorNumber(obj[key], depth + 1);
              if (found) return found;
            }
          }
          return null;
        };

        let vendorNumber = extractVendorNumber(sess.body, 0);
        if (!vendorNumber) {
          for (const vUrl of [
            '/trends/gsf/salesTrendsApp/business/vendors_and_regions',
            '/WebObjects/iTunesConnect.woa/ra/paymentConsolidation/vendors'
          ]) {
            try {
              const vResp = await fetchJson(vUrl);
              if (vResp.ok && vResp.body) {
                vendorNumber = extractVendorNumber(vResp.body, 0);
                if (vendorNumber) break;
              }
            } catch (_e) {
              // best-effort discovery only
            }
          }
        }

        const keyName = #{encoded_name};
        const extractPem = async (createdBody, createdKeyId) => {
          const inlinePem = createdBody && createdBody.data && createdBody.data.attributes && createdBody.data.attributes.privateKey;
          if (typeof inlinePem === 'string' && inlinePem.includes('BEGIN PRIVATE KEY')) {
            return inlinePem;
          }
          const detail = await fetchJson(`/iris/v1/apiKeys/${encodeURIComponent(createdKeyId)}?fields[apiKeys]=privateKey`);
          const detailPem = detail.body && detail.body.data && detail.body.data.attributes && detail.body.data.attributes.privateKey;
          if (typeof detailPem === 'string' && detailPem.includes('BEGIN PRIVATE KEY')) {
            return detailPem;
          }
          const rawResp = await fetchWithTimeout(`/iris/v1/apiKeys/${encodeURIComponent(createdKeyId)}/privateKey`, {
            credentials: 'include',
            headers: { Accept: 'application/x-pem-file, text/plain, application/json' }
          });
          if (rawResp.ok) {
            const text = await rawResp.text();
            if (text.includes('BEGIN PRIVATE KEY')) return text;
          }
          return null;
        };

        const attempts = [];
        if (issuerId) {
          attempts.push({
            keyType: 'team',
            payload: {
              data: {
                type: 'apiKeys',
                attributes: {
                  nickname: keyName,
                  keyType: 'PUBLIC_API',
                  roles: ['APP_MANAGER', 'SALES'],
                  allAppsVisible: true
                }
              }
            }
          });
          attempts.push({
            keyType: 'team',
            payload: {
              data: {
                type: 'apiKeys',
                attributes: {
                  nickname: keyName,
                  keyType: 'PUBLIC_API',
                  roles: ['APP_MANAGER'],
                  allAppsVisible: true
                }
              }
            }
          });
        }
        attempts.push({
          keyType: 'individual',
          payload: {
            data: {
              type: 'apiKeys',
              attributes: {
                nickname: keyName,
                keyType: 'INDIVIDUAL'
              }
            }
          }
        });

        const ORPHAN_DELETE_TIMEOUT_MS = #{@orphan_delete_timeout_ms};
        const deleteOrphanKey = async (orphanKeyId) => {
          const controller = new AbortController();
          const timer = setTimeout(() => controller.abort(), ORPHAN_DELETE_TIMEOUT_MS);
          try {
            await fetch(`/iris/v1/apiKeys/${encodeURIComponent(orphanKeyId)}`, {
              method: 'DELETE',
              credentials: 'include',
              headers: { Accept: 'application/json' },
              signal: controller.signal
            });
          } catch (_e) {
            // best-effort orphan cleanup only
          } finally {
            clearTimeout(timer);
          }
        };

        let lastStatus = 0;
        for (const attempt of attempts) {
          const created = await fetchJson('/iris/v1/apiKeys', {
            method: 'POST',
            body: JSON.stringify(attempt.payload)
          });
          lastStatus = created.status;
          if (created.ok && created.body && created.body.data && created.body.data.id) {
            const keyId = String(created.body.data.id);
            let pem = null;
            try {
              pem = await extractPem(created.body, keyId);
            } catch (extractErr) {
              await deleteOrphanKey(keyId);
              throw extractErr;
            }
            if (pem) {
              return {
                status: 'provisioned',
                key_type: attempt.keyType,
                issuer_id: attempt.keyType === 'team' ? issuerId : null,
                key_id: keyId,
                private_key: pem,
                vendor_number: vendorNumber
              };
            }
            await deleteOrphanKey(keyId);
          }
        }

        return {
          status: 'browser_session_fallback',
          http_status: lastStatus,
          reason: lastStatus === 403 ? 'role_cannot_create_api_key' : 'api_key_creation_unavailable'
        };
      } catch (err) {
        if (err && err.message === 'ASC_BUDGET_EXCEEDED') {
          return { status: 'browser_session_fallback', reason: 'budget_exceeded' };
        }
        return { status: 'browser_session_fallback', reason: 'browser_fetch_failed' };
      }
    })()
    """
  end

  @doc "Build a self-contained JS IIFE to revoke a freshly created orphan API key with an independent 3s timeout."
  @spec revoke_key_js(String.t()) :: String.t()
  def revoke_key_js(key_id) when is_binary(key_id) do
    encoded_id = Jason.encode!(String.trim(key_id))

    """
    (async () => {
      if (window.location.hostname !== 'appstoreconnect.apple.com') {
        return { status: 'not_on_app_store_connect' };
      }
      const keyId = #{encoded_id};
      if (!keyId) return { status: 'invalid_key_id' };
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), #{@orphan_delete_timeout_ms});
      try {
        const resp = await fetch(`/iris/v1/apiKeys/${encodeURIComponent(keyId)}`, {
          method: 'DELETE',
          credentials: 'include',
          headers: { Accept: 'application/json' },
          signal: controller.signal
        });
        return { status: resp.ok ? 'revoked' : 'revoke_failed', http_status: resp.status };
      } catch (_err) {
        return { status: 'revoke_failed' };
      } finally {
        clearTimeout(timer);
      }
    })()
    """
  end
end
