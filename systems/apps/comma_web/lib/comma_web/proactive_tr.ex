defmodule CommaWeb.ProactiveTr do
  @moduledoc """
  One desktop breakpoint evaluates the discussion for both lanes. A ready draft
  takes priority, with a single-device claim and a live evidence check. Only
  the personal Workspace owner with automatic messages enabled is eligible.
  """
  alias Comma.{ProactiveDrafts, ProactiveRootIdentity}
  alias Comma.ProactiveTrUsage, as: Usage
  alias Comma.Proactivity.Availability

  alias CommaWeb.{
    HomeMail,
    Proactive,
    ProactiveAnchorRead,
    ProactiveImage,
    ProactiveLocalDocs,
    ProactiveOwner
  }

  alias CommaWeb.ProactiveTr.{Drafts, Home}
  import CommaWeb.ProactiveTr.Drafts, only: [check: 2]
  alias CommaWeb.ProactiveCheck.Pipeline
  alias SalixIM.{ConversationServer, MailInteraction, ProactiveScope}
  alias SalixStore.ProactiveKernel

  @bars %{r: 7_200, t: 7_200, image: 7_500, demo: 7_300, reopen: 4_000}
  @t_ttl_ms 180_000
  def bars, do: @bars
  def r_bar, do: @bars.r

  def events_topic(owner_id, workspace_id),
    do: "proactive:tr:events:" <> owner_id <> ":" <> workspace_id

  defdelegate draft(args), to: Drafts
  defdelegate quiet_at?(read, now_ms), to: Drafts
  defdelegate list_drafts(user, session, workspace_id, opts \\ []), to: Drafts
  defdelegate preview(user, session, id, workspace_id, expected \\ nil, opts \\ []), to: Drafts
  defdelegate steer(user, session, id, req, opts \\ []), to: Drafts
  defdelegate discard(user, session, id, req), to: Drafts
  defdelegate undo_discard(user, session, id, req), to: Drafts
  defdelegate apply(user, session, key, req, opts \\ []), to: Home
  defdelegate dismiss(user, session, key, req), to: Home
  defdelegate mute_scope(user, session, req), to: Home
  defdelegate attach_prd(router, id, rev, payload), to: Home

  def load(user, session, workspace_id) do
    with {:ok, record} <- CommaWeb.ProactiveRequest.member_workspace(user, session, workspace_id),
         {:ok, workspace, ctx, home} <- HomeMail.context(user, session, record.salix_group_id) do
      {:ok,
       %{
         owner_id: user["id"],
         workspace_id: workspace_id,
         group: record.salix_group_id,
         workspace: workspace,
         ctx: ctx,
         home: home
       }}
    else
      _ -> {:error, :forbidden}
    end
  end

  def eligible?(c) do
    ProactiveOwner.single_owner_workspace?(c.workspace, c.owner_id) and
      Proactive.automatic?(c.group, c.owner_id) == {:ok, true}
  end

  @toolkits ~w(slack github linear feishu lark gmail outlook)
  def default_grants(workspace, owner_id, profile, toolkits \\ @toolkits) do
    for toolkit <- toolkits,
        source = enabled_source(profile, toolkit),
        source != nil,
        {:ok, identity} <-
          [member_identity(workspace, owner_id, source)],
        subject = ProactiveRootIdentity.subject(toolkit, identity),
        is_binary(subject),
        into: %{},
        do: {toolkit, %{source: source, identity: identity, subject: subject}}
  end

  defp member_identity(ws, owner, %{"kind" => "composio"} = source),
    do: CommaWeb.RecommendationComposioMemberSource.mail_identity(ws, owner, source)

  defp member_identity(ws, owner, source),
    do: CommaWeb.RecommendationMemberIdentity.resolve(ws, owner, source)

  # A web anchor has no account ID. Never guess between enabled mailboxes.
  defp enabled_source(profile, toolkit) when toolkit in ~w(gmail outlook) do
    case Enum.filter(
           profile.sources || [],
           &(&1["enabled"] == true and &1["kind"] == "composio" and &1["toolkit"] == toolkit)
         ) do
      [source] -> source
      _ -> nil
    end
  end

  defp enabled_source(profile, toolkit) do
    Enum.find(profile.sources || [], fn source ->
      source["enabled"] == true and source["kind"] == "managed_oauth" and
        source["appId"] == toolkit
    end)
  end

  def ports(c) do
    defaults = %{
      clock: nil,
      decide: fn args, entrypoint, deadline ->
        with :ok <- Availability.check_lane_tr(c.owner_id) do
          SalixAgent.Decide.system_call(args, c.ctx,
            entrypoint: entrypoint,
            admission_deadline: deadline,
            settlement: "record"
          )
        end
      end,
      sources: %{read: &ProactiveAnchorRead.Provider.read/3, grants: &__MODULE__.default_grants/3},
      llm: &router_call(c, :proactive_prd, &1, &2),
      media_resolver: &SalixAgent.MediaResolver.resolve/1,
      image_brief: &router_call(c, :proactive_image_brief, &1, &2),
      image_gen: &ProactiveImage.dispatch_image_gen/3,
      demo: &router_call(c, :proactive_demo, &1, &2),
      tasks: %{
        lookup: &ConversationServer.lookup_task_create_request/2,
        create: &SalixIM.TaskPlacement.create_task_conversation/4,
        attach: &attach_prd/4
      },
      enqueue: fn job -> Oban.insert(Comma.Oban, job) end,
      worker_anchors: &CommaWeb.ProactiveCheck.active_worker_anchors/1
    }

    overrides = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports, %{})

    deferred_dispatch_keys =
      [:llm, :image_brief, :image_gen, :demo]
      |> Enum.reject(&Map.has_key?(overrides, &1))
      |> MapSet.new()

    Map.merge(defaults, overrides, fn
      key, default, override when key in [:sources, :tasks] and is_map(override) ->
        Map.merge(default, override)

      _key, _default, override ->
        override
    end)
    |> Map.put(:__deferred_dispatch_keys__, deferred_dispatch_keys)
    |> then(fn ports -> Map.put(ports, :clock, clock(ports)) end)
  end

  defp router_call(c, fun, input, opts) do
    CommaWeb.ProactiveModel.run_with_fallback(
      c.workspace,
      60_000,
      fn model, remaining_ms ->
        args = [
          c.workspace,
          model,
          input,
          Keyword.fetch!(opts, :max_tokens),
          remaining_ms,
          c.owner_id,
          Keyword.get(opts, :on_dispatch)
        ]

        apply(CommaWeb.RecommendationRenderer, fun, args)
      end,
      caller: "proactive_tr",
      allow_platform_fallback: false
    )
  end

  # Always read the commit-time clock, including after slow provider probes.
  defp clock(%{clock: fun}) when is_function(fun, 0),
    do: %{now: fn -> fun.() |> Map.fetch!(:now_ms) end}

  defp clock(_ports), do: %{now: fn -> SystemsClock.system_time(:millisecond) end}

  def now_ms(ports), do: ports.clock.now.()

  def trigger(user, session, %{} = req, opts \\ []), do: run(user, session, req, opts, :trigger)
  def claim(user, session, %{} = req, opts \\ []), do: run(user, session, req, opts, :claim)

  defp run(user, session, req, opts, mode) do
    with {:ok, c} <- load(user, session, req["workspace_id"]) do
      result = screen(c, req, ports(c), opts, mode)
      {:ok, if(mode == :claim, do: Map.drop(result, [:lane, :root_key]), else: result)}
    end
  end

  defp screen(c, req, ports, opts, mode) do
    with :ok <- check(eligible?(c), :not_eligible),
         {:ok, anchor} <- anchor(req),
         :ok <-
           check(
             not (ProactiveKernel.document_anchor?(anchor["type"]) and not local_writing_req?(req) and
                    mode != :claim),
             :document_edge_only
           ),
         {:ok, scope} <- Drafts.scope(c, ports),
         conv_scope = attach_conversation(scope),
         {:ok, root} <- resolve_root(conv_scope, anchor) do
      case awake(conv_scope, ports) do
        {:skip, reason} ->
          skipped(reason, root)

        {:ok, deliver_before_ms} ->
          entry = Home.entry(conv_scope, root.mail_key)

          cond do
            Home.scope_suppressed?(conv_scope, anchor, entry) ->
              skipped(:scope_muted, root)

            true ->
              view = MailInteraction.tr_view(entry)
              ready = view && ready_draft(scope, view, ports)

              cond do
                view && view["accepted"] ->
                  skipped(:already_accepted, root)

                ready != nil and
                    (mode == :claim or req["breakpoint_kind"] in ["idle_pause", "selection_pause"]) ->
                  deliver_claim(
                    scope,
                    root,
                    view,
                    ready,
                    req["device_id"],
                    deliver_before_ms,
                    ports,
                    opts
                  )

                ready != nil ->
                  pending(root)

                mode == :claim ->
                  skipped(:abstain, root)

                true ->
                  evaluate(
                    scope,
                    root,
                    entry,
                    view,
                    req,
                    ports,
                    opts
                  )
              end
          end
      end
    else
      {status, reason} when status in [:skip, :error] -> skipped(reason, nil)
    end
  end

  defp attach_conversation(scope) do
    case SalixIM.Conversations.get_group_conversation_record(scope.group, scope.home) do
      {:ok, %{} = record} -> Map.put(scope, :conversation, record)
      _ -> Map.delete(scope, :conversation)
    end
  end

  defp home_matter_status(nil, _owner_id, _root, _read), do: :none

  defp home_matter_status(%{} = conv, owner_id, root, read) when is_binary(owner_id) do
    root_keys =
      if is_map(read) do
        read
        |> Map.put("anchor", root.anchor)
        |> Map.put("anchor_type", root.anchor_type)
        |> ProactiveKernel.canonical_identity_keys()
      else
        ProactiveKernel.canonical_identity_keys(root.anchor)
      end

    if MapSet.size(root_keys) == 0 do
      :none
    else
      latest =
        conv
        |> MailInteraction.entries()
        |> Map.values()
        |> Enum.filter(fn entry ->
          entry["owner_id"] == owner_id and
            ProactiveKernel.canonical_identity_match?(root_keys, entry)
        end)
        |> Enum.max_by(
          &{&1["changed_at"] || 0, if(home_entry_active?(&1), do: 1, else: 0)},
          fn -> nil end
        )

      cond do
        is_nil(latest) -> :none
        home_entry_handled?(latest) -> {:handled, latest["changed_at"]}
        home_entry_active?(latest) -> :active
        true -> :none
      end
    end
  end

  defp home_matter_status(_conv, _owner_id, _root, _read), do: :none

  defp home_entry_handled?(entry) do
    entry["state"] in ~w(handled quiet) or
      entry["resolution"] in ~w(dismissed resolved) or
      (is_binary(entry["task_id"]) and entry["task_id"] != "")
  end

  defp home_entry_active?(entry) do
    entry["state"] in ~w(active routed) and not home_entry_handled?(entry)
  end

  # A handled Home matter suppresses T/R only when every message in `read` has at
  # least one timestamp and every present timestamp is parseable and <= handled_at.
  # Missing `handled_at`, empty messages, or any message missing/failing timestamp
  # parsing fails open so newer activity is never silently suppressed.
  defp home_handled_stale?({:handled, handled_at}, read)
       when is_integer(handled_at) and is_map(read) do
    messages = for msg <- List.wrap(read["messages"]), is_map(msg), do: msg

    messages != [] and
      Enum.all?(messages, fn msg ->
        raw_ts =
          [msg["edited_ts"], msg["updated_at"], msg["ts"]]
          |> Enum.reject(&(&1 in [nil, ""]))

        msg_ts = Enum.map(raw_ts, &parse_message_ts_ms/1)
        msg_ts != [] and Enum.all?(msg_ts, &(is_integer(&1) and &1 <= handled_at))
      end)
  end

  defp home_handled_stale?(_status, _read), do: false

  defp parse_message_ts_ms(ms) when is_integer(ms), do: ms

  defp parse_message_ts_ms(ts) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _offset} ->
        DateTime.to_unix(dt, :millisecond)

      _ ->
        case Float.parse(ts) do
          {ms, ""} when ms >= 1_000_000_000_000 -> trunc(ms)
          {secs, ""} when secs > 1_000_000_000 -> trunc(secs * 1_000)
          _ -> nil
        end
    end
  end

  defp parse_message_ts_ms(_), do: nil

  defp local_writing_req?(%{"local_writing" => %{}}), do: true
  defp local_writing_req?(_), do: false

  defp pending(root), do: result(root, "R", nil, nil)
  defp skipped(reason, root), do: result(root, nil, nil, reason)

  defp delivered(root, proposal) do
    Home.emit(proposal.lane, proposal.artifact_kind, "delivered")
    result(root, proposal.lane, proposal, nil)
  end

  defp result(root, lane, proposal, reason) do
    %{
      ok: not is_nil(lane),
      skipped_reason: reason,
      root_key: root && root.root_key,
      lane: lane,
      claimed: lane == "R" and not is_nil(proposal),
      proposal: proposal
    }
  end

  defp anchor(req) do
    case ProactiveRootIdentity.anchor(req["anchor_type"], req["anchor_key"]) do
      {:ok, anchor} -> {:ok, attach_site_host(anchor, req)}
      {:error, _} -> {:skip, :not_eligible}
    end
  end

  defp attach_site_host(%{"type" => "desktop_note"} = anchor, %{
         "local_writing" => %{"page_origin" => origin}
       }) do
    case ProactiveScope.site_host_from_origin(origin) do
      host when is_binary(host) -> Map.put(anchor, "site_host", host)
      _ -> anchor
    end
  end

  defp attach_site_host(%{"type" => "drive"} = anchor, %{
         "local_writing" => %{"page_origin" => origin}
       }) do
    case ProactiveScope.site_host_from_origin(origin) do
      host when host in ["docs.google.com", "drive.google.com"] ->
        Map.put(anchor, "site_host", host)

      _ ->
        anchor
    end
  end

  defp attach_site_host(anchor, _req), do: anchor

  # The anchor's own root, or the existing root whose context a mutual
  # ticket edge joins.
  defp resolve_root(scope, anchor) do
    entries = Home.tr_entries(scope)

    case ProactiveRootIdentity.joined_root(entries, anchor["type"], anchor["key"]) do
      root_key when is_binary(root_key) ->
        entry = Enum.find(entries, &(&1["thread_id"] == root_key))

        case Drafts.stored_root(scope, get_in(entry, ["tr", "anchor"]), root_key) do
          {:ok, root} -> {:ok, root}
          _ -> {:skip, :stale_subject}
        end

      nil ->
        Drafts.root_for(scope, anchor)
    end
  end

  defp evaluate(scope, root, entry, view, req, ports, opts) do
    at_anchor? = req["breakpoint_kind"] == "idle_pause"
    root = Map.put(root, :companions, req["companion_anchors"])
    # An expired draft or expired unclicked intent stays closed until substantive
    # news reopens it (or a new on-demand intent replaces the expired one).
    intent_gone? =
      view != nil and not is_map(view["tr"]["draft"]) and is_map(view["tr"]["intent"]) and
        is_integer(view["tr"]["intent"]["expires_at_ms"]) and
        now_ms(ports) >= view["tr"]["intent"]["expires_at_ms"]

    gone? =
      (view != nil and is_map(view["tr"]["draft"]) and ready_draft(scope, view, ports) == nil) or
        intent_gone?

    closed? = view != nil and (view["dismissed"] or gone?)

    with {:ok, read} <- read_root(scope, root, req, ports),
         fresh_scope = attach_conversation(scope),
         home_status =
           home_matter_status(Map.get(fresh_scope, :conversation), scope.owner_id, root, read),
         :ok <- check(not home_handled_stale?(home_status, read), :home_handled),
         {:ok, deliver_before_ms} <- awake(fresh_scope, ports),
         true <- is_binary(read["evidence_rev"]) || {:skip, :abstain},
         false <- absorbed?(scope, root, ports),
         read = Map.merge(read, Map.take(req, ["local_docs"])),
         {:ok, scores} <- score(scope, root, read, view && view["tr"]["eval"], closed?, ports),
         :ok <- check(Availability.check_lane_tr(scope.owner_id) == :ok, :proactivity_unavailable) do
      arbitrate(
        scope,
        root,
        entry,
        view,
        read,
        scores,
        gone?,
        at_anchor?,
        deliver_before_ms,
        home_status == :active,
        req,
        ports,
        opts
      )
    else
      true -> skipped(:already_accepted, root)
      {:quiet, _} -> skipped(:quiet, root)
      {:skip, :seen} -> skipped(:quiet, root)
      {:skip, reason} -> skipped(reason, root)
      {:error, _} -> skipped(:abstain, root)
    end
  end

  def owner_background(scope, ports) do
    case Map.get(ports, :owner_background) do
      fun when is_function(fun, 0) ->
        fun.()

      %{} = bg ->
        bg

      _ ->
        CommaWeb.ProactiveOwnerContext.tr_owner_background(
          scope.workspace,
          scope.ctx,
          scope.profile,
          Drafts.now(ports)
        )
    end
  end

  defp score(scope, root, read, cached, closed?, ports) do
    rev = read["evidence_rev"]
    owner = scope.owner_id

    cond do
      is_map(cached) and cached["rev"] == rev ->
        {:ok,
         %{
           r_bp: cached["r"],
           t_bp: cached["t"],
           image_bp: cached["image"] || 0,
           demo_bp: cached["demo"] || 0,
           reopen_bp: cached["reopen"] || 0,
           cached_eval: cached
         }}

      Usage.seen?(owner, root.root_key, rev, Drafts.now(ports)) ->
        {:quiet, :seen}

      true ->
        workspace = scope.workspace_id
        key = root.root_key

        admit = fn ->
          with {:ok, _deliver_before_ms} <- awake(attach_conversation(scope), ports),
               :ok <- Availability.check_lane_tr(owner) do
            Usage.admit_evaluation(owner, workspace, key, rev, Drafts.now(ports))
          else
            {:skip, reason} -> {:error, reason}
            other -> other
          end
        end

        quiet = fn -> Usage.note_quiet(owner, workspace, key, rev, Drafts.now(ports)) end

        bg = owner_background(scope, ports)

        case awake(attach_conversation(scope), ports) do
          {:skip, reason} ->
            {:skip, reason}

          {:ok, _deliver_before_ms} ->
            context = %{
              dismissed: closed?,
              image_enabled?: match?({:ok, _}, Drafts.image_cfg(scope, ports)),
              demo_enabled?: Availability.demo_enabled_for?(owner),
              owner_background: bg,
              admit: admit,
              quiet: quiet
            }

            Pipeline.run_tr(read, context, ports)
        end
    end
  end

  defp canonical_draft_kind(scores, scope, read, ports) do
    default = if scores.r_bp >= @bars.r, do: "prd"
    demo_enabled? = Availability.demo_enabled_for?(scope.owner_id)
    image_enabled? = fn -> match?({:ok, _}, Drafts.image_cfg(scope, ports)) end
    prototype? = read["intent_hint"] == "prototype"

    cond do
      prototype? and (scores.r_bp >= @bars.r or (scores[:demo_bp] || 0) >= @bars.demo) ->
        if demo_enabled?, do: "demo", else: default

      true ->
        case scores[:cached_eval] do
          %{"kind" => "demo"} ->
            if demo_enabled?, do: "demo", else: default

          %{"kind" => "image"} ->
            if image_enabled?.(), do: "image", else: default

          %{} = cached ->
            Map.get(cached, "kind", default)

          nil ->
            image = scores[:image_bp] || 0
            demo = scores[:demo_bp] || 0
            image? = image >= @bars.image and image_enabled?.()
            demo? = demo >= @bars.demo and demo_enabled?

            cond do
              image? and (not demo? or image >= demo) -> "image"
              demo? -> "demo"
              true -> default
            end
        end
    end
  end

  defp project_client_draft_kind(eval_kind, scores, opts) do
    default = if scores.r_bp >= @bars.r, do: "prd"

    case eval_kind do
      "demo" ->
        if Drafts.artifact_supported?(%{artifact_kind: "demo"}, opts), do: "demo", else: default

      "image" ->
        if Drafts.artifact_supported?(%{artifact_kind: "image"}, opts), do: "image", else: default

      other ->
        other
    end
  end

  defp arbitrate(
         scope,
         root,
         entry,
         view,
         read,
         scores,
         gone?,
         at_anchor?,
         deliver_before_ms,
         suppress_t?,
         req,
         ports,
         opts
       ) do
    on_demand? = req["on_demand_draft"] == true

    reopen? =
      view != nil and (view["dismissed"] or gone?) and scores.reopen_bp >= @bars.reopen

    eval_kind = canonical_draft_kind(scores, scope, read, ports)
    r_kind = project_client_draft_kind(eval_kind, scores, opts)

    read = Map.put(read, "eval", Map.put(scores, :kind, eval_kind))

    old_intent_id = get_in(entry || %{}, ["tr", "intent", "draft_id"])
    old_epoch = entry && entry["message_id"]

    current =
      if reopen? do
        case observe(scope, root, read, true, gone?) do
          {:ok, next_entry} ->
            if is_binary(old_intent_id) and next_entry["message_id"] != old_epoch do
              ProactiveLocalDocs.delete_intent_and_writing(
                scope.owner_id,
                scope.workspace_id,
                old_intent_id
              )
            end

            {:ok, next_entry}

          other ->
            other
        end
      else
        {:ok, entry}
      end

    with {:ok, entry} <- current do
      view = MailInteraction.tr_view(entry)
      local_writing? = root.anchor_type == "desktop_note" or read["local_writing"] == true

      lane =
        ProactiveKernel.tr_lane(%{
          tr: if(view, do: view["tr"], else: %{}),
          intent_epoch: view && view["intent_epoch"],
          accepted?: view != nil and view["accepted"],
          r?: r_kind != nil,
          t?: not local_writing? and not suppress_t? and scores.t_bp >= @bars.t,
          owner_responsible?: owner_responsible?(read),
          complete?: read["complete"],
          at_anchor?: at_anchor?
        })

      case {view, lane, local_writing?} do
        {%{"dismissed" => true}, _, _} ->
          skipped(:already_handled, root)

        {_, {:lane, "R"}, true} when on_demand? ->
          stage_intent(scope, root, read, r_kind, req["device_id"], deliver_before_ms, ports)

        {_, {:lane, "R"}, _} ->
          if is_map(get_in(entry || %{}, ["tr", "intent"])) do
            skipped(:already_delivered, root)
          else
            queue_draft(scope, root, read, r_kind, ports)
          end

        {_, lane, true} when elem(lane, 0) == :lane ->
          skipped(:abstain, root)

        {_, {:lane, "T"}, _} ->
          propose_t(scope, root, read, false, deliver_before_ms, ports)

        # T in place of a failed R: only at the anchor, and the client checks again.
        {_, {:lane, "T", :fallback}, _} ->
          propose_t(scope, root, read, true, deliver_before_ms, ports)

        {_, {:skip, reason}, _} ->
          skipped(reason, root)
      end
    else
      {:error, _} -> skipped(:already_handled, root)
    end
  end

  # Verifiable owner responsibility (`REQ-TR-04` 1): the owner wrote in the
  # anchored window, is mentioned by their provider id, or is an assignee.
  def owner_responsible?(read) do
    owner_ids = List.wrap(read["owner_ids"])

    owner_ids != [] and
      (Enum.any?(read["messages"] || [], &(&1["author_id"] in owner_ids)) or
         Enum.any?(read["messages"] || [], fn m ->
           Enum.any?(List.wrap(m["mentions"]), &(&1 in owner_ids)) or
             (read["anchor_type"] not in ~w(gmail outlook) and
                Enum.any?(owner_ids, &String.contains?(m["text"] || "", "<@" <> &1 <> ">")))
         end) or
         Enum.any?(List.wrap(read["assignees"]), &(&1 in owner_ids)))
  end

  # An in-progress station worker on this root absorbs it (`REQ-TR-04` 5).
  defp absorbed?(scope, root, ports) do
    workers =
      scope.group
      |> ports.worker_anchors.()
      |> Enum.map(&ProactiveKernel.legacy_key_normal/1)

    case ProactiveKernel.worker_match_key(root.anchor) do
      nil -> false
      key -> ProactiveKernel.absorb_by_worker?(false, false, false, [key], workers)
    end
  end

  defp stage_intent(scope, root, read, artifact_kind, device_id, deliver_before_ms, ports) do
    with {:ok, value} <- observe(scope, root, read, false, false),
         {:ok, intent, next_value} <-
           Drafts.stage_intent_draft(
             scope,
             root,
             value,
             read,
             artifact_kind,
             device_id,
             deliver_before_ms,
             ports
           ) do
      proposal =
        next_value
        |> proposal("R", intent, read["evidence_rev"], intent.expires_at_ms, ports)
        |> Map.put(:intent_only, true)

      delivered(root, proposal)
    else
      {:skip, reason} -> skipped(reason, root)
      {:error, reason} -> skipped(mail_skip(reason), root)
    end
  end

  defp queue_draft(scope, root, read, artifact_kind, ports) do
    # Persist `tr.eval` first (matching `propose_t`) so a quiet-hours abort right
    # before enqueue can reuse the cached evaluation after quiet hours end.
    with {:ok, value} <- observe(scope, root, read, false, false) do
      if is_map(get_in(value, ["tr", "intent"])) do
        skipped(:already_delivered, root)
      else
        args = %{
          "workspace_id" => scope.workspace_id,
          "owner_id" => scope.owner_id,
          "anchor_type" => root.anchor_type,
          "anchor_key" => root.anchor_key,
          "root_key" => root.root_key,
          "evidence_rev" => read["evidence_rev"],
          "reset_generation" => scope.reset_generation,
          "artifact_kind" => artifact_kind || "prd"
        }

        companions =
          for %{"companion" => true} = edge <- read["edges"],
              do: %{"anchor_type" => edge["type"], "anchor_key" => edge["key"]}

        args = if companions == [], do: args, else: Map.put(args, "companion_anchors", companions)

        local_writing? = root.anchor_type == "desktop_note" or read["local_writing"] == true

        args =
          if local_writing? and root.anchor_type != "desktop_note",
            do: Map.put(args, "local_writing", true),
            else: args

        stage_now_ms = now_ms(ports)
        stage_opts = [now_ms: stage_now_ms]

        args =
          if local_writing?,
            do:
              args
              |> Map.put(
                "local_writing_expires_at_ms",
                stage_now_ms + ProactiveLocalDocs.ttl_ms()
              )
              |> ProactiveLocalDocs.stage_writing(read, stage_opts),
            else: ProactiveLocalDocs.stage(args, read, stage_opts)

        if local_writing? and not is_binary(args["context_token"]) do
          skipped(:abstain, root)
        else
          # Final live quiet-hours recheck right before Oban enqueue.
          case awake(attach_conversation(scope), ports) do
            {:skip, reason} ->
              ProactiveLocalDocs.delete_staged(
                if(local_writing?, do: :writing, else: :docs),
                args
              )

              skipped(reason, root)

            {:ok, _deliver_before_ms} ->
              job = CommaWeb.ProactiveDraftWorker.new(args)

              case ports.enqueue.(job) do
                {:ok, %{conflict?: true}} ->
                  ProactiveLocalDocs.delete_staged(
                    if(local_writing?, do: :writing, else: :docs),
                    args
                  )

                  pending(root)

                {:ok, _} ->
                  pending(root)

                _ ->
                  ProactiveLocalDocs.delete_staged(
                    if(local_writing?, do: :writing, else: :docs),
                    args
                  )

                  skipped(:abstain, root)
              end
          end
        end
      end
    else
      {:skip, reason} -> skipped(reason, root)
      {:error, reason} -> skipped(mail_skip(reason), root)
    end
  end

  defp propose_t(scope, root, read, require_at_anchor?, deliver_before_ms, ports) do
    with {:ok, value} <- observe(scope, root, read, false, false),
         {:ok, value} <-
           Home.mail_tr(scope, %{
             "action" => "tr_propose",
             "key" => root.mail_key,
             "intent_epoch" => value["message_id"],
             "deliver_before_ms" => deliver_before_ms
           }) do
      proposal =
        value
        |> proposal("T", nil, read["evidence_rev"], now_ms(ports) + @t_ttl_ms, ports)
        |> Map.put(:require_at_anchor, require_at_anchor?)

      delivered(root, proposal)
    else
      {:skip, reason} -> skipped(reason, root)
      {:error, reason} -> skipped(mail_skip(reason), root)
    end
  end

  def awake(scope, ports) do
    now = now_ms(ports)
    timezone = scope.profile.timezone
    quiet_opts = quiet_window_opts(scope)

    case CommaWeb.ProactiveCheck.quiet_hours_until_ms(timezone, %{}, "ordinary", now, quiet_opts) do
      nil -> {:ok, CommaWeb.ProactiveCheck.quiet_hours_from_ms(timezone, now, quiet_opts)}
      _until -> {:skip, :quiet_hours}
    end
  end

  defp quiet_window_opts(scope) when is_map(scope) do
    cond do
      is_map(Map.get(scope, :quiet_window)) ->
        [quiet_window: scope.quiet_window]

      is_map(Map.get(scope, :conversation)) and is_binary(Map.get(scope, :owner_id)) ->
        [conversation: scope.conversation, owner_id: scope.owner_id]

      is_binary(Map.get(scope, :group)) and is_binary(Map.get(scope, :home)) and
          is_binary(Map.get(scope, :owner_id)) ->
        case SalixIM.Conversations.get_group_conversation_record(scope.group, scope.home) do
          {:ok, %{} = conv} -> [conversation: conv, owner_id: scope.owner_id]
          _ -> []
        end

      true ->
        []
    end
  rescue
    _ -> []
  end

  defp observe(scope, root, read, reopen?, gone?) do
    scores = read["eval"]

    eval = %{
      "rev" => read["evidence_rev"],
      "r" => scores.r_bp,
      "t" => scores.t_bp,
      "image" => scores[:image_bp] || 0,
      "demo" => scores[:demo_bp] || 0,
      "kind" => scores[:kind],
      "reopen" => scores.reopen_bp
    }

    cmd = %{
      "action" => "tr_observe",
      "eval" => eval,
      "draft_gone" => gone?,
      "key" => root.mail_key,
      "root_key" => root.root_key,
      "anchor" => root.anchor_key,
      "title" => read["title"],
      "source_url" => read["url"] || Drafts.root_url(root),
      "evidence_rev" => read["evidence_rev"],
      "edges" =>
        Enum.map(read["edges"] || [], fn edge ->
          %{"k" => edge["key"], "t" => edge["type"], "m" => edge["mutual"] == true}
        end),
      "reopen" => reopen?
    }

    cmd =
      case observe_scope(root, read) do
        %{} = site_scope -> Map.put(cmd, "scope", site_scope)
        nil -> cmd
      end

    cmd =
      case observe_source_refs(scope, root, read) do
        [_ | _] = refs -> Map.put(cmd, "source_refs", refs)
        [] -> cmd
      end

    cmd =
      case observe_provider_ids(root, read) do
        pids when map_size(pids) > 0 -> Map.put(cmd, "provider_ids", pids)
        _ -> cmd
      end

    Home.mail_tr(scope, cmd)
  end

  defp observe_provider_ids(%{anchor_type: type}, %{} = read)
       when type in ~w(gmail outlook feishu lark) do
    [
      {"threadId", read["thread_id"]},
      {"messageId", read["message_id"]}
    ]
    |> Enum.reduce(%{}, fn
      {k, v}, acc when is_binary(v) ->
        trimmed = String.trim(v)
        if trimmed != "", do: Map.put(acc, k, trimmed), else: acc

      _, acc ->
        acc
    end)
  end

  defp observe_provider_ids(_root, _read), do: %{}

  defp observe_source_refs(scope, root, read) do
    local? = root.anchor_type == "desktop_note" or read["local_writing"] == true

    root_ref =
      if local? do
        [%{"id" => "desktop_note", "toolkit" => "desktop_note", "subject" => "desktop_note"}]
      else
        tk = ProactiveAnchorRead.toolkit(root.anchor_type)
        id = ProactiveAnchorRead.source_id(scope, root.anchor_type)
        subj = Map.get(root, :subject) || get_in(scope, [:grants, tk, :subject])

        if is_binary(id) and id != "" and is_binary(subj) and subj != "" do
          [%{"id" => id, "toolkit" => tk, "subject" => subj}]
        else
          []
        end
      end

    edge_refs =
      for %{"read_status" => "verified", "type" => type} = edge <- List.wrap(read["edges"]),
          tk = ProactiveAnchorRead.toolkit(type),
          id = ProactiveAnchorRead.source_id(scope, type),
          subj = edge["subject"] || get_in(scope, [:grants, tk, :subject]),
          is_binary(id) and id != "" and is_binary(subj) and subj != "" do
        %{"id" => id, "toolkit" => tk, "subject" => subj}
      end

    root_ref ++ edge_refs
  end

  defp observe_scope(%{anchor: %{"type" => "desktop_note", "site_host" => host}}, _read)
       when is_binary(host) do
    case ProactiveScope.key_from_anchor(%{"type" => "desktop_note", "site_host" => host}) do
      "site_host:" <> clean = key -> %{"key" => key, "label" => clean}
      _ -> nil
    end
  end

  defp observe_scope(%{anchor: %{"type" => type} = anchor}, _read)
       when type in ["notion", "drive"] do
    case ProactiveScope.key_from_anchor(anchor) do
      "site_host:" <> clean = key -> %{"key" => key, "label" => clean}
      _ -> nil
    end
  end

  defp observe_scope(%{anchor_type: type}, %{} = read) when type in ~w(gmail outlook) do
    read["messages"]
    |> List.wrap()
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{"author_id" => "mail:" <> email} when is_binary(email) ->
        down = email |> String.trim() |> String.downcase()

        if down != "" do
          ProactiveScope.compact(%{"key" => "mail_sender:" <> down, "label" => down})
        end

      _ ->
        nil
    end)
  end

  defp observe_scope(_root, _read), do: nil

  # Claim once, then compare the live evidence before issuing the Home command.
  defp deliver_claim(
         scope,
         root,
         view,
         ready_row,
         device_id,
         deliver_before_ms,
         ports,
         opts
       ) do
    tr = view["tr"]
    handle = tr["draft"]

    with :ok <- Availability.check_lane_tr(scope.owner_id),
         :ok <- check(Drafts.artifact_supported?(ready_row, opts), :unsupported_artifact_kind),
         :ok <-
           check(
             not (tr["delivered"] == view["intent_epoch"] and
                    tr["delivered_rev"] == ready_row.draft_rev),
             :already_handled
           ),
         {:ok, row} <-
           claim_row(scope, handle, device_id, ports),
         {:ok, read} <- reread(scope, Drafts.with_companions(root, row), row, ports),
         :ok <-
           if(is_map(read),
             do:
               check(
                 not home_handled_stale?(
                   home_matter_status(
                     Map.get(attach_conversation(scope), :conversation),
                     scope.owner_id,
                     root,
                     read
                   ),
                   read
                 ),
                 :home_handled
               ),
             else: :ok
           ),
         :ok <- deliverable(scope, root, row, read),
         :ok <- Availability.check_lane_tr(scope.owner_id),
         {:ok, {locked, value}} <-
           ProactiveDrafts.with_locked(
             row.id,
             scope.owner_id,
             scope.workspace_id,
             row.draft_rev,
             fn -> Drafts.now(ports) end,
             fn locked ->
               lock_now = Drafts.now(ports)

               with true <- locked.root_key == root.root_key || {:error, :draft_unavailable},
                    true <-
                      locked.intent_epoch == view["intent_epoch"] || {:error, :draft_unavailable},
                    true <-
                      (locked.claimed_device_id == device_id and
                         not is_nil(locked.claim_expires_at) and
                         DateTime.compare(locked.claim_expires_at, lock_now) == :gt) ||
                        {:error, :claimed_elsewhere},
                    :ok <- Availability.check_lane_tr(scope.owner_id),
                    {:ok, value} <-
                      Home.mail_tr(scope, %{
                        "action" => "tr_claim",
                        "key" => root.mail_key,
                        "intent_epoch" => view["intent_epoch"],
                        "draft_id" => locked.id,
                        "draft_rev" => locked.draft_rev,
                        "device_id" => device_id,
                        "deliver_before_ms" => deliver_before_ms
                      }) do
                 {:ok, {locked, value}}
               end
             end
           ) do
      expires = DateTime.to_unix(locked.expires_at, :millisecond)
      proposal = proposal(value, "R", locked, locked.evidence_rev, expires, ports)

      delivered(root, proposal)
    else
      {:skip, reason} -> skipped(reason, root)
      {:error, reason} -> skipped(mail_skip(reason), root)
    end
  end

  defp claim_row(scope, %{"draft_id" => id}, device_id, ports) do
    case ProactiveDrafts.claim(
           id,
           scope.owner_id,
           scope.workspace_id,
           device_id,
           Drafts.now(ports)
         ) do
      {:ok, row} -> {:ok, row}
      {:error, :claimed_elsewhere} -> {:skip, :already_handled}
      {:error, _} -> {:skip, :abstain}
    end
  end

  defp reread(_scope, %{anchor_type: "desktop_note"}, _row, _ports), do: {:ok, :local_writing}

  defp reread(scope, root, row, ports) do
    if Drafts.local_writing_row?(row) do
      {:ok, :local_writing}
    else
      case ProactiveAnchorRead.read(scope, root, :reserved, with_quiet_edge_guard(scope, ports)) do
        {:ok, read} -> {:ok, read}
        {:error, reason} when reason in [:quiet_hours, :quiet_window] -> {:skip, reason}
        {:error, :stale_subject} -> {:skip, :stale_subject}
        {:error, _} -> {:skip, :read_failed}
      end
    end
  end

  defp with_quiet_edge_guard(scope, ports) do
    Map.put(ports, :before_edge_read, fn -> awake(attach_conversation(scope), ports) end)
  end

  defp deliverable(_scope, _root, _row, :local_writing), do: :ok

  defp deliverable(scope, root, row, read) do
    case ProactiveAnchorRead.verdict_against_draft(read, row) do
      {:ok, :fresh} -> :ok
      {:ok, :changed} -> withdraw(scope, root, row, :stale_evidence)
      {:ok, :incomplete} -> withdraw(scope, root, row, :read_failed)
      _ -> {:skip, :read_failed}
    end
  end

  # Only this revision at this evidence: a newer draft committed meanwhile stays.
  defp withdraw(scope, root, row, reason) do
    deleted =
      ProactiveDrafts.delete(Drafts.draft_ref(row) |> Map.put(:evidence_rev, row.evidence_rev))

    if deleted == 1 do
      Home.mail_tr(scope, %{
        "action" => "tr_withdraw",
        "key" => root.mail_key,
        "intent_epoch" => row.intent_epoch,
        "draft_id" => row.id
      })
    end

    {:skip, reason}
  end

  defp ready_draft(scope, view, ports) do
    with %{"draft_id" => id} <- view["tr"]["draft"],
         {:ok, row} <- Drafts.fetch(scope, id, ports) do
      row
    else
      _ -> nil
    end
  end

  defp read_root(scope, %{anchor_type: type} = root, %{"local_writing" => %{} = w}, p)
       when type in ["desktop_note", "notion", "drive"] do
    app = w["app_name"]
    t = w["title"]
    title = if is_binary(t) and String.trim(t) != "", do: t, else: app
    ts = DateTime.from_unix!((now_ms(p) - 300_000) * 1000, :microsecond) |> DateTime.to_iso8601()
    sel? = w["selection_mode"] == true
    hint = w["intent_hint"]

    rev_parts =
      if type == "desktop_note" and not sel? and is_nil(hint) do
        [app, 0, title, 0, w["text"]]
      else
        [type, 0, app, 0, title, 0, w["text"], 0, to_string(sel?), 0, hint || ""]
      end

    rev = :crypto.hash(:sha256, rev_parts) |> Base.encode16(case: :lower)

    m = %{
      "id" => "note#1",
      "author" => "owner",
      "author_id" => scope.owner_id,
      "text" => w["text"],
      "ts" => ts
    }

    read = %{
      "root_key" => root.root_key,
      "anchor_key" => root.anchor_key,
      "anchor_type" => type,
      "local_writing" => true,
      "selection_mode" => sel?,
      "intent_hint" => hint,
      "title" => title,
      "owner_ids" => [scope.owner_id],
      "complete" => true,
      "edges" => [],
      "evidence_rev" => rev,
      "messages" => [m]
    }

    url = Drafts.root_url(root)
    {:ok, if(is_binary(url), do: Map.put(read, "url", url), else: read)}
  end

  defp read_root(_scope, %{anchor_type: type}, _req, _ports)
       when type in ["desktop_note", "notion", "drive"],
       do: {:skip, :abstain}

  defp read_root(scope, root, _req, ports) do
    case ProactiveAnchorRead.read(scope, root, :trigger, with_quiet_edge_guard(scope, ports)) do
      {:ok, _} = result ->
        result

      {:error, reason}
      when reason in [
             :cooldown,
             :rate_limited,
             :daily_budget_exhausted,
             :stale_subject,
             :quiet_hours,
             :quiet_window
           ] ->
        {:skip, reason}

      {:error, :denied} ->
        {:skip, :object_access_denied}

      _ ->
        {:skip, :abstain}
    end
  end

  defp proposal(value, lane, row, evidence_rev, expires_ms, ports) do
    kind = Drafts.anchor_type_of(get_in(value, ["tr", "anchor"]))
    fmt = Drafts.deliverable_format(row, value)
    site_host = proposal_site_host(value)

    %{
      key: value["key"],
      lane: lane,
      root_key: value["thread_id"],
      intent_epoch: value["message_id"],
      draft_id: row && row.id,
      draft_rev: row && row.draft_rev,
      artifact_kind: row && row.artifact_kind,
      title:
        case (row && row.title) || value["subject"] do
          t when is_binary(t) -> Comma.ProactiveText.clip_utf8_bytes(t, 160)
          other -> other
        end,
      # The root's anchor type; the client words it in the owner's language.
      source_kind: kind,
      source_url: value["source_url"],
      evidence_rev: evidence_rev,
      runs_on_default: "sandbox",
      expires_at_ms: expires_ms,
      arrived_at_ms: now_ms(ports)
    }
    |> then(fn map ->
      if is_binary(fmt), do: Map.put(map, :deliverable_format, fmt), else: map
    end)
    |> then(fn map ->
      if is_binary(site_host), do: Map.put(map, :site_host, site_host), else: map
    end)
    |> then(fn map ->
      if is_map(row) and Map.get(row, :intent_only) == true,
        do: Map.put(map, :intent_only, true),
        else: map
    end)
  end

  defp proposal_site_host(%{"scope" => %{"key" => "site_host:" <> host}})
       when is_binary(host) and host != "",
       do: host

  defp proposal_site_host(value) when is_map(value) do
    case ProactiveScope.key_from_entry(value) do
      "site_host:" <> host when host != "" -> host
      _ -> nil
    end
  end

  defp proposal_site_host(_value), do: nil

  defp mail_skip(:tr_already_accepted), do: :already_accepted
  defp mail_skip(:mail_source_handled), do: :already_handled
  defp mail_skip(:tr_already_delivered), do: :already_handled
  defp mail_skip(:claimed_elsewhere), do: :already_handled
  defp mail_skip(:proactivity_unavailable), do: :proactivity_unavailable
  defp mail_skip(:proactive_disabled), do: :not_eligible
  defp mail_skip(:tr_delivery_expired), do: :quiet_hours
  defp mail_skip(:scope_muted), do: :scope_muted
  defp mail_skip(_reason), do: :abstain
end
