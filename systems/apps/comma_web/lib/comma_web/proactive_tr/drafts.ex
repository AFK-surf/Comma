defmodule CommaWeb.ProactiveTr.Drafts do
  @moduledoc """
  Bind the owner's grants to a root, then draft only the admitted revision.
  Preview checks consent and each object again before it returns any content.
  """
  require Logger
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

    with true <- is_map(eval) and Map.get(eval, "kind", "prd") == kind,
         {:ok, _} <- draft_cfg(kind, scope, ports) do
      locale = Comma.Accounts.locale(scope.owner_id)

      result =
        with {:ok, read} <-
               if(root.anchor_type == "desktop_note",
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
               if(root.anchor_type == "desktop_note",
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

  defp write_draft(scope, root, view, read, prd, ports) do
    sources = contributing_sources(scope, root, read)

    attrs = %{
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
      artifact_kind: Map.get(prd, :artifact_kind, "prd"),
      artifact_mime: Map.get(prd, :artifact_mime),
      artifact_bytes: Map.get(prd, :artifact_bytes)
    }

    result =
      ProactiveDrafts.put(attrs, now(ports), fn handle ->
        with :ok <- Availability.check_lane_tr(scope.owner_id),
             {:ok, _} <-
               Home.mail_tr(scope, %{
                 "action" => "tr_draft",
                 "key" => root.mail_key,
                 "intent_epoch" => view["intent_epoch"],
                 "draft_id" => handle.draft_id,
                 "draft_rev" => handle.draft_rev,
                 "evidence_rev" => read["evidence_rev"]
               }) do
          :ok
        end
      end)

    with {:ok, row} <- result do
      Reaper.schedule(row, row.expires_at, ports)
      {:ok, row}
    end
  end

  defp contributing_sources(scope, root, read) do
    main =
      source(
        scope,
        root.anchor_type,
        root.subject,
        root.anchor_key,
        read["title"],
        read["url"] || root_url(root)
      )

    edges =
      for %{"read_status" => "verified", "type" => type} = edge <- read["edges"] || [],
          %{source: %{"connectionId" => _}, subject: subject} <- [
            scope.grants[ProactiveAnchorRead.toolkit(type)]
          ] do
        source(scope, type, subject, edge["key"], nil, edge["url"])
        |> Map.merge(Map.take(edge, ["companion"]))
      end

    Enum.uniq_by([main | edges], & &1["anchor_key"])
  end

  defp source(scope, type, subject, key, title, url) do
    note? = type == "desktop_note"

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
      held = MapSet.new(Home.tr_entries(c), &get_in(&1, ["tr", "draft", "draft_id"]))

      drafts =
        for row <- ProactiveDrafts.list_readable(c.owner_id, c.workspace_id, now(ports)),
            MapSet.member?(held, row.id),
            artifact_supported?(row, opts) do
          data = summary(row)
          if row.artifact_mime, do: Map.put(data, :artifact_mime, row.artifact_mime), else: data
        end

      {:ok, %{drafts: drafts}}
    end
  end

  defp summary(row) do
    row
    |> Map.take(~w(draft_rev root_key mail_key title artifact_kind)a)
    |> Map.put(:draft_id, row.id)
    |> Map.put(:expires_at_ms, DateTime.to_unix(row.expires_at, :millisecond))
  end

  @lease ~w(draft_id draft_rev row_generation valid_until_ms expires_at_ms stale_unverified discussion_updated)a
  def preview(user, session, id, workspace, expected, opts) do
    lease? = Keyword.get(opts, :lease_only, false) == true

    with {:ok, c, ports} <- context(user, session, workspace),
         {:ok, row} <- readable(c, id, ports),
         :ok <- ensure_artifact_supported(row, opts),
         true <- expected in [nil, row.draft_rev] || {:error, :draft_rev_changed},
         {:ok, scope} <- scope(c, ports, :consent_revoked),
         :ok <- verify(scope, row, ports),
         {:ok, stale?, updated?} <- freshness(scope, row, ports),
         # Fetch again after permission probes. Only the same live revision may leave.
         {:ok, current} <-
           if(not lease? and row.artifact_kind in ["image", "demo"],
             do: artifact(c, row, ports),
             else: readable(c, row.id, ports)
           ),
         true <-
           held?(Home.entry(c, current.mail_key), current.id) || {:error, :draft_unavailable},
         true <- current.draft_rev == row.draft_rev || {:error, :draft_rev_changed} do
      payload = preview_payload(current, stale?, updated?, ports)
      {:ok, if(lease?, do: Map.put(Map.take(payload, @lease), :lease_only, true), else: payload)}
    end
  end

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
        if source["toolkit"] == "desktop_note",
          do: "desktop_note::" <> scope.owner_id,
          else: get_in(scope.grants, [source["toolkit"], :subject])

      with true <- is_binary(subject) and subject == source["account_subject"],
           {:ok, anchor} <- ProactiveRootIdentity.anchor(type, source["anchor_key"]) do
        {:cont, {:ok, [Map.put(anchor, "subject", subject) | acc]}}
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
    with [_ | _] = remote <- Enum.reject(objects, &(&1["type"] == "desktop_note")),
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
         false <- root.anchor_type == "desktop_note",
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

  def with_companions(root, row) do
    anchors =
      for %{"companion" => true, "anchor_key" => key} <- row.contributing_sources,
          do: %{"anchor_type" => anchor_type_of(key), "anchor_key" => key}

    Map.put(root, :companions, anchors)
  end

  defp preview_payload(row, stale?, updated?, ports) do
    info = summary(row)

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
