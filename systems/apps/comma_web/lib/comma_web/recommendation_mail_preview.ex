defmodule CommaWeb.RecommendationMailPreview do
  @moduledoc false

  def enabled_connection_ids(profile, toolkit) do
    for row <- profile.sources || [],
        row["toolkit"] == toolkit and row["kind"] == "composio" and row["enabled"] == true and
          is_binary(row["connectionId"]),
        into: MapSet.new() do
      row["connectionId"]
    end
  end

  def matching_items(entries, workspace, viewer, toolkit, consents_by_id, enabled_ids, href) do
    Enum.flat_map(entries, fn entry ->
      with true <-
             entry.collected and entry.state.toolkit == toolkit and
               MapSet.member?(enabled_ids, entry.state.source_id),
           %{} = consent <- Map.get(consents_by_id, entry.state.source_id),
           items = Enum.filter(entry.items, &(&1.url == href)),
           true <- items != [],
           true <-
             subject_matches_consent?(workspace, viewer, toolkit, consent, entry.state.subject) do
        Enum.map(items, &{consent, entry, &1})
      else
        _ -> []
      end
    end)
  end

  def truncate_text(text, max_chars) do
    if String.length(text) > max_chars,
      do: String.slice(text, 0, max_chars - 1) <> "…",
      else: text
  end

  defp subject_matches_consent?(
         workspace,
         viewer,
         toolkit,
         %{"connection_id" => id} = consent,
         subject
       )
       when is_map(subject) do
    workspace["owner_user_id"] == viewer and
      subject["toolkit"] == toolkit and
      subject["connection_id"] == id and
      subject["user_id"] == viewer and
      Map.take(subject, ~w(connection_id consent_revision)) == consent
  end

  defp subject_matches_consent?(_, _, _, _, _), do: false
end
