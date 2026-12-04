defmodule SalixAgent.PlatformCapabilities do
  @moduledoc """
  Current-source interaction capabilities, intersecting the platform, product
  adapter and live connection. Cached tool disclosure is never authorization.
  """
  @interactive ~w(question.request permission.request location.request oauth.request_authorization)
  @types %{
    "question.request" => "question",
    "permission.request" => "permission",
    "location.request" => "location",
    "oauth.request_authorization" => "oauth"
  }

  # A call bound to nobody (several people wait and it names none) reaches
  # no person, so it can prompt nobody.
  def capabilities(ctx) do
    if SalixStore.ActingPerson.unnamed?(ctx), do: %{}, else: origin_capabilities(ctx)
  end

  defp origin_capabilities(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

    case origin["provider"] do
      "telegram" ->
        mod = SystemsRuntime.get_env(:salix_agent, :telegram_interaction_mod)

        if is_atom(mod) and not is_nil(mod) and SystemsRuntime.Proc.ensure_loaded?(mod) and
             function_exported?(mod, :capabilities, 1), do: mod.capabilities(ctx), else: %{}

      provider when provider in [nil, "internal"] ->
        %{"permission" => true, "location" => true, "oauth" => true}

      _ ->
        # Other providers can carry an OAuth browser URL, but cannot promise a
        # host permission/location prompt. Ordinary text questions remain valid.
        %{"oauth" => true}
    end
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  def allowed?(ctx, tool) when tool in @interactive,
    do: capabilities(ctx)[@types[tool]] == true

  def allowed?(_, _), do: true

  # An activation can hold several people: a prompt is offered when any of
  # them can receive it, and each call then names its person (`allowed?/2`).
  def scope_config(config, ctx) do
    people = people(ctx)

    if Enum.any?(people, &external_source?/1),
      do: scope_external_config(config, ctx, people),
      else: config
  end

  defp people(ctx) do
    [SalixStore.ActingPerson.origin(ctx) | List.wrap(ctx[:trusted_origins])]
    |> Enum.filter(&(is_map(&1) and &1["source_actor_type"] in ["user", "provider_user"]))
    |> Enum.uniq()
    |> case do
      [] -> List.wrap(SalixStore.ActingPerson.origin(ctx))
      people -> people
    end
  end

  defp external_source?(origin), do: (origin || %{})["provider"] not in [nil, "internal"]

  defp scope_external_config(config, ctx, people) do
    capabilities =
      people
      |> Enum.map(&capabilities(SalixAgent.ToolCallProvenance.act_for(ctx, &1)))
      |> Enum.reduce(%{}, fn caps, acc ->
        Map.merge(acc, caps, fn _, x, y -> x == true or y == true end)
      end)

    tools =
      config.tool_disclosure["tools"]
      |> Enum.filter(fn entry ->
        entry["name"] not in @interactive or capabilities[@types[entry["name"]]] == true
      end)
      |> Enum.map(&location_schema/1)

    disclosure = Map.put(config.tool_disclosure, "tools", tools)

    %{
      config
      | tool_disclosure: disclosure,
        tool_specs: SalixAgent.ToolDisclosure.internal_llm_specs(config.role, disclosure)
    }
  end

  # Only Telegram exposes location to an external source. Reuse the existing
  # disclosed-parameter validator; internal host requests keep their schema.
  # The rewritten schema differs from the registry, so the entry carries it
  # inline, with the examples of the registry schema as before.
  defp location_schema(%{"name" => "location.request"} = entry) do
    case SalixAgent.ToolDisclosure.entry_schema(entry) do
      schema when is_map(schema) ->
        examples = SalixAgent.ToolDisclosure.entry_examples(entry)
        schema = Map.update(schema, "required", ["locale"], &Enum.uniq(&1 ++ ["locale"]))
        entry |> Map.put("input_schema", schema) |> Map.put("examples", examples)

      _missing ->
        entry
    end
  end

  defp location_schema(entry), do: entry

  @doc "The interactive tools that `disclosure` offers the current source."
  def interaction_tools(disclosure),
    do:
      for(%{"name" => name} <- (disclosure || %{})["tools"] || [], name in @interactive, do: name)

  @doc "The model guidance for the interactive tools that `disclosure` offers."
  def reminder(disclosure),
    do: SalixAgent.InternalSession.request_projection({:platform_reminder, disclosure})
end
