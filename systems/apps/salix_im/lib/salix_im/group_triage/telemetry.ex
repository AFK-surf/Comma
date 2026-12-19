defmodule SalixIM.GroupTriage.Telemetry do
  @moduledoc """
  Finite-cardinality, content-free Prometheus metrics for unified group chat
  triage (`SalixIM.GroupTriage`) and its Stage-1 Jev intake pre-gate
  (`SalixWeb.GroupTriageIntakeGate`).
  """

  import Telemetry.Metrics

  @batch_event [:salix_im, :group_triage, :batch]
  @intake_gate_event [:salix_im, :group_triage, :intake_gate]

  @providers ~w(slack feishu lark telegram other)
  @voices ~w(triage lead operator router paused unknown other)
  @states ~w(applied stale retry failed investigating other)
  @decision_kinds ~w(silence reaction reply delegate none other)
  @reason_codes ~w(
    already_handled
    no_useful_addition
    insufficient_evidence
    ambient_chatter
    external_chat
    audience_unknown
    audience_changed
    paused
    cmft_router
    cmft_router_low_signal
    operator_wake
    operator_fork_reply
    operator
    source_disabled
    target_changed
    lease_lost
    voice_changed
    investigation_ready
    investigation_replied
    investigation_expired
    investigation_off
    cmft_voice_unavailable
    router_handoff_unavailable
    evaluation_failed
    billing_unavailable
    group_unavailable
    connect_unavailable
    none
    other
  )
  @gate_outcomes ~w(silence_chatter silence_no_addition investigate unconfigured error other)

  @batch_duration_buckets [5, 10, 25, 50, 100, 250, 500, 1_000, 2_500, 5_000, 15_000]
  @gate_duration_buckets [5, 10, 25, 50, 100, 250, 500, 1_000, 2_500, 5_000]

  @doc "Prometheus-owned metric definitions for unified group triage."
  def metrics do
    [
      # How many group triage batches settled per platform, voice, outcome, and
      # silence/delegation reason? Tracks Router wakeup volume and silence mix.
      counter("salix_im.group_triage.batches.total",
        event_name: @batch_event,
        tags: [:provider, :mode, :state, :kind, :reason],
        tag_values: &batch_tags/1
      ),
      # How long does end-to-end group triage batch processing take per
      # platform, voice, and terminal state? Detects slow context reads or stalls.
      distribution("salix_im.group_triage.batch.duration_ms",
        event_name: @batch_event,
        measurement: :duration_ms,
        tags: [:provider, :mode, :state],
        tag_values: &batch_duration_tags/1,
        reporter_options: [buckets: @batch_duration_buckets]
      ),
      # What share of ambient batches does the Stage-1 Jev pre-gate silence vs
      # pass through vs fail open (error/unconfigured) per platform?
      counter("salix_im.group_triage.intake_gate.total",
        event_name: @intake_gate_event,
        tags: [:provider, :outcome],
        tag_values: &intake_gate_tags/1
      ),
      # How fast is the Stage-1 Jev pre-gate responding per platform and
      # outcome? Flags latency spikes approaching the 3 s fail-open deadline.
      distribution("salix_im.group_triage.intake_gate.duration_ms",
        event_name: @intake_gate_event,
        measurement: :duration_ms,
        tags: [:provider, :outcome],
        tag_values: &intake_gate_tags/1,
        reporter_options: [buckets: @gate_duration_buckets]
      )
    ]
  end

  @doc "Emits one content-free batch settlement event."
  @spec emit_batch(String.t() | nil, atom() | String.t(), map(), non_neg_integer()) :: :ok
  def emit_batch(provider, voice, outcome, duration_ms) when is_map(outcome) do
    metadata = %{
      provider: finite(provider, @providers),
      voice: finite(voice, @voices),
      state: finite(Map.get(outcome, :state), @states),
      decision_kind: finite(Map.get(outcome, :decision_kind) || "none", @decision_kinds),
      reason_code:
        finite(
          Map.get(outcome, :reason_code) || Map.get(outcome, :error_code) || "none",
          @reason_codes
        )
    }

    SystemsRuntime.Telemetry.execute(
      @batch_event,
      %{count: 1, duration_ms: max(duration_ms, 0)},
      metadata
    )

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc "Emits one content-free Stage-1 intake gate event."
  @spec emit_intake_gate(String.t() | nil, String.t() | atom(), non_neg_integer()) :: :ok
  def emit_intake_gate(provider, outcome, duration_ms) do
    metadata = %{
      provider: finite(provider, @providers),
      outcome: finite(outcome, @gate_outcomes)
    }

    SystemsRuntime.Telemetry.execute(
      @intake_gate_event,
      %{count: 1, duration_ms: max(duration_ms, 0)},
      metadata
    )

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp batch_tags(meta) do
    %{
      provider: finite(meta[:provider], @providers),
      mode: finite(meta[:voice] || meta[:mode], @voices),
      state: finite(meta[:state], @states),
      kind: finite(meta[:decision_kind] || meta[:kind] || "none", @decision_kinds),
      reason: finite(meta[:reason_code] || meta[:reason] || "none", @reason_codes)
    }
  end

  defp batch_duration_tags(meta) do
    %{
      provider: finite(meta[:provider], @providers),
      mode: finite(meta[:voice] || meta[:mode], @voices),
      state: finite(meta[:state], @states)
    }
  end

  defp intake_gate_tags(meta) do
    %{
      provider: finite(meta[:provider], @providers),
      outcome: finite(meta[:outcome], @gate_outcomes)
    }
  end

  defp finite(value, allowed) when is_atom(value) and not is_nil(value),
    do: finite(Atom.to_string(value), allowed)

  defp finite(value, allowed) when is_binary(value) do
    if value in allowed, do: value, else: "other"
  end

  defp finite(_value, _allowed), do: "other"
end
