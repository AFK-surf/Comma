defmodule SalixAgent.Ports.CxoDreaming do
  @moduledoc """
  Outbound port from the `"cxo"` Group's tools to CFT, which owns the
  offline Dreaming schedule, its runs and the Skill proposals
  (`BridgeForTeams.DreamingDistillation`). Salix cannot depend on CFT, so the
  binding is configured (`config :salix_agent, :cxo_dreaming_mod`).

    * `authorize_read/1`: admit one `cxo.list_tasks` or `cxo.read_task` call
      of a distillation Task. `request`: `"tenant_id"`, `"group_id"`,
      `"conversation_id"` (the call's sealed Task conversation), `"tool"`,
      and `"since"`/`"until"` for a listing. `{:ok, window}` or
      `{:error, reason}`; `:not_a_dreaming_run` when the conversation is no
      distillation Task.
    * `propose/1` and `list_proposals/1`: `dreaming.propose_skill` and
      `dreaming.list_proposals`. `request` adds `"principals"`
      (`[%{"connect_id", "open_id"}]`, the supervisors who asked) and the
      tool's arguments.

  Without a binding every call is refused.
  """

  @callback authorize_read(map()) :: {:ok, map()} | {:error, atom()}
  @callback propose(map()) :: {:ok, map()} | {:error, term()}
  @callback list_proposals(map()) :: {:ok, map()} | {:error, term()}

  def authorize_read(request), do: impl().authorize_read(request)
  def propose(request), do: impl().propose(request)
  def list_proposals(request), do: impl().list_proposals(request)

  defp impl, do: SystemsRuntime.get_env(:salix_agent, :cxo_dreaming_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixAgent.Ports.CxoDreaming

    @impl true
    def authorize_read(_request), do: {:error, :not_a_dreaming_run}

    @impl true
    def propose(_request), do: {:error, :cxo_dreaming_not_configured}

    @impl true
    def list_proposals(_request), do: {:error, :cxo_dreaming_not_configured}
  end
end
