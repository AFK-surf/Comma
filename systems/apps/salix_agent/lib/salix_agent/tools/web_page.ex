defmodule SalixAgent.Tools.WebPage do
  @moduledoc false

  @html ~w(text/html application/xhtml+xml)
  @text ~w(application/json application/xml)
  @player ~r/\bytInitialPlayerResponse\s*=\s*(?=\{)/
  @meta ~w(og:title og:description description author article:published_time)

  def body_limit(headers) do
    type = content_type(headers)

    cond do
      header(headers, "content-encoding") not in ["", "identity"] -> 0
      type in @html -> 2 * 1024 * 1024
      text_type?(type) -> 128 * 1024
      true -> 0
    end
  end

  defp text_type?(type),
    do:
      type in @text or type == "" or String.starts_with?(type, "text/") or
        String.ends_with?(type, ["+xml", "+json"])

  defp content_type(headers) do
    headers |> header("content-type") |> String.split(";", parts: 2) |> hd() |> String.trim()
  end

  defp header(headers, key) do
    headers
    |> Enum.find_value("", fn {name, value} -> if name == key, do: value end)
    |> String.trim()
    |> String.downcase()
  end

  def extract(response, max_chars, remaining) do
    SystemsClock.run_bounded(
      fn ->
        # Limit the heap for the HTML tree and the decoded JSON.
        Process.flag(:max_heap_size, %{size: 8_000_000, kill: true, error_logger: false})
        parse(response, max_chars)
      end,
      remaining
    )
  end

  defp parse(%{body: body, headers: headers, truncated: truncated}, max_chars) do
    with {:ok, body} <- utf8(body, truncated),
         false <- String.contains?(body, <<0>>) do
      type = content_type(headers)

      if type in @html or (type == "" and Regex.match?(~r/<html\b/i, String.slice(body, 0, 2048))) do
        html(body, max_chars)
      else
        page(nil, [body], max_chars)
      end
    else
      _ -> nil
    end
  end

  defp utf8(body, truncated) do
    case :unicode.characters_to_binary(body, :utf8, :utf8) do
      valid when is_binary(valid) -> {:ok, valid}
      {:incomplete, prefix, _} when truncated -> {:ok, prefix}
      _ -> :error
    end
  end

  defp html(body, max_chars) do
    tree = Floki.parse_document!(body, attributes_as_maps: true)
    initial = %{meta: %{}, ld: {nil, %{}}, player: %{}, title: nil, body: []}
    %{meta: meta, ld: {_, ld}, player: player} = data = Enum.reduce(tree, initial, &collect/2)

    title =
      player["title"] || meta["og:title"] || present(ld["headline"]) || present(ld["name"]) ||
        data.title

    parts = [
      player["author"] || present(author(ld["author"])) || meta["author"],
      player["publishDate"] || present(ld["datePublished"]) || meta["article:published_time"],
      views(player["viewCount"]),
      player["shortDescription"],
      ld["description"],
      meta["og:description"],
      meta["description"],
      ld["articleBody"],
      data.body |> Enum.reverse() |> Enum.join(" ")
    ]

    page(title, parts, max_chars)
  end

  defp collect(text, data) when is_binary(text), do: %{data | body: [text | data.body]}
  defp collect({tag, _, _}, data) when tag in ["style", "noscript"], do: data

  # Floki keeps character references in title nodes but decodes normal text and attributes.
  defp collect({"title", _, _} = node, %{title: nil} = data) do
    title =
      Regex.replace(
        ~r/&(?:[a-zA-Z][a-zA-Z0-9]{1,31}|#\d{1,8}|#[xX][a-fA-F0-9]{1,6});/,
        Floki.text(node),
        fn entity ->
          case Floki.Entities.decode(entity) do
            {:ok, value} -> value
            _ -> entity
          end
        end
      )

    %{data | title: present(title)}
  end

  defp collect({"title", _, _}, data), do: data

  defp collect({"meta", attrs, _}, data) do
    key = String.downcase(attrs["property"] || attrs["name"] || "")

    content = present(attrs["content"])

    if key in @meta and content != nil do
      %{data | meta: Map.put_new(data.meta, key, content)}
    else
      data
    end
  end

  defp collect({"script", attrs, [script]}, data) when is_binary(script) do
    cond do
      String.downcase(attrs["type"] || "") == "application/ld+json" ->
        %{data | ld: linked_data(script, data.ld)}

      data.player == %{} ->
        %{data | player: player_details(script)}

      true ->
        data
    end
  end

  defp collect({"script", _, _}, data), do: data

  defp collect({tag, attrs, children}, data) when is_binary(tag) do
    if Map.has_key?(attrs, "hidden") or
         Regex.match?(
           ~r/(?:^|;)\s*display\s*:\s*none\s*(?:!important\s*)?(?:;|$)/i,
           attrs["style"] || ""
         ) do
      data
    else
      Enum.reduce(children, data, &collect/2)
    end
  end

  defp collect(_, data), do: data

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp present(_), do: nil

  defp linked_data(script, current) do
    case Jason.decode(script) do
      {:ok, json} ->
        json
        |> List.wrap()
        |> Enum.take(32)
        |> Enum.flat_map(fn
          %{"@graph" => graph} when is_list(graph) -> Enum.take(graph, 32)
          node -> [node]
        end)
        |> Enum.filter(&is_map/1)
        |> Enum.reduce(current, fn node, {best_score, _} = best ->
          score = entity_score(node)
          if is_nil(best_score) or score > best_score, do: {score, node}, else: best
        end)

      _ ->
        current
    end
  end

  defp entity_score(node) do
    types = List.wrap(node["@type"])
    primary = Enum.any?(types, &(&1 in ~w(Article NewsArticle BlogPosting VideoObject)))

    {present(node["articleBody"]) != nil, primary, "WebPage" in types,
     byte_size(present(node["description"]) || ""), present(node["headline"]) != nil,
     present(node["name"]) != nil}
  end

  # Check only the first four assignments per script. A page can initialize the object twice.
  defp player_details(script), do: player_details(script, 4)
  defp player_details(_, 0), do: %{}

  defp player_details(script, attempts) do
    case Regex.run(@player, script, return: :index) do
      [{offset, size}] ->
        json = binary_part(script, offset + size, byte_size(script) - offset - size)

        case decode_player(json) do
          details when map_size(details) > 0 -> details
          _ -> player_details(json, attempts - 1)
        end

      _ ->
        %{}
    end
  end

  defp decode_player(json) do
    {player, _, _} = :json.decode(json, nil, %{})
    details = player["videoDetails"]
    micro = get_in(player, ["microformat", "playerMicroformatRenderer"])
    count = view_count(details["viewCount"]) || view_count(micro["viewCount"])

    %{
      "title" => present(details["title"]) || present(get_in(micro, ["title", "simpleText"])),
      "author" => present(details["author"]) || present(micro["ownerChannelName"]),
      "shortDescription" =>
        present(details["shortDescription"]) ||
          present(get_in(micro, ["description", "simpleText"])),
      "publishDate" => present(micro["publishDate"]),
      "viewCount" => count
    }
    |> Map.reject(fn {_, value} -> is_nil(value) end)
  rescue
    _ -> %{}
  end

  defp view_count(count) when is_integer(count), do: count
  defp view_count(count), do: present(count)

  defp author([first | _]), do: author(first)
  defp author(%{"name" => name}), do: name
  defp author(name) when is_binary(name), do: name
  defp author(_), do: nil

  defp views(count) when is_binary(count) or is_integer(count), do: "Views: #{count}"
  defp views(_), do: nil

  defp page(title, parts, max_chars) do
    title = clean(title, 256)

    text =
      parts
      |> Enum.map(&clean(&1, max_chars))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.join("\n")
      |> String.slice(0, max_chars)

    if title != "" or text != "" do
      %{"title" => title, "text" => text} |> Map.reject(fn {_, value} -> value == "" end)
    end
  end

  defp clean(text, max_chars) when is_binary(text) do
    text |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, max_chars)
  end

  defp clean(_, _), do: ""
end
