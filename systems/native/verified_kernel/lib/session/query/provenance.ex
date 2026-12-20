defmodule SalixVerifiedKernel.Session.Query.Provenance do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect}

  def pv(value, key, fallback \\ nil) do
    if is_map(value) do
      case Data.fetch_existing_atom(key) do
        {:ok, atom_key} ->
          cond do
            Map.has_key?(value, atom_key) -> Map.get(value, atom_key)
            Map.has_key?(value, key) -> Map.get(value, key)
            true -> fallback
          end

        :error ->
          if Map.has_key?(value, key), do: Map.get(value, key), else: fallback
      end
    else
      fallback
    end
  end

  def text(value) do
    case Data.string_chars!(value) do
      raw when is_binary(raw) -> Data.trim(raw)
      other -> other
    end
  end

  defp max_or_0([]), do: 0
  defp max_or_0([x | xs]), do: Enum.reduce(xs, x, &Data.maximum(&2, &1))

  def organization_scopes(state, {source_ids_raw, kind}) do
    if not is_binary(kind), do: Effect.fail(:badarg, [kind])
    source_ids = Data.wrap(source_ids_raw)
    messages = Enum.filter(Data.wrap(pv(state, "messages")), &is_map/1)

    scopes =
      Enum.reduce(messages, [], fn message, acc ->
        origin = Data.default(pv(message, "trusted_origin"), %{})
        role = pv(message, "role")
        authority = Data.access!(origin, "authority")
        integrity = Data.access!(authority, "integrity")

        if role in [:user, "user"] and
             Enum.any?(source_ids, &(&1 == pv(message, "source_message_id"))) and
             integrity === "command" do
          scope = Data.access!(origin, kind)
          if is_map(scope), do: acc ++ [scope], else: acc
        else
          acc
        end
      end)

    Data.uniq(scopes)
  end

  def organization_scopes(_state, _args), do: Effect.fail(:function_clause)

  def activation_ack_id(state, messages) do
    stored = pv(state, "last_ack_message_id")

    if Data.truthy?(stored) do
      stored
    else
      messages
      |> Enum.filter(&(pv(&1, "role") === "user"))
      |> Enum.map(&pv(&1, "id"))
      |> Enum.filter(&is_integer/1)
      |> max_or_0()
    end
  end

  def activation_user_messages(state, messages) do
    ack_id = activation_ack_id(state, messages)

    if is_integer(ack_id) and Data.greater?(ack_id, 0) do
      answered =
        Enum.filter(messages, fn message ->
          id = pv(message, "id")
          pv(message, "role") === "assistant" and is_integer(id) and Data.at_most?(id, ack_id)
        end)

      previous = max_or_0(Enum.map(answered, &pv(&1, "id")))

      Enum.filter(messages, fn message ->
        id = pv(message, "id")

        pv(message, "role") === "user" and is_integer(id) and
          Data.greater?(id, previous) and Data.at_most?(id, ack_id)
      end)
    else
      case messages |> Enum.reverse() |> Enum.find(&(pv(&1, "role") === "user")) do
        nil -> []
        message -> [message]
      end
    end
  end

  defp message_activation_id(message) do
    case pv(message, "id") do
      n when is_integer(n) -> "message:" <> Integer.to_string(n)
      raw when is_binary(raw) and raw != "" -> "message:" <> raw
      _ -> nil
    end
  end

  def user_activation_id(message) do
    case pv(message, "source_message_id") do
      raw when is_binary(raw) and raw != "" -> "source:" <> raw
      _ -> message_activation_id(message)
    end
  end

  def fresh_question(state) do
    messages = Data.wrap(pv(state, "messages", []))
    user_messages = activation_user_messages(state, messages)

    if user_messages == [] do
      :none
    else
      collected =
        Enum.reduce(user_messages, {[], []}, fn
          _message, nil ->
            nil

          message, {questions, ids} ->
            case pv(message, "content") do
              raw when is_binary(raw) ->
                trimmed = Data.trim(raw)

                if trimmed === "" do
                  nil
                else
                  case user_activation_id(message) do
                    nil -> nil
                    id -> {[trimmed | questions], [id | ids]}
                  end
                end

              _ ->
                nil
            end
        end)

      case collected do
        nil ->
          :none

        {questions, ids} ->
          {:ok, questions |> Enum.reverse() |> Enum.join("\n\n"), Enum.reverse(ids)}
      end
    end
  end

  def activation_boundary(state) do
    stored = pv(state, "next_message_id")

    if Data.truthy?(stored) do
      stored
    else
      messages = Data.wrap(pv(state, "messages", []))
      max_id = messages |> Enum.map(&pv(&1, "id", 0)) |> Enum.filter(&is_integer/1) |> max_or_0()
      Data.add(max_id, 1)
    end
  end

  def already_committed?(state, args) do
    messages = Data.wrap(pv(state, "messages", []))
    Enum.any?(messages, &(pv(&1, "runtime_message_id") == args))
  end

  def table do
    [
      {"organization_scopes", &organization_scopes/2},
      {"project_knowledge_question", fn state, _ -> fresh_question(state) end},
      {"project_knowledge_activation_boundary", fn state, _ -> activation_boundary(state) end},
      {"project_knowledge_committed?", &already_committed?/2}
    ]
  end
end
