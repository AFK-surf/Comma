defmodule SalixIM.Ports.CmftVoice do
  @moduledoc """
  Who speaks publicly for a Group's Triage: Triage itself, or the Group's
  Router because it runs on the Swarm's CMFT machine.

  A Swarm whose Router runs on CMFT (`execution_mode: "cmft"`, not
  `workers_only`) has one public voice: that Router. Slack Triage effects and
  group triage hand their work to the Router there instead of answering in
  the chat. An AI colleague (`:operator`; `:lead` from a CFT node of an
  earlier release during a rollout, handled the same) speaks only through
  its Router and wakes only for batches
  whose senders prove `:internal_only` (`SalixIM.OperatorAudience` — on
  Slack, human senders plus live-verified workspace root bots/apps with a
  per-channel sliding-window cap on bot-only wakes; on Feishu/Lark, human
  senders only): group triage checks sender audience before
  evaluation and before Router handoff (including full-CMFT `:router` Groups
  marked `operator`), decides whether to wake the Router for an internal
  colleague's batch, and the Router decides what to say and when to ask its
  lead first (`SalixIM.GroupTriage`). A paused AI colleague
  (`:paused`) is silent: group triage evaluates nothing, and
  `swarm_paused?/1` keeps people's messages from its Router.
  `Salix.App.configure/0` binds `BridgeForTeams.TriageDelegation.triage_voice/1`
  before the Triage workers start; it reads the CMFT project authority
  (`BridgeForTeams.Cmft.resolve_cmft_project/1`) directly. When the mode cannot
  be read (the BFT Repo is not running yet, a database error, no Group) the
  answer is an error, and callers retry instead of answering. Without a binding
  (tests of Salix alone) Triage speaks.
  """

  @callback triage_voice(group_id :: String.t()) ::
              {:ok, :router | :triage | :lead | :operator | :paused} | {:error, term()}

  @callback swarm_paused?(group_id :: String.t()) :: {:ok, boolean()} | {:error, term()}

  @optional_callbacks swarm_paused?: 1

  @spec triage_voice(String.t()) ::
          {:ok, :router | :triage | :lead | :operator | :paused} | {:error, term()}
  def triage_voice(group_id) when is_binary(group_id) and group_id != "" do
    impl().triage_voice(group_id)
  rescue
    _exception -> {:error, :cmft_voice_unavailable}
  catch
    :exit, _reason -> {:error, :cmft_voice_unavailable}
  end

  def triage_voice(_group_id), do: {:error, :cmft_voice_unavailable}

  @doc """
  Whether the Swarm of `group_id` is paused (an AI colleague its lead
  paused). `{:error, _}` when that cannot be read now: the caller asks the
  provider to deliver again rather than drop a person's message. A binding
  without the callback pauses nothing.
  """
  @spec swarm_paused?(String.t()) :: {:ok, boolean()} | {:error, term()}
  def swarm_paused?(group_id) when is_binary(group_id) and group_id != "" do
    impl = impl()

    if Code.ensure_loaded?(impl) and function_exported?(impl, :swarm_paused?, 1),
      do: impl.swarm_paused?(group_id),
      else: {:ok, false}
  rescue
    _exception -> {:error, :swarm_pause_unavailable}
  catch
    :exit, _reason -> {:error, :swarm_pause_unavailable}
  end

  def swarm_paused?(_group_id), do: {:ok, false}

  defp impl, do: SystemsRuntime.get_env(:salix_im, :cmft_voice_mod, __MODULE__.Triage)

  defmodule Triage do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :triage}
  end
end
