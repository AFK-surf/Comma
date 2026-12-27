defmodule SalixAgent.PluginCatalogContext do
  @moduledoc """
  The context provider that tells a Router which Comma plugins its Workspace
  installed and which it can install with `plugin.request_install`
  (`SalixAgent.PluginCatalog`).

  Only a Router that can call `plugin.request_install` gets it: Workers,
  guest Routers and rounds without a product catalog get nothing and keep no
  state. The catalog is a stored runtime message, not part of the system
  prompt, so the prompt prefix stays cacheable.

  Its state (`known["plugin_catalog"]`) records the installed and uninstalled
  ids the Session saw, a digest of the entries, and the compaction boundary
  it saw them at:

    * a Session with no state (a fresh one, or one older than this provider)
      and a Session compacted since it saw the catalog receive the whole
      catalog;
    * a change of installed or uninstalled ids sends only what changed;
    * a change of entry text with the same ids sends the whole catalog again;
    * otherwise nothing is sent.

  A failed catalog read keeps the state the Session has, so the next round
  retries. Nothing here wakes a Session.
  """

  require SalixAgent.InternalSession

  alias SalixAgent.{InternalSession, PluginCatalog}

  @provider "plugin_catalog"

  @doc "The provider state key."
  def provider, do: @provider

  @doc """
  `{messages, state}` for the activation about to run. `known` is the
  provider state map the Session adopted last time. The state is empty when
  the provider does not apply.
  """
  def prepare(session, session_config, known) do
    previous = known[@provider] || %{}

    if applies?(session_config) do
      case PluginCatalog.fetch(
             value(session_config, :tenant_id),
             value(session_config, :group_id)
           ) do
        {:ok, catalog} ->
          state = state(catalog, session)
          {messages(previous, state, catalog), state}

        :unavailable ->
          {[], previous}
      end
    else
      {[], %{}}
    end
  end

  @doc "Whether this round's configuration gets the catalog."
  def applies?(session_config) when is_map(session_config) do
    PluginCatalog.request_install_available?(
      value(session_config, :role),
      value(session_config, :tool_disclosure)
    )
  end

  def applies?(_session_config), do: false

  defp messages(previous, state, _catalog) when previous == state, do: []

  defp messages(previous, state, catalog) do
    cond do
      previous == %{} or
          Map.get(previous, "compacted_through") != Map.get(state, "compacted_through") ->
        [full_payload(catalog)]

      ids(previous) == ids(state) ->
        [full_payload(catalog)]

      true ->
        [change_payload(previous, catalog)]
    end
  end

  defp ids(state), do: Map.take(state, ["installed", "uninstalled"])

  defp state(catalog, session) do
    %{
      "installed" => catalog["installed"] |> Enum.map(& &1["id"]) |> Enum.sort(),
      "uninstalled" => catalog["uninstalled"] |> Enum.map(& &1["id"]) |> Enum.sort(),
      "digest" => digest(catalog)
    }
    |> put_present("compacted_through", compacted_through(session))
  end

  @doc false
  def full_payload(catalog) do
    content =
      [
        "Comma plugin catalog of this Workspace. It replaces any earlier plugin catalog in your context.",
        installed_line(catalog["installed"]),
        uninstalled_section(catalog["uninstalled"])
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")

    payload("Comma plugin catalog", content)
  end

  defp change_payload(previous, catalog) do
    known_installed = MapSet.new(previous["installed"] || [])
    known_uninstalled = MapSet.new(previous["uninstalled"] || [])
    current_ids = Enum.map(catalog["installed"] ++ catalog["uninstalled"], & &1["id"])

    newly_installed =
      catalog["installed"] |> Enum.reject(&MapSet.member?(known_installed, &1["id"]))

    newly_uninstalled =
      catalog["uninstalled"] |> Enum.reject(&MapSet.member?(known_uninstalled, &1["id"]))

    removed =
      known_installed
      |> MapSet.union(known_uninstalled)
      |> MapSet.difference(MapSet.new(current_ids))
      |> Enum.sort()

    {newly_uninstalled_device, newly_uninstalled_requestable} =
      Enum.split_with(newly_uninstalled, & &1["device_local"])

    content =
      [
        "Comma plugin catalog changed. The rest of the earlier plugin catalog in your context is unchanged.",
        newly_installed != [] &&
          "Now installed: " <> Enum.map_join(newly_installed, ", ", & &1["id"]) <> ".",
        newly_uninstalled_requestable != [] &&
          "Now not installed, available via plugin.request_install(plugin_id, reason):\n" <>
            Enum.map_join(newly_uninstalled_requestable, "\n", &entry_line/1),
        newly_uninstalled_device != [] &&
          "Now not installed, device-local (do not call plugin.request_install; ask the user to install from the Comma desktop app on their computer):\n" <>
            Enum.map_join(newly_uninstalled_device, "\n", &entry_line/1),
        removed != [] && "No longer offered: " <> Enum.join(removed, ", ") <> ".",
        installed_line(catalog["installed"])
      ]
      |> Enum.filter(&is_binary/1)
      |> Enum.join("\n")

    payload("Comma plugin catalog changed", content)
  end

  defp installed_line([]),
    do: "Currently installed Comma plugins in this Workspace: none."

  defp installed_line(installed) do
    line =
      "Currently installed Comma plugins in this Workspace: " <>
        Enum.map_join(installed, ", ", & &1["id"]) <> "."

    [line | Enum.flat_map(installed, &installed_hint/1)] |> Enum.join("\n")
  end

  # An installed plugin whose card also signs its owner in (Feishu, Lark).
  defp installed_hint(entry) do
    case install_when(entry) do
      "" -> []
      text -> ["- #{entry["id"]}, although installed:#{text}"]
    end
  end

  defp uninstalled_section([]), do: nil

  defp uninstalled_section(uninstalled) do
    {device_local, requestable} = Enum.split_with(uninstalled, & &1["device_local"])

    [
      requestable != [] &&
        "Uninstalled Comma plugins available via plugin.request_install(plugin_id, reason):\n" <>
          Enum.map_join(requestable, "\n", &entry_line/1),
      device_local != [] &&
        "Device-local Comma plugins (do not call plugin.request_install; ask the user to install from the Comma desktop app on their computer):\n" <>
          Enum.map_join(device_local, "\n", &entry_line/1)
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
  end

  defp entry_line(entry) do
    summary = if entry["summary"] == "", do: "", else: ": " <> entry["summary"]

    "- #{entry["id"]} (#{entry["name"]})#{summary}#{install_when(entry)}"
  end

  defp install_when(entry) do
    if entry["device_local"] == true or entry["install_when"] in [nil, ""],
      do: "",
      else: " Call plugin.request_install first when #{entry["install_when"]}."
  end

  defp payload(summary, content) do
    %{
      "runtime_message_id" => "plugin-catalog:" <> SystemsRuntime.Proc.uuid(),
      "runtime_message_type" => "runtime_guidance",
      "content_kind" => "model_context",
      "summary" => summary,
      "content" => content,
      "created_at" => SystemsClock.system_time(:second),
      "source_refs" => %{"providers" => [@provider]}
    }
  end

  defp digest(catalog) do
    text =
      Enum.map(catalog["installed"], &["i", &1["id"], install_when(&1)]) ++
        Enum.map(catalog["uninstalled"], &["u", &1["device_local"] == true, entry_line(&1)])

    :crypto.hash(:sha256, Jason.encode!(text))
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 16)
  end

  defp compacted_through(session) when InternalSession.is_session(session),
    do: InternalSession.compacted_through(session)

  defp compacted_through(session) when is_map(session), do: value(session, :compacted_through)
  defp compacted_through(_session), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp value(map, key), do: Map.get(map, key, Map.get(map, to_string(key)))
end
