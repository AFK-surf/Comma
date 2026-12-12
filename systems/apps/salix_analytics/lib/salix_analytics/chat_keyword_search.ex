defmodule SalixAnalytics.ChatKeywordSearch do
  @moduledoc false

  def pattern_groups([]), do: {:ok, []}

  def pattern_groups(patterns) do
    cond do
      Enum.all?(patterns, &(is_binary(&1) and &1 != "")) ->
        {:ok, [patterns]}

      Enum.all?(patterns, fn group ->
        is_list(group) and group != [] and Enum.all?(group, &(is_binary(&1) and &1 != ""))
      end) ->
        {:ok, patterns}

      true ->
        :error
    end
  end

  def term_predicates([], 0), do: "1 = 1"

  def term_predicates(groups, exclude_count) do
    {include_sql, offset} =
      case groups do
        [] ->
          {"1 = 1", 0}

        groups ->
          {parts, offset} =
            Enum.map_reduce(groups, 0, fn terms, offset ->
              group =
                offset..(offset + length(terms) - 1)
                |> Enum.map_join(" AND ", fn i ->
                  "(text ILIKE {term_#{i}:String} OR content ILIKE {term_#{i}:String})"
                end)

              {"(#{group})", offset + length(terms)}
            end)

          {"(#{Enum.join(parts, " OR ")})", offset}
      end

    excludes =
      if exclude_count == 0,
        do: [],
        else:
          Enum.map(offset..(offset + exclude_count - 1), &"NOT text ILIKE {term_#{&1}:String}")

    Enum.join([include_sql | excludes], " AND ")
  end

  def binds(scope, parsed) do
    terms = List.flatten(parsed.groups) ++ parsed.exclude_patterns

    [
      tenant_id: scope["tenant_id"],
      app_id: scope["app_id"],
      limit: parsed.limit + 1,
      has_chat: flag(parsed.chat_id),
      chat_id: parsed.chat_id || "",
      has_thread: flag(parsed.thread_id),
      thread_id: parsed.thread_id || "",
      has_actor: flag(parsed.actor_id),
      actor_id: parsed.actor_id || "",
      has_file: if(parsed.has_file?, do: 1, else: 0),
      has_after: flag(parsed.after_us),
      after_us: parsed.after_us || 0,
      has_before: flag(parsed.before_us),
      before_us: parsed.before_us || 0,
      has_cursor: flag(parsed.cursor_ts_us),
      cursor_ts_us: parsed.cursor_ts_us || 0,
      cursor_message_id: parsed.cursor_message_id || ""
    ] ++
      Enum.with_index(terms, fn pattern, index -> {String.to_atom("term_#{index}"), pattern} end)
  end

  defp flag(nil), do: 0
  defp flag(_value), do: 1
end
