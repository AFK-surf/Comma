defmodule SalixIM.Ports.CmftVoice do
  @moduledoc """
  Who speaks publicly for a Group's Triage: Triage itself, or the Group's
  Router because it runs on the Swarm's CMFT machine.

  A Swarm whose Router runs on CMFT (`execution_mode: "cmft"`, not
  `workers_only`) has one public voice: that Router. Slack Triage effects and
  group triage hand their work to the Router there instead of answering in
  the chat.
  `Salix.App.configure/0` binds `BridgeForTeams.TriageDelegation.triage_voice/1`
  before the Triage workers start; it reads the CMFT project authority
  (`BridgeForTeams.Cmft.resolve_cmft_project/1`) directly. When the mode cannot
  be read (the BFT Repo is not running yet, a database error, no Group) the
  answer is an error, and callers retry instead of answering. Without a binding
  (tests of Salix alone) Triage speaks.
  """

  @callback triage_voice(group_id :: String.t()) ::
              {:ok, :router | :triage} | {:error, term()}

  @spec triage_voice(String.t()) ::
          {:ok, :router | :triage} | {:error, term()}
  def triage_voice(group_id) when is_binary(group_id) and group_id != "" do
    impl().triage_voice(group_id)
  rescue
    _exception -> {:error, :cmft_voice_unavailable}
  catch
    :exit, _reason -> {:error, :cmft_voice_unavailable}
  end

  def triage_voice(_group_id), do: {:error, :cmft_voice_unavailable}

  defp impl, do: SystemsRuntime.get_env(:salix_im, :cmft_voice_mod, __MODULE__.Triage)

  defmodule Triage do
    @moduledoc false
    def triage_voice(_group_id), do: {:ok, :triage}
  end
end
