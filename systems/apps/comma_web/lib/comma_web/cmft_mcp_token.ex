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

  The token also signs the `source_message_ids` of the input its dispatch
  carried. Threat: a machine cannot name an input Comma never delivered to
  its Session, but among the Session's inputs (several people's,
  in a Router's continuous Session) it could pick another person's message,
  and act with that person's credentials and sign-ins or send Task requests
  for them. Comma's dispatch is the only authority for these ids:
  `CommaWeb.StationMcp` takes the person a tool acts for, the catalog, and
  the source of `task_request.targets`/`task_request.send`/`task_request.list`/
  `task_request.update` only from the ids
  the token signs that the call also names (all signed ids when it names
  none). A token without the claim, a station call without a token, or no
  common id binds no input: no person, and `cmft_source_binding_required` for
  those source-bound tools.

  A token minted for a Swarm Task Request's own thread also signs `srq_id`
  and `thread_key` (`cft_req:<srq_id>`). Threat: `task_request.report`
  publishes a result to the requester and ends their request; without this
  claim any chat of the Swarm's machine (the Router's continuous thread, or a
  replayed transcript) could publish for a request it never got. Comma's
  dispatch (`CommaWeb.CmftSwarmRequests`) is the only authority for it;
  `CommaWeb.StationMcp` accepts a report only for the signed request, and
  only while Comma's stored thread mapping still names this token's machine
  and Project. A token without the claim reports no CMFT request.

  A token also carries the trusted origin of the input it signs (`origin`,
  as the dispatch frame's `metadata.trusted_origin`) and the Session's
  `platform`, when the dispatch has them. They are not a second authority:
  the same dispatch that signs `source_message_ids` read them from the same
  input, and `CommaWeb.StationMcp` uses them only for those signed ids, so a
  tool call resolves the input's provenance without reading the Session
  (`SalixAgent.ExternalToolCall`). An origin is carried whole or not at all
  (tools read the person's whole message from it). A token without one
  (signed before it existed, or a long message's that would exceed 4 KiB)
  resolves it from the input's dedupe row instead, whole.

  The signed ids stay bound for the token's whole life: the Session
  acknowledging the input (an external turn's end) does not end them. The
  dispatch, the machine and the live Project, binding and role checks are
  the authority, not the Session's read position, so a call never reads the
  Session to decide it, and a long Worker turn keeps its person and reply
  place. Product-authored Triage handoffs (`provider_system`, non-person) in a
  mixed Router turn do not require token signing because a newer frame in the
  same turn overwrites the session's bearer token; they are selected from the
  authenticated station's `_meta.source_message_ids` intersected with this
  Session's dedupe rows and revalidated by `SalixIM.Triage.DelegationAuthorization`,
  while person-impersonating `source_message_id` selection always requires a
  signed id in the token.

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
  @max_source_ids 50
  @max_source_id_bytes 256
  @context_claims [:origin, :platform]

  @type claims :: %{
          tenant_id: String.t(),
          group_id: String.t(),
          project_id: String.t(),
          agent_id: String.t(),
          cft_session_id: String.t(),
          role: String.t(),
          device_id: String.t() | nil,
          station_id: String.t() | nil,
          source_message_ids: [String.t()] | nil,
          srq_id: String.t() | nil,
          thread_key: String.t() | nil,
          origin: map() | nil,
          platform: String.t() | nil
        }

  @doc """
  Signs `claims`; `{:ok, token, expires_at_unix_seconds}`. `source_message_ids`
  (the dispatched input's ids, at most 50) defaults to none. `origin` and
  `platform` are left out when absent; `origin` is dropped when the token
  would exceed 4 KiB, and `platform` too when it still would.
  """
  @spec sign(claims(), keyword()) :: {:ok, String.t(), integer()} | {:error, term()}
  def sign(claims, opts \\ []) when is_map(claims) do
    ttl = Keyword.get(opts, :ttl_seconds, ttl_seconds())
    now = SystemsClock.system_time(:second)
    exp = now + ttl

    with {:ok, key} <- key(),
         {:ok, payload} <- payload(claims, []) do
      sign_payload = fn payload ->
        Plug.Crypto.sign(key, @salt, Map.put(compact(payload), :exp, exp),
          signed_at: now * 1000,
          max_age: ttl
        )
      end

      # An origin is carried whole or not at all: a tool reads the person's
      # whole message from it (a Meet link at its end). One that does not fit
      # is left out, and the input's dedupe row gives it whole.
      token =
        [
          payload,
          %{payload | origin: nil},
          %{payload | origin: nil, platform: nil}
        ]
        |> Enum.reduce_while(nil, fn candidate, _ ->
          token = sign_payload.(candidate)
          if byte_size(token) <= @max_token_bytes, do: {:halt, token}, else: {:cont, token}
        end)

      {:ok, token, exp}
    end
  end

  # The optional context claims are left out of the signed term when absent.
  defp compact(payload) do
    Enum.reduce(@context_claims, payload, fn key, acc ->
      if is_nil(Map.get(acc, key)), do: Map.delete(acc, key), else: acc
    end)
  end

  @doc """
  Verifies a bearer token; `{:ok, claims}` or `{:error, :invalid_token}`. A
  token signed before the `source_message_ids` claim existed verifies with
  `source_message_ids: nil` (bound to no input); one signed before `origin`
  and `platform` existed verifies with them `nil`.
  """
  @spec verify(String.t()) :: {:ok, claims()} | {:error, :invalid_token | :not_configured}
  def verify(token) when is_binary(token) and byte_size(token) <= @max_token_bytes do
    with {:ok, key} <- key(),
         {:ok, %{exp: exp} = data} when is_integer(exp) <-
           Plug.Crypto.verify(key, @salt, token, max_age: :infinity),
         true <- exp > SystemsClock.system_time(:second),
         {:ok, claims} <- payload(Map.delete(data, :exp), nil) do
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

  defp payload(claims, sources_default) do
    fetch = &(Map.get(claims, &1) || Map.get(claims, Atom.to_string(&1)))
    values = Map.new(@claims, &{&1, fetch.(&1)})

    sources =
      case fetch.(:source_message_ids) do
        nil -> sources_default
        ids -> ids
      end

    targets =
      Map.new(@targets, fn key ->
        case fetch.(key) do
          v when is_binary(v) and v != "" -> {key, v}
          _ -> {key, nil}
        end
      end)

    request = {fetch.(:srq_id), fetch.(:thread_key)}

    origin =
      case fetch.(:origin) do
        %{} = origin when map_size(origin) > 0 -> origin
        _ -> nil
      end

    platform =
      case fetch.(:platform) do
        p when is_binary(p) and p != "" and byte_size(p) <= @max_source_id_bytes -> p
        _ -> nil
      end

    cond do
      not valid_request?(request) ->
        {:error, :invalid_claims}

      not Enum.all?(values, fn {_k, v} -> is_binary(v) and v != "" end) ->
        {:error, :invalid_claims}

      values.role not in @roles ->
        {:error, :invalid_claims}

      Enum.count(targets, fn {_k, v} -> not is_nil(v) end) != 1 ->
        {:error, :invalid_claims}

      not valid_sources?(sources) ->
        {:error, :invalid_claims}

      true ->
        {:ok,
         values
         |> Map.merge(targets)
         |> Map.merge(%{
           source_message_ids: sources,
           srq_id: elem(request, 0),
           thread_key: elem(request, 1),
           origin: origin,
           platform: platform
         })}
    end
  end

  defp valid_request?({nil, nil}), do: true

  defp valid_request?({"srq_" <> _ = id, "cft_req:" <> key_id})
       when byte_size(id) <= @max_source_id_bytes,
       do: key_id == id

  defp valid_request?(_request), do: false

  defp valid_sources?(nil), do: true

  defp valid_sources?(ids) when is_list(ids) and length(ids) <= @max_source_ids,
    do: Enum.all?(ids, &(is_binary(&1) and &1 != "" and byte_size(&1) <= @max_source_id_bytes))

  defp valid_sources?(_ids), do: false

  defp key do
    case SystemsRuntime.get_env(:comma_core, :auth, [])[:secret] do
      secret when is_binary(secret) and secret != "" ->
        {:ok, :crypto.mac(:hmac, :sha256, secret, @purpose)}

      _ ->
        {:error, :not_configured}
    end
  end
end
