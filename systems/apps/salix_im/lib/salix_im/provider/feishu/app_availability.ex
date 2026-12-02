defmodule SalixIM.Provider.Feishu.AppAvailability do
  @moduledoc """
  Whether a connect's Feishu app is available to one person (the app's
  availability range, which the tenant's administrators set in the Feishu
  admin console), and who that person is.

  `CommaWeb.Stations` asks it on every station tool call of a person who has
  no account in the product (`SalixStore.StationMembers.app_member_role/2`)
  when the connect's member scope is `"organization"`
  (`SalixIM.ProviderConnects.Members`), so an administrator's change applies
  to the next call. The person's name
  and email are kept per connect and person for at most an hour, in a table
  of at most 10,000 entries that the connect API process owns
  (`SalixIM.Provider.Feishu.API`); availability itself is never kept.

  Availability needs the app permission `application:application:self_manage`;
  the email needs `contact:user.email:readonly`.

  """

  @type failure ::
          :not_available | :no_email | {:missing_scope, String.t()} | String.t()

  alias SalixIM.Provider.LarkSuite.AppAvailability

  @region SalixIM.Provider.LarkSuite.Region.feishu()

  @doc """
  The person `open_id` as the connect's app knows them, `%{"name", "email"}`,
  when the app is available to them: their item of the app's visibility check
  is on the white list and not on the black list. A person the check does not
  list is not available. The user is read only for a person it is available
  to. An empty email is `{:missing_scope, "contact:user.email:readonly"}`
  when the app's granted scopes lack that permission, else `:no_email`.
  """
  @spec member(map(), String.t()) :: {:ok, map()} | {:error, failure()}
  def member(connect, open_id), do: AppAvailability.member(connect, open_id, @region)

  @doc false
  def create_cache(), do: AppAvailability.create_cache(@region)

  @doc false
  def reset_cache(), do: AppAvailability.reset_cache(@region)
end
