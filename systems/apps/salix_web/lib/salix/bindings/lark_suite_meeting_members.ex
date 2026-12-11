defmodule Salix.Bindings.LarkSuiteMeetingMembers do
  @moduledoc false

  @max_pages 8
  @page_size 50
  @max_members @max_pages * @page_size
  @max_name_graphemes 100
  @open_id ~r/\Aou_[A-Za-z0-9_-]{1,128}\z/

  def collect_pages(fetch_page, max_pages \\ @max_pages)
      when is_function(fetch_page, 1) and is_integer(max_pages) and max_pages > 0 do
    do_collect_pages(fetch_page, nil, MapSet.new(), [], 1, min(max_pages, @max_pages))
  end

  def eligible_roster(members) when is_list(members) do
    members
    |> eligible_member_rows()
    |> roster_from_rows()
  end

  def eligible_roster(_members), do: []

  def resolve_members_with_context(action_items, members, provider)
      when is_list(action_items) and is_list(members) do
    %{eligible: eligible, blocked_names: blocked_names} = member_analysis(members)

    %{
      mapping: resolve_members_from_rows(action_items, eligible, provider),
      roster: roster_from_rows(eligible),
      blocked_owner_indices: blocked_owner_indices(action_items, blocked_names)
    }
  end

  def resolve_members_with_context(_action_items, _members, _provider), do: empty_context()

  def valid_open_id?(value), do: is_binary(value) and Regex.match?(@open_id, value)

  defp do_collect_pages(_fetch_page, _token, _seen, members, page, max_pages)
       when page > max_pages do
    if length(members) <= @max_members,
      do: {:error, :pagination_budget_exhausted},
      else: {:error, :member_budget_exhausted}
  end

  defp do_collect_pages(fetch_page, token, seen, members, page, max_pages) do
    case fetch_page.(token) do
      {:ok, result} when is_map(result) ->
        collect_page_result(fetch_page, token, seen, members, page, max_pages, result)

      {:error, reason} ->
        {:error, {:provider_error, reason}}

      other ->
        {:error, {:invalid_member_page, error_class(other)}}
    end
  end

  defp collect_page_result(fetch_page, token, seen, members, page, max_pages, result) do
    page_members = result["members"]

    with true <- is_list(page_members),
         true <- length(page_members) <= @page_size,
         combined <- members ++ page_members,
         true <- length(combined) <= @max_members do
      case result["has_more"] do
        true ->
          next_token = trim(result["next_page_token"])

          cond do
            page >= max_pages ->
              {:error, :pagination_budget_exhausted}

            next_token == "" ->
              {:error, :missing_next_page_token}

            next_token == token or MapSet.member?(seen, next_token) ->
              {:error, :non_progressing_page_token}

            true ->
              do_collect_pages(
                fetch_page,
                next_token,
                MapSet.put(seen, next_token),
                combined,
                page + 1,
                max_pages
              )
          end

        false ->
          {:ok, combined}

        _invalid ->
          {:error, :invalid_has_more}
      end
    else
      false -> {:error, :invalid_or_oversized_page}
    end
  end

  defp member_row(%{} = member) do
    name = trusted_name(member)
    %{user_id: trusted_user_id(member), name: name, normalized_name: normalize_name(name)}
  end

  defp member_row(_member), do: %{user_id: "", name: "", normalized_name: ""}

  defp eligible_member_rows(members) do
    members
    |> member_analysis()
    |> Map.fetch!(:eligible)
  end

  defp member_analysis(members) do
    rows = Enum.map(members, &member_row/1)

    conflicting_ids =
      rows
      |> Enum.filter(&(&1.user_id != "" and &1.normalized_name != ""))
      |> Enum.group_by(& &1.user_id, & &1.normalized_name)
      |> Enum.reduce(MapSet.new(), fn {user_id, names}, acc ->
        if names |> Enum.uniq() |> length() > 1,
          do: MapSet.put(acc, user_id),
          else: acc
      end)

    candidates =
      rows
      |> Enum.reject(&(&1.normalized_name == ""))
      |> Enum.group_by(& &1.normalized_name)
      |> Map.new(fn {name, bucket} -> {name, unique_member(bucket, conflicting_ids)} end)

    eligible =
      rows
      |> Enum.map(&Map.get(candidates, &1.normalized_name))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.user_id)

    observed_names =
      rows
      |> Enum.map(& &1.normalized_name)
      |> Enum.reject(&(&1 == ""))
      |> MapSet.new()

    eligible_names = MapSet.new(eligible, & &1.normalized_name)

    %{
      eligible: eligible,
      blocked_names: MapSet.difference(observed_names, eligible_names)
    }
  end

  defp roster_from_rows(rows) do
    Enum.map(rows, fn member ->
      %{"user_id" => member.user_id, "display_name" => member.name}
    end)
  end

  defp blocked_owner_indices(action_items, blocked_names) do
    action_items
    |> Enum.with_index()
    |> Enum.reduce([], fn {item, index}, acc ->
      if MapSet.member?(blocked_names, normalize_name(owner_name(item))),
        do: [index | acc],
        else: acc
    end)
    |> Enum.reverse()
  end

  def empty_context do
    %{mapping: %{}, roster: [], blocked_owner_indices: []}
  end

  defp unique_member(bucket, conflicting_ids) do
    ids = Enum.map(bucket, & &1.user_id)
    unique_ids = ids |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    cond do
      Enum.any?(ids, &(&1 == "")) ->
        nil

      length(unique_ids) != 1 ->
        nil

      MapSet.member?(conflicting_ids, hd(unique_ids)) ->
        nil

      true ->
        %{
          user_id: hd(unique_ids),
          name: hd(bucket).name,
          normalized_name: hd(bucket).normalized_name
        }
    end
  end

  defp trusted_name(member) do
    name = trim(member["name"])

    if name != "" and String.length(name) <= @max_name_graphemes,
      do: name,
      else: ""
  end

  defp owner_name(%{} = item),
    do: trim(item["owner"] || item["assignee"] || item["owner_name"])

  defp owner_name(_item), do: ""

  defp normalize_name(name) do
    name = trim(name)

    if String.length(name) <= @max_name_graphemes do
      name
      |> String.normalize(:nfkc)
      |> :string.casefold()
    else
      ""
    end
  end

  defp resolve_members_from_rows(action_items, eligible, provider) do
    candidates = Map.new(eligible, &{&1.normalized_name, &1})

    action_items
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {item, index}, acc ->
      owner = owner_name(item)

      case Map.get(candidates, normalize_name(owner)) do
        %{user_id: user_id, name: name} when owner != "" ->
          Map.put(acc, index, %{
            "provider" => provider,
            "user_id" => user_id,
            "display_name" => name
          })

        _unresolved_or_ambiguous ->
          acc
      end
    end)
  end

  def trim(nil), do: ""

  def trim(value) when is_binary(value), do: String.trim(value)

  def trim(value) when is_atom(value) or is_number(value),
    do: value |> to_string() |> String.trim()

  def trim(_value), do: ""

  def error_class(reason) when is_atom(reason), do: Atom.to_string(reason)

  def error_class({kind, _detail}) when is_atom(kind), do: Atom.to_string(kind)

  def error_class(reason) when is_binary(reason), do: "provider_error"

  def error_class(_reason), do: "unknown"

  def trusted_user_id(member) do
    ids =
      [member["member_id"], member["open_id"]]
      |> Enum.map(&trim/1)
      |> Enum.reject(&(&1 == ""))

    if ids != [] and Enum.all?(ids, &valid_open_id?/1) and length(Enum.uniq(ids)) == 1,
      do: hd(ids),
      else: ""
  end
end
