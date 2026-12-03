defmodule SalixIM.Triage.WorkerSelection do
  @moduledoc """
  Assigns ordinary intake to its frozen dedicated Worker.

  The source projection resolves the domain-owned Worker before freezing.
  Historical model decisions retain alias restoration from their sealed roster.
  Admission still checks current project and Agent authority.
  """

  @kind "available_investigation_worker"
  @pregate_silence_reasons ~w(no_actionable_request already_answered)

  def kind, do: @kind
  def pregate_silence_reasons, do: @pregate_silence_reasons

  def refs(memory) when is_map(memory) do
    memory
    |> Map.get("facts", [])
    |> Enum.filter(&(&1["kind"] == @kind))
    |> Enum.map(& &1["source_ref"])
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  def refs(_memory), do: []

  def validate(decision, memory) when is_map(decision) do
    available = refs(memory)

    if Enum.all?(decision["delegations"] || [], &(&1["worker_ref"] in available)),
      do: :ok,
      else: {:error, :invalid_investigation_worker}
  end

  # Fresh ordinary batches always reach a Worker. Historical decisions and
  # scheduled reminder settlement keep their frozen decision contract.
  def intake?(context) when is_map(context) do
    mode = get_in(context, ["identity_context", "source_mode"])
    slack_context = context["slack_context"]

    case slack_context do
      %{"decision_target" => %{"syntactic_addressee" => addressee} = target}
      when is_binary(mode) and is_binary(addressee) ->
        target_ref = target["source_ref"]

        actor_is_agent? =
          Enum.any?(List.wrap(slack_context["messages"]), fn
            %{"source_ref" => ^target_ref, "actor_kind" => "agent"} -> true
            _ -> false
          end)

        SalixVerifiedKernel.Proactive.triage_intake?(mode, addressee, actor_is_agent?)

      _ ->
        false
    end
  end

  def intake?(_), do: false

  # Ordinary intake has one domain-owned Worker. The Worker decides whether
  # to participate after reading the current source; no model selects an Agent.
  def assignment(%{"snapshot" => context}) do
    with true <- intake?(context),
         [worker_ref] <- refs(context["team_project_memory"]),
         %{"source_ref" => source_ref} when is_binary(source_ref) <-
           get_in(context, ["slack_context", "decision_target"]) do
      {:ok,
       %{
         "schema" => "comma.triage-product-decision.v2",
         "communication" => pending_communication(),
         "companion_reaction" => nil,
         "context_candidates" => [],
         "delegations" => [
           %{
             "task" =>
               "Read the current source and decide whether to reply, react, investigate, follow up, or remain silent.",
             "worker_ref" => worker_ref,
             "source_refs" => [source_ref]
           }
         ],
         "identity_interpretation" => %{"topic" => "none", "referenced_principal_refs" => []}
       }}
    else
      _ -> {:error, :triage_worker_unavailable}
    end
  end

  def assignment(_), do: {:error, :triage_worker_unavailable}

  def pending_communication do
    %{
      "kind" => "silence",
      "reason" => "worker_pending",
      "explanation" => "The assigned Worker owns the participation decision.",
      "source_refs" => []
    }
  end

  def pregate_silence_decision(reason, explanation)
      when reason in @pregate_silence_reasons and is_binary(explanation) do
    %{
      "schema" => "comma.triage-product-decision.v2",
      "communication" => %{
        "kind" => "silence",
        "reason" => reason,
        "explanation" => explanation |> String.trim() |> String.slice(0, 280),
        "source_refs" => []
      },
      "companion_reaction" => nil,
      "context_candidates" => [],
      "delegations" => [],
      "identity_interpretation" => %{"topic" => "none", "referenced_principal_refs" => []}
    }
  end

  def pregate_silence_decision?(%{
        "schema" => "comma.triage-product-decision.v2",
        "communication" => %{
          "kind" => "silence",
          "reason" => reason,
          "explanation" => explanation,
          "source_refs" => []
        },
        "companion_reaction" => nil,
        "context_candidates" => [],
        "delegations" => [],
        "identity_interpretation" => %{"topic" => "none", "referenced_principal_refs" => []}
      })
      when reason in @pregate_silence_reasons and is_binary(explanation) do
    String.trim(explanation) != ""
  end

  def pregate_silence_decision?(_decision), do: false

  def validate_intake(decision, context) do
    if intake?(context) do
      cond do
        pregate_silence_decision?(decision) ->
          :ok

        match?([_], decision["delegations"]) and
          decision["communication"] == pending_communication() and
          is_nil(decision["companion_reaction"]) and
          decision["context_candidates"] == [] and
            validate(decision, context["team_project_memory"]) == :ok ->
          :ok

        true ->
          {:error, :invalid_triage_worker_assignment}
      end
    else
      :ok
    end
  end

  def restore(delegations, raw_memory, aliases) do
    available = refs(raw_memory)
    by_alias = Map.new(aliases, fn {raw, projected} -> {projected, raw} end)

    Enum.reduce_while(delegations, {:ok, []}, fn delegation, {:ok, acc} ->
      # Already committed decisions predate Worker selection. New model output
      # must have a closed Worker ref before it reaches this materializer.
      case Map.fetch(delegation, "worker_ref") do
        :error ->
          {:cont, {:ok, [delegation | acc]}}

        {:ok, selected} ->
          case Map.fetch(by_alias, selected) do
            {:ok, "comma-agent://" <> worker_id = ref} when worker_id != "" ->
              if ref in available,
                do: {:cont, {:ok, [Map.put(delegation, "worker_ref", ref) | acc]}},
                else: {:halt, {:error, :invalid_investigation_worker}}

            _ ->
              {:halt, {:error, :invalid_investigation_worker}}
          end
      end
    end)
    |> case do
      {:ok, restored} -> {:ok, Enum.reverse(restored)}
      error -> error
    end
  end
end
