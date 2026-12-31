defmodule Comma.AfkIdAuth.JWKS do
  @moduledoc """
  Bounded cache of AFK ID's ML-DSA-87 public keys (JWKS).

  Only `kty: "AKP"`, `alg: "ML-DSA-87"` keys with an optional `use: "sig"` and a
  2592-byte raw public key (`pub`) are accepted. Unknown `kid` values trigger at
  most one refresh per cooldown window so rotating keys succeed without letting
  arbitrary `kid` inputs amplify outbound requests.
  """

  use SystemsRuntime.Server

  @max_jwks_bytes 65_536
  @max_keys 32
  @mldsa87_pub_bytes 2_592
  @ttl_ms 600_000
  @refresh_cooldown_ms 30_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(_opts) do
    {:ok,
     %{
       jwks_url: nil,
       keys: [],
       fetched_at: nil,
       miss_refreshed_at: nil,
       failed_at: nil
     }}
  end

  @spec get_key(String.t(), keyword()) ::
          {:ok, binary()} | {:error, :invalid_afk_id_token | :afk_id_provider_unavailable}
  def get_key(kid, config) when is_binary(kid) and byte_size(kid) in 1..200 and is_list(config) do
    server = Keyword.get(config, :jwks_server, __MODULE__)
    SystemsRuntime.Server.call(server, {:get_key, kid, config}, 6_000)
  catch
    :exit, _reason -> {:error, :afk_id_provider_unavailable}
  end

  def get_key(_kid, _config), do: {:error, :invalid_afk_id_token}

  @spec reset(GenServer.server()) :: :ok
  def reset(server \\ __MODULE__) do
    SystemsRuntime.Server.call(server, :reset, 5_000)
  end

  @impl true
  def handle_call(:reset, _from, _state) do
    {:reply, :ok,
     %{
       jwks_url: nil,
       keys: [],
       fetched_at: nil,
       miss_refreshed_at: nil,
       failed_at: nil
     }}
  end

  def handle_call({:get_key, kid, config}, _from, state) do
    now = SystemsClock.monotonic_time(:millisecond)

    case resolve_jwks_url(config) do
      {:error, _reason} ->
        {:reply, {:error, :afk_id_provider_unavailable}, state}

      {:ok, jwks_url} ->
        state =
          if state.jwks_url == jwks_url,
            do: state,
            else: %{
              state
              | jwks_url: jwks_url,
                keys: [],
                fetched_at: nil,
                miss_refreshed_at: nil,
                failed_at: nil
            }

        fresh? = is_integer(state.fetched_at) and now - state.fetched_at < @ttl_ms
        existing = if fresh?, do: find_key(state.keys, kid)

        cond do
          existing != nil ->
            {:reply, {:ok, existing}, state}

          cooled_down?(state.failed_at, now) ->
            {:reply, {:error, :afk_id_provider_unavailable}, state}

          fresh? and cooled_down?(state.miss_refreshed_at, now) ->
            {:reply, {:error, :invalid_afk_id_token}, state}

          true ->
            fetch_and_reply(jwks_url, kid, config, state, now, fresh?)
        end
    end
  end

  defp fetch_and_reply(jwks_url, kid, config, state, now, miss_refresh?) do
    case fetch_jwks(jwks_url, config) do
      {:ok, keys} ->
        next = %{
          state
          | keys: keys,
            fetched_at: now,
            failed_at: nil,
            miss_refreshed_at: if(miss_refresh?, do: now, else: nil)
        }

        case find_key(keys, kid) do
          nil -> {:reply, {:error, :invalid_afk_id_token}, next}
          pub -> {:reply, {:ok, pub}, next}
        end

      {:error, _reason} ->
        next = %{
          state
          | failed_at: now,
            miss_refreshed_at: if(miss_refresh?, do: now, else: state.miss_refreshed_at)
        }

        {:reply, {:error, :afk_id_provider_unavailable}, next}
    end
  end

  defp cooled_down?(nil, _now), do: false
  defp cooled_down?(at, now), do: now - at < @refresh_cooldown_ms

  defp fetch_jwks(jwks_url, config) do
    with {:ok, %{status: 200, body: body}} <-
           Comma.AfkIdAuth.http_request(:get, jwks_url, [], config),
         true <- is_binary(body) and byte_size(body) in 1..@max_jwks_bytes,
         {:ok, %{"keys" => keys}} <- Comma.AfkIdAuth.decode_json_strict(body, true),
         true <- is_list(keys) and length(keys) in 1..@max_keys,
         true <- Enum.all?(keys, &is_map/1) do
      {:ok, keys}
    else
      _other -> {:error, :afk_id_provider_unavailable}
    end
  rescue
    _exception -> {:error, :afk_id_provider_unavailable}
  end

  defp find_key(keys, kid) do
    Enum.find_value(keys, fn key ->
      with true <- key["kid"] == kid,
           true <- key["kty"] == "AKP",
           true <- key["alg"] == "ML-DSA-87",
           true <- Map.get(key, "use", "sig") == "sig",
           pub_b64 when is_binary(pub_b64) <- key["pub"],
           {:ok, pub} when byte_size(pub) == @mldsa87_pub_bytes <-
             Comma.AfkIdAuth.decode_b64url(pub_b64) do
        pub
      else
        _other -> nil
      end
    end)
  end

  defp resolve_jwks_url(config) do
    case config[:jwks_url] do
      url when is_binary(url) and url != "" ->
        {:ok, String.trim(url)}

      _unset ->
        case Comma.AfkIdAuth.normalize_issuer(config[:issuer]) do
          {:ok, issuer} -> {:ok, issuer <> "/.well-known/jwks.json"}
          {:error, _} = error -> error
        end
    end
  end
end
