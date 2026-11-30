defmodule CommaWeb.TrustedPrincipal do
  @moduledoc """
  The person a Comma tool call acts for, read from the activation's
  server-sealed `trusted_origin`.

  The model never supplies the origin. Only these sealed facts name a
  principal:

    * `principal_ref` of a provider or Comma inbound:
      `{:provider_user, connect_id, subject_id}` or `{:comma_user, subject_id}`;
    * the sealed principal of a `schedule` or `loop` delivery, which acts
      with its creator's authority (`{:schedule, id, creator}`);
    * the sealed assigned agent of an organization command (`internal` with
      `meeting_preparation` or `triage_investigation`): `{:agent, agent_id}`;
    * the `participant_id` of an `internal` delivery that a person authored
      (`human_authored?/1`): `{:comma_user, participant_id}`.

  Everything else is `nil`. Callers match only the principal kinds they
  accept and refuse the rest.

  The sealed block is `authority` (`%{"integrity" =>, "principal" =>}`).
  The wire form of a principal is `kind|part|…`, as the runtime encodes it.
  """

  @type t ::
          {:provider_user, binary, binary}
          | {:comma_user, binary}
          | {:agent, binary}
          | {:schedule, binary, t}
          | {:api_key, binary, t}
          | :system

  @separator "|"
  @sealed_blocks ["authority"]

  @doc "The principal a sealed `trusted_origin` names, or `nil`."
  @spec from_origin(term()) :: t() | nil
  def from_origin(%{} = trusted_origin) do
    ref = value(trusted_origin, "principal_ref")
    provider = text(value(trusted_origin, "provider"))

    cond do
      is_map(ref) ->
        connect = ref |> value("connect_id") |> text()
        subject = ref |> value("subject_id") |> text()

        cond do
          connect != "" and subject != "" -> {:provider_user, connect, subject}
          subject != "" -> {:comma_user, subject}
          true -> nil
        end

      # A schedule fire or a Loop: its principal was sealed onto the delivery
      # when it was created. Nothing at fire time knows who asked.
      provider in ["schedule", "loop"] ->
        sealed_principal(trusted_origin)

      # An organization command keeps its sealed assigned-agent identity.
      # Command integrity alone does not make a Task participant a person.
      provider == "internal" and
          (is_map(value(trusted_origin, "meeting_preparation")) or
             is_map(value(trusted_origin, "triage_investigation"))) ->
        case sealed_principal(trusted_origin) do
          {:agent, _} = principal -> principal
          _other -> nil
        end

      # A participant id names whoever the delivery came from, agents and
      # system posts included. It is a person only when the delivery says a
      # person authored it.
      provider == "internal" ->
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

  @doc """
  True when the delivery itself says a person authored it: the sealed
  integrity class is `command`, or, with no sealed block, the actor type it
  came in with is a user. Anything else is not a person.
  """
  @spec human_authored?(term()) :: boolean()
  def human_authored?(trusted_origin) when is_map(trusted_origin) do
    case sealed_block(trusted_origin) do
      %{} = block when is_map_key(block, "integrity") or is_map_key(block, :integrity) ->
        text(value(block, "integrity")) == "command"

      _absent ->
        text(value(trusted_origin, "source_actor_type")) in ["user", "provider_user"]
    end
  end

  def human_authored?(_trusted_origin), do: false

  @doc "Decodes the wire form of a principal."
  @spec decode(term()) :: {:ok, t()} | :error
  def decode(value) when is_binary(value) do
    case String.split(value, @separator, parts: 3) do
      ["system"] ->
        {:ok, :system}

      ["comma_user", id] ->
        present({:comma_user, id}, [id])

      ["agent", id] ->
        present({:agent, id}, [id])

      ["provider_user", connect, user] ->
        present({:provider_user, connect, user}, [connect, user])

      ["schedule", id, creator] ->
        wrapped(:schedule, id, creator)

      ["api_key", id, creator] ->
        wrapped(:api_key, id, creator)

      _other ->
        :error
    end
  end

  def decode(_value), do: :error

  defp wrapped(kind, id, creator) do
    case decode(creator) do
      {:ok, creator} -> present({kind, id, creator}, [id])
      :error -> :error
    end
  end

  defp present(principal, parts) do
    if Enum.all?(parts, &(&1 != "")), do: {:ok, principal}, else: :error
  end

  defp sealed_principal(trusted_origin) do
    block = sealed_block(trusted_origin) || %{}

    case decode(text(value(block, "principal"))) do
      {:ok, principal} -> principal
      :error -> nil
    end
  end

  defp sealed_block(trusted_origin) do
    Enum.find_value(@sealed_blocks, fn key ->
      case value(trusted_origin, key) do
        %{} = block -> block
        _other -> nil
      end
    end)
  end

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
