defmodule SalixAgent.RoundConfig do
  require SalixAgent.InternalSession

  @moduledoc """
  Round and runtime session configuration for one agent.

  These are pure reads over the agent control record, provider resolution,
  plugin and skill projections and tool disclosure. They hold no process
  state, so every caller builds them in its own process.
  """

  @doc false
  def build_runtime_session_config(agent_id, role, attrs)
      when is_binary(agent_id) and is_map(attrs) do
    case attrs[:control_record] do
      %{} = control_record ->
        build_runtime_session_config_from_runtime(agent_id, role, attrs, control_record)

      _ ->
        with {:ok, control_record} <- SalixAgent.AgentRuntimeConfig.resolve(agent_id) do
          build_runtime_session_config_from_runtime(agent_id, role, attrs, control_record)
        end
    end
  end

  @doc false
  # Builds a cacheable static base snapshot for external tool calls
  # (`SalixAgent.ExternalToolConfigCache`). Caches only pure static DB/IO inputs
  # (`round_group`, `group_flags`, `mcp_snapshot`, and non-Worker `im_snapshot`).
  # `plugin_projection` is intentionally omitted here so `PluginCatalogCache`
  # remains the single source of truth for plugin freshness.
  # Never pre-caches Tool Disclosure or per-request context (`session_id`,
  # `trusted_origins`, `disabled_tools`, `inspector_policy`).
  # Workers skip IM discovery here so origin-bearing Workers never discover IM twice.
  def build_external_base_snapshot(agent_id, role, control_record)
      when is_binary(agent_id) and is_map(control_record) do
    static_control =
      control_record
      |> Map.put(:disabled_tools, [])
      |> Map.put(:inspector_policy, nil)

    case round_group(static_control) do
      {:ok, round_group} ->
        {base_disclosure_context, _policies} =
          build_disclosure_context(agent_id, role, static_control, round_group, %{})

        im_disclosure_context =
          base_disclosure_context
          |> Map.put(:role, role)
          |> Map.put(:runtime_kind, :internal)

        with [group_flags_result, im_result, mcp_result] <-
               run_parallel_reads([
                 fn -> {:ok, group_flags(base_disclosure_context, role, round_group)} end,
                 if(role == "worker",
                   do: {:known, {:ok, nil}},
                   else: fn ->
                     {:ok,
                      SalixAgent.Tools.ImRouter.dynamic_disclosure_entries_with_status(
                        im_disclosure_context
                      )}
                   end
                 ),
                 fn ->
                   {:ok, SalixAgent.Tools.MCP.snapshot_with_status(base_disclosure_context)}
                 end
               ]),
             {:ok, raw_group_flags} <- group_flags_result,
             {:ok, im_snapshot} <- im_result,
             {:ok, {mcp_status, _mcp_provider_state, _mcp_entries} = mcp_snapshot} <- mcp_result do
          cacheable? =
            case im_snapshot do
              nil ->
                mcp_status == :ok

              {im_status, _im_entries, _im_providers, im_unknown_providers} ->
                im_status == :ok and im_unknown_providers == [] and mcp_status == :ok
            end

          snapshot = %{
            tenant_id: static_control[:tenant_id],
            group_id: static_control[:group_id],
            purpose: static_control[:purpose],
            round_group: round_group,
            group_flags: raw_group_flags,
            im_snapshot: im_snapshot,
            mcp_snapshot: mcp_snapshot
          }

          {:ok, snapshot, cacheable?}
        end

      {:error, reason} ->
        {:error, {:group_unavailable, reason}}
    end
  end

  @doc false
  def build_round_config(agent_id, role, session_context)
      when is_binary(agent_id) and is_binary(role) and is_map(session_context) do
    SystemsObservability.Trace.with_span(
      :salix_round_config_build,
      %{component: "salix_agent", surface: SystemsObservability.Context.current_surface()},
      fn -> traced_build_round_config(agent_id, role, session_context) end
    )
  end

  defp traced_build_round_config(agent_id, role, session_context) do
    with {:ok, agent_record} <- SalixAgent.Control.get_record(agent_id),
         :ok <-
           if(SalixAgent.Control.archived?(agent_record),
             do: {:error, {:bad_request, "agent is archived"}},
             else: :ok
           ),
         runtime_config = SalixAgent.AgentRuntimeConfig.from_control(agent_record),
         [llm_result, session_config_result] <-
           run_parallel([
             fn -> resolve_round_llm(agent_id, agent_record, session_context) end,
             fn ->
               build_runtime_session_config_from_runtime(
                 agent_id,
                 role,
                 %{
                   platform: Map.get(session_context, :platform),
                   session_context: session_context
                 },
                 runtime_config
               )
             end
           ]),
         {:ok, llm_opts} <- llm_result,
         llm_opts =
           llm_opts
           |> SalixAgent.LlmResolver.apply_voice_cua_model(agent_record, session_context)
           |> SalixAgent.LlmResolver.apply_triage_reasoning_floor(session_context),
         {:ok, session_config} <- session_config_result do
      {:ok, %{llm_opts: llm_opts, session_config: session_config}}
    else
      {:error, _} = error -> error
    end
  end

  @doc false
  def build_round_snapshot(agent_id, session_context \\ %{}) do
    SystemsObservability.Trace.with_span(
      :salix_round_config_build,
      %{component: "salix_agent", surface: SystemsObservability.Context.current_surface()},
      fn ->
        with {:ok, record} <- SalixAgent.Control.get_record(agent_id),
             false <- SalixAgent.Control.archived?(record),
             runtime = SalixAgent.AgentRuntimeConfig.from_control(record),
             [llm, plugin, skills, group_search] <-
               run_parallel([
                 fn -> resolve_snapshot_llm(agent_id, record) end,
                 fn -> runtime_plugin_projection(runtime) end,
                 fn ->
                   {policies, _scope} =
                     SalixAgent.PolicyDecoder.resolve_agent_policies(
                       Map.put(runtime, :agent_id, agent_id)
                     )

                   SalixAgent.SkillProjection.prepare_materialization(
                     Map.merge(policies, %{
                       agent_id: agent_id,
                       tenant_id: runtime[:tenant_id],
                       inspector_policy: runtime[:inspector_policy],
                       recommendation_policy:
                         if(runtime[:purpose] == "comma_recommendation",
                           do: :restricted,
                           else: :ordinary
                         ),
                       group_id: runtime[:group_id]
                     })
                   )
                 end,
                 fn -> group_search_fingerprint(runtime, record["role"], agent_id) end
               ]),
             {:ok, llm_opts} <- llm,
             {:ok, plugin_projection} <- plugin,
             {:ok, skill_materialization} <- skills do
          snapshot = %{
            provider_record: record,
            role: record["role"],
            runtime_config: runtime,
            llm_opts: llm_opts,
            plugin_projection: plugin_projection,
            skill_materialization: skill_materialization,
            group_search_fingerprint: group_search
          }

          # A reusable catalog never carries a previous activation's grants.
          context = Map.take(session_context, [:platform])

          with {:ok, config} <-
                 build_runtime_session_config_from_runtime(
                   agent_id,
                   snapshot.role,
                   %{
                     platform: context[:platform],
                     session_context: context,
                     round_snapshot: snapshot,
                     retain_round_inputs: true
                   },
                   runtime
                 ) do
            {inputs, config} = Map.pop(config, :round_inputs)
            {:ok, Map.merge(snapshot, %{session_config: config, config_inputs: inputs})}
          end
        else
          true -> {:error, {:bad_request, "agent is archived"}}
          {:error, _} = error -> error
        end
      end
    )
  end

  # A refresh reads only these snapshot fields and the platform. The prefetch
  # task, its read-scope key and its reply carry them and a small outcome,
  # never the snapshot itself: it holds the tool catalog (hundreds of KB).
  @doc false
  def prefetch_round_refresh(agent_id, snapshot, context) do
    {inputs, catalog_context} = refresh_inputs(snapshot, context)
    key = {:round_refresh, agent_id, inputs, catalog_context}
    seed = SalixStore.ReadScope.capture() || %{}

    SalixStore.ReadScope.prefetch(key, fn ->
      SalixStore.ReadScope.run(seed, fn ->
        result = refresh_outcome(agent_id, inputs, catalog_context)
        {:ok, {result, SalixStore.ReadScope.capture()}}
      end)
    end)
  end

  @doc false
  def join_round_refresh(agent_id, snapshot, context) do
    {inputs, catalog_context} = refresh_inputs(snapshot, context)
    key = {:round_refresh, agent_id, inputs, catalog_context}

    {:ok, {result, reads}} =
      SalixStore.ReadScope.fetch(key, fn ->
        {:ok, {refresh_outcome(agent_id, inputs, catalog_context), nil}}
      end)

    SalixStore.ReadScope.merge(reads)
    apply_refresh(snapshot, result)
  end

  @doc false
  def refresh_round_snapshot(agent_id, snapshot, session_context) do
    {inputs, catalog_context} = refresh_inputs(snapshot, session_context)
    apply_refresh(snapshot, refresh_outcome(agent_id, inputs, catalog_context))
  end

  defp refresh_inputs(snapshot, session_context) do
    inputs = %{
      provider_record: snapshot[:provider_record],
      role: snapshot[:role],
      runtime_config: snapshot.runtime_config,
      plugin_projection: snapshot.plugin_projection,
      skill_projection_revision: snapshot.session_config.skill_projection_revision,
      group_search_fingerprint: snapshot[:group_search_fingerprint],
      sandbox: cached_sandbox_runtimes(snapshot),
      cmft_workspace: cached_cmft_workspace(snapshot),
      capability_degraded?: snapshot_capability_degraded?(snapshot)
    }

    # `build_round_snapshot/2` keeps only the platform of its context.
    {inputs, Map.take(session_context, [:platform])}
  end

  defp apply_refresh(snapshot, {:ok, {:current, llm_opts, record}}),
    do: {:ok, %{snapshot | llm_opts: llm_opts} |> Map.put(:provider_record, record)}

  defp apply_refresh(_snapshot, {:ok, {:rebuilt, snapshot}}), do: {:ok, snapshot}
  defp apply_refresh(_snapshot, {:error, _} = error), do: error

  defp refresh_outcome(agent_id, inputs, catalog_context) do
    # Resolve the current provider in parallel with its Agent binding. If the
    # binding changed, discard that preparation and resolve the current record.
    previous_record = inputs.provider_record

    [control, llm, catalog] =
      run_parallel([
        fn -> SalixAgent.Control.get_record(agent_id) end,
        fn ->
          if is_map(previous_record),
            do: resolve_snapshot_llm(agent_id, previous_record),
            else: {:error, :missing_provider_record}
        end,
        fn -> round_catalog_versions(agent_id, inputs) end
      ])

    with {:ok, record} <- control,
         false <- SalixAgent.Control.archived?(record),
         runtime = SalixAgent.AgentRuntimeConfig.from_control(record),
         {:ok, llm_opts} <-
           if(record == previous_record,
             do: llm,
             else: resolve_snapshot_llm(agent_id, record)
           ),
         {:ok, plugins, skills, group_search, sandbox} <-
           catalog do
      if runtime == inputs.runtime_config and plugins == inputs.plugin_projection and
           skills == inputs.skill_projection_revision and
           group_search == inputs.group_search_fingerprint and
           sandbox == inputs.sandbox and
           cmft_workspace_cached?(runtime[:group_id]) == inputs.cmft_workspace and
           not inputs.capability_degraded? do
        {:ok, {:current, llm_opts, record}}
      else
        with {:ok, snapshot} <- build_round_snapshot(agent_id, catalog_context),
             do: {:ok, {:rebuilt, snapshot}}
      end
    else
      true -> {:error, {:bad_request, "agent is archived"}}
      {:error, _} = error -> error
    end
  end

  defp round_catalog_versions(agent_id, inputs) do
    runtime = inputs.runtime_config

    with {:ok, plugins} <- runtime_plugin_projection(runtime),
         [skills_res, group_search, sandbox] <-
           run_parallel([
             fn ->
               {policies, _scope} =
                 SalixAgent.PolicyDecoder.resolve_agent_policies(
                   Map.put(runtime, :agent_id, agent_id)
                 )

               SalixAgent.SkillProjection.revision(
                 Map.merge(policies, %{
                   agent_id: agent_id,
                   tenant_id: runtime[:tenant_id],
                   inspector_policy: runtime[:inspector_policy],
                   recommendation_policy:
                     if(runtime[:purpose] == "comma_recommendation",
                       do: :restricted,
                       else: :ordinary
                     ),
                   group_id: runtime[:group_id],
                   skill_projection_revision: inputs.skill_projection_revision,
                   plugin_projection: plugins,
                   plugin_projection_revision: plugins && plugins["revision"]
                 })
               )
             end,
             fn ->
               current_group_search_fingerprint(
                 runtime,
                 inputs.role,
                 agent_id,
                 inputs.group_search_fingerprint
               )
             end,
             fn -> current_sandbox_runtimes(runtime, inputs.sandbox) end
           ]),
         {:ok, skills} <- skills_res do
      {:ok, plugins, skills, group_search, sandbox}
    end
  end

  defp snapshot_capability_degraded?(snapshot) do
    inputs = snapshot[:config_inputs] || %{}

    Map.get(inputs, :im_status, :ok) != :ok or
      List.wrap(Map.get(inputs, :im_unknown_providers, [])) != [] or
      Map.get(inputs, :mcp_status, :ok) != :ok or
      match?({_, _, :unavailable}, snapshot[:group_search_fingerprint])
  end

  defp im_entries_digest(entries) when is_list(entries) do
    names =
      entries
      |> Enum.map(fn entry -> (is_map(entry) && entry["name"]) || "" end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.sort()

    :crypto.hash(:sha256, Jason.encode!(names))
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 16)
  end

  # The sandbox runtimes the cached prompts offer, with what decides whether a
  # round reads them. Lending or removing an account in Settings changes none
  # of the other refresh inputs, so a warm actor compares these too.
  defp cached_sandbox_runtimes(snapshot) do
    flags = get_in(snapshot, [:config_inputs, :group_flags]) || %{}

    %{
      role: snapshot[:role],
      cloud_vm_retired: flags[:cloud_vm_retired] == true,
      runtimes: flags[:sandbox_runtimes]
    }
  end

  defp cached_cmft_workspace(snapshot) do
    inputs = snapshot[:config_inputs] || %{}

    case Map.fetch(inputs, :raw_cmft_workspace) do
      {:ok, value} -> value == true
      :error -> get_in(inputs, [:group_flags, :cmft_workspace]) == true
    end
  end

  # Unread now: keep the cached runtimes rather than rebuild for a failed read.
  defp current_sandbox_runtimes(runtime, %{role: role, cloud_vm_retired: retired} = cached) do
    account = fn -> group_billing_account(runtime[:tenant_id], runtime[:group_id]) end

    case sandbox_runtimes(role, retired, runtime[:tenant_id], account) do
      nil -> cached
      runtimes -> %{cached | runtimes: runtimes}
    end
  end

  # The `group.*` tools and their target list follow the Group's
  # `search_group_ids` and its targets' names, and the `cxo.*` tools its
  # `cxo_global_read`, which no agent record or catalog revision covers.
  defp group_search_fingerprint(runtime, role, agent_id),
    do:
      {SalixAgent.Tools.GroupSearch.disclosure_fingerprint(
         runtime[:tenant_id],
         runtime[:group_id]
       ), SalixAgent.Tools.CxoTaskSearch.enabled?(runtime[:tenant_id], runtime[:group_id]),
       SalixAgent.Tools.WorkspaceKnowledge.disclosure_fingerprint(
         role,
         runtime[:tenant_id],
         runtime[:group_id],
         agent_id
       )}

  # Unread workspace knowledge scope during refresh: keep a cached definite
  # fingerprint rather than rebuilding or freezing `:unavailable` into a warm
  # snapshot. If the cached snapshot itself was built degraded (`:unavailable`),
  # `snapshot_capability_degraded?/1` ensures refresh keeps re-checking.
  defp current_group_search_fingerprint(runtime, role, agent_id, cached) do
    case {group_search_fingerprint(runtime, role, agent_id), cached} do
      {{gs, cxo, :unavailable}, {_cached_gs, _cached_cxo, cached_wk}}
      when cached_wk != :unavailable ->
        {gs, cxo, cached_wk}

      {fresh, _cached} ->
        fresh
    end
  end

  @doc false
  def materialize_round_snapshot(agent_id, snapshot, session_context) do
    SystemsObservability.Trace.with_span(
      :salix_round_materialize,
      %{component: "salix_agent", surface: SystemsObservability.Context.current_surface()},
      fn -> do_materialize_round_snapshot(agent_id, snapshot, session_context) end
    )
  end

  defp do_materialize_round_snapshot(agent_id, snapshot, session_context) do
    with {:ok, llm_opts} <- session_llm_opts(agent_id, snapshot, session_context) do
      llm_opts =
        llm_opts
        |> maybe_apply_voice_cua_model(snapshot, session_context)
        |> SalixAgent.LlmResolver.apply_triage_reasoning_floor(session_context)

      # Task-scoped IM grants must be derived from this activation, not the
      # catalog's refresh activation. Dispatch still validates current authority.
      # Likewise, Router Home Widget turns promote `ui.create` / `home.widget.*`
      # to `@manual` on this round without mutating the cached snapshot.
      home_widget_router? =
        snapshot.role == "router" and
          SalixAgent.ToolDisclosure.home_widget_intent?(session_context) and
          SalixAgent.HomeSpaces.enabled?(
            session_context
            |> Map.put_new(:group_id, snapshot.runtime_config[:group_id])
            |> Map.put_new(:tenant_id, snapshot.runtime_config[:tenant_id])
          )

      if (snapshot.role == "worker" and List.wrap(session_context[:trusted_origins]) != []) or
           home_widget_router? do
        with {:ok, config} <-
               build_runtime_session_config_from_runtime(
                 agent_id,
                 snapshot.role,
                 %{
                   platform: session_context[:platform],
                   session_context: session_context,
                   round_snapshot: snapshot
                 },
                 snapshot.runtime_config
               ) do
          {:ok, %{llm_opts: llm_opts, session_config: config}}
        end
      else
        {:ok,
         %{
           llm_opts: llm_opts,
           session_config: Map.put(snapshot.session_config, :platform, session_context[:platform])
         }}
      end
    end
  end

  # The snapshot is the Agent's and is shared by its Sessions; a Session with
  # its own model choice (`SalixAgent.ModelChoice`) replaces only the model.
  # For Workers with no explicit Session model, resolve dynamically on each
  # round so Group/product `default_task_model` edits apply even while the
  # shared snapshot stays warm.
  defp session_llm_opts(agent_id, snapshot, %{model: model})
       when is_map(model) and map_size(model) > 0 do
    record = snapshot_provider_record(agent_id, snapshot)

    with {:ok, llm} <- SalixAgent.LlmResolver.session_llm(model, record) do
      {:ok, SalixAgent.AgentModel.with_handover(llm, record)}
    end
  end

  defp session_llm_opts(agent_id, %{role: "worker"} = snapshot, _session_context) do
    record = snapshot_provider_record(agent_id, snapshot)

    cond do
      SalixAgent.LlmResolver.dynamic_worker_session_resolver?() ->
        SalixAgent.LlmResolver.resolve_worker_session_runtime(agent_id, record)

      snapshot.llm_opts == :deferred ->
        SalixAgent.LlmResolver.resolve_runtime(agent_id, record)

      true ->
        {:ok, snapshot.llm_opts}
    end
  end

  defp session_llm_opts(_agent_id, snapshot, _session_context), do: {:ok, snapshot.llm_opts}

  defp snapshot_provider_record(agent_id, snapshot) do
    snapshot[:provider_record] ||
      %{
        "agent_id" => agent_id,
        "tenant_id" => snapshot.runtime_config[:tenant_id],
        "group_id" => snapshot.runtime_config[:group_id],
        "role" => snapshot.role
      }
  end

  defp resolve_round_llm(_agent_id, agent_record, %{model: model})
       when is_map(model) and map_size(model) > 0 do
    with {:ok, llm} <- SalixAgent.LlmResolver.session_llm(model, agent_record) do
      {:ok, SalixAgent.AgentModel.with_handover(llm, agent_record)}
    end
  end

  defp resolve_round_llm(agent_id, %{"role" => "worker"} = agent_record, _session_context),
    do: SalixAgent.LlmResolver.resolve_worker_session_runtime(agent_id, agent_record)

  defp resolve_round_llm(agent_id, agent_record, _session_context),
    do: SalixAgent.LlmResolver.resolve_runtime(agent_id, agent_record)

  # Dynamic Workers resolve their LLM once at `materialize_round_snapshot/3`
  # after seeing `session_context[:model]`, so a broken or unavailable Group or
  # product default never blocks a Session that explicitly pinned a valid model
  # and normal rounds do not resolve twice.
  defp resolve_snapshot_llm(agent_id, %{"role" => "worker"} = record) do
    if SalixAgent.LlmResolver.dynamic_worker_session_resolver?() do
      {:ok, :deferred}
    else
      SalixAgent.LlmResolver.resolve_runtime(agent_id, record)
    end
  end

  defp resolve_snapshot_llm(agent_id, record),
    do: SalixAgent.LlmResolver.resolve_runtime(agent_id, record)

  defp maybe_apply_voice_cua_model(llm_opts, _snapshot, %{model: model})
       when is_map(model) and map_size(model) > 0,
       do: llm_opts

  defp maybe_apply_voice_cua_model(llm_opts, snapshot, session_context) do
    record =
      snapshot[:provider_record] ||
        %{
          "tenant_id" => snapshot.runtime_config[:tenant_id],
          "group_id" => snapshot.runtime_config[:group_id],
          "role" => snapshot.role
        }

    SalixAgent.LlmResolver.apply_voice_cua_model(llm_opts, record, session_context)
  end

  # The disclosure context seeded from a session is plain data: its identity
  # and platform. The session itself never crosses into the disclosure pipeline.
  @doc """
  The data a round configuration reads from the session: its identity,
  platform and model choice, the activation's admitted source ids, and the current turn's
  trusted origins. Tool disclosure resolves Task-delegated grants from the
  last two, so every caller that seeds a configuration from a session handle
  projects it through here.
  """
  @spec round_session_context(SalixAgent.InternalSession.t() | map() | term()) :: map()
  def round_session_context(session) when SalixAgent.InternalSession.is_session(session) do
    source_message_ids = SalixAgent.InternalSession.current_source_ids(session)
    user_messages = current_activation_user_messages(session, source_message_ids)
    turn_text = merge_messages_text(user_messages)
    attached_texts = merge_messages_attached_texts(user_messages)

    trusted_origins =
      SalixAgent.InternalSession.current_turn_trusted_origins(session, source_message_ids)

    base = %{
      session_id: SalixAgent.InternalSession.session_id(session),
      platform: SalixAgent.InternalSession.get(session, :platform),
      model: SalixAgent.LlmResolver.session_model(session),
      source_message_ids: source_message_ids,
      trusted_origins: trusted_origins
    }

    base =
      if is_binary(turn_text) and turn_text != "" do
        Map.put(base, :turn_text, turn_text)
      else
        base
      end

    base =
      if attached_texts != [] do
        Map.put(base, :attached_texts, attached_texts)
      else
        base
      end

    put_activation_target_widget_ids(base, session, source_message_ids)
  end

  def round_session_context(context) when is_map(context), do: context
  def round_session_context(_context), do: %{}

  @doc false
  @spec put_activation_target_widget_ids(
          map(),
          SalixAgent.InternalSession.t() | map() | term(),
          [String.t()] | nil,
          keyword()
        ) :: map()
  def put_activation_target_widget_ids(ctx, session_or_ctx, source_message_ids, opts \\ [])
      when is_map(ctx) do
    case current_activation_target_widget_ids(session_or_ctx, source_message_ids, opts) do
      [single] when is_binary(single) and single != "" ->
        ctx |> Map.put(:target_widget_id, single) |> Map.put(:target_widget_ids, [single])

      [_ | _] = ids ->
        Map.put(ctx, :target_widget_ids, ids)

      _ ->
        ctx
    end
  end

  @doc false
  @spec current_activation_target_widget_id(
          SalixAgent.InternalSession.t() | map() | term(),
          [String.t()] | nil,
          keyword()
        ) :: String.t() | nil
  def current_activation_target_widget_id(session_or_ctx, source_message_ids \\ nil, opts \\ []) do
    case current_activation_target_widget_ids(session_or_ctx, source_message_ids, opts) do
      [single] -> single
      _ -> nil
    end
  end

  @doc false
  @spec current_activation_target_widget_ids(
          SalixAgent.InternalSession.t() | map() | term(),
          [String.t()] | nil,
          keyword()
        ) :: [String.t()]
  def current_activation_target_widget_ids(session_or_ctx, source_message_ids \\ nil, opts \\ [])

  def current_activation_target_widget_ids(session, source_message_ids, opts)
      when SalixAgent.InternalSession.is_session(session) do
    source_ids =
      if is_list(source_message_ids),
        do: source_message_ids,
        else: SalixAgent.InternalSession.current_source_ids(session)

    user_messages =
      session
      |> current_activation_user_messages(source_ids)
      |> filter_widget_text_messages(session, source_ids)

    ctx = %{
      role: Keyword.get(opts, :role),
      turn_text: merge_messages_text(user_messages),
      attached_texts: merge_messages_attached_texts(user_messages),
      trusted_origins:
        SalixAgent.InternalSession.current_turn_trusted_origins(session, source_ids)
    }

    SalixAgent.Tools.HomeWidgets.resolve_implicit_target_widget_ids(ctx)
  end

  def current_activation_target_widget_ids(context, source_message_ids, opts)
      when is_map(context) do
    role = Keyword.get(opts, :role) || Map.get(context, :role) || Map.get(context, "role")

    has_messages? =
      Enum.any?(
        [:input_messages, "input_messages", :messages, "messages"],
        &Map.has_key?(context, &1)
      )

    ctx =
      if has_messages? do
        user_messages =
          context
          |> current_activation_user_messages_from_map(source_message_ids)
          |> filter_widget_text_messages(context, source_message_ids)

        context
        |> Map.put(:role, role)
        |> Map.put(:turn_text, merge_messages_text(user_messages))
        |> Map.put(:attached_texts, merge_messages_attached_texts(user_messages))
      else
        Map.put(context, :role, role)
      end

    SalixAgent.Tools.HomeWidgets.resolve_implicit_target_widget_ids(ctx)
  end

  def current_activation_target_widget_ids(_session_or_ctx, _source_message_ids, _opts), do: []

  defp filter_widget_text_messages(messages, session_or_ctx, source_ids) do
    Enum.filter(messages, fn msg ->
      msg
      |> message_trusted_origins(session_or_ctx, source_ids)
      |> Enum.any?(&SalixAgent.Tools.HomeWidgets.internal_human_widget_origin?/1)
    end)
  end

  defp message_trusted_origins(msg, session_or_ctx, source_ids) do
    direct =
      case Map.get(msg, "trusted_origin") || Map.get(msg, :trusted_origin) do
        %{} = origin -> [origin]
        _ -> []
      end

    src_id = Map.get(msg, "source_message_id") || Map.get(msg, :source_message_id)

    from_session =
      cond do
        direct != [] ->
          []

        SalixAgent.InternalSession.is_session(session_or_ctx) and is_binary(src_id) and
            src_id != "" ->
          SalixAgent.InternalSession.current_turn_trusted_origins(session_or_ctx, [src_id])

        is_map(session_or_ctx) ->
          SalixAgent.ToolCallProvenance.message_origins(msg, List.wrap(source_ids))

        true ->
          []
      end

    (direct ++ List.wrap(from_session)) |> Enum.filter(&is_map/1)
  end

  defp current_activation_user_messages(session, source_message_ids) do
    last_ack = SalixAgent.InternalSession.last_ack_message_id(session) || 0
    messages = List.wrap(SalixAgent.InternalSession.get(session, :messages))
    filter_activation_user_messages(messages, last_ack, source_message_ids)
  end

  defp current_activation_user_messages_from_map(context, source_message_ids) do
    case Map.get(context, :input_messages) || Map.get(context, "input_messages") do
      inputs when is_list(inputs) ->
        Enum.filter(inputs, &user_role_message?/1)

      _ ->
        last_ack =
          Map.get(context, :last_ack_message_id) || Map.get(context, "last_ack_message_id") || 0

        messages = List.wrap(Map.get(context, :messages) || Map.get(context, "messages"))
        filter_activation_user_messages(messages, last_ack, source_message_ids)
    end
  end

  defp filter_activation_user_messages(messages, last_ack, source_message_ids) do
    source_set = MapSet.new(List.wrap(source_message_ids))

    Enum.filter(messages, fn msg ->
      if user_role_message?(msg) do
        id = Map.get(msg, "id") || Map.get(msg, :id)
        src_id = Map.get(msg, "source_message_id") || Map.get(msg, :source_message_id)

        (is_integer(id) and id > last_ack) or
          (is_binary(src_id) and MapSet.member?(source_set, src_id))
      else
        false
      end
    end)
  end

  defp user_role_message?(msg) when is_map(msg),
    do: (Map.get(msg, "role") || Map.get(msg, :role)) == "user"

  defp user_role_message?(_), do: false

  defp merge_messages_text(messages) do
    messages
    |> Enum.map(&extract_message_text/1)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> case do
      [] -> nil
      parts -> Enum.join(parts, "\n")
    end
  end

  defp merge_messages_attached_texts(messages) do
    Enum.flat_map(messages, &extract_attached_texts/1)
  end

  defp extract_attached_texts(%{"attached_texts" => list}) when is_list(list), do: list
  defp extract_attached_texts(%{attached_texts: list}) when is_list(list), do: list
  defp extract_attached_texts(_), do: []

  defp extract_message_text(%{"content" => content}), do: extract_content_text(content)
  defp extract_message_text(%{content: content}), do: extract_content_text(content)
  defp extract_message_text(%{"text" => text}) when is_binary(text), do: text
  defp extract_message_text(%{text: text}) when is_binary(text), do: text
  defp extract_message_text(_), do: nil

  defp extract_content_text(text) when is_binary(text), do: text

  defp extract_content_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      %{type: "text", text: text} when is_binary(text) -> text
      %{"text" => text} when is_binary(text) -> text
      %{text: text} when is_binary(text) -> text
      text when is_binary(text) -> text
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, "\n")
    end
  end

  defp extract_content_text(_), do: nil

  # Only the Conversation owner supplies these Task flags. Mixed sources
  # must not select the direct Worker profile.
  @doc false
  def quick_cua_worker?("worker", %{trusted_origins: [%{"conversation_id" => id} | _] = origins})
      when is_binary(id) and id != "" do
    Enum.all?(origins, fn
      %{
        "provider" => "internal",
        "conversation_kind" => "agent_task",
        "conversation_id" => ^id,
        "quick_cua_direct" => true,
        "voice_cua_mode" => true
      } ->
        true

      _ ->
        false
    end)
  end

  def quick_cua_worker?(_, _), do: false

  @doc false
  def quick_cua_closed?(%{trusted_origins: origins}) when is_list(origins),
    do: Enum.any?(origins, &match?(%{"quick_cua_closed" => true}, &1))

  def quick_cua_closed?(_context), do: false

  # The policies of a round read its Group first. A Group that cannot be read
  # fails the round: a `privacy` Group's Agent must never run as `:ordinary`.
  defp build_runtime_session_config_from_runtime(agent_id, role, attrs, runtime_config)
       when is_binary(agent_id) and is_map(attrs) and is_map(runtime_config) do
    case attrs[:base_snapshot] do
      %{round_group: round_group} ->
        build_runtime_session_config_with_group(
          agent_id,
          role,
          attrs,
          runtime_config,
          round_group
        )

      _ ->
        case round_group(runtime_config) do
          {:ok, round_group} ->
            build_runtime_session_config_with_group(
              agent_id,
              role,
              attrs,
              runtime_config,
              round_group
            )

          {:error, reason} ->
            {:error, {:group_unavailable, reason}}
        end
    end
  end

  defp build_runtime_session_config_with_group(
         agent_id,
         role,
         attrs,
         runtime_config,
         round_group
       ) do
    platform = attrs["platform"] || attrs[:platform]
    session_context = round_session_context(attrs["session_context"] || attrs[:session_context])

    runtime_kind =
      normalize_runtime_kind(attrs["runtime_kind"] || attrs[:runtime_kind] || :internal)

    {base_disclosure_context, policies} =
      build_disclosure_context(agent_id, role, runtime_config, round_group, session_context)

    %{
      recommendation_policy: recommendation_policy,
      guest_policy: guest_policy,
      collaboration_policy: collaboration_policy,
      privacy_cft_policy: privacy_cft_policy,
      privacy_cft_scope: privacy_cft_scope,
      cross_swarm_ask_policy: cross_swarm_ask_policy,
      cxo_dreaming_policy: cxo_dreaming_policy,
      group_triage_policy: group_triage_policy
    } = policies

    im_disclosure_context =
      base_disclosure_context
      |> Map.put(:role, role)
      |> Map.put(:runtime_kind, runtime_kind)

    snapshot = attrs[:round_snapshot]
    cached = snapshot && snapshot[:config_inputs]
    base_snapshot = attrs[:base_snapshot]
    include_prompt_artifacts? = Map.get(attrs, :include_prompt_artifacts?, true) != false

    reuse_base_im? =
      is_map(base_snapshot) and is_tuple(base_snapshot[:im_snapshot])

    # A cached snapshot already holds most inputs. Only the reads run in
    # parallel tasks, and those capture none of the snapshot.
    with [
           plugin_result,
           skill_materialization_result,
           group_flags_result,
           im_entries_result,
           mcp_snapshot_result
         ] <-
           run_parallel_reads([
             if(snapshot,
               do: {:known, {:ok, snapshot.plugin_projection}},
               else: fn -> runtime_plugin_projection(runtime_config) end
             ),
             cond do
               not include_prompt_artifacts? ->
                 {:known, {:ok, nil}}

               snapshot ->
                 {:known, {:ok, snapshot.skill_materialization}}

               true ->
                 fn ->
                   SalixAgent.SkillProjection.prepare_materialization(base_disclosure_context)
                 end
             end,
             cond do
               cached -> {:known, {:ok, cached.group_flags}}
               base_snapshot -> {:known, {:ok, base_snapshot.group_flags}}
               true -> fn -> {:ok, group_flags(base_disclosure_context, role, round_group)} end
             end,
             if(reuse_base_im?,
               do: {:known, {:ok, base_snapshot.im_snapshot}},
               else: fn ->
                 im_ctx =
                   if snapshot != nil and snapshot.plugin_projection != nil do
                     Map.put(
                       im_disclosure_context,
                       :plugin_projection,
                       snapshot.plugin_projection
                     )
                   else
                     im_disclosure_context
                   end

                 {:ok, SalixAgent.Tools.ImRouter.dynamic_disclosure_entries_with_status(im_ctx)}
               end
             ),
             cond do
               cached ->
                 {:known,
                  {:ok, {Map.get(cached, :mcp_status, :ok), cached.mcp_state, cached.mcp_entries}}}

               base_snapshot ->
                 {:known, {:ok, base_snapshot.mcp_snapshot}}

               true ->
                 fn ->
                   {:ok, SalixAgent.Tools.MCP.snapshot_with_status(base_disclosure_context)}
                 end
             end
           ]),
         {:ok, plugin_projection} <- plugin_result,
         {:ok, skill_materialization} <- skill_materialization_result,
         {:ok, raw_group_flags} <- group_flags_result,
         group_flags = isolate_group_flags(raw_group_flags, collaboration_policy),
         group_flags = isolate_group_flags(group_flags, privacy_cft_policy),
         group_flags = isolate_group_flags(group_flags, cross_swarm_ask_policy),
         group_flags = isolate_group_flags(group_flags, cxo_dreaming_policy),
         group_flags = isolate_group_flags(group_flags, group_triage_policy),
         {:ok, {im_status, im_entries, im_providers, im_unknown_providers}} <-
           im_entries_result,
         {:ok, {mcp_status, mcp_provider_state, mcp_entries}} <-
           mcp_snapshot_result do
      disclosure_context =
        base_disclosure_context
        |> Map.put(:plugin_projection, plugin_projection)
        |> Map.put(
          :plugin_projection_revision,
          plugin_projection && plugin_projection["revision"]
        )

      skill_result =
        if include_prompt_artifacts? do
          SalixAgent.SkillProjection.finish_materialization(
            skill_materialization,
            Map.put(disclosure_context, :standard_cft_swarm, group_flags[:standard_cft_swarm])
          )
        else
          {:ok, nil}
        end

      with {:ok, skill_projection} <- skill_result do
        skill_projection_revision = skill_projection && skill_projection.revision

        disclosure_context =
          disclosure_context
          |> Map.put(:skill_projection_revision, skill_projection_revision)
          |> Map.merge(group_flags)

        disclosure =
          SalixAgent.ToolDisclosure.materialize_prepared(
            role,
            runtime_kind,
            disclosure_context,
            im_entries,
            mcp_entries
          )
          |> Map.put("recommendation_policy", Atom.to_string(recommendation_policy))
          |> Map.put("guest_policy", Atom.to_string(guest_policy))
          |> Map.put("collaboration_policy", Atom.to_string(collaboration_policy))
          |> Map.merge(
            SalixAgent.PrivacyCftPolicy.disclosure(privacy_cft_policy, privacy_cft_scope)
          )
          |> Map.merge(SalixAgent.CrossSwarmAskPolicy.disclosure(cross_swarm_ask_policy))
          |> Map.merge(SalixAgent.CxoDreamingPolicy.disclosure(cxo_dreaming_policy))
          |> Map.merge(SalixAgent.GroupTriagePolicy.disclosure(group_triage_policy))
          |> Map.put("automatic_task_model", group_flags.task_model_selection)
          |> Map.put("cloud_vm_retired", group_flags.cloud_vm_retired)
          |> Map.put("sandbox_runtimes", group_flags[:sandbox_runtimes])
          |> Map.put("inspector_policy", runtime_config[:inspector_policy])
          |> Map.put("workspace_kind", group_flags[:workspace_kind])
          |> Map.put("org_id", group_flags[:org_id])
          |> Map.put("workspace_status", group_flags[:workspace_status])
          |> Map.put("cmft_workspace", group_flags[:cmft_workspace] == true)
          |> Map.put(
            "personal_meeting_bot_enabled",
            group_flags[:personal_meeting_bot_enabled] == true
          )
          |> put_strict_governance(group_flags[:strict_governance] == true)

        mcp_allowed? =
          SalixAgent.CapabilityBaselineContext.mcp_allowed_in_disclosure?(disclosure)

        effective_mcp_provider_state = if mcp_allowed?, do: mcp_provider_state, else: %{}

        static_router? =
          include_prompt_artifacts? and role == "router" and runtime_kind == :internal and
            guest_policy == :ordinary and disclosure["workspace_kind"] != "guest" and
            is_nil(runtime_config[:inspector_policy]) and
            is_nil(SalixAgent.ToolPolicy.system_prompt(role, runtime_config.prompts)) and
            Enum.all?(skill_projection.skills, &(&1[:builtin_package?] == true)) and
            SalixAgent.ToolPolicy.skills_visible?(disclosure_context) and
            platform_tools_only?(disclosure["tools"], mcp_entries)

        {visible_im_providers, visible_unknown_im_providers, system_prompt, miniskill_projection,
         capability_baseline, tool_specs} =
          if include_prompt_artifacts? do
            vis_im =
              Enum.filter(
                im_providers,
                &SalixAgent.PluginPolicy.visible_im_provider?(disclosure_context, &1)
              )

            vis_unknown =
              Enum.filter(
                im_unknown_providers,
                &SalixAgent.PluginPolicy.visible_im_provider?(disclosure_context, &1)
              )

            prompts = role_prompts(role, runtime_config.prompts, group_flags)

            prompt =
              if static_router? do
                # Render the projection we checked. A second lookup can see a later skill edit.
                section =
                  SalixAgent.SkillProjection.render_prompt_section(skill_projection.skills,
                    role: role,
                    workspace_grants: SalixAgent.WorkspacePolicy.tool_grants(disclosure_context)
                  )

                SalixAgent.ToolPolicy.compose_session_prompt(
                  role,
                  prompts,
                  agent_id,
                  runtime_kind,
                  disclosure,
                  section
                )
              else
                SalixAgent.ToolPolicy.session_prompt(
                  role,
                  prompts,
                  agent_id,
                  runtime_kind,
                  disclosure,
                  disclosure_context
                )
              end

            miniskills =
              if SalixAgent.ToolPolicy.skills_visible?(disclosure_context) do
                skill_projection
              else
                %{revision: skill_projection_revision, skills: [], paths: %{}}
              end

            baseline =
              SalixAgent.CapabilityBaselineContext.build_signals(
                plugin_projection: plugin_projection,
                im_status: im_status,
                im_providers: vis_im,
                im_unknown_providers: vis_unknown,
                im_entries: im_entries,
                mcp_status: mcp_status,
                mcp_provider_state: effective_mcp_provider_state,
                mcp_entries: mcp_entries,
                tool_disclosure: disclosure
              )

            specs = SalixAgent.ToolPolicy.specs_for(role, disclosure)
            {vis_im, vis_unknown, prompt, miniskills, baseline, specs}
          else
            {[], [], nil, nil, nil, nil}
          end

        config = %{
          platform: platform,
          role: role,
          tenant_id: runtime_config[:tenant_id],
          group_id: runtime_config[:group_id],
          condensed_workspace_enabled:
            group_flags.condensed_workspace_enabled and runtime_kind == :internal,
          system_prompt: system_prompt,
          static_router_prompt: if(static_router?, do: system_prompt),
          tool_disclosure: disclosure,
          tool_disclosure_revision: disclosure["revision"],
          plugin_projection: plugin_projection,
          plugin_projection_revision: plugin_projection && plugin_projection["revision"],
          skill_projection_revision: skill_projection_revision,
          miniskill_projection: miniskill_projection,
          mcp_provider_state: effective_mcp_provider_state,
          capability_baseline: capability_baseline,
          tool_specs: tool_specs
        }

        config =
          if attrs[:retain_round_inputs] do
            inputs = %{
              group_flags: group_flags,
              raw_cmft_workspace: raw_group_flags[:cmft_workspace] == true,
              im_status: im_status,
              im_providers: visible_im_providers,
              im_unknown_providers: visible_unknown_im_providers,
              im_op_digest: im_entries_digest(im_entries),
              mcp_entries: mcp_entries,
              mcp_state: mcp_provider_state,
              mcp_status: mcp_status
            }

            Map.put(config, :round_inputs, inputs)
          else
            config
          end

        {:ok, config}
      end
    end
  end

  # Group search includes editable target names. Task creation's full manual/schema
  # can include Group label text, whereas its `@summary` visibility renders only the
  # static first sentence ("Create one distinct durable Task.") without Group labels.
  defp platform_tools_only?(tools, mcp_entries) do
    custom = MapSet.new(mcp_entries, & &1["name"])

    Enum.all?(tools, fn tool ->
      tool["prompt_visibility"] == "hidden" or
        (tool["name"] == "im_api.internal.task.create" and tool["prompt_visibility"] == "summary") or
        (tool["name"] not in ["group.search_conversations", "im_api.internal.task.create"] and
           not MapSet.member?(custom, tool["name"]))
    end)
  end

  defp build_disclosure_context(agent_id, role, runtime_config, round_group, session_context) do
    recommendation_policy =
      if runtime_config[:purpose] == "comma_recommendation", do: :restricted, else: :ordinary

    {policies, privacy_cft_scope} =
      SalixAgent.PolicyDecoder.resolve_agent_policies(
        Map.put(runtime_config, :agent_id, agent_id),
        group: {:ok, round_group}
      )

    ctx =
      session_context
      |> Map.put(:agent_id, agent_id)
      |> Map.put(:tenant_id, runtime_config[:tenant_id])
      |> Map.put(:group_id, runtime_config[:group_id])
      |> Map.put(
        :disabled_tools,
        (runtime_config[:disabled_tools] || []) ++
          SalixAgent.ToolPolicy.role_disabled_tools(role)
      )
      |> Map.put(:inspector_policy, runtime_config[:inspector_policy])
      |> Map.put(:recommendation_policy, recommendation_policy)
      |> Map.merge(policies)
      |> Map.merge(privacy_cft_context(policies.privacy_cft_policy, privacy_cft_scope))

    policies =
      Map.merge(policies, %{
        recommendation_policy: recommendation_policy,
        privacy_cft_scope: privacy_cft_scope
      })

    {ctx, policies}
  end

  # One read of the Group record answers every Group-owned flag a round uses.
  defp group_flags(ctx, role, loaded_group) do
    group = if is_map(loaded_group), do: loaded_group, else: %{}

    cloud_vm_retired = SalixAgent.Sandboxes.cloud_vm_retired?(group)
    {workspace_kind, org_id, workspace_status} = resolve_workspace_domain(ctx[:group_id], group)

    %{
      task_model_selection: SalixAgent.TaskRouting.automatic?(group["task_model_selection"]),
      memory_ask_worker_enabled: group["memory_ask_worker_enabled"] == true,
      condensed_workspace_enabled: group["condensed_workspace_enabled"] == true,
      cloud_vm_retired: cloud_vm_retired,
      sandbox_runtimes:
        sandbox_runtimes(role, cloud_vm_retired, ctx[:tenant_id], fn ->
          if group == %{},
            do: group_billing_account(ctx[:tenant_id], ctx[:group_id]),
            else: SalixAgent.HostedModelPolicy.group_account(group)
        end),
      router_reply_style: router_reply_style(role, group, ctx[:group_id]),
      workspace_kind: workspace_kind,
      org_id: org_id,
      workspace_status: workspace_status,
      cmft_workspace: cmft_workspace_cached?(ctx[:group_id]),
      personal_meeting_bot_enabled:
        role == "router" and workspace_kind not in ["guest", "team"] and
          SalixAgent.Meetings.personal_bot_enabled?(ctx[:agent_id]),
      strict_governance: role == "router" and SalixAgent.SwarmGovernance.strict?(group),
      # The Router of a `"standard"` CFT Swarm may ask another Swarm
      # (`SalixAgent.Tools.CrossSwarmAsk`); its turn is checked again on each call.
      cross_swarm_ask: role == "router" and SalixAgent.Tools.CrossSwarmAsk.standard_swarm?(group),
      # Every Agent of a `"standard"` CFT Swarm sees its audience-scoped
      # built-in skills (`SalixAgent.SkillProjection.standard_cft_swarm_group?/1`).
      standard_cft_swarm: SalixAgent.SkillProjection.standard_cft_swarm_group?(group),
      cft_swarm: SalixAgent.Tools.Proactive.cft_swarm_group?(group)
    }
  end

  # A Router of a Group under strict Swarm governance is told that its name and
  # identity are fixed (`SalixAgent.ToolPolicy`). Any other disclosure is as
  # before.
  defp put_strict_governance(disclosure, true),
    do: Map.put(disclosure, "strict_governance", true)

  defp put_strict_governance(disclosure, false), do: disclosure

  defp cmft_workspace_cached?(group_id) when is_binary(group_id) and group_id != "" do
    mod = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)

    is_atom(mod) and not is_nil(mod) and Code.ensure_loaded?(mod) and
      function_exported?(mod, :cmft_workspace_cached?, 1) and
      mod.cmft_workspace_cached?(group_id) == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp cmft_workspace_cached?(_group_id), do: false

  defp resolve_workspace_domain(group_id, group) do
    workspaces_mod = :"Elixir.Comma.Workspaces"

    from_comma =
      if is_binary(group_id) and group_id != "" and Code.ensure_loaded?(workspaces_mod) and
           function_exported?(workspaces_mod, :get_by_group, 1) do
        try do
          case apply(workspaces_mod, :get_by_group, [group_id]) do
            {:ok, %{"kind" => kind} = ws} when is_binary(kind) ->
              {kind, ws["org_id"], ws["status"]}

            _ ->
              nil
          end
        rescue
          _ -> nil
        catch
          :exit, _ -> nil
        end
      end

    case from_comma do
      {kind, org_id, status} -> {kind, org_id, status}
      nil -> {group["workspace_kind"], group["org_id"], group["workspace_status"]}
    end
  end

  # A Collaborative Task's Worker shares nothing of the host's Group: neither its
  # Condensed Workspace nor the memory of the Group's other Workers. A Team
  # Collaborative Task's Worker (`:team_restricted`) is isolated the same way:
  # no Workspace kind or org grants, so no team admin, swarm or computer tool;
  # its org context is only what its Group carries (the org pays, the org's
  # model policy governs, `CommaWeb.AgentManagement`) and the read-only `/org`
  # mount (`SalixAgent.CollaborationPolicy`).
  # A privacy Group's Agents share nothing of the Group either
  # (`SalixAgent.PrivacyCftPolicy`): no Condensed Workspace, no memory of
  # other Workers.
  defp isolate_group_flags(flags, policy)
       when policy in [
              :restricted,
              :team_restricted,
              :sandbox_restricted,
              :internal,
              :external,
              :unbound,
              :read_only
            ],
       do:
         %{
           flags
           | condensed_workspace_enabled: false,
             memory_ask_worker_enabled: false,
             router_reply_style: nil,
             workspace_kind: nil,
             org_id: nil,
             workspace_status: nil,
             personal_meeting_bot_enabled: false
         }
         |> Map.put(:cross_swarm_ask, false)
         |> Map.put(:cmft_workspace, false)
         |> Map.put(:standard_cft_swarm, false)

  defp isolate_group_flags(flags, _policy), do: flags

  # The round's Group record, read once for the policies above: `nil` for an
  # Agent without a Group or whose Group is gone, `{:error, reason}` when the
  # Group cannot be read now.
  defp round_group(runtime_config) do
    with tenant_id when is_binary(tenant_id) and tenant_id != "" <- runtime_config[:tenant_id],
         group_id when is_binary(group_id) and group_id != "" <- runtime_config[:group_id] do
      case SalixAgent.GroupContext.get(group_id, tenant_id) do
        {:ok, group} -> {:ok, group}
        {:error, :not_found} -> {:ok, nil}
        {:error, reason} -> {:error, reason}
      end
    else
      _ -> {:ok, nil}
    end
  end

  defp privacy_cft_context(:ordinary, _scope), do: %{privacy_cft_policy: :ordinary}

  defp privacy_cft_context(policy, scope) do
    %{
      privacy_cft_policy: policy,
      privacy_cft_scope:
        if(policy == :unbound,
          do: %{},
          else: Map.take(scope, SalixAgent.PrivacyCftPolicy.scope_keys())
        )
    }
  end

  # The runtimes a new sandbox of the workspace runs, for the prompts that
  # offer sandbox Tasks: a Router's and, where the Cloud VM is retired, a
  # Worker's (`SalixAgent.ToolPolicy`). One indexed read per round, only for
  # those. Unread, the prompts offer both runtimes and placement still refuses
  # one the sandbox cannot run.
  # The platform's runtime is offered only where the Group's hosted model
  # allowance lends it (`SalixAgent.Sandboxes.runtimes/3`); a billing owner
  # that cannot be read offers only the Tenant's own runtimes.
  defp sandbox_runtimes(role, true, tenant_id, account)
       when role in ["router", "worker"] and is_binary(tenant_id) and tenant_id != "" do
    case SalixAgent.Sandboxes.runtimes(tenant_id, nil, billing_account_id: account.()) do
      {:ok, runtimes} -> runtimes
      {:error, _unread} -> nil
    end
  end

  defp sandbox_runtimes(_role, _retired, _tenant_id, _account), do: nil

  # The Group's billing account: nil for a Group without one, `:unread`
  # when its record cannot be read.
  defp group_billing_account(tenant_id, group_id)
       when is_binary(tenant_id) and is_binary(group_id) do
    case SalixAgent.GroupContext.get(group_id, tenant_id) do
      {:ok, group} -> SalixAgent.HostedModelPolicy.group_account(group)
      {:error, :not_found} -> nil
      _unread -> :unread
    end
  rescue
    _ -> :unread
  catch
    :exit, _ -> :unread
  end

  defp group_billing_account(_tenant_id, _group_id), do: nil

  # The reply style is stored on the Group's Router (Settings › General).
  # `ToolPolicy` applies it to the Router only; Workers stay on the Task default.
  defp router_reply_style("worker", group, group_id) do
    with agent_id when is_binary(agent_id) and agent_id != "" <- group["router_agent_id"],
         {:ok, %{"role" => "router", "group_id" => ^group_id} = router} <-
           SalixAgent.AgentControl.get_record(agent_id) do
      router["reply_style"]
    else
      _ -> nil
    end
  end

  defp router_reply_style(_role, _group, _group_id), do: nil

  defp role_prompts("worker", prompts, %{router_reply_style: style}) when is_binary(style),
    do: Map.put(prompts, "reply_style", style)

  defp role_prompts("worker", prompts, _group_flags), do: Map.delete(prompts, "reply_style")
  defp role_prompts(_role, prompts, _group_flags), do: prompts

  # Branches start from the control records the caller already holds, and
  # the caller learns what the branches read, so a later step in the same
  # unit of work (a Group policy gate after the catalog branches) is served
  # without another round trip.
  # Runs the functions in parallel and keeps each `{:known, value}` in place.
  defp run_parallel_reads(entries) do
    results = entries |> Enum.filter(&is_function(&1, 0)) |> run_parallel()

    {resolved, []} =
      Enum.map_reduce(entries, results, fn
        {:known, value}, rest -> {value, rest}
        fun, [result | rest] when is_function(fun, 0) -> {result, rest}
      end)

    resolved
  end

  defp run_parallel([]), do: []

  defp run_parallel(funs) do
    observability_context = SystemsObservability.Context.capture()
    read_scope = SalixStore.ReadScope.capture()

    funs
    |> SystemsClock.async_stream(
      fn fun ->
        SystemsObservability.Context.run(observability_context, fn ->
          SalixStore.ReadScope.run(read_scope, fn ->
            result = fun.()
            {result, SalixStore.ReadScope.capture()}
          end)
        end)
      end,
      ordered: true,
      max_concurrency: length(funs),
      timeout: :infinity
    )
    |> Enum.map(fn
      {:ok, {result, branch_scope}} ->
        SalixStore.ReadScope.merge(branch_scope)
        result

      {:exit, reason} ->
        {:error, {:parallel_runtime_read_failed, reason}}
    end)
  end

  defp normalize_runtime_kind(kind) when kind in [:script, "script"],
    do: :script

  defp normalize_runtime_kind(_kind), do: :internal

  defp runtime_plugin_projection(runtime_config) do
    tenant_id = runtime_config[:tenant_id]
    group_id = runtime_config[:group_id]

    case SalixAgent.PluginStore.runtime_projection(%{
           "tenant_id" => tenant_id,
           "group_id" => group_id
         }) do
      {:ok, projection} ->
        {:ok, projection}

      {:error, reason} ->
        {:error, {:plugin_projection, reason}}
    end
  end
end
