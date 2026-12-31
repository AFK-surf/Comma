defmodule SalixStore.DynamicUIView.Level4 do
  @moduledoc """
  The view tree as `ui.create` takes it while Home Spaces is off: what every
  released client draws, and nothing that came later.

  A node, word or action that came later is refused, as it was before it existed.
  An attribute that came later is left out: clients always ignored one they did
  not know, and a newer client must not draw it either.
  """

  alias SalixStore.DynamicUIView

  @types ~w(stack row grid surface divider text metric badge progress kv table chart tabs collapse toggle slider stepper segmented button link diff range_bar svg)
  @tones ~w(neutral brand success warning error)
  @shape_tones ~w(neutral muted brand success warning error)
  @toned ~w(surface text badge progress)
  @text_roles ~w(title heading body caption mono)
  @actions ~w(set toggle inc request openUrl)
  @later_fields %{
    "surface" => ~w(icon status people density),
    "text" => ~w(lines emphasis),
    "badge" => ~w(status),
    "progress" => ~w(steps segments),
    "chart" => ~w(from max highlight tone)
  }

  @doc "The tree to store, or what its author must change."
  @spec validate(term(), term()) :: {:ok, map()} | DynamicUIView.error()
  def validate(view, state) when is_map(view) do
    view = without_later_fields(view)

    with :ok <- check(view),
         :ok <- DynamicUIView.validate(view, state, :drawn),
         do: {:ok, DynamicUIView.normalize_icon_aliases(view)}
  end

  def validate(view, state), do: DynamicUIView.validate(view, state, :drawn)

  defp without_later_fields(%{"type" => "button", "action" => %{} = action} = node),
    do: %{node | "action" => Map.drop(action, ["expand", "refresh"])}

  defp without_later_fields(%{} = node) do
    node = Map.drop(node, Map.get(@later_fields, node["type"], []))

    Enum.reduce(~w(children body items), node, fn key, node ->
      case node do
        %{^key => [_ | _] = parts} -> %{node | key => Enum.map(parts, &without_later_fields/1)}
        _ -> node
      end
    end)
  end

  defp without_later_fields(other), do: other

  defp check(node) do
    with :ok <- check_type(node["type"]),
         :ok <- check_when(node["when"]),
         :ok <- check_tones(node),
         :ok <- check_words(node) do
      Enum.find_value(DynamicUIView.child_nodes(node), :ok, fn child ->
        with :ok <- check(child), do: nil
      end)
    end
  end

  defp check_type(type) when type in @types, do: :ok

  defp check_type(type) do
    {:error, "view", "Unsupported view node type #{inspect(type)}",
     "Use #{Enum.join(@types, ", ")}; a card template is html/script with comma.card, not a view node"}
  end

  # `$size` and any other name with a `$` came later.
  defp check_when(condition) when is_binary(condition) do
    if condition |> String.trim() |> String.starts_with?(["$", "!$"]) do
      {:error, "view", "Invalid when condition #{inspect(condition)}",
       "Use key, !key, key=val, or key!=val"}
    else
      :ok
    end
  end

  defp check_when(_), do: :ok

  defp check_tones(%{"type" => type} = node) do
    own = if type in @toned, do: [node], else: []
    cells = List.flatten(List.wrap(node["rows"]))
    parts = own ++ cells ++ Enum.flat_map(~w(items ranges series), &List.wrap(node[&1]))

    cond do
      not toned?(parts, @tones) ->
        one_of("#{type}.tone", @tones)

      not toned?(List.wrap(node["shapes"]), @shape_tones) ->
        one_of("svg.shapes[].tone", @shape_tones)

      true ->
        :ok
    end
  end

  defp toned?(parts, tones),
    do: Enum.all?(parts, &(not is_map(&1) or is_nil(&1["tone"]) or &1["tone"] in tones))

  defp check_words(%{"type" => "text", "role" => role})
       when not is_nil(role) and role not in @text_roles,
       do: one_of("text.role", @text_roles)

  defp check_words(%{"type" => "metric"} = node) do
    label = node["label"]

    if is_binary(label) and String.trim(label) != "" and String.length(label) <= 120 do
      :ok
    else
      {:error, "view", "metric.label must be non-empty text (<= 120 chars)",
       "Provide a short non-empty string for metric.label"}
    end
  end

  defp check_words(%{"type" => "chart"} = node) do
    if node["chart"] in ["bar", "line"] do
      :ok
    else
      {:error, "view", "chart.chart must be bar or line", "Set chart to \"bar\" or \"line\""}
    end
  end

  defp check_words(%{"type" => "button", "action" => %{} = action}) do
    if Enum.count(@actions, &Map.has_key?(action, &1)) == 1 do
      :ok
    else
      {:error, "view",
       "button.action must specify exactly one of set, toggle, inc, request, or openUrl",
       "Pass a single action object such as {\"toggle\":\"showDetails\"}"}
    end
  end

  defp check_words(_node), do: :ok

  defp one_of(field, words) do
    {:error, "view", "#{field} must be one of #{Enum.join(words, ", ")}",
     "Use one of: #{Enum.join(words, ", ")}"}
  end
end
