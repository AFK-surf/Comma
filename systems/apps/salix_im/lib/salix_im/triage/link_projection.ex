defmodule SalixIM.Triage.LinkProjection do
  @moduledoc false

  @raw_uri ~r/\b[a-z][a-z0-9+.-]*:\/\/[^\s<>"']+/i
  @slack_mrkdwn_link ~r/<(https?:\/\/[^>|]+)(?:\|[^>]*)?>/i

  def project_links(messages, projected, registry) do
    registry.links
    |> Enum.sort_by(fn {_raw, ref} -> ref end)
    |> Enum.map(fn {raw, ref} ->
      occurrences =
        messages
        |> Enum.with_index()
        |> Enum.filter(fn {message, _index} -> raw in extract_raw_links(message["text"]) end)
        |> Enum.map(fn {_message, index} -> Enum.at(projected, index) end)

      %{
        "link_ref" => ref,
        "display_alias" => link_display_alias(ref),
        "message_refs" => occurrences |> Enum.map(& &1["message_ref"]) |> Enum.uniq(),
        "source_refs" => occurrences |> Enum.map(& &1["source_ref"]) |> Enum.uniq()
      }
    end)
  end

  def project_link_refs(text, registry) do
    text
    |> extract_raw_links()
    |> Enum.map(&registry.links[&1])
    |> Enum.filter(&present?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  def raw_message_links(messages) do
    messages
    |> Enum.flat_map(&extract_raw_links(&1["text"]))
    |> Enum.uniq()
    |> Enum.sort()
  end

  def link_display_alias("link://run/" <> suffix), do: "@link:#{suffix}"

  def link_display_alias(_ref), do: "@link:l000"

  defp extract_raw_links(text) when is_binary(text) do
    slack_links =
      @slack_mrkdwn_link
      |> Regex.scan(text, capture: :all_but_first)
      |> Enum.map(&hd/1)

    generic_links =
      Regex.replace(@slack_mrkdwn_link, text, " ")
      |> then(&Regex.scan(@raw_uri, &1, capture: :first))
      |> Enum.map(&hd/1)

    (slack_links ++ generic_links)
    |> Enum.map(&String.replace(&1, ~r/[.,;:!?\)\]\}]+$/, ""))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp extract_raw_links(_text), do: []

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
