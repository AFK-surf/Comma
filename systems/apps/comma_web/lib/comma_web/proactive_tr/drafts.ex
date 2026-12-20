defmodule CommaWeb.ProactiveTr.Drafts do
  @moduledoc """
  Bind the owner's grants to a root, then draft only the admitted revision.
  Preview checks consent and each object again before it returns any content.
  """
  require Logger
  require SystemsRuntime.Proc
  alias Comma.{ProactiveDrafts, ProactiveRootIdentity, Repo}
  alias Comma.ProactiveTrUsage, as: Usage
  alias Comma.Proactivity.Availability

  alias CommaWeb.{
    ProactiveAnchorRead,
    ProactiveDemo,
    ProactiveImage,
    ProactivePrd,
    ProactiveLocalDocs,
    ProactiveTr
  }

  alias CommaWeb.ProactiveTr.Home
  alias CommaWeb.ProactiveDraftReaper, as: Reaper
  alias SalixIM.MailInteraction
  alias SalixStore.ProactiveKernel

  @quiet_ms 180_000
  @retry_s 100
  @preview_lease_ms 60_000
  @intent_ttl_ms 15 * 60 * 1_000
  @intent_wait_ms 55_000

  def intent_done_topic(draft_id), do: "proactive:tr:intent_done:" <> draft_id

  @doc "Resolves the deliverable format for a PRD draft (`nil` for image/demo/nil)."
  def deliverable_format(row, entry \\ nil)

  def deliverable_format(nil, _entry), do: nil

  def deliverable_format(row, entry) when is_map(row) do
    if Map.get(row, :artifact_kind) == "prd" do
      case Map.get(row, :deliverable_format) ||
             get_in(entry || %{}, ["tr", "draft", "deliverable_format"]) ||
             get_in(entry || %{}, ["tr", "intent", "deliverable_format"]) do
        fmt when is_binary(fmt) -> fmt
        _ -> "prd"
      end
    else
      nil
    end
  end

  def context(user, session, workspace_id) do
    with {:ok, c} <- ProactiveTr.load(user, session, workspace_id),
         true <- ProactiveTr.eligible?(c) || {:error, :not_eligible},
         do: {:ok, c, ProactiveTr.ports(c)}
  end

  def now(ports), do: DateTime.from_unix!(ProactiveTr.now_ms(ports) * 1000, :microsecond)

  def scope(c, ports, failure \\ :not_eligible), do: scope_for(c, ports, nil, failure)

  def scope_for(c, ports, anchor_type, failure \\ :not_eligible) do
    with {:ok, profile} <- Comma.Recommendations.get_runtime_profile(c.workspace_id, c.owner_id) do
      grants =
        if is_binary(anchor_type) and ports.sources.grants == (&ProactiveTr.default_grants/3) do
          toolkit = ProactiveAnchorRead.toolkit(anchor_type)
          ProactiveTr.default_grants(c.workspace, c.owner_id, profile, [toolkit])
        else
          ports.sources.grants.(c.workspace, c.owner_id, profile)
        end

      {:ok,
       Map.merge(c, %{
         profile: profile,
         grants: grants,
         sources: Map.new(grants, fn {toolkit, grant} -> {toolkit, grant.source} end),
         # A draft judged now is written only if the profile was not reset
         # (automatic messages off and on) since.
         reset_generation: profile.proactive_reset_generation
       })}
    else
      _ -> {:error, failure}
    end
  end

  def root_for(scope, %{"type" => "desktop_note"} = anchor) do
    subject = "desktop_note::" <> scope.owner_id
    root = ProactiveRootIdentity.root(scope.owner_id, scope.workspace_id, subject, anchor)
    {:ok, Map.put(root, :mail_key, MailInteraction.tr_key(root.root_key))}
  end

  def root_for(scope, %{"type" => type} = anchor) when type in ["notion", "drive"] do
    subject = document_subject(scope, type)
    root = ProactiveRootIdentity.root(scope.owner_id, scope.workspace_id, subject, anchor)
    {:ok, Map.put(root, :mail_key, MailInteraction.tr_key(root.root_key))}
  end

  def root_for(scope, anchor) do
    case scope.grants[ProactiveAnchorRead.toolkit(anchor["type"])] do
      %{subject: subject} ->
        root = ProactiveRootIdentity.root(scope.owner_id, scope.workspace_id, subject, anchor)
        {:ok, Map.put(root, :mail_key, MailInteraction.tr_key(root.root_key))}

      # The Workspace qualifies, but the owner has not connected the source
      # this anchor needs.
      _ ->
        {:skip, :source_unconnected}
    end
  end

  defp document_subject(scope, type) when type in ["notion", "drive"] do
    case scope.grants[ProactiveAnchorRead.toolkit(type)] do
      %{subject: s} when is_binary(s) -> s
      _ -> type <> "::" <> scope.owner_id
    end
  end

  defp document_subject(scope, _type), do: "desktop_note::" <> scope.owner_id

  def anchor_type_of("desktop_note:" <> _), do: "desktop_note"

  def anchor_type_of(key) when is_binary(key) do
    case String.split(key, ":", parts: 2) do
      [type, _] -> if type in ProactiveKernel.anchor_types(), do: type
      _ -> nil
    end
  end

  def anchor_type_of(_key), do: nil

  def stored_root(scope, key, expected) do
    with type when is_binary(type) <- anchor_type_of(key),
         {:ok, anchor} <- ProactiveRootIdentity.anchor(type, key),
         {:ok, %{root_key: ^expected} = root} <- root_for(scope, anchor) do
      {:ok, root}
    else
      _ -> {:error, :source_revoked}
    end
  end

  def draft(%{"workspace_id" => workspace, "owner_id" => owner} = args) do
    with true <- Availability.lane_tr_enabled_for?(owner),
         {:ok, user} <- Comma.Accounts.get_user(owner),
         {:ok, c, ports} <- context(user, %{}, workspace),
         {:ok, anchor} <- ProactiveRootIdentity.anchor(args["anchor_type"], args["anchor_key"]),
         {:ok, scope} <- scope(c, ports),
         scope = %{scope | reset_generation: args["reset_generation"]},
         {:ok, root} <- root_for(scope, anchor),
         true <- root.root_key == args["root_key"],
         view when not is_nil(view) <- MailInteraction.tr_view(Home.entry(scope, root.mail_key)),
         false <- view["accepted"] or view["dismissed"] or is_map(view["tr"]["draft"]) do
      draft_root(scope, root, view, ports, args)
    else
      _ -> :ok
    end
  end

  @terminal ~w(tr_already_accepted tr_rewrite_limit source_revoked profile_reset proactivity_unavailable)a
  defp draft_root(scope, root, view, ports, args) do
    root = Map.put(root, :companions, args["companion_anchors"])
    expected_rev = args["evidence_rev"]
    kind = args["artifact_kind"] || "prd"
    eval = view["tr"]["eval"]

    local_writing? = root.anchor_type == "desktop_note" or args["local_writing"] == true

    with true <- is_map(eval) and Map.get(eval, "kind", "prd") == kind,
         {:ok, _} <- draft_cfg(kind, scope, ports) do
      locale = Comma.Accounts.locale(scope.owner_id)

      result =
        with {:ok, read} <-
               if(local_writing?,
                 do:
                   with(
                     :error <- ProactiveLocalDocs.take_writing(args),
                     do: {:skip, :stale_writing}
                   ),
                 else: ProactiveAnchorRead.read(scope, root, :draft, ports)
               ),
             :ok <- wait_for(read),
             :ok <- check(read["evidence_rev"] == expected_rev, :evidence_changed),
             :ok <- check(read["complete"] == true, :incomplete),
             :ok <- quiet_enough(view, read, ports),
             {:ok, _} <- draft_cfg(kind, scope, ports),
             :ok <- admit_draft(kind, scope, root, read["evidence_rev"], ports),
             input =
               if(local_writing?,
                 do: read,
                 else: ProactiveLocalDocs.take(read, args)
               ),
             {:ok, draft} <- generate_draft(kind, scope, input, ports, locale),
             :ok <- ProactiveLocalDocs.check_output(draft, input),
             :ok <- Availability.check_lane_tr(scope.owner_id) do
          write_draft(scope, root, view, read, draft, ports)
        end

      case result do
        {:ok, _} ->
          result

        {:skip, :stale_writing} ->
          :ok

        {:error, reason} when reason in [:rate_limited, :daily_budget_exhausted] ->
          source = ProactiveAnchorRead.source_id(scope, root.anchor_type)
          ms = Usage.retry_after_ms(scope.owner_id, source, now(ports))
          {:snooze, max(1, div(ms + 999, 1000))}

        {:error, :transient} ->
          {:snooze, @retry_s}

        {:skip, {:wait, seconds}} ->
          {:snooze, seconds}

        {:skip, reason} when reason in [:not_quiet, :evidence_changed, :already_dispatched] ->
          {:error, reason}

        {:error, reason} when reason in @terminal ->
          result

        other ->
          failed(scope, root, view, args, elem_or(other))
      end
    else
      _ -> :ok
    end
  end

  defp failed(scope, root, view, args, reason) do
    if reset_since?(scope) do
      {:error, :profile_reset}
    else
      reason = if args["context_token"] && not is_atom(reason), do: :draft_failed, else: reason
      Logger.info("proactive_tr draft failed reason=#{inspect(reason)}")

      Home.mail_tr(scope, %{
        "action" => "tr_draft_failed",
        "key" => root.mail_key,
        "intent_epoch" => view["intent_epoch"]
      })

      {:error, reason}
    end
  end

  defp draft_cfg("image", scope, ports), do: image_cfg(scope, ports)
  defp draft_cfg("demo", scope, _ports), do: demo_cfg(scope)

  defp draft_cfg("prd", scope, _ports),
    do:
      if(Availability.lane_tr_enabled_for?(scope.owner_id),
        do: {:ok, nil},
        else: {:error, :proactivity_unavailable}
      )

  defp draft_cfg(_, _scope, _ports), do: {:error, :unsupported_artifact_kind}

  defp demo_cfg(scope) do
    with :ok <- Availability.check_lane_tr(scope.owner_id) do
      if Availability.demo_enabled_for?(scope.owner_id),
        do: {:ok, :enabled},
        else: {:error, :demo_unconfigured}
    end
  end

  defp generate_draft("image", scope, read, ports, locale),
    do: ProactiveImage.generate(scope, read, fn -> image_cfg(scope, ports) end, ports, locale)

  defp generate_draft("demo", scope, read, ports, locale),
    do: ProactiveDemo.generate(scope, read, fn -> demo_cfg(scope) end, ports, locale)

  defp generate_draft("prd", _scope, read, ports, locale),
    do: ProactivePrd.generate(read, ports.llm, locale)

  def image_cfg(scope, ports) do
    with :ok <- Availability.check_lane_tr(scope.owner_id) do
      if Availability.image_enabled_for?(scope.owner_id),
        do: ProactiveImage.approved_config(scope, ports.media_resolver),
        else: {:error, :image_unconfigured}
    end
  end

  defp wait_for(%{"evidence_rev" => rev}) when is_binary(rev), do: :ok

  defp wait_for(read) do
    seconds =
      case read["retry_after_ms"] do
        ms when is_integer(ms) and ms > 0 -> div(ms + 999, 1000)
        0 -> 1
        _ -> @retry_s
      end

    {:skip, {:wait, seconds}}
  end

  defp reset_since?(scope) do
    case Repo.get(Comma.Data.RecommendationProfile, scope.profile.id) do
      %{proactive_reset_generation: generation} -> generation != scope.reset_generation
      nil -> true
    end
  end

  defp elem_or({:error, reason}), do: reason
  defp elem_or({:skip, reason}), do: reason
  defp elem_or(other), do: other

  defp reserve_draft("prd", scope, root, rev, ports) do
    Usage.reserve_draft(scope.owner_id, scope.workspace_id, "prd", root.root_key, rev, now(ports))
  end

  defp reserve_draft(kind, scope, root, rev, ports) when kind in ["image", "demo"] do
    exhausted = if kind == "image", do: :image_budget_exhausted, else: :demo_budget_exhausted

    case Usage.reserve_draft(
           scope.owner_id,
           scope.workspace_id,
           kind,
           root.root_key,
           rev,
           now(ports)
         ) do
      {:error, :already_dispatched} -> {:skip, :already_dispatched}
      {:error, :daily_budget_exhausted} -> {:error, exhausted}
      other -> other
    end
  end

  defp admit_draft("prd", scope, root, _, ports) do
    Usage.admit(scope.owner_id, scope.workspace_id, :draft, root.root_key, now(ports))
  end

  defp admit_draft(kind, scope, root, rev, ports) do
    {admit, exhausted} =
      case kind do
        "image" -> {&Usage.admit_image/5, :image_budget_exhausted}
        "demo" -> {&Usage.admit_demo/5, :demo_budget_exhausted}
      end

    case admit.(scope.owner_id, scope.workspace_id, root.root_key, rev, now(ports)) do
      {:error, :already_dispatched} -> {:skip, :already_dispatched}
      {:error, :daily_budget_exhausted} -> {:error, exhausted}
      other -> other
    end
  end

  # A rerun is delivered only after the thread was quiet for 3 minutes.
  defp quiet_enough(view, read, ports) do
    rerun? = (view["tr"]["drafted"] || []) != []

    if rerun? and not quiet_at?(read, ProactiveTr.now_ms(ports)),
      do: {:skip, :not_quiet},
      else: :ok
  end

  def quiet_at?(read, now_ms) do
    latest =
      (read["messages"] || [])
      |> Enum.flat_map(fn m -> Enum.map(~w(edited_ts updated_at ts), &time_ms(m[&1])) end)
      |> Enum.reject(&is_nil/1)
      |> Enum.max(fn -> nil end)

    is_integer(latest) and now_ms - latest >= @quiet_ms
  end

  def time_ms(value) when is_binary(value) do
    case Float.parse(value) do
      {seconds, ""} ->
        trunc(seconds * 1000)

      _ ->
        case DateTime.from_iso8601(value) do
          {:ok, at, _offset} -> DateTime.to_unix(at, :millisecond)
          _ -> nil
        end
    end
  end

  def time_ms(_value), do: nil

  defp write_draft(scope, root, view, read, prd, ports, opts \\ []) do
    sources = contributing_sources(scope, root, read)
    artifact_kind = Map.get(prd, :artifact_kind, "prd")
    format = if artifact_kind == "prd", do: ProactivePrd.deliverable_format(read), else: nil

    attrs =
      %{
        expected_reset_generation: scope.reset_generation,
        profile_id: scope.profile.id,
        owner_user_id: scope.owner_id,
        workspace_id: scope.workspace_id,
        root_key: root.root_key,
        mail_key: root.mail_key,
        intent_epoch: view["intent_epoch"],
        evidence_rev: read["evidence_rev"],
        title: prd.title,
        contributing_sources: sources,
        body_markdown: prd.markdown,
        artifact_kind: artifact_kind,
        artifact_mime: Map.get(prd, :artifact_mime),
        artifact_bytes: Map.get(prd, :artifact_bytes)
      }
      |> then(fn map ->
        case Keyword.get(opts, :draft_id) do
          draft_id when is_binary(draft_id) -> Map.put(map, :draft_id, draft_id)
          _ -> map
        end
      end)

    result =
      ProactiveDrafts.put(attrs, now(ports), fn handle ->
        cmd =
          %{
            "action" => "tr_draft",
            "key" => root.mail_key,
            "intent_epoch" => view["intent_epoch"],
            "draft_id" => handle.draft_id,
            "draft_rev" => handle.draft_rev,
            "evidence_rev" => read["evidence_rev"]
          }
          |> then(fn map ->
            if artifact_kind == "prd" and format in ~w(comparison summary reply_draft),
              do: Map.put(map, "deliverable_format", format),
              else: map
          end)
          |> then(fn map ->
            if Keyword.get(opts, :already_delivered) == true do
              map
              |> Map.put("already_delivered", true)
              |> Map.put("device_id", Keyword.get(opts, :device_id))
            else
              map
            end
          end)

        with :ok <- Availability.check_lane_tr(scope.owner_id),
             {:ok, _} <- Home.mail_tr(scope, cmd) do
          :ok
        end
      end)

    with {:ok, row} <- result do
      Reaper.schedule(row, row.expires_at, ports)
      broadcast_draft_ready(row, format)
      {:ok, row}
    end
  end

  @doc """
  Stages an on-demand `intent_ready` placeholder (`draft_rev: 0`, `intent_only: true`)
  in AEAD-encrypted shared Redis + Home `tr.intent` handle (15-minute TTL, zero
  Oban enqueue, zero draft-generation LLM calls, zero plaintext in PG/Home/logs).
  """
  def stage_intent_draft(
        scope,
        root,
        value,
        read,
        artifact_kind,
        device_id,
        deliver_before_ms,
        ports
      ) do
    kind = artifact_kind || "prd"
    now_ms = ProactiveTr.now_ms(ports)

    with {:ok, _} <- draft_cfg(kind, scope, ports) do
      existing = get_in(value, ["tr", "intent"])

      if is_map(existing) and existing["evidence_rev"] == read["evidence_rev"] do
        {:skip, :already_delivered}
      else
        stage_args =
          %{
            "root_key" => root.root_key,
            "evidence_rev" => read["evidence_rev"]
          }
          |> ProactiveLocalDocs.stage_writing(read, ttl_ms: @intent_ttl_ms)

        case stage_args["context_token"] do
          token when is_binary(token) ->
            expires_at_ms = now_ms + @intent_ttl_ms
            fmt = if kind == "prd", do: ProactivePrd.deliverable_format(read), else: nil

            draft_id =
              "pdr_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)

            title = safe_intent_title(read["title"], fmt, kind)

            intent_meta = %{
              "id" => draft_id,
              "draft_rev" => 0,
              "intent_only" => true,
              "artifact_kind" => kind,
              "deliverable_format" => fmt,
              "title" => title,
              "context_token" => token,
              "owner_user_id" => scope.owner_id,
              "workspace_id" => scope.workspace_id,
              "profile_id" => scope.profile.id,
              "reset_generation" => scope.reset_generation,
              "root_key" => root.root_key,
              "mail_key" => root.mail_key,
              "anchor_type" => root.anchor_type,
              "anchor_key" => root.anchor_key,
              "anchor" => root.anchor,
              "subject" => root.subject,
              "intent_epoch" => value["message_id"],
              "evidence_rev" => read["evidence_rev"],
              "device_id" => device_id,
              "expires_at_ms" => expires_at_ms
            }

            with :ok <-
                   ProactiveLocalDocs.stage_intent(
                     scope.owner_id,
                     scope.workspace_id,
                     draft_id,
                     intent_meta,
                     ttl_ms: @intent_ttl_ms,
                     now_ms: now_ms
                   ),
                 {:ok, next_value} <-
                   record_home_intent(
                     scope,
                     root,
                     value,
                     draft_id,
                     kind,
                     fmt,
                     read["evidence_rev"],
                     expires_at_ms,
                     now_ms,
                     device_id,
                     deliver_before_ms
                   ) do
              intent = %{
                id: draft_id,
                draft_rev: 0,
                intent_only: true,
                artifact_kind: kind,
                deliverable_format: fmt,
                title: title,
                expires_at_ms: expires_at_ms
              }

              {:ok, intent, next_value}
            else
              error ->
                ProactiveLocalDocs.delete_intent(scope.owner_id, scope.workspace_id, draft_id)
                _ = ProactiveLocalDocs.pop_writing(stage_args)
                error
            end

          _ ->
            {:error, :stage_failed}
        end
      end
    end
  end

  defp record_home_intent(
         scope,
         root,
         value,
         draft_id,
         kind,
         fmt,
         evidence_rev,
         expires_at_ms,
         now_ms,
         device_id,
         deliver_before_ms
       ) do
    cmd =
      %{
        "action" => "tr_stage_intent",
        "key" => root.mail_key,
        "intent_epoch" => value["message_id"],
        "draft_id" => draft_id,
        "artifact_kind" => kind,
        "evidence_rev" => evidence_rev,
        "expires_at_ms" => expires_at_ms,
        "now_ms" => now_ms,
        "device_id" => device_id,
        "deliver_before_ms" => deliver_before_ms
      }
      |> then(fn map ->
        if is_binary(fmt), do: Map.put(map, "deliverable_format", fmt), else: map
      end)

    case Home.mail_tr(scope, cmd) do
      {:ok, next_value} -> {:ok, next_value}
      {:error, :tr_already_delivered} -> {:skip, :already_delivered}
      {:error, :tr_delivery_expired} -> {:skip, :quiet_hours}
      other -> other
    end
  end

  defp safe_intent_title(raw_title, fmt, kind) do
    cleaned =
      if is_binary(raw_title) do
        raw_title
        |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()
        |> String.slice(0, 160)
      else
        ""
      end

    if cleaned != "" do
      cleaned
    else
      case {kind, fmt} do
        {"demo", _} -> "Interactive prototype"
        {"image", _} -> "Visual draft"
        {_, "comparison"} -> "Comparison"
        {_, "summary"} -> "Summary"
        {_, "reply_draft"} -> "Reply draft"
        _ -> "PRD"
      end
    end
  end

  @doc """
  Authorizes and classifies a `/drafts/:id/stream` request as either an already
  materialized draft (`{:ok, :ready, payload}`), an expired intent (`{:ok, :expired}`),
  or a pending on-demand intent (`{:ok, :on_demand, ctx}`).
  """
  def prepare_stream(user, session, id, workspace_id, expected, opts) do
    with {:ok, c, ports} <- context(user, session, workspace_id) do
      case resolve_draft_access(user, session, c, ports, id, expected, opts) do
        {:persisted, {:ok, payload}} -> {:ok, :ready, payload}
        {:persisted, error} -> error
        {:on_demand, ctx} -> {:ok, :on_demand, ctx}
        {:expired, _} -> {:ok, :expired}
        {:error, _} = error -> error
      end
    end
  end

  # PG/Home is the single source of truth; Redis intent is only a temporary staging buffer.
  defp resolve_draft_access(user, session, c, ports, id, expected, opts) do
    now_ms = ProactiveTr.now_ms(ports)

    case ProactiveLocalDocs.get_intent(c.owner_id, c.workspace_id, id, now_ms) do
      {:ok, intent} ->
        case readable(c, id, ports) do
          {:ok, _row} ->
            ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, id)
            {:persisted, preview_persisted(c, id, expected, opts, ports, false)}

          _ ->
            with :ok <- ensure_artifact_supported(%{artifact_kind: intent["artifact_kind"]}, opts),
                 true <- expected in [nil, 0] || {:error, :draft_rev_changed} do
              {:on_demand,
               %{
                 user: user,
                 session: session,
                 c: c,
                 ports: ports,
                 id: id,
                 workspace_id: c.workspace_id,
                 expected: expected,
                 opts: opts
               }}
            end
        end

      {:error, :draft_expired} ->
        case readable(c, id, ports) do
          {:ok, _row} ->
            ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, id)
            {:persisted, preview_persisted(c, id, expected, opts, ports, false)}

          _ ->
            ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, id)
            withdraw_home_intent_by_draft_id(c, id)
            {:expired, {:error, :draft_expired}}
        end

      :not_found ->
        {:persisted, preview_persisted(c, id, expected, opts, ports, false)}
    end
  end

  @doc """
  Materializes an `intent_ready` placeholder on demand under a cross-pod Redis NX
  single-flight lock, enforcing quota/admission checks before atomic Redis `pop_writing`,
  full `ProactivePrd` citation/provenance validation, and `draft_rev: 1` commit before
  returning the preview payload and broadcasting completion to followers.
  """
  def materialize_intent(%{c: c, id: id} = ctx) do
    case ProactiveLocalDocs.acquire_intent_flight(id, c.owner_id, c.workspace_id) do
      {:ok, flight_token} ->
        run_leader_flight(ctx, flight_token)

      :busy ->
        wait_for_leader_flight(ctx)

      {:error, :unavailable} ->
        {:error, :draft_failed}
    end
  end

  defp run_leader_flight(%{c: c, ports: ports, id: id} = ctx, flight_token) do
    now_ms = ProactiveTr.now_ms(ports)
    notified = :atomics.new(1, signed: false)

    try do
      result =
        case ProactiveLocalDocs.get_intent(c.owner_id, c.workspace_id, id, now_ms) do
          {:ok, intent} ->
            run_on_demand_materialization(c, intent, ctx.expected, ctx.opts, ports)

          {:error, :draft_expired} ->
            ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, id)

            case readable(c, id, ports) do
              {:ok, _row} ->
                preview_persisted(c, id, ctx.expected, ctx.opts, ports, false)

              _ ->
                withdraw_home_intent_by_draft_id(c, id)
                {:error, :draft_expired}
            end

          :not_found ->
            case readable(c, id, ports) do
              {:ok, _row} -> preview_persisted(c, id, ctx.expected, ctx.opts, ports, false)
              _ -> {:error, :draft_expired}
            end
        end

      :atomics.put(notified, 1, 1)
      broadcast_intent_done(id, result)
      result
    rescue
      _ ->
        :atomics.put(notified, 1, 1)
        broadcast_intent_done(id, {:error, :draft_failed})
        {:error, :draft_failed}
    catch
      _kind, _reason ->
        :atomics.put(notified, 1, 1)
        broadcast_intent_done(id, {:error, :draft_failed})
        {:error, :draft_failed}
    after
      ProactiveLocalDocs.release_intent_flight(id, c.owner_id, c.workspace_id, flight_token)

      if :atomics.get(notified, 1) == 0 do
        broadcast_intent_done(id, {:error, :draft_failed})
      end
    end
  end

  defp wait_for_leader_flight(%{c: c, ports: ports, id: id} = ctx) do
    topic = intent_done_topic(id)
    pubsub? = SystemsRuntime.Proc.whereis(SalixWeb.PubSub) != nil

    if pubsub?, do: :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

    try do
      case preview_persisted(c, id, ctx.expected, ctx.opts, ports, false) do
        {:ok, payload} ->
          {:ok, payload}

        {:error, :draft_rev_changed} ->
          {:error, :draft_rev_changed}

        _ when pubsub? ->
          timer_ref =
            SystemsClock.send_after(
              SystemsRuntime.Proc.self(),
              :proactive_intent_flight_timeout,
              @intent_wait_ms
            )

          try do
            SystemsRuntime.Proc.receive do
              {:intent_done, ^id, result} ->
                result

              :proactive_intent_flight_timeout ->
                case preview_persisted(c, id, ctx.expected, ctx.opts, ports, false) do
                  {:ok, payload} -> {:ok, payload}
                  {:error, :draft_rev_changed} -> {:error, :draft_rev_changed}
                  _ -> {:error, :draft_failed}
                end
            end
          after
            SystemsClock.cancel_timer(timer_ref)
            drain_intent_flight_timer()
          end

        _ ->
          {:error, :draft_failed}
      end
    after
      if pubsub?, do: Phoenix.PubSub.unsubscribe(SalixWeb.PubSub, topic)
    end
  end

  defp drain_intent_flight_timer do
    SystemsRuntime.Proc.receive do
      :proactive_intent_flight_timeout -> drain_intent_flight_timer()
    after
      0 -> :ok
    end
  end

  defp broadcast_intent_done(draft_id, result) do
    if SystemsRuntime.Proc.whereis(SalixWeb.PubSub) do
      Phoenix.PubSub.broadcast(
        SalixWeb.PubSub,
        intent_done_topic(draft_id),
        {:intent_done, draft_id, result}
      )
    end

    :ok
  rescue
    _ -> :ok
  end

  defp run_on_demand_materialization(c, intent, expected, opts, ports) do
    kind = intent["artifact_kind"] || "prd"
    draft_id = intent["id"]

    with :ok <- Availability.check_lane_tr(c.owner_id),
         {:ok, scope} <- scope(c, ports, :consent_revoked),
         scope = %{scope | reset_generation: intent["reset_generation"]},
         true <- not reset_since?(scope) || {:error, :profile_reset},
         {:ok, root} <- root_for(scope, intent["anchor"]),
         true <- root.root_key == intent["root_key"] || {:error, :draft_unavailable},
         entry when is_map(entry) <-
           Home.entry(scope, root.mail_key) || {:error, :draft_unavailable},
         %{} = view <- MailInteraction.tr_view(entry),
         true <- view["intent_epoch"] == intent["intent_epoch"] || {:error, :intent_epoch_changed},
         true <- not view["accepted"] || {:error, :already_accepted},
         true <- not view["dismissed"] || {:error, :proposal_dismissed},
         :ok <-
           if(get_in(view, ["tr", "draft", "draft_id"]) == draft_id,
             do: :already_materialized,
             else: :ok
           ),
         {:ok, _} <- draft_cfg(kind, scope, ports),
         {:ok, usage_id} <- reserve_draft(kind, scope, root, intent["evidence_rev"], ports) do
      case pop_and_commit_intent(c, scope, root, view, intent, kind, usage_id, ports) do
        {:ok, payload} ->
          ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, draft_id)
          {:ok, payload}

        {:error, reason} ->
          ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, draft_id)
          {:error, reason}
      end
    else
      :already_materialized ->
        ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, draft_id)
        preview_persisted(c, draft_id, expected, opts, ports, false)

      {:skip, :already_dispatched} ->
        ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, draft_id)

        case readable(c, draft_id, ports) do
          {:ok, _row} ->
            preview_persisted(c, draft_id, expected, opts, ports, false)

          _ ->
            withdraw_home_intent(c, intent)
            {:error, :already_dispatched}
        end

      {:skip, reason} ->
        {:error, reason}

      {:error, reason} = err
      when reason in [
             :daily_budget_exhausted,
             :image_budget_exhausted,
             :demo_budget_exhausted,
             :rate_limited,
             :proactivity_unavailable,
             :consent_revoked
           ] ->
        err

      {:error, reason} = err
      when reason in [
             :draft_expired,
             :profile_reset,
             :already_accepted,
             :proposal_dismissed,
             :intent_epoch_changed,
             :draft_unavailable
           ] ->
        ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, draft_id)
        err

      {:error, reason} ->
        ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, draft_id)
        record_on_demand_failure(c, intent)
        {:error, if(is_atom(reason), do: reason, else: :draft_failed)}

      _ ->
        ProactiveLocalDocs.delete_intent(c.owner_id, c.workspace_id, draft_id)
        record_on_demand_failure(c, intent)
        {:error, :draft_failed}
    end
  end

  defp pop_and_commit_intent(c, scope, root, view, intent, kind, usage_id, ports) do
    with {:ok, read} <- pop_intent_writing(intent),
         :ok <- check(read["evidence_rev"] == intent["evidence_rev"], :evidence_changed) do
      commit_materialized_intent(c, scope, root, view, intent, kind, read, ports)
    else
      {:error, :draft_expired} ->
        Usage.release_reservation(scope.owner_id, usage_id)
        withdraw_home_intent(c, intent)
        {:error, :draft_expired}

      {:skip, :evidence_changed} ->
        Usage.release_reservation(scope.owner_id, usage_id)
        record_on_demand_failure(c, intent)
        {:error, :evidence_changed}
    end
  end

  defp commit_materialized_intent(c, scope, root, view, intent, kind, read, ports) do
    with locale = Comma.Accounts.locale(scope.owner_id),
         {:ok, draft} <- generate_draft(kind, scope, read, ports, locale),
         :ok <- ProactiveLocalDocs.check_output(draft, read),
         :ok <- Availability.check_lane_tr(scope.owner_id),
         {:ok, row} <-
           write_draft(scope, root, view, read, draft, ports,
             draft_id: intent["id"],
             already_delivered: true,
             device_id: intent["device_id"]
           ) do
      # Draft is already committed to PG and Home `tr.draft`; do not emit
      # `tr_draft_failed` if reloading artifact bytes fails after commit.
      case ensure_preview_artifact(c, row, ports) do
        {:ok, loaded} ->
          entry = Home.entry(scope, loaded.mail_key)
          {:ok, preview_payload(loaded, entry, false, false, ports)}

        {:error, _} ->
          {:error, :draft_failed}
      end
    else
      {:skip, reason} ->
        {:error, reason}

      {:error, reason} ->
        record_on_demand_failure(c, intent)
        {:error, if(is_atom(reason), do: reason, else: :draft_failed)}

      _ ->
        record_on_demand_failure(c, intent)
        {:error, :draft_failed}
    end
  end

  defp pop_intent_writing(intent) do
    case ProactiveLocalDocs.pop_writing(%{
           "root_key" => intent["root_key"],
           "evidence_rev" => intent["evidence_rev"],
           "context_token" => intent["context_token"]
         }) do
      {:ok, read} -> {:ok, read}
      :error -> {:error, :draft_expired}
    end
  end

  defp ensure_preview_artifact(c, row, ports) do
    if row.artifact_kind in ["image", "demo"] and not is_binary(row.artifact_bytes) do
      case artifact(c, row, ports) do
        {:ok, loaded} -> {:ok, loaded}
        _ -> {:error, :draft_unavailable}
      end
    else
      {:ok, row}
    end
  end

  defp withdraw_home_intent(c, intent) do
    Home.mail_tr(c, %{
      "action" => "tr_withdraw",
      "key" => intent["mail_key"],
      "intent_epoch" => intent["intent_epoch"],
      "draft_id" => intent["id"],
      "intent_only" => true
    })
  rescue
    _ -> :ok
  end

  defp withdraw_home_intent_by_draft_id(c, draft_id) when is_binary(draft_id) do
    case Enum.find(Home.tr_entries(c), &(get_in(&1, ["tr", "intent", "draft_id"]) == draft_id)) do
      %{"thread_id" => root_key, "message_id" => intent_epoch} = entry
      when is_binary(root_key) and is_binary(intent_epoch) ->
        mail_key = entry["key"] || MailInteraction.tr_key(root_key)

        Home.mail_tr(c, %{
          "action" => "tr_withdraw",
          "key" => mail_key,
          "intent_epoch" => intent_epoch,
          "draft_id" => draft_id,
          "intent_only" => true
        })

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp record_on_demand_failure(c, intent) do
    Home.mail_tr(c, %{
      "action" => "tr_draft_failed",
      "key" => intent["mail_key"],
      "intent_epoch" => intent["intent_epoch"]
    })
  rescue
    _ -> :ok
  end

  @doc "Fail-open PubSub broadcast notifying connected SSE clients that a draft revision is ready."
  def broadcast_draft_ready(row, format \\ nil) do
    if SystemsRuntime.Proc.whereis(SalixWeb.PubSub) do
      topic = ProactiveTr.events_topic(row.owner_user_id, row.workspace_id)
      fmt = format || deliverable_format(row)

      payload =
        %{
          workspace_id: row.workspace_id,
          root_key: row.root_key,
          draft_id: row.id,
          draft_rev: row.draft_rev,
          artifact_kind: row.artifact_kind,
          title: row.title,
          expires_at_ms: DateTime.to_unix(row.expires_at, :millisecond)
        }
        |> then(fn map ->
          if is_binary(fmt), do: Map.put(map, :deliverable_format, fmt), else: map
        end)

      Phoenix.PubSub.broadcast(SalixWeb.PubSub, topic, {:proactive_draft_ready, payload})
    end

    :ok
  rescue
    _ -> :ok
  end

  defp contributing_sources(scope, root, read) do
    local? = root.anchor_type == "desktop_note" or read["local_writing"] == true

    main =
      source(
        scope,
        root.anchor_type,
        root.subject,
        root.anchor_key,
        read["title"],
        read["url"] || root_url(root),
        local?
      )

    edges =
      for %{"read_status" => "verified", "type" => type} = edge <- read["edges"] || [],
          %{source: %{"connectionId" => _}, subject: subject} <- [
            scope.grants[ProactiveAnchorRead.toolkit(type)]
          ] do
        source(scope, type, subject, edge["key"], nil, edge["url"], false)
        |> Map.merge(Map.take(edge, ["companion"]))
      end

    Enum.uniq_by([main | edges], & &1["anchor_key"])
  end

  defp source(scope, type, subject, key, title, url, local?) do
    note? = type == "desktop_note" or local?

    %{
      "source_id" =>
        if(note?, do: "desktop_note", else: ProactiveAnchorRead.source_id(scope, type)),
      "toolkit" => if(note?, do: "desktop_note", else: ProactiveAnchorRead.toolkit(type)),
      "account_subject" => subject,
      "anchor_key" => key,
      "label" => title || key,
      "url" => if(note?, do: url || "", else: url),
      "read_status" => "verified"
    }
  end

  def root_url(%{anchor_type: "notion", anchor: %{"page_id" => id}}),
    do: "https://www.notion.so/#{id}"

  def root_url(%{anchor_type: "drive", anchor: %{"file_id" => id}}),
    do: "https://drive.google.com/file/d/#{id}/view"

  def root_url(%{anchor_type: "slack", anchor: a}),
    do:
      "https://#{a["workspace_host"]}.slack.com/archives/#{a["channel"]}/p" <>
        String.replace(a["thread_ts"], ".", "")

  def root_url(%{anchor_type: "github", anchor: a}),
    do: "https://github.com/#{a["owner"]}/#{a["repo"]}/#{a["kind"]}/#{a["number"]}"

  def root_url(%{anchor_type: "github_run", anchor: a}),
    do: "https://github.com/#{a["owner"]}/#{a["repo"]}/actions/runs/#{a["number"]}"

  def root_url(%{anchor_type: "linear", anchor: a}),
    do: "https://linear.app/#{a["workspace_slug"]}/issue/#{a["identifier"]}"

  def root_url(%{anchor_type: type, anchor: %{"im_id" => id}}) when type in ~w(feishu lark),
    do: CommaWeb.RecommendationLarkMemberSource.im_url(type, id)

  def root_url(_root), do: nil

  def list_drafts(user, session, workspace, opts) do
    with {:ok, c, ports} <- context(user, session, workspace) do
      entries_by_draft_id =
        for entry <- Home.tr_entries(c),
            draft_id = get_in(entry, ["tr", "draft", "draft_id"]),
            is_binary(draft_id),
            into: %{},
            do: {draft_id, entry}

      drafts =
        for row <- ProactiveDrafts.list_readable(c.owner_id, c.workspace_id, now(ports)),
            entry = Map.get(entries_by_draft_id, row.id),
            not is_nil(entry),
            artifact_supported?(row, opts) do
          data = summary(row, entry)
          if row.artifact_mime, do: Map.put(data, :artifact_mime, row.artifact_mime), else: data
        end

      {:ok, %{drafts: drafts}}
    end
  end

  defp summary(row, entry) do
    fmt = deliverable_format(row, entry)

    row
    |> Map.take(~w(draft_rev root_key mail_key title artifact_kind)a)
    |> Map.put(:draft_id, row.id)
    |> Map.put(:expires_at_ms, DateTime.to_unix(row.expires_at, :millisecond))
    |> then(fn map ->
      if is_binary(fmt), do: Map.put(map, :deliverable_format, fmt), else: map
    end)
  end

  @lease ~w(draft_id draft_rev row_generation valid_until_ms expires_at_ms stale_unverified discussion_updated)a
  def preview(user, session, id, workspace, expected, opts) do
    lease? = Keyword.get(opts, :lease_only, false) == true

    with {:ok, c, ports} <- context(user, session, workspace) do
      if lease? do
        preview_persisted(c, id, expected, opts, ports, true)
      else
        case resolve_draft_access(user, session, c, ports, id, expected, opts) do
          {:persisted, result} -> result
          {:on_demand, ctx} -> materialize_intent(ctx)
          {:expired, error} -> error
          {:error, _} = error -> error
        end
      end
    end
  end

  defp preview_persisted(c, id, expected, opts, ports, lease?) do
    with {:ok, row} <- readable(c, id, ports),
         :ok <- ensure_artifact_supported(row, opts),
         true <-
           preview_rev_matches?(expected, row.draft_rev, lease?) || {:error, :draft_rev_changed},
         {:ok, scope} <- scope(c, ports, :consent_revoked),
         :ok <- verify(scope, row, ports),
         {:ok, stale?, updated?} <- freshness(scope, row, ports),
         # Fetch again after permission probes. Only the same live revision may leave.
         {:ok, current} <-
           if(not lease? and row.artifact_kind in ["image", "demo"],
             do: artifact(c, row, ports),
             else: readable(c, row.id, ports)
           ),
         entry when is_map(entry) <-
           Home.entry(c, current.mail_key) || {:error, :draft_unavailable},
         true <- held?(entry, current.id) || {:error, :draft_unavailable},
         true <- current.draft_rev == row.draft_rev || {:error, :draft_rev_changed} do
      payload = preview_payload(current, entry, stale?, updated?, ports)
      {:ok, if(lease?, do: Map.put(Map.take(payload, @lease), :lease_only, true), else: payload)}
    end
  end

  defp preview_rev_matches?(nil, _rev, _lease?), do: true
  defp preview_rev_matches?(rev, rev, _lease?), do: true
  # Non-lease preview with `expected_draft_rev=0` after an on-demand intent just committed
  # to `draft_rev: 1` (e.g. double-click or second device racing intent deletion) returns rev 1.
  defp preview_rev_matches?(0, 1, false), do: true
  defp preview_rev_matches?(_expected, _rev, _lease?), do: false

  def artifact(c, row, ports) do
    now = now(ports)

    ProactiveDrafts.get_readable_with_artifact(
      row.id,
      c.owner_id,
      c.workspace_id,
      now,
      row.draft_rev
    )
  end

  def fetch(c, id, ports),
    do: ProactiveDrafts.get_readable(id, c.owner_id, c.workspace_id, now(ports))

  def verify(scope, row, ports) do
    with :ok <- consent(scope, row),
         {:ok, objects} <- objects(scope, row),
         do: access(scope, objects, ports)
  end

  def consent(scope, row) do
    enabled = Comma.MemberSourceItems.enabled_source_ids(scope.profile)
    ok? = Enum.all?(row.contributing_sources, &(&1["source_id"] in ["desktop_note" | enabled]))
    if ok?, do: :ok, else: {:error, :consent_revoked}
  end

  # The contributing objects with the subject each must still be read with.
  # A rebound account (another subject) is no longer the owner's grant.
  defp objects(scope, row) do
    Enum.reduce_while(row.contributing_sources, {:ok, []}, fn source, {:ok, acc} ->
      type = anchor_type_of(source["anchor_key"])

      subject =
        if source["toolkit"] == "desktop_note" do
          document_subject(scope, type)
        else
          get_in(scope.grants, [source["toolkit"], :subject])
        end

      with true <- is_binary(subject) and subject == source["account_subject"],
           {:ok, anchor} <- ProactiveRootIdentity.anchor(type, source["anchor_key"]) do
        obj =
          anchor
          |> Map.put("subject", subject)
          |> Map.put("local_writing", source["toolkit"] == "desktop_note")

        {:cont, {:ok, [obj | acc]}}
      else
        _ -> {:halt, {:error, :object_access_denied}}
      end
    end)
    |> case do
      {:ok, objects} -> {:ok, Enum.reverse(objects)}
      error -> error
    end
  end

  defp access(scope, objects, ports) do
    with [_ | _] = remote <-
           Enum.reject(objects, &(&1["type"] == "desktop_note" or &1["local_writing"] == true)),
         {:error, reason} <- ProactiveAnchorRead.verify_access(scope, remote, ports) do
      {:error, if(reason == :denied, do: :object_access_denied, else: :permission_unverifiable)}
    else
      _ -> :ok
    end
  end

  # After successful probes, transient or cut reads can only show a stale snapshot.
  @transient ~w(transient rate_limited daily_budget_exhausted cooldown)a
  defp freshness(scope, row, ports) do
    with [%{"anchor_key" => key} | _] <- row.contributing_sources,
         {:ok, root} <- stored_root(scope, key, row.root_key),
         false <- root.anchor_type == "desktop_note" or local_writing_row?(row),
         {:ok, read} <-
           ProactiveAnchorRead.read(scope, with_companions(root, row), :reserved, ports),
         {:ok, verdict} <- ProactiveAnchorRead.verdict_against_draft(read, row) do
      {:ok, verdict in [:stale_unverified, :incomplete], verdict == :changed}
    else
      true -> {:ok, false, false}
      {:error, reason} when reason in @transient -> {:ok, true, false}
      _ -> {:error, :object_access_denied}
    end
  end

  def local_writing_row?(%{contributing_sources: sources})
      when is_list(sources) and sources != [],
      do: Enum.all?(sources, &(&1["source_id"] == "desktop_note"))

  def local_writing_row?(_), do: false

  def with_companions(root, row) do
    anchors =
      for %{"companion" => true, "anchor_key" => key} <- row.contributing_sources,
          do: %{"anchor_type" => anchor_type_of(key), "anchor_key" => key}

    Map.put(root, :companions, anchors)
  end

  defp preview_payload(row, entry, stale?, updated?, ports) do
    info = summary(row, entry)

    sources =
      for s <- row.contributing_sources do
        %{
          source_id: s["source_id"],
          toolkit: s["toolkit"],
          label: s["label"],
          url: s["url"],
          read_status: s["read_status"]
        }
      end

    base =
      Map.merge(info, %{
        row_generation: row.row_generation,
        intent_epoch: row.intent_epoch,
        intent_only: false,
        body_markdown: row.body_markdown,
        evidence_rev: row.evidence_rev,
        valid_until_ms: min(ProactiveTr.now_ms(ports) + @preview_lease_ms, info.expires_at_ms),
        snapshot_at_ms: DateTime.to_unix(row.updated_at, :millisecond),
        stale_unverified: stale?,
        discussion_updated: updated?,
        contributing_sources: sources
      })

    case {row.artifact_kind, row.artifact_bytes} do
      {"image", bytes} when is_binary(bytes) ->
        Map.merge(base, %{artifact_mime: row.artifact_mime, image_base64: Base.encode64(bytes)})

      {"demo", bytes} when is_binary(bytes) ->
        Map.merge(base, %{artifact_mime: row.artifact_mime, demo_html: bytes})

      _ ->
        base
    end
  end

  @doc "Revises a readable PRD draft in place via a short user instruction and CAS `expected_rev`."
  def steer(user, session, id, req, opts \\ []) do
    with :ok <- Availability.check_lane_tr(user["id"]),
         {:ok, c, ports} <- context(user, session, req["workspace_id"]),
         {:ok, row} <- readable(c, id, ports),
         true <- row.draft_rev == req["draft_rev"] || {:error, :draft_mismatch},
         true <- row.artifact_kind == "prd" || {:error, :unsupported_artifact_kind},
         :ok <- ensure_artifact_supported(row, opts),
         {:ok, scope} <- scope(c, ports, :consent_revoked),
         :ok <- verify(scope, row, ports),
         entry when is_map(entry) <-
           Home.entry(scope, row.mail_key) || {:error, :draft_unavailable},
         %{} = view <- MailInteraction.tr_view(entry),
         true <- not view["accepted"] || {:error, :already_accepted},
         true <- not view["dismissed"] || {:error, :proposal_dismissed},
         true <-
           MailInteraction.tr_steered_count(entry, ProactiveTr.now_ms(ports)) <
             MailInteraction.tr_steers_per_window() || {:error, :tr_rewrite_limit},
         {:ok, stale?, updated?} <- freshness(scope, row, ports),
         prev_format = deliverable_format(row, entry),
         {:ok, steered} <- run_steer(scope, row, req["instruction"], ports),
         :ok <- Availability.check_lane_tr(scope.owner_id),
         {:ok, updated} <- commit_steered(scope, row, steered, prev_format, ports) do
      Reaper.schedule(updated, updated.expires_at, ports)
      broadcast_draft_ready(updated, prev_format)
      updated_entry = Home.entry(scope, updated.mail_key)
      {:ok, preview_payload(updated, updated_entry, stale?, updated?, ports)}
    end
  end

  defp run_steer(scope, row, instruction, ports) do
    steer_fn = Map.get(ports, :steer, ports.llm)
    locale = Comma.Accounts.locale(scope.owner_id)

    input = %{
      "mode" => "steer",
      "title" => row.title,
      "current_markdown" => row.body_markdown,
      "instruction" => String.trim(instruction),
      "outputLanguage" => locale
    }

    with {:ok, answer} <- steer_fn.(input, max_tokens: ProactivePrd.max_tokens(), tools: []),
         {:ok, decoded} <- decode_steer(answer, row.title, row.body_markdown) do
      {:ok, decoded}
    end
  end

  defp decode_steer(answer, fallback_title, source_markdown) when is_binary(answer) do
    case Jason.decode(answer) do
      {:ok, %{} = map} -> decode_steer(map, fallback_title, source_markdown)
      _ -> {:error, :invalid_draft}
    end
  end

  defp decode_steer(%{"markdown" => md} = map, fallback_title, source_markdown)
       when is_binary(md) do
    trimmed = String.trim(md)

    cond do
      trimmed == "" ->
        {:error, :invalid_draft}

      byte_size(trimmed) > ProactiveDrafts.max_body_bytes() ->
        {:error, :draft_too_large}

      fabricated_urls_or_citations?(trimmed, source_markdown) ->
        {:error, :invalid_draft}

      true ->
        title =
          case map["title"] do
            t when is_binary(t) ->
              t = t |> String.replace(~r/\s+/, " ") |> String.trim()
              if t != "", do: String.slice(t, 0, 160), else: fallback_title

            _ ->
              fallback_title
          end

        {:ok, %{title: title, markdown: trimmed}}
    end
  end

  defp decode_steer(_, _fallback_title, _source_markdown), do: {:error, :invalid_draft}

  @any_url_re ~r/https?:\/\/[^\s<>)\]"'`]+/i
  @trailing_url_punct_re ~r/[.,;:!?]+$/
  @citation_tag_re ~r/\b(?:root|e\d+|local)#[A-Za-z0-9._:-]+/

  defp fabricated_urls_or_citations?(output_markdown, source_markdown) do
    allowed = source_markdown || ""

    bad_url? =
      Regex.scan(@any_url_re, output_markdown)
      |> Enum.any?(fn [raw] ->
        url = String.replace(raw, @trailing_url_punct_re, "")
        url != "" and not String.contains?(allowed, url)
      end)

    bad_cite? =
      Regex.scan(@citation_tag_re, output_markdown)
      |> Enum.any?(fn [tag] -> not String.contains?(allowed, tag) end)

    bad_url? or bad_cite?
  end

  defp commit_steered(scope, row, steered, prev_format, ports) do
    attrs = %{
      expected_rev: row.draft_rev,
      expected_reset_generation: scope.reset_generation,
      profile_id: row.profile_id,
      owner_user_id: scope.owner_id,
      workspace_id: scope.workspace_id,
      root_key: row.root_key,
      mail_key: row.mail_key,
      intent_epoch: row.intent_epoch,
      evidence_rev: row.evidence_rev,
      title: steered.title,
      contributing_sources: row.contributing_sources,
      body_markdown: steered.markdown,
      artifact_kind: "prd"
    }

    ProactiveDrafts.put(attrs, now(ports), fn handle ->
      cmd =
        %{
          "action" => "tr_draft",
          "key" => row.mail_key,
          "intent_epoch" => row.intent_epoch,
          "draft_id" => handle.draft_id,
          "draft_rev" => handle.draft_rev,
          "evidence_rev" => row.evidence_rev,
          "steer" => true
        }
        |> then(fn map ->
          if prev_format in ~w(comparison summary reply_draft),
            do: Map.put(map, "deliverable_format", prev_format),
            else: map
        end)

      with :ok <- Availability.check_lane_tr(scope.owner_id),
           {:ok, _} <- Home.mail_tr(scope, cmd) do
        :ok
      end
    end)
  end

  def discard(user, session, id, req) do
    with {:ok, c, ports} <- context(user, session, req["workspace_id"]),
         {:ok, row, changed?} <-
           ProactiveDrafts.discard_with_status(
             id,
             c.owner_id,
             c.workspace_id,
             req["draft_rev"],
             now(ports)
           ) do
      Reaper.schedule(row, row.burn_at, ports)
      if changed?, do: Home.emit("R", row.artifact_kind, "discarded")

      {:ok,
       %{
         ok: true,
         draft_id: row.id,
         row_generation: row.row_generation,
         burn_at_ms: DateTime.to_unix(row.burn_at, :millisecond),
         undo_window_ms: ProactiveDrafts.burn_ms()
       }}
    end
  end

  def undo_discard(user, session, id, req) do
    with {:ok, c, ports} <- context(user, session, req["workspace_id"]),
         {:ok, row} <-
           ProactiveDrafts.undo_discard(
             id,
             c.owner_id,
             c.workspace_id,
             req["row_generation"],
             now(ports)
           ) do
      {:ok,
       %{
         ok: true,
         draft_id: row.id,
         draft_rev: row.draft_rev,
         expires_at_ms: DateTime.to_unix(row.expires_at, :millisecond)
       }}
    end
  end

  defp readable(c, id, ports) do
    with {:ok, row} <- fetch(c, id, ports) do
      if held?(Home.entry(c, row.mail_key), row.id),
        do: {:ok, row},
        else: {:error, :draft_unavailable}
    end
  end

  defp held?(entry, draft_id), do: get_in(entry || %{}, ["tr", "draft", "draft_id"]) == draft_id

  def draft_ref(row), do: Map.take(row, ~w(owner_user_id workspace_id root_key id draft_rev)a)
  def artifact_supported?(%{artifact_kind: kind}, _) when kind in [nil, "prd"], do: true

  def artifact_supported?(%{artifact_kind: kind}, opts) when kind in ["image", "demo"] do
    key = if kind == "image", do: :supports_image?, else: :supports_demo?

    opts[key] == true or
      (match?(%Comma.ClientCapabilities{}, opts[:capabilities]) and
         MapSet.member?(opts[:capabilities].capabilities, "proactive-" <> kind))
  end

  def artifact_supported?(_, _), do: false

  def ensure_artifact_supported(r, o),
    do: if(artifact_supported?(r, o), do: :ok, else: {:error, :unsupported_artifact_kind})

  def check(true, _reason), do: :ok
  def check(false, reason), do: {:skip, reason}
end
