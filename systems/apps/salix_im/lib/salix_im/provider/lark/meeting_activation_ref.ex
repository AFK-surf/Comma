defmodule SalixIM.Provider.Lark.MeetingActivationRef do
  @moduledoc """
  A signed grant that lets a turn started by a finished Lark meeting send to
  one Lark target. The key is the connect's resource reference key, and the
  scope is the Group and the connect, so a grant of one connect opens nothing
  on another.
  """

  alias SalixIM.Provider.LarkSuite.MeetingActivationRef

  @region SalixIM.Provider.LarkSuite.Region.lark()

  @spec max_ref_bytes() :: pos_integer()
  defdelegate max_ref_bytes(), to: MeetingActivationRef

  def encode(scope, signing_key, grant),
    do: MeetingActivationRef.encode(scope, signing_key, grant, @region)

  def decode(ref, scope, signing_key),
    do: MeetingActivationRef.decode(ref, scope, signing_key, @region)
end
