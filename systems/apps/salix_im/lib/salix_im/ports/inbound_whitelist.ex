defmodule SalixIM.Ports.InboundWhitelist do
  @moduledoc """
  Outbound port for the one write an approved join request makes
  (`SalixIM.LarkSuiteWhitelistRequests`): one provider user key added to a
  `"standard"` Group's inbound whitelist `members`. The Group record stays
  owned by the control plane (`Salix.Control.Groups`).
  """

  @doc """
  Adds `key` (`provider_user|<connect_id>|<open_id>`) to the Group's
  `inbound_whitelist.members`. A key already listed is `:ok`. A full list is
  `{:error, :inbound_whitelist_full}`; a `"cxo"` or `"privacy"` Group is
  `{:error, :inbound_whitelist_locked}`.
  """
  @callback add_member(group_id :: String.t(), key :: String.t()) :: :ok | {:error, term()}

  def add_member(group_id, key), do: impl().add_member(group_id, key)

  @doc """
  Records a lead's decision on a whitelist request card of the Group for its
  owners (`facts`: `decision` `"approved"` or `"rejected"`, `provider`,
  `connect_id`, `via`). Best effort: always `:ok`.
  """
  @callback record_decision(group_id :: String.t(), facts :: map()) :: :ok

  def record_decision(group_id, facts) do
    impl().record_decision(group_id, facts)
    :ok
  rescue
    _exception -> :ok
  end

  defp impl,
    do: SystemsRuntime.get_env(:salix_im, :inbound_whitelist_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.InboundWhitelist

    @impl true
    def add_member(_group_id, _key), do: {:error, :inbound_whitelist_not_configured}

    @impl true
    def record_decision(_group_id, _facts), do: :ok
  end
end
