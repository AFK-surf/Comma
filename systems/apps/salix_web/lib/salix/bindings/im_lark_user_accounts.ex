defmodule Salix.Bindings.IMLarkUserAccounts do
  @moduledoc """
  The Lark people who signed in for a Group, from its OAuth Bindings of
  provider `lark` (`Salix.Bindings.IMUserAccounts`). A person's own sign-in
  (an `"owner"`, as alias `lark-member` always has) is there only for a read
  that acts for them, within the limits there.
  """

  @behaviour SalixIM.Ports.LarkUserAccounts

  alias Salix.Bindings.IMUserAccounts

  @impl true
  def list(group_id, acting), do: IMUserAccounts.list("lark", group_id, acting)

  @impl true
  def access_token(agent_id, alias_name, acting),
    do:
      IMUserAccounts.access_token("lark", "LARK_USER_ACCESS_TOKEN", agent_id, alias_name, acting)

  @impl true
  def member_connect?(group_id), do: IMUserAccounts.member_connect?("lark", group_id)

  @impl true
  def member_connect_status(group_id),
    do: IMUserAccounts.member_connect_status("lark", group_id)
end
