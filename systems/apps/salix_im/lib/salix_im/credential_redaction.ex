defmodule SalixIM.CredentialRedaction do
  @moduledoc false

  defdelegate redact_untrusted_text(text), to: SalixStore.CredentialRedaction
  defdelegate withhold_bearer_credentials(text), to: SalixStore.CredentialRedaction
  defdelegate contains_credential?(value), to: SalixStore.CredentialRedaction
end
