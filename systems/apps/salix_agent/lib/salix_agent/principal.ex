defmodule SalixAgent.Principal do
  @moduledoc """
  Who an activation acts for.

  A delivery names its person in its server-sealed `trusted_origin`: a
  provider inbound by `principal_ref`, and a delivery with no person behind
  it (a schedule fire, a Loop, a Task's station, an organization command) by
  the `authority` block the runtime sealed onto it:

      %{"integrity" => "command" | "data", "principal" => encoded principal}

  The model never supplies either. A tool that acts for a person reads the
  person here and nowhere else.

      {:provider_user, connect, user_id}   a Slack, Feishu, Telegram, … user
      {:comma_user, id}                    a Comma product user
      {:agent, agent_id}                   an assigned agent of an organization command
      {:schedule, schedule_id, creator}    acts with its creator's authority
      {:api_key, key_id, creator}          acts with its creator's authority
      :system
  """

  alias SalixStore.PrincipalRef

  @type t ::
          {:provider_user, binary, binary}
          | {:comma_user, binary}
          | {:agent, binary}
          | {:schedule, binary, t}
          | {:api_key, binary, t}
          | :system

  @separator "|"

  # ---------------------------------------------------------------------------
  # Wire form
  # ---------------------------------------------------------------------------

  @doc "Encodes a principal, or `:error` when it cannot round-trip."
  @spec encode(t()) :: {:ok, binary} | :error
  def encode(:system), do: {:ok, "system"}
  def encode({:provider_user, c, u}), do: join(["provider_user", c, u])
  def encode({:comma_user, id}), do: join(["comma_user", id])
  def encode({:agent, id}), do: join(["agent", id])

  def encode({:schedule, id, creator}) do
    case encode(creator) do
      {:ok, creator} -> join_tail(["schedule", id], creator)
      :error -> :error
    end
  end

  def encode({:api_key, id, creator}) do
    case encode(creator) do
      {:ok, creator} -> join_tail(["api_key", id], creator)
      :error -> :error
    end
  end

  def encode(_other), do: :error

  @doc "Encodes a principal, raising when it cannot round-trip."
  @spec encode!(t()) :: binary
  def encode!(principal) do
    case encode(principal) do
      {:ok, encoded} -> encoded
      :error -> raise ArgumentError, "unencodable principal #{inspect(principal)}"
    end
  end

  @doc "Decodes a principal."
  @spec decode(term) :: {:ok, t()} | :error
  def decode(value) when is_binary(value) do
    case String.split(value, @separator, parts: 3) do
      ["system"] ->
        {:ok, :system}

      ["comma_user", id] ->
        present({:comma_user, id}, [id])

      ["agent", id] ->
        present({:agent, id}, [id])

      ["provider_user", c, u] ->
        present({:provider_user, c, u}, [c, u])

      ["schedule", id, creator] ->
        case decode(creator) do
          {:ok, creator} -> present({:schedule, id, creator}, [id])
          :error -> :error
        end

      ["api_key", id, creator] ->
        case decode(creator) do
          {:ok, creator} -> present({:api_key, id, creator}, [id])
          :error -> :error
        end

      _other ->
        :error
    end
  end

  def decode(_value), do: :error

  @doc "The identity a principal acts as: a schedule or an API key unwrapped to its creator."
  @spec key(t() | nil) :: t() | nil
  def key({:schedule, _id, creator}), do: key(creator)
  def key({:api_key, _id, creator}), do: key(creator)
  def key(principal), do: principal

  @direct_dm_chat_types ~w(p2p private im c2c dm direct)

  @doc "True for the key of one provider user (`provider_user|connect|user`)."
  @spec provider_user_key?(term()) :: boolean()
  def provider_user_key?(key), do: match?({:ok, {:provider_user, _, _}}, decode(key))

  @doc """
  True when a sealed origin or `source_refs` map positively identifies a 1:1 DM
  (`p2p`, `private`, `im`, `c2c`, `dm`, `direct`). Fails closed on absent
  `chat_type` / `channel_type`, non-maps, and multi-person chats (`group`,
  `supergroup`, `channel`, `mpim`, `room`, etc.).

  If `origin["origin_chat"]` is a map (as sealed on Task `source_refs`), that
  nested map is inspected. WeChat ClawBot is strictly 1:1 and omits `chat_type`,
  so when no `chat_type` / `channel_type` is present and `provider == "wechat"`,
  a non-blank `wechat_id` or `scope_id` is required.
  """
  @spec direct_dm_origin?(term()) :: boolean()
  def direct_dm_origin?(origin) when is_map(origin) do
    target =
      case value(origin, "origin_chat") do
        %{} = origin_chat -> origin_chat
        _ -> origin
      end

    pctx = value(target, "provider_context")

    types =
      [
        value(target, "chat_type"),
        value(target, "channel_type"),
        if(is_map(pctx), do: value(pctx, "chat_type")),
        if(is_map(pctx), do: value(pctx, "channel_type"))
      ]
      |> Enum.map(&(&1 |> text() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))

    cond do
      types != [] ->
        Enum.all?(types, &(&1 in @direct_dm_chat_types))

      target |> value("provider") |> text() |> String.downcase() == "wechat" ->
        [
          value(target, "wechat_id"),
          value(target, "scope_id"),
          if(is_map(pctx), do: value(pctx, "wechat_id"))
        ]
        |> Enum.any?(&(text(&1) != ""))

      true ->
        false
    end
  end

  def direct_dm_origin?(_origin), do: false

  defp join(parts) do
    if Enum.all?(parts, &valid_part?/1), do: {:ok, Enum.join(parts, @separator)}, else: :error
  end

  defp join_tail(parts, tail) do
    if Enum.all?(parts, &valid_part?/1),
      do: {:ok, Enum.join(parts ++ [tail], @separator)},
      else: :error
  end

  defp valid_part?(part),
    do: is_binary(part) and part != "" and not String.contains?(part, @separator)

  defp present(value, parts) do
    if Enum.all?(parts, &(&1 != "")), do: {:ok, value}, else: :error
  end

  # ---------------------------------------------------------------------------
  # Sealed origins
  # ---------------------------------------------------------------------------

  @doc """
  The sealed origin one schedule fire delivers with, or `nil` when the
  schedule has no creator.

  A fire acts with its creator's authority: the principal is
  `{:schedule, id, creator}`. A schedule nobody asked for has no creator: its
  fire delivers without a person and authorizes nothing that needs one.
  """
  @spec schedule_origin(term(), term()) :: map() | nil
  def schedule_origin(schedule_id, creator) do
    id = text(schedule_id)

    with false <- id == "",
         true <- is_binary(creator),
         {:ok, decoded} <- decode(creator),
         {:ok, principal} <- encode({:schedule, id, decoded}) do
      %{"provider" => "schedule", "schedule_id" => id, "authority" => command(principal)}
    else
      _no_authority -> nil
    end
  end

  @doc """
  The sealed origin of a background Loop notification or host call.

  A Loop acts with its creator's authority, as a schedule fire does: the
  principal is `{:schedule, "loop:" <> loop_id, creator}`. A Loop with no
  creator delivers without a person.
  """
  @spec loop_origin(term(), term()) :: map() | nil
  def loop_origin(loop_id, creator) do
    id = text(loop_id)

    with false <- id == "",
         true <- is_binary(creator),
         {:ok, decoded} <- decode(creator),
         {:ok, principal} <- encode({:schedule, "loop:" <> id, decoded}) do
      %{"provider" => "loop", "loop_id" => id, "authority" => command(principal)}
    else
      _no_authority -> nil
    end
  end

  @doc """
  The sealed origin of a registry tool call a Task's own station makes
  (`SalixAgent.StationToolCalls`).

  The station acts for the person whose Task it is: the principal is
  `{:schedule, "station:" <> device_id, person}`, keyed by that person (a
  Comma user id, or the person's provider principal). A Worker is never the
  principal: an agent's id does not command effects.
  """
  @spec station_origin(term(), term()) :: map() | nil
  def station_origin(device_id, requester) do
    device = text(device_id)
    id = "station:" <> device

    with false <- device == "",
         {:ok, person} <- station_person(requester),
         {:ok, principal} <- encode({:schedule, id, person}) do
      %{
        "provider" => "schedule",
        "schedule_id" => id,
        "device_id" => device,
        "authority" => command(principal)
      }
    else
      _no_authority -> nil
    end
  end

  @doc "The `authority` block of a delivery a person commands."
  @spec command(binary()) :: map()
  def command(principal) when is_binary(principal),
    do: %{"integrity" => "command", "principal" => principal}

  defp station_person({:comma_user, user} = person) when is_binary(user) and user != "",
    do: {:ok, person}

  defp station_person({:provider_user, connect, user} = person)
       when is_binary(connect) and connect != "" and is_binary(user) and user != "",
       do: {:ok, person}

  defp station_person(user) when is_binary(user) do
    case text(user) do
      "" -> :error
      user -> {:ok, {:comma_user, user}}
    end
  end

  defp station_person(_requester), do: :error

  @doc """
  Who a schedule, Loop or Task created in this activation acts for, encoded,
  or `nil` when nobody asked: reads only `SalixStore.ActingPerson.person!/1`.

  When this returns `nil`, `SalixAgent.Tools.Schedules` and `SalixAgent.Loops`
  fall back to `SalixAgent.Tools.PersonalIMSend.verified_sole_owner_principal/1`,
  sealing the sole owner on schedules/Loops created in verified sole-owner
  Router turns so their fires act with that owner's delegated authority across
  person-bound tools.
  """
  @spec creator(term()) :: String.t() | nil
  def creator(%{} = ctx), do: origin_person(SalixStore.ActingPerson.person!(ctx))
  def creator(_ctx), do: nil

  defp origin_person(%{} = origin) do
    case origin |> from_origin() |> origin_person_principal() do
      nil -> nil
      person -> encode!(person)
    end
  end

  defp origin_person(_origin), do: nil

  defp origin_person_principal({:comma_user, _user} = person), do: person
  defp origin_person_principal({:provider_user, _connect, _user} = person), do: person
  defp origin_person_principal({:schedule, _id, inner}), do: origin_person_principal(inner)
  defp origin_person_principal(_principal), do: nil

  @doc """
  The principal a sealed `trusted_origin` names, or `nil`.
  """
  @spec from_origin(term()) :: t() | nil
  def from_origin(%{} = trusted_origin) do
    ref = value(trusted_origin, "principal_ref")

    cond do
      is_map(ref) ->
        PrincipalRef.from_origin(trusted_origin, ref)

      # A schedule fire or a Loop. Its principal was sealed onto the delivery
      # from what the creating activation established, so it is read back
      # rather than reconstructed: nothing at fire time knows who asked.
      text(value(trusted_origin, "provider")) in ["schedule", "loop"] ->
        sealed_principal(trusted_origin)

      text(value(trusted_origin, "provider")) == "internal" and
          (is_map(value(trusted_origin, "meeting_preparation")) or
             is_map(value(trusted_origin, "triage_investigation"))) ->
        # Organization commands retain their sealed assigned-agent identity.
        # Command integrity alone does not make a Task participant a person.
        case sealed_principal(trusted_origin) do
          {:agent, _} = principal -> principal
          _ -> nil
        end

      text(value(trusted_origin, "provider")) == "internal" ->
        # A participant id names whoever the delivery came from, agents and
        # system posts included. It is a human principal only when the
        # delivery itself says a person authored it; manufacturing one from a
        # worker's id would hand an agent the authority to command effects.
        if human_authored?(trusted_origin) do
          case text(value(trusted_origin, "participant_id")) do
            "" -> nil
            participant -> {:comma_user, participant}
          end
        end

      true ->
        nil
    end
  end

  def from_origin(_trusted_origin), do: nil

  defp sealed_principal(trusted_origin) do
    authority = value(trusted_origin, "authority") || %{}

    case decode(text(value(authority, "principal"))) do
      {:ok, principal} -> principal
      :error -> nil
    end
  end

  @doc """
  The delivery's own account of who authored it: the integrity class sealed
  when it was delivered, and the actor type it came in with when there is no
  sealed block. Anything else — an agent, a system post, a delivery that says
  nothing — is not a person.
  """
  @spec human_authored?(term()) :: boolean()
  def human_authored?(trusted_origin) when is_map(trusted_origin) do
    case value(trusted_origin, "authority") do
      %{} = authority
      when is_map_key(authority, "integrity") or is_map_key(authority, :integrity) ->
        text(value(authority, "integrity")) == "command"

      _absent ->
        text(value(trusted_origin, "source_actor_type")) in ["user", "provider_user"]
    end
  end

  def human_authored?(_trusted_origin), do: false

  defp value(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, safe_atom(key))
    end
  end

  defp value(_map, _key), do: nil

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)

  defp text(value) when is_atom(value) or is_number(value),
    do: value |> to_string() |> String.trim()

  defp text(_value), do: ""

  defp safe_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end
end
