defmodule CommaWeb.ProactiveCheck.Pipeline do
  @moduledoc """
  Unified port-injected screening pipeline shared by `CommaWeb.ProactiveCheck`,
  `CommaWeb.ProactiveReplay`, and offline evaluation runners.

  Injects four ports so production, replay, and virtual-clock evaluations execute
  the exact same OTP fast-pass, evidence loading, worker absorption, Decide
  pre-gate, bounded multi-round investigation, and `ProactiveCheck.decide/5`
  semantics with zero drift:

    * `:clock` — `%{now_ms: integer(), monotonic_ms: (-> integer())}` (defaults to `SystemsClock`)
    * `:decide` — `(args, entrypoint, deadline_ms -> {:ok, map()} | {:error, term()}) | :skip`
    * `:sources` — `%{with_evidence: (map() -> map()), research_env: (map() -> term()), run_research: (list(), term(), keyword() -> list())}`
    * `:llm` — `(round_input, opts -> {:ok, map()} | {:error, term()})`
  """

  alias CommaWeb.{
    MemberPortrait,
    ProactiveCheck,
    ProactiveEvidence,
    ProactiveOtpFastPath,
    ProactiveResearch,
    ProactiveTrust
  }

  alias SalixStore.ProactiveKernel

  @evidence_limit 12
  @otp_deadline_ms 1_500
  @pregate_deadline_ms 3_000

  @doc """
  Runs OTP fast-pass classification on `matters` using `ports.decide`.

  Returns `{fast_hits, escalates}` where `fast_hits` is a list of
  `{matter, {:fast_pass, fast_item, message}}` and `escalates` is the remaining
  list of matters to screen through the full pipeline.
  """
  def run_otp_fast_pass(matters, context, ports \\ %{})
      when is_list(matters) and is_map(context) do
    decide_port = Map.get(ports, :decide, :skip)
    now_ms = clock_now_ms(ports)

    if decide_port == :skip or matters == [] do
      {[], matters}
    else
      annotated =
        Enum.map(matters, fn matter ->
          {matter, ProactiveOtpFastPath.candidate_code(matter, now_ms)}
        end)

      if Enum.all?(annotated, &(elem(&1, 1) == :none)) do
        {[], matters}
      else
        locale = context[:locale] || "en"
        concurrency = Map.get(ports, :otp_concurrency, 4)

        classified =
          annotated
          |> run_stream(
            fn
              {matter, {:ok, code}} ->
                deadline = clock_monotonic_ms(ports) + @otp_deadline_ms

                result =
                  case decide_port.(
                         ProactiveOtpFastPath.decide_request(matter),
                         "proactive_otp_fastpass",
                         deadline
                       ) do
                    {:ok, answer} ->
                      ProactiveOtpFastPath.evaluate_answer(matter, code, locale, answer)

                    {:error, _reason} ->
                      :escalate
                  end

                {matter, result}

              {matter, :none} ->
                {matter, :escalate}
            end,
            concurrency,
            3_000
          )
          |> Enum.zip(matters)
          |> Enum.map(fn
            {{:ok, result}, _matter} -> result
            {{:exit, _reason}, matter} -> {matter, :escalate}
          end)

        {fast_hits, escalates} =
          Enum.split_with(classified, fn
            {_matter, {:fast_pass, _, _}} -> true
            _ -> false
          end)

        {fast_hits, Enum.map(escalates, &elem(&1, 0))}
      end
    end
  end

  @doc """
  Runs the full screening pipeline over `matters` (OTP fast-pass -> evidence ->
  portrait term matching -> worker absorption -> Decide pre-gate -> bounded
  multi-round LLM investigation -> `ProactiveCheck.decide/5`).

  Returns:
    `%{fast_passes: [{matter, {:fast_pass, item, msg}}], screened: [{matter, result}], meta: [map()]}`
  """
  def run(matters, context, ports \\ %{}) when is_list(matters) and is_map(context) do
    {fast_hits, remaining} = run_otp_fast_pass(matters, context, ports)

    {screened, meta} =
      if remaining == [] do
        {[], []}
      else
        screen_batch(remaining, context, ports)
      end

    fast_meta =
      Enum.map(fast_hits, fn {matter, {:fast_pass, item, _msg}} ->
        %{
          id: matter["id"],
          stage: :otp_fast_pass,
          pool: "code",
          rounds: 0,
          local: [],
          queries: [],
          findings: [],
          item: item
        }
      end)

    %{fast_passes: fast_hits, screened: screened, meta: fast_meta ++ meta}
  end

  @doc """
  Screens a batch of non-fast-passed `matters` with evidence loading, portrait
  terms, worker absorption, Decide pre-gate, and bounded multi-round LLM
  investigation. Returns `{screened_pairs, meta_list}`.
  """
  def screen_batch(matters, context, ports \\ %{}) when is_list(matters) and is_map(context) do
    statements = context[:statements] || []
    portrait_terms = MemberPortrait.targets(statements)["terms"] || []
    evidence_limit = Map.get(ports, :evidence_limit, @evidence_limit)
    read_ids = ProactiveCheck.select_evidence_ids(matters, evidence_limit)
    concurrency = Map.get(ports, :screen_concurrency, 1)
    timeout_ms = Map.get(ports, :screen_timeout_ms, 90_000)
    abort_ref = Map.get(ports, :abort_ref)
    abort_check = Map.get(ports, :abort_on_error?)

    results =
      matters
      |> run_stream(
        fn matter ->
          if is_reference(abort_ref) and :atomics.get(abort_ref, 1) == 1 do
            {{matter, {:error, :batch_aborted}}, empty_meta(matter, :batch_aborted)}
          else
            load_evidence? = MapSet.member?(read_ids, matter["id"])
            {res_pair, meta} = screen_one(matter, context, ports, portrait_terms, load_evidence?)

            if is_reference(abort_ref) and is_function(abort_check, 1) and
                 abort_check.(elem(res_pair, 1)) do
              :atomics.put(abort_ref, 1, 1)
            end

            {res_pair, meta}
          end
        end,
        concurrency,
        timeout_ms
      )
      |> Enum.zip(matters)
      |> Enum.map(fn
        {{:ok, {res_pair, meta}}, _matter} ->
          {res_pair, meta}

        {{:exit, _reason}, matter} ->
          {{matter, {:error, :model_timed_out}}, empty_meta(matter, :timeout)}
      end)

    {Enum.map(results, &elem(&1, 0)), Enum.map(results, &elem(&1, 1))}
  end

  @doc false
  def screen_one(matter, context, ports, portrait_terms, load_evidence? \\ true) do
    sources = Map.get(ports, :sources, %{})
    with_evidence = Map.get(sources, :with_evidence, & &1)

    matter = if load_evidence?, do: with_evidence.(matter), else: matter
    matter = ProactiveCheck.attach_portrait_terms(matter, portrait_terms)

    worker_anchors = context[:worker_anchors] || MapSet.new()

    if ProactiveCheck.absorbed_by_worker?(matter, worker_anchors) do
      assessment = %{
        "role" => "waiting",
        "link" => "assigned",
        "cost" => "",
        "due" => nil,
        "reversible" => true,
        "repeats" => false,
        "code" => false,
        "reason" => "Handled by active station Task"
      }

      {{matter, {:ok, {:settle_local, "briefing", assessment}}},
       empty_meta(matter, :worker_absorbed)}
    else
      case run_jev_pregate(matter, context, ports) do
        {:quiet, assessment} ->
          meta = empty_meta(matter, :jev_pregate)
          {{matter, {:ok, {:settle_local, "briefing", assessment}}}, meta}

        :escalate_to_llm ->
          {result, meta} = run_llm_screen(matter, context, ports)
          {{matter, result}, meta}
      end
    end
  end

  defp run_jev_pregate(matter, context, ports) do
    decide_port = Map.get(ports, :decide, :skip)

    cond do
      decide_port == :skip ->
        :escalate_to_llm

      ProactiveCheck.bypass_jev_pregate?(matter) ->
        :escalate_to_llm

      true ->
        args =
          ProactiveCheck.pregate_request(matter, context[:statements] || [], context[:notebook])

        deadline = clock_monotonic_ms(ports) + @pregate_deadline_ms

        case decide_port.(args, "proactive_pregate", deadline) do
          {:ok, answer} ->
            choice = get_in(answer, ["answers", "gate", "choice"])
            prob_bp = get_in(answer, ["answers", "gate", "probabilities_bp", choice]) || 0

            case ProactiveKernel.gate_jev_decision(%{choice: choice, probability_bp: prob_bp}) do
              :quiet ->
                assessment = %{
                  "role" => "reference",
                  "link" => "subscribed",
                  "cost" => "",
                  "due" => nil,
                  "reversible" => true,
                  "repeats" => false,
                  "code" => false,
                  "reason" => "Pre-gated by high-confidence Decide screen"
                }

                {:quiet, assessment}

              :escalate_to_llm ->
                :escalate_to_llm
            end

          {:error, _reason} ->
            :escalate_to_llm
        end
    end
  end

  defp run_llm_screen(matter, context, ports) do
    now = clock_at(ports)
    history = context[:history] || []
    statements = context[:statements] || []
    known = context[:known] || []
    notebook = context[:notebook]
    identity = context[:identity]
    timezone = context[:timezone] || "Etc/UTC"

    input =
      ProactiveCheck.attention_input(
        [matter],
        history,
        statements,
        now,
        known,
        notebook,
        identity
      )

    allow_investigate? = Map.get(context, :allow_investigate, true)

    effective_notebook = ProactiveCheck.notebook_for_items(notebook, [matter])
    sources = Map.get(ports, :sources, %{})
    research_env_fn = Map.get(sources, :research_env)
    env = if is_function(research_env_fn, 1), do: research_env_fn.(matter), else: nil

    local =
      if allow_investigate? and not is_nil(env),
        do: ProactiveResearch.local_context(matter, env),
        else: []

    input = if local == [], do: input, else: Map.put(input, "relatedContext", local)

    deadline_ms =
      case Map.get(ports, :research_deadline_ms) do
        :infinity -> :infinity
        n when is_integer(n) -> n
        _ -> clock_monotonic_ms(ports) + ProactiveResearch.total_timeout_ms()
      end

    investigate_loop(
      matter,
      input,
      now,
      known,
      env,
      local,
      effective_notebook,
      identity,
      timezone,
      ports,
      allow_investigate?,
      1,
      ProactiveResearch.max_rounds(),
      deadline_ms,
      MapSet.new(),
      [],
      []
    )
  end

  defp investigate_loop(
         matter,
         input,
         now,
         known,
         env,
         local,
         effective_notebook,
         identity,
         timezone,
         ports,
         allow_investigate?,
         round,
         max_rounds,
         deadline_ms,
         seen_queries,
         all_queries,
         all_findings
       ) do
    has_time? =
      deadline_ms == :infinity or deadline_ms - clock_monotonic_ms(ports) > 2_000

    can_investigate? = allow_investigate? and round < max_rounds and has_time?

    permitted_sources =
      ProactiveTrust.allowed_research_sources(matter)
      |> then(fn list ->
        if ProactiveEvidence.unfurl_allowed_item?(matter),
          do: list,
          else: Enum.reject(list, &(&1 == "web_read"))
      end)

    round_input =
      input
      |> then(&if(all_findings == [], do: &1, else: Map.put(&1, "research", all_findings)))
      |> then(fn map ->
        if round > 1,
          do:
            map
            |> Map.put("investigationRound", round)
            |> Map.put("maxInvestigationRounds", max_rounds),
          else: map
      end)

    llm_port = Map.fetch!(ports, :llm)

    with {:ok, answer} <-
           llm_port.(round_input,
             allow_investigate: can_investigate?,
             allowed_research_sources: permitted_sources
           ),
         {:ok, decision} <-
           ProactiveCheck.decide(answer, matter, now, known,
             allow_investigate: can_investigate?,
             related_context: local,
             research: all_findings,
             notebook: effective_notebook,
             member_identity: identity,
             timezone: timezone
           ) do
      case decision do
        :unclear when can_investigate? ->
          if answer["decision"] == "investigate" do
            policy_finding = %{
              "source" => "policy",
              "query" => "allowed_sources",
              "matches" => [],
              "note" =>
                "Requested research sources are not permitted for this item; allowed sources: #{Enum.join(permitted_sources, ", ")}. Decide now from existing context or permitted sources."
            }

            investigate_loop(
              matter,
              input,
              now,
              known,
              env,
              local,
              effective_notebook,
              identity,
              timezone,
              ports,
              false,
              max_rounds,
              max_rounds,
              deadline_ms,
              seen_queries,
              all_queries,
              ProactiveResearch.merge_findings(all_findings, [policy_finding])
            )
          else
            {{:ok, :unclear},
             %{
               id: matter["id"],
               stage: :llm_screen,
               pool: nil,
               rounds: round,
               local: local,
               queries: all_queries,
               findings: all_findings
             }}
          end

        {:investigate, queries} ->
          fresh_queries =
            Enum.reject(queries, fn q ->
              MapSet.member?(seen_queries, {q["source"], String.downcase(q["query"])})
            end)

          remaining_ms =
            if deadline_ms == :infinity,
              do: :infinity,
              else: deadline_ms - clock_monotonic_ms(ports)

          if fresh_queries == [] or (remaining_ms != :infinity and remaining_ms <= 1_000) do
            investigate_loop(
              matter,
              input,
              now,
              known,
              env,
              local,
              effective_notebook,
              identity,
              timezone,
              ports,
              false,
              max_rounds,
              max_rounds,
              deadline_ms,
              seen_queries,
              all_queries,
              all_findings
            )
          else
            sources = Map.get(ports, :sources, %{})
            run_research = Map.get(sources, :run_research, &ProactiveResearch.run/3)

            research_opts =
              [
                allowed_sources: ProactiveTrust.allowed_research_sources(matter),
                allow_web_read: ProactiveEvidence.unfurl_allowed_item?(matter)
              ]
              |> then(fn opts ->
                if is_integer(remaining_ms),
                  do: Keyword.put(opts, :timeout_ms, min(10_000, remaining_ms)),
                  else: opts
              end)

            findings =
              if is_nil(env), do: [], else: run_research.(fresh_queries, env, research_opts)

            next_seen =
              Enum.reduce(fresh_queries, seen_queries, fn q, acc ->
                MapSet.put(acc, {q["source"], String.downcase(q["query"])})
              end)

            merged_findings = ProactiveResearch.merge_findings(all_findings, findings)

            investigate_loop(
              matter,
              input,
              now,
              known,
              env,
              local,
              effective_notebook,
              identity,
              timezone,
              ports,
              allow_investigate?,
              round + 1,
              max_rounds,
              deadline_ms,
              next_seen,
              all_queries ++ fresh_queries,
              merged_findings
            )
          end

        {:handoff, item, message} ->
          attached_local = if item["decision"] == "signal", do: local, else: []
          item = ProactiveCheck.attach_research(item, attached_local, all_findings)
          pool = ProactiveCheck.pool_for(item, now)

          {{:ok, {:handoff, item, message}},
           %{
             id: matter["id"],
             stage: :llm_screen,
             pool: pool,
             rounds: round,
             local: local,
             queries: all_queries,
             findings: all_findings
           }}

        other ->
          {{:ok, other},
           %{
             id: matter["id"],
             stage: :llm_screen,
             pool: nil,
             rounds: round,
             local: local,
             queries: all_queries,
             findings: all_findings
           }}
      end
    else
      {:error, reason} ->
        {{:error, reason},
         %{
           id: matter["id"],
           stage: :llm_screen,
           pool: nil,
           rounds: round,
           local: local,
           queries: all_queries,
           findings: all_findings
         }}
    end
  end

  defp empty_meta(matter, stage) do
    %{
      id: matter["id"],
      stage: stage,
      pool: nil,
      rounds: 0,
      local: [],
      queries: [],
      findings: []
    }
  end

  defp clock_now_ms(ports) do
    case get_in(ports, [:clock, :now_ms]) do
      ms when is_integer(ms) -> ms
      _ -> SystemsClock.system_time(:millisecond)
    end
  end

  defp clock_at(ports) do
    case get_in(ports, [:clock, :at]) do
      %DateTime{} = dt -> dt
      _ -> DateTime.from_unix!(clock_now_ms(ports), :millisecond)
    end
  end

  defp clock_monotonic_ms(ports) do
    case get_in(ports, [:clock, :monotonic_ms]) do
      fun when is_function(fun, 0) -> fun.()
      _ -> SystemsClock.monotonic_time(:millisecond)
    end
  end

  defp run_stream(items, fun, concurrency, _timeout_ms) when concurrency <= 1 do
    Enum.map(items, fn item -> {:ok, fun.(item)} end)
  end

  defp run_stream(items, fun, concurrency, timeout_ms) do
    SystemsClock.async_stream(items, fun,
      max_concurrency: concurrency,
      timeout: timeout_ms,
      on_timeout: :kill_task,
      ordered: true
    )
  end
end
