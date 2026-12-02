defmodule CommaWeb.CmftMcpToken do
  @moduledoc """
  Session-scoped credential a CMFT machine uses on the CFT MCP endpoint
  (`POST /v1/comma/stations/mcp`) for one agent Session:

    * a bound Monoid (still.fail) workspace sends it as `Authorization:
      Bearer` (it has no station key Comma knows), bound to its `device_id`;
    * an L4ES managed station sends it in `x-cmft-session-token` beside its
      Ed25519 signature, bound to its `station_id`, so every MCP request of a
      Worker's chat (`initialize`, `tools/list`, `tools/call`) acts as that
      Worker and Session, never as the Router.

  Threat: without a credential naming the exact agent and Session a dispatch
  gave the machine, any device of the group, or a leaked chat transcript,
  could call the Swarm's tools as any of its agents, and a station's Worker
  chat would list the Router's tools. The token binds `{tenant_id, group_id,
  project_id, agent_id, cft_session_id, role}`, exactly one of `device_id` or
  `station_id`, and an expiry. Comma is the only authority for these claims:
  `CommaWeb.ChannelBridge` mints one for each dispatch, and
  `CommaWeb.StationMcp` verifies it and, on every request, re-checks that the
  Project is still in `"cmft"` mode, still bound to the device (or still owns
  the station), allows the role (`workers_only` refuses the Router) and owns
  the agent. An expired, forged or foreign token gets 401; an unbound
  workspace or a refused role gets 403. The machine never chooses the
  identity.

  The signing key is derived from the Comma auth secret under its own purpose.
  The TTL is 24 hours so a long Worker turn never fails mid-way; revocation
  does not wait for it, because binding, mode and role are checked live on
  each request.
  """

  @salt "comma-cmft-mcp-token-v1"
  @purpose "comma-cmft-mcp-token-key-v1"
  @default_ttl_seconds 24 * 60 * 60
  @max_token_bytes 4096
  @roles ["router", "worker"]
  @claims ~w(tenant_id group_id project_id agent_id cft_session_id role)a
  @targets ~w(device_id station_id)a

  @type claims :: %{
          tenant_id: String.t(),
          group_id: String.t(),
          project_id: String.t(),
          agent_id: String.t(),
          cft_session_id: String.t(),
          role: String.t(),
          device_id: String.t() | nil,
          station_id: String.t() | nil
        }

  @doc "Signs `claims`; `{:ok, token, expires_at_unix_seconds}`."
  @spec sign(claims(), keyword()) :: {:ok, String.t(), integer()} | {:error, term()}
  def sign(claims, opts \\ []) when is_map(claims) do
    ttl = Keyword.get(opts, :ttl_seconds, ttl_seconds())
    now = SystemsClock.system_time(:second)
    exp = now + ttl

    with {:ok, key} <- key(),
         {:ok, payload} <- payload(claims) do
      token =
        Plug.Crypto.sign(key, @salt, Map.put(payload, :exp, exp),
          signed_at: now * 1000,
          max_age: ttl
        )

      {:ok, token, exp}
    end
  end

  @doc "Verifies a bearer token; `{:ok, claims}` or `{:error, :invalid_token}`."
  @spec verify(String.t()) :: {:ok, claims()} | {:error, :invalid_token | :not_configured}
  def verify(token) when is_binary(token) and byte_size(token) <= @max_token_bytes do
    with {:ok, key} <- key(),
         {:ok, %{exp: exp} = data} when is_integer(exp) <-
           Plug.Crypto.verify(key, @salt, token, max_age: :infinity),
         true <- exp > SystemsClock.system_time(:second),
         {:ok, claims} <- payload(Map.delete(data, :exp)) do
      {:ok, claims}
    else
      {:error, :not_configured} -> {:error, :not_configured}
      _ -> {:error, :invalid_token}
    end
  end

  def verify(_token), do: {:error, :invalid_token}

  @doc "The token lifetime in seconds."
  def ttl_seconds do
    case SystemsRuntime.get_env(:comma_web, :cmft_mcp_token_ttl_seconds) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_ttl_seconds
    end
  end

  defp payload(claims) do
    fetch = &(Map.get(claims, &1) || Map.get(claims, Atom.to_string(&1)))
    values = Map.new(@claims, &{&1, fetch.(&1)})

    targets =
      Map.new(@targets, fn key ->
        case fetch.(key) do
          v when is_binary(v) and v != "" -> {key, v}
          _ -> {key, nil}
        end
      end)

    cond do
      not Enum.all?(values, fn {_k, v} -> is_binary(v) and v != "" end) ->
        {:error, :invalid_claims}

      values.role not in @roles ->
        {:error, :invalid_claims}

      Enum.count(targets, fn {_k, v} -> not is_nil(v) end) != 1 ->
        {:error, :invalid_claims}

      true ->
        {:ok, Map.merge(values, targets)}
    end
  end

  defp key do
    case SystemsRuntime.get_env(:comma_core, :auth, [])[:secret] do
      secret when is_binary(secret) and secret != "" ->
        {:ok, :crypto.mac(:hmac, :sha256, secret, @purpose)}

      _ ->
        {:error, :not_configured}
    end
  end
end
