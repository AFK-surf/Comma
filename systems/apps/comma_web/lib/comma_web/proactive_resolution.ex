defmodule CommaWeb.ProactiveResolution do
  @moduledoc """
  Monotonic version/build target extraction and comparison for proactive
  self-closing advice.

  Prevents late failure notifications from an older build or release (for
  example, an attempt-3 failure for `1.0.5 (27)`) from reopening a Home matter
  that was already closed by a newer build or release on the same track (for
  example, `1.0.6 (27)`).
  """

  @semver_re ~r/\bv?(\d{1,4})\.(\d{1,4})\.(\d{1,4})(?:\s*\(\s*(\d{1,6})\s*\)|\s+build\s*#?(\d{1,6}))?/i
  @repo_re ~r/\b([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)\b/
  @failure_re ~r/\b(fail(?:ed|ure|ing)?|reject(?:ed|ion)?|invalid|error|blocked|broken|crash(?:ed)?|unable|cannot)\b|失败|被拒|驳回|报错|异常/iu

  @generic_tokens MapSet.new(~w(
    a an the of to in on for with from by at as is are was were be been being
    has have had will would should could may might can not no new your our this
    that these those it its and or but if then now ready available complete
    completed finished processed processing succeeded success passed passing
    failed failure failing rejected rejection invalid error errors issue issues
    problem problems warning warnings alert alerts notice notification update
    updates build builds version release releases app store connect workflow
    workflows run runs job jobs attempt attempts action actions github actions
    check checks status report summary message email mail subject body link
    superseded resolved closed fixed handled done testing test
    testflight ios android macos windows linux desktop mobile web play google
    apple internal alpha beta canary nightly staging prod production preview
    track channel docker ghcr npm pypi cargo crates dmg ipa apk aab upload
    uploaded publish published deploy deployed deployment pipeline delayed
    console developer developers package packages container image binary
  ))

  @doc """
  Extracts a bounded release/build target map from a matter or raw text when
  an explicit `major.minor.patch` version is present. Returns `nil` when no
  structured version is found so non-versioned matters are never suppressed.
  """
  def extract_target(matter) when is_map(matter) do
    title = matter["title"] || matter["subject"] || ""
    excerpt = matter["excerpt"] || ""
    context = get_in(matter, ["context", "text"]) || ""
    url = matter["url"] || matter["source_url"] || ""

    linked_text =
      matter["linked"]
      |> List.wrap()
      |> Enum.map_join(" ", fn
        %{} = entry ->
          Enum.join(
            Enum.filter([entry["title"], entry["name"], entry["text"]], &is_binary/1),
            " "
          )

        _ ->
          ""
      end)

    text = Enum.join([title, excerpt, context, linked_text], " ")
    extract_target_from_text(text, Enum.join([title, url, linked_text], " "))
  end

  def extract_target(text) when is_binary(text), do: extract_target_from_text(text, text)
  def extract_target(_other), do: nil

  @doc """
  Extracts the highest versioned target referenced as the resolving outcome
  from a resolving matter and its screening assessment.
  """
  def extract_resolution_target(matter, assessment) when is_map(matter) do
    reason = if is_map(assessment), do: assessment["reason"] || "", else: ""
    title = matter["title"] || ""
    excerpt = matter["excerpt"] || ""
    context = get_in(matter, ["context", "text"]) || ""
    url = matter["url"] || ""

    track_source = Enum.join([title, reason, url], " ")
    candidates = [reason, title, excerpt, context]

    candidates
    |> Enum.flat_map(&all_targets_in_text(&1, track_source))
    |> Enum.max_by(&target_rank/1, fn -> nil end)
  end

  def extract_resolution_target(_matter, _assessment), do: nil

  @doc "Whether two structured targets refer to the same product/release track."
  def same_track?(%{"tokens" => a_tokens} = a, %{"tokens" => b_tokens} = b)
      when is_list(a_tokens) and is_list(b_tokens) do
    repo_a = a["repo"]
    repo_b = b["repo"]

    cond do
      is_binary(repo_a) and is_binary(repo_b) and repo_a != repo_b ->
        false

      is_binary(repo_a) and is_binary(repo_b) and repo_a == repo_b ->
        true

      true ->
        set_a = MapSet.new(a_tokens)
        set_b = MapSet.new(b_tokens)
        not MapSet.disjoint?(set_a, set_b)
    end
  end

  def same_track?(_a, _b), do: false

  @doc """
  Compares an incoming target against a closed resolution target on the same
  track: `:older`, `:equal`, `:newer`, or `:unrelated`.
  """
  def compare_targets(
        %{"version" => [_, _, _]} = incoming,
        %{"version" => [_, _, _]} = closed
      ) do
    if same_track?(incoming, closed) do
      in_rank = target_rank(incoming)
      closed_rank = target_rank(closed)

      cond do
        in_rank < closed_rank -> :older
        in_rank == closed_rank -> :equal
        true -> :newer
      end
    else
      :unrelated
    end
  end

  def compare_targets(_incoming, _closed), do: :unrelated

  @doc "Whether the matter's text describes a failure or rejection."
  def failure_signal?(matter) when is_map(matter) do
    text =
      [matter["title"], matter["excerpt"], get_in(matter, ["context", "text"])]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")

    Regex.match?(@failure_re, text)
  end

  def failure_signal?(text) when is_binary(text), do: Regex.match?(@failure_re, text)
  def failure_signal?(_other), do: false

  @doc """
  Returns `{:superseded, closed_matter}` when `incoming_matter` names a
  versioned release/build target strictly older than (or a failure on the same
  version as) a recently handled Home matter's recorded resolution target on
  the same release track; otherwise `false`.
  """
  def superseded_by_closed_matter?(incoming_matter, matters, continues_key \\ nil)
      when is_map(incoming_matter) and is_list(matters) do
    case extract_target(incoming_matter) do
      nil ->
        false

      incoming_target ->
        incoming_failure? = failure_signal?(incoming_matter)

        Enum.find_value(matters, false, fn closed ->
          with "handled" <- closed["state"],
               %{"target" => %{"version" => [_, _, _]} = closed_target} = res <-
                 closed["resolution"] do
            continues_match? = is_binary(continues_key) and closed["key"] == continues_key
            track_match? = continues_match? or same_track?(incoming_target, closed_target)

            if track_match? do
              in_rank = target_rank(incoming_target)
              closed_rank = target_rank(closed_target)

              cond do
                in_rank < closed_rank ->
                  {:superseded, closed}

                in_rank == closed_rank and incoming_failure? and res["kind"] == "resolved" ->
                  {:superseded, closed}

                true ->
                  false
              end
            else
              false
            end
          else
            _ -> false
          end
        end)
    end
  end

  @doc """
  Returns active automatic Home matter keys whose extracted versioned target is
  strictly older than `resolution_target` on the same release track.
  """
  def older_active_keys(entries, owner, %{"version" => [_, _, _]} = resolution_target)
      when is_map(entries) and is_binary(owner) do
    for {key, entry} <- entries,
        entry["owner_id"] == owner,
        entry["state"] == "active",
        entry["automatic"] == true,
        is_nil(entry["task_id"]),
        is_nil(entry["schedule_id"]),
        entry_target = extract_target(entry),
        compare_targets(entry_target, resolution_target) == :older,
        do: key
  end

  def older_active_keys(_entries, _owner, _resolution_target), do: []

  defp extract_target_from_text(text, track_source) when is_binary(text) do
    case all_targets_in_text(text, track_source) do
      [first | _] -> first
      [] -> nil
    end
  end

  defp all_targets_in_text(text, track_source) when is_binary(text) do
    tokens = track_tokens(track_source)
    repo = extract_repo(track_source)

    Regex.scan(@semver_re, text)
    |> Enum.map(fn match ->
      [_, maj, min, pat | rest] = match
      build_str = Enum.find(rest, &(is_binary(&1) and &1 != ""))
      version = [String.to_integer(maj), String.to_integer(min), String.to_integer(pat)]
      build = if build_str, do: String.to_integer(build_str), else: nil

      label =
        if build,
          do: "#{maj}.#{min}.#{pat} (#{build})",
          else: "#{maj}.#{min}.#{pat}"

      %{"version" => version, "tokens" => tokens, "label" => label}
      |> then(&if(build, do: Map.put(&1, "build", build), else: &1))
      |> then(&if(repo, do: Map.put(&1, "repo", repo), else: &1))
    end)
  end

  defp target_rank(%{"version" => [maj, min, pat]} = target) do
    {maj, min, pat, target["build"] || -1}
  end

  defp extract_repo(text) when is_binary(text) do
    case Regex.run(~r/github\.com\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)/i, text) do
      [_, repo] ->
        String.downcase(repo)

      nil ->
        case Regex.run(@repo_re, text) do
          [_, repo] ->
            down = String.downcase(repo)
            if String.contains?(down, "."), do: nil, else: down

          nil ->
            nil
        end
    end
  end

  defp track_tokens(text) when is_binary(text) do
    stripped =
      text
      |> String.downcase()
      |> String.replace(~r/https?:\/\/\S+/, " ")
      |> String.replace(@semver_re, " ")

    Regex.scan(~r/[a-z0-9][a-z0-9_-]{1,31}|[\p{Han}]{2,16}/u, stripped)
    |> List.flatten()
    |> Enum.reject(fn tok ->
      MapSet.member?(@generic_tokens, tok) or Regex.match?(~r/^\d+$/, tok)
    end)
    |> Enum.uniq()
    |> Enum.take(8)
  end
end
