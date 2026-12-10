defmodule CommaWeb.ProactiveTrust do
  @moduledoc """
  Single trust-boundary policy for proactive screening, evidence collection,
  research, execution cards, and unread fallback.

  Untrusted items (identified via canonical envelope `facts["trust"] == "untrusted"`,
  legacy `relationship == "in_your_junk_folder"`, `assessment["junk"] == true`, or
  any untrusted member inside a grouped matter) are governed from one capability
  table: zero external network/GitHub egress, zero body URLs, zero reserve/OTP
  fast-path/execution cards/unread IM fallback, zero cross-matter portrait or
  pool pollution, while permitting read-only local `memory`/`pool` corroboration.
  """

  @local_research_sources ~w(memory pool)

  @doc """
  True when `item` (a candidate map, grouped matter map, or `MemberSourceItem`
  struct) is untrusted or contains any untrusted grouped member.
  """
  def untrusted?(%{__struct__: _} = item) do
    Map.get(item, :relationship) == "in_your_junk_folder" or
      get_in(Map.get(item, :facts) || %{}, ["trust"]) == "untrusted" or
      get_in(Map.get(item, :attention) || %{}, ["assessment", "junk"]) == true
  end

  def untrusted?(matter) when is_map(matter) do
    untrusted_entry?(matter) or
      Enum.any?(List.wrap(matter["members"]), &untrusted_entry?/1)
  end

  def untrusted?(_other), do: false

  @doc "Returns the trust classification atom (`:untrusted` or `:trusted`)."
  def level(matter), do: if(untrusted?(matter), do: :untrusted, else: :trusted)

  @doc "Returns the read-only research sources permitted for `matter`."
  def allowed_research_sources(matter) do
    if untrusted?(matter),
      do: @local_research_sources,
      else: CommaWeb.ProactiveResearch.allowed_sources()
  end

  @doc "Returns the full capability map enforced for `matter`."
  def capabilities(matter) do
    trusted? = not untrusted?(matter)

    %{
      trust: if(trusted?, do: :trusted, else: :untrusted),
      allow_unfurl: trusted?,
      allow_body_urls: trusted?,
      allow_direct_code_fast_path: trusted?,
      allow_reserve: trusted?,
      allow_execution_card: trusted?,
      allow_unread_fallback: trusted?,
      allow_portrait_input: trusted?,
      allow_pool_index: trusted?,
      allow_local_context: true,
      allowed_research_sources: allowed_research_sources(matter)
    }
  end

  defp untrusted_entry?(item) when is_map(item) do
    item["relationship"] == "in_your_junk_folder" or
      get_in(item, ["facts", "trust"]) == "untrusted" or
      get_in(item, ["assessment", "junk"]) == true
  end

  defp untrusted_entry?(_other), do: false
end
