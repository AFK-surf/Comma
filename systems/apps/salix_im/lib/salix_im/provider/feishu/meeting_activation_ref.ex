defmodule SalixIM.Provider.Feishu.MeetingActivationRef do
  @moduledoc false

  alias SalixIM.Provider.LarkSuite.MeetingActivationRef

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @spec max_ref_bytes() :: pos_integer()
  defdelegate max_ref_bytes(), to: MeetingActivationRef

  def encode(scope, signing_key, grant),
    do: MeetingActivationRef.encode(scope, signing_key, grant, @region)

  def decode(ref, scope, signing_key),
    do: MeetingActivationRef.decode(ref, scope, signing_key, @region)
end
