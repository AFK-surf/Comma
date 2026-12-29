defmodule SalixIM.Ports.GroupTriageIntakeGate do
  @moduledoc """
  Lightweight Stage-1 pre-gate for unified group chat triage (`SalixIM.GroupTriage`).

  Runs before the full evaluator or CMFT Router handoff so obvious ambient
  chatter, peer coordination, and exchanges with other bots settle directly as
  `{:silence, reason_code}`. Any actionable signal, uncertainty, missing
  configuration, timeout, or failure fails open to `:investigate`. Only an
  account that cannot pay for the call answers `:billing_unavailable`: the
  batch ends there, since every later step costs more.
  """

  @type verdict :: {:silence, reason :: String.t()} | :investigate | :billing_unavailable

  @callback evaluate(request :: map(), identity :: map(), opts :: keyword()) :: verdict()

  @doc """
  Evaluates a group triage batch through the configured `:group_triage_intake_gate`
  implementation, failing open to `:investigate` when unconfigured.
  """
  @spec evaluate(map(), map(), keyword()) :: verdict()
  def evaluate(request, identity, opts \\ []) when is_map(request) and is_map(identity) do
    case SystemsRuntime.get_env(:salix_im, :group_triage_intake_gate) do
      mod when is_atom(mod) and not is_nil(mod) ->
        mod.evaluate(request, identity, opts)

      _unconfigured ->
        :investigate
    end
  end
end
